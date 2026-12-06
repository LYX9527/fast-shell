package fastshell.kafka;

import java.util.ArrayList;
import java.util.Collection;
import java.util.Comparator;
import java.util.HashMap;
import java.util.HashSet;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Optional;
import java.util.PriorityQueue;
import java.util.Set;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicBoolean;

import fastshell.kafka.Protocol.Failure;
import fastshell.kafka.Protocol.Reply;
import fastshell.kafka.Protocol.Request;

import static fastshell.kafka.Deadline.API_MILLIS;
import static fastshell.kafka.KafkaArguments.MAX_PARTITIONS;
import static fastshell.kafka.KafkaArguments.groupName;
import static fastshell.kafka.KafkaArguments.topicName;
import static fastshell.kafka.KafkaDriver.COMMON;
import static fastshell.kafka.KafkaDriver.CONSUMER_PKG;
import static fastshell.kafka.KafkaDriver.TOPIC_PARTITION;
import static fastshell.kafka.KafkaDriver.call;
import static fastshell.kafka.KafkaDriver.close;
import static fastshell.kafka.KafkaDriver.collection;
import static fastshell.kafka.KafkaDriver.construct;
import static fastshell.kafka.KafkaDriver.invoke;
import static fastshell.kafka.KafkaDriver.map;
import static fastshell.kafka.KafkaDriver.signature;
import static fastshell.kafka.KafkaDriver.topicPartition;
import static fastshell.kafka.KafkaDriver.type;
import static fastshell.kafka.Protocol.MAX_ROWS;
import static fastshell.kafka.Protocol.checkSize;
import static fastshell.kafka.Protocol.errorCode;
import static fastshell.kafka.Protocol.number;
import static fastshell.kafka.Protocol.string;

/** Broker metadata and administrative operations; writes never retry. */
final class Admin {
    private static final String ADMIN_PKG = "org.apache.kafka.clients.admin.";
    private static final String ADMIN = ADMIN_PKG + "Admin";
    private static final String LIMITED = "limited";
    // Leave a wire row and enough bytes for the partial-result marker.
    private static final int MAX_LISTINGS = MAX_ROWS - 1;
    private static final long LIMITED_BYTES = Reply.encodedSize(LIMITED);
    private static final Comparator<Listing> LISTING_ORDER =
            Comparator.comparing(Listing::name).thenComparing(Listing::detail);

    private record Listing(String name, String detail) { }

    private final Deadline deadline;
    private final Reply reply;

    Admin(Deadline deadline, Reply reply) {
        this.deadline = deadline;
        this.reply = reply;
    }

    void run(Request request, Map<String, Object> config, AtomicBoolean writeStarted) throws Exception {
        // Read-only calls may need protocol/coordinator fallback (including classic groups).
        // Administrative writes are never retried.
        config.put("retries", switch (request.operation()) {
            case "createTopic", "deleteTopic", "deleteGroup" -> 0;
            default -> 2;
        });
        Object admin = invoke(ADMIN, null, "create", signature(Map.class), config);
        try {
            administer(admin, request, writeStarted);
        } finally {
            close(ADMIN, admin);
        }
    }

    void checkProduceTarget(Map<String, Object> config, String topic, Integer partition) throws Exception {
        Map<String, Object> readConfig = new HashMap<>(config);
        readConfig.put("retries", 2);
        Object admin = invoke(ADMIN, null, "create", signature(Map.class), readConfig);
        try {
            Collection<?> partitions = topicPartitions(admin, topic);
            if (partition != null && partition >= partitions.size()) throw new Failure("INVALID_REQUEST");
        } finally {
            close(ADMIN, admin);
        }
    }

    private void administer(Object admin, Request request, AtomicBoolean writeStarted) throws Exception {
        switch (request.operation()) {
            case "health" -> health(admin);
            case "topics" -> topics(admin);
            case "topic" -> topic(admin, topicName(request.arg(0, 249)));
            case "configs" -> configs(admin, topicName(request.arg(0, 249)));
            case "groups" -> groups(admin);
            case "group" -> group(admin, groupName(request.arg(0, 512)));
            case "createTopic" -> {
                String name = topicName(request.arg(0, 249));
                int partitions = (int) number(request.arg(1, 12), 1, MAX_PARTITIONS);
                short replicas = (short) number(request.arg(2, 6), 1, Short.MAX_VALUE);
                Object topic = construct(ADMIN_PKG + "NewTopic", signature(String.class, int.class, short.class),
                        name, partitions, replicas);
                writeStarted.set(true);
                adminResult(admin, "createTopics", signature(Collection.class), "CreateTopicsResult", "all",
                        List.of(topic));
            }
            case "deleteTopic" -> {
                String name = topicName(request.arg(0, 249));
                writeStarted.set(true);
                adminResult(admin, "deleteTopics", signature(Collection.class), "DeleteTopicsResult", "all",
                        List.of(name));
            }
            case "deleteGroup" -> {
                String name = groupName(request.arg(0, 512));
                writeStarted.set(true);
                adminResult(admin, "deleteConsumerGroups", signature(Collection.class),
                        "DeleteConsumerGroupsResult", "all", List.of(name));
            }
            default -> throw new Failure("INVALID_REQUEST");
        }
    }

    private void health(Object admin) throws Exception {
        Object result = call(ADMIN, admin, "describeCluster");
        String owner = ADMIN_PKG + "DescribeClusterResult";
        Object id = await(call(owner, result, "clusterId"));
        Object controller = await(call(owner, result, "controller"));
        reply.row("health", string(id), controller == null ? "" : nodeId(controller));
        Collection<?> nodes = collection(await(call(owner, result, "nodes")));
        checkSize(nodes.size(), MAX_ROWS - 1);
        for (Object node : nodes) {
            reply.row("broker", nodeId(node), string(call(COMMON + "Node", node, "host")),
                    string(call(COMMON + "Node", node, "port")), string(call(COMMON + "Node", node, "rack")));
        }
    }

    private void topics(Object admin) throws Exception {
        String optionName = ADMIN_PKG + "ListTopicsOptions";
        Object options = construct(optionName, signature());
        invoke(optionName, options, "listInternal", signature(boolean.class), true);
        Collection<?> listings = collection(adminResult(admin, "listTopics", signature(type(optionName)),
                "ListTopicsResult", "listings", options));
        writeListings(listings, "topic", ADMIN_PKG + "TopicListing", "name", "isInternal");
    }

    private void topic(Object admin, String name) throws Exception {
        Collection<?> partitions = topicPartitions(admin, name);
        checkSize(partitions.size(), MAX_PARTITIONS);
        String owner = COMMON + "TopicPartitionInfo";
        Map<Object, Object> metadata = new LinkedHashMap<>();
        for (Object p : partitions) {
            int id = (int) call(owner, p, "partition");
            metadata.put(topicPartition(name, id), p);
        }
        Map<Object, Long> starts = adminOffsets(admin, metadata.keySet(), "earliest", false);
        Map<Object, Long> ends = adminOffsets(admin, metadata.keySet(), "latest", false);
        for (Map.Entry<Object, Object> entry : metadata.entrySet()) {
            Object p = entry.getValue();
            Object leader = call(owner, p, "leader");
            reply.row("partition", string(call(owner, p, "partition")), leader == null ? "" : nodeId(leader),
                    nodeIds(collection(call(owner, p, "replicas"))), nodeIds(collection(call(owner, p, "isr"))),
                    string(starts.get(entry.getKey())), string(ends.get(entry.getKey())));
        }
    }

    private Collection<?> topicPartitions(Object admin, String name) throws Exception {
        Map<?, ?> descriptions = map(adminResult(admin, "describeTopics", signature(Collection.class),
                "DescribeTopicsResult", "allTopicNames", List.of(name)));
        Object description = descriptions.get(name);
        if (description == null) throw new Failure("TOPIC_NOT_FOUND");
        return collection(call(ADMIN_PKG + "TopicDescription", description, "partitions"));
    }

    private void configs(Object admin, String name) throws Exception {
        String resource = COMMON + "config.ConfigResource";
        String resourceType = resource + "$Type";
        Object topic = type(resourceType).getField("TOPIC").get(null);
        Object key = construct(resource, signature(type(resourceType), String.class), topic, name);
        Map<?, ?> configs = map(adminResult(admin, "describeConfigs", signature(Collection.class),
                "DescribeConfigsResult", "all", List.of(key)));
        if (!configs.containsKey(key)) throw new Failure("TOPIC_NOT_FOUND");
        Collection<?> entries = collection(call(ADMIN_PKG + "Config", configs.get(key), "entries"));
        checkSize(entries.size(), MAX_ROWS);
        String owner = ADMIN_PKG + "ConfigEntry";
        for (Object entry : entries) {
            boolean hidden = (boolean) call(owner, entry, "isSensitive");
            reply.row("config", string(call(owner, entry, "name")), hidden ? "" : string(call(owner, entry, "value")),
                    string(call(owner, entry, "source")), Boolean.toString(hidden));
        }
    }

    private void groups(Object admin) throws Exception {
        Collection<?> groups = collection(adminResult(admin, "listConsumerGroups", signature(),
                "ListConsumerGroupsResult", "all"));
        writeListings(groups, "group", ADMIN_PKG + "ConsumerGroupListing", "groupId", "state");
    }

    private void writeListings(Collection<?> rows, String kind, String owner, String nameMethod, String detailMethod)
            throws Exception {
        // Kafka's list APIs materialize the broker-visible collection and have no cursor.
        // Keep only the smallest names, not a second copy of the entire result for sorting.
        var smallest = new PriorityQueue<Listing>(LISTING_ORDER.reversed());
        boolean limited = false;
        for (Object row : rows) {
            String name = string(call(owner, row, nameMethod));
            Object detail = call(owner, row, detailMethod);
            if (detail instanceof Optional<?> state) detail = state.orElse(null);
            var listing = new Listing(name, string(detail));
            if (smallest.size() == MAX_LISTINGS) {
                limited = true;
                if (LISTING_ORDER.compare(listing, smallest.element()) >= 0) continue;
                smallest.remove();
            }
            smallest.add(listing);
        }
        var ordered = new ArrayList<>(smallest);
        ordered.sort(LISTING_ORDER);
        for (Listing listing : ordered) {
            if (!reply.tryRow(LIMITED_BYTES, kind, Protocol.bytes(listing.name()), Protocol.bytes(listing.detail()))) {
                limited = true;
                break; // Keep an ordered prefix, even when a long group ID exhausts the byte budget.
            }
        }
        if (limited) reply.row(LIMITED);
    }

    private void group(Object admin, String id) throws Exception {
        Object description = invoke(ADMIN, admin, "describeConsumerGroups", signature(Collection.class), List.of(id));
        Object offsets = invoke(ADMIN, admin, "listConsumerGroupOffsets", signature(String.class), id);
        Map<?, ?> descriptions = map(await(call(ADMIN_PKG + "DescribeConsumerGroupsResult", description, "all")));
        Object group = descriptions.get(id);
        if (group == null) throw new Failure("GROUP_NOT_FOUND");
        Map<?, ?> committed = map(await(call(ADMIN_PKG + "ListConsumerGroupOffsetsResult", offsets,
                "partitionsToOffsetAndMetadata")));
        checkSize(committed.size(), MAX_PARTITIONS);
        Set<Object> partitions = new HashSet<>(committed.keySet());
        Collection<?> members = collection(call(ADMIN_PKG + "ConsumerGroupDescription", group, "members"));
        checkSize(members.size(), MAX_ROWS);
        String owner = ADMIN_PKG + "MemberDescription";
        for (Object member : members) {
            Object assignment = call(owner, member, "assignment");
            Collection<?> assigned = collection(call(ADMIN_PKG + "MemberAssignment", assignment, "topicPartitions"));
            checkSize(assigned.size(), MAX_PARTITIONS);
            partitions.addAll(assigned);
            checkSize(partitions.size(), MAX_PARTITIONS);
            List<String> names = new ArrayList<>();
            for (Object p : assigned) {
                names.add(string(call(TOPIC_PARTITION, p, "topic")) + ":" + call(TOPIC_PARTITION, p, "partition"));
            }
            names.sort(Comparator.naturalOrder());
            reply.row("member", string(call(owner, member, "consumerId")), string(call(owner, member, "clientId")),
                    string(call(owner, member, "host")), String.join(",", names));
        }
        Map<Object, Long> ends = adminOffsets(admin, partitions, "latest", true);
        for (Object p : partitions) {
            Object entry = committed.get(p);
            Long offset = entry == null ? null : (long) call(CONSUMER_PKG + "OffsetAndMetadata", entry, "offset");
            Long end = ends.get(p);
            String lag = offset == null || end == null ? "" : Long.toString(Math.max(0, end - offset));
            reply.row("offset", string(call(TOPIC_PARTITION, p, "topic")),
                    string(call(TOPIC_PARTITION, p, "partition")), string(offset), string(end), lag);
        }
    }

    private Map<Object, Long> adminOffsets(Object admin, Collection<?> partitions, String selector,
                                           boolean allowUnknown) throws Exception {
        Map<Object, Long> offsets = new HashMap<>();
        if (partitions.isEmpty()) return offsets;
        Object specification = call(ADMIN_PKG + "OffsetSpec", null, selector);
        Map<Object, Object> query = new HashMap<>();
        for (Object p : partitions) query.put(p, specification);
        String owner = ADMIN_PKG + "ListOffsetsResult";
        Object result = invoke(ADMIN, admin, "listOffsets", signature(Map.class), query);
        if (!allowUnknown) {
            Map<?, ?> all = map(await(call(owner, result, "all")));
            for (Map.Entry<?, ?> entry : all.entrySet()) {
                offsets.put(entry.getKey(), adminOffset(entry.getValue()));
            }
            return offsets;
        }
        long cutoff = System.nanoTime() + TimeUnit.MILLISECONDS.toNanos(API_MILLIS);
        for (Object p : partitions) {
            Object future = invoke(owner, result, "partitionResult", signature(type(TOPIC_PARTITION)), p);
            try {
                Object info = await(future, Math.max(0, TimeUnit.NANOSECONDS.toMillis(cutoff - System.nanoTime())));
                long offset = adminOffset(info);
                if (offset >= 0) offsets.put(p, offset);
            } catch (Exception failure) {
                // Lag is optional if the topic was deleted, lag is unauthorized or offsets are unavailable.
                switch (errorCode(failure, false)) {
                    case "TOPIC_NOT_FOUND", "AUTHORIZATION_FAILED", "TIMEOUT", "BROKER_UNAVAILABLE", "OFFSET_OUT_OF_RANGE" -> { }
                    default -> throw failure;
                }
            }
        }
        return offsets;
    }

    private Object adminResult(Object admin, String method, Class<?>[] types, String owner, String getter,
                               Object... args) throws Exception {
        return await(call(ADMIN_PKG + owner, invoke(ADMIN, admin, method, types, args), getter));
    }

    private static long adminOffset(Object result) throws Exception {
        return (long) call(ADMIN_PKG + "ListOffsetsResult$ListOffsetsResultInfo", result, "offset");
    }

    private static String nodeId(Object node) throws Exception {
        int id = (int) call(COMMON + "Node", node, "id");
        return id < 0 ? "" : Integer.toString(id);
    }

    private static String nodeIds(Collection<?> nodes) throws Exception {
        List<String> ids = new ArrayList<>();
        for (Object node : nodes) ids.add(nodeId(node));
        return String.join(",", ids);
    }

    private Object await(Object future) throws Exception {
        return await(future, API_MILLIS);
    }

    private Object await(Object future, long maxMillis) throws Exception {
        long millis = maxMillis == 0 ? 0 : deadline.remaining(maxMillis);
        return invoke(COMMON + "KafkaFuture", future, "get", signature(long.class, TimeUnit.class),
                millis, TimeUnit.MILLISECONDS);
    }
}
