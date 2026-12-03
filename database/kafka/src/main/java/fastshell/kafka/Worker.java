package fastshell.kafka;

import java.io.BufferedInputStream;
import java.io.ByteArrayInputStream;
import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.io.OutputStream;
import java.io.PrintStream;
import java.lang.reflect.InvocationTargetException;
import java.net.ProxySelector;
import java.net.URI;
import java.net.http.HttpClient;
import java.net.http.HttpRequest;
import java.net.http.HttpResponse;
import java.nio.ByteBuffer;
import java.nio.charset.CharacterCodingException;
import java.nio.charset.StandardCharsets;
import java.nio.file.Files;
import java.nio.file.LinkOption;
import java.nio.file.Path;
import java.nio.file.StandardOpenOption;
import java.nio.file.attribute.BasicFileAttributes;
import java.security.KeyStore;
import java.security.PrivateKey;
import java.security.cert.Certificate;
import java.time.Duration;
import java.util.ArrayList;
import java.util.Arrays;
import java.util.Base64;
import java.util.Collection;
import java.util.Comparator;
import java.util.HashMap;
import java.util.HashSet;
import java.util.LinkedHashMap;
import java.util.List;
import java.util.Map;
import java.util.Optional;
import java.util.Set;
import java.util.concurrent.Future;
import java.util.concurrent.FutureTask;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.TimeoutException;
import java.util.concurrent.atomic.AtomicBoolean;

/** Single-request stdio bridge. Only the installed, pinned Kafka driver knows Kafka types. */
public final class Worker {
    private static final String CLIENT_VERSION = "4.1.2";
    private static final String ADMIN_PKG = "org.apache.kafka.clients.admin.";
    private static final String CONSUMER_PKG = "org.apache.kafka.clients.consumer.";
    private static final String PRODUCER_PKG = "org.apache.kafka.clients.producer.";
    private static final String COMMON = "org.apache.kafka.common.";
    private static final String ADMIN = ADMIN_PKG + "Admin";
    private static final String CONSUMER = CONSUMER_PKG + "Consumer";
    private static final String PRODUCER = PRODUCER_PKG + "Producer";
    private static final String TOPIC_PARTITION = COMMON + "TopicPartition";
    private static final String BYTE_SERIALIZER = COMMON + "serialization.ByteArraySerializer";
    private static final String BYTE_DESERIALIZER = COMMON + "serialization.ByteArrayDeserializer";
    private static final int MIB = 1024 * 1024;
    private static final int MAX_INPUT = 3 * MIB;
    private static final int MAX_OUTPUT = 8 * MIB;
    private static final int MAX_ROWS = 10_000;
    private static final int MAX_PARTITIONS = 1_000;
    private static final int MAX_FETCH = 500;
    private static final int MAX_BYTES = MIB;
    private static final int MAX_HEADERS = 2_048;
    private static final long REQUEST_MILLIS = 18_000;
    private static final long API_MILLIS = 5_000;
    private static final byte[] EMPTY = new byte[0];
    private static final Class<?>[] NONE = new Class<?>[0];
    private static final Base64.Encoder BASE64 = Base64.getEncoder();
    private static final Base64.Decoder DECODER = Base64.getDecoder();

    private Worker() { }

    public static void main(String[] args) {
        PrintStream protocol = System.out;
        PrintStream silent = new PrintStream(OutputStream.nullOutputStream());
        System.setOut(silent);
        System.setErr(silent);
        // DNS, key providers and third-party JVM shutdown hooks must not hold the worker open.
        Thread.ofPlatform().daemon().start(() -> {
            try {
                Thread.sleep(REQUEST_MILLIS + 2_000);
                Runtime.getRuntime().halt(1);
            } catch (InterruptedException ignored) {
                Thread.currentThread().interrupt();
            }
        });
        AtomicBoolean writeStarted = new AtomicBoolean();
        FutureTask<byte[]> task = new FutureTask<>(() -> {
            try {
                return new Operation(readRequest(), writeStarted).run();
            } catch (Exception | LinkageError failure) {
                return error(errorCode(failure, writeStarted.get()));
            }
        });
        Thread.ofPlatform().daemon().start(task);
        byte[] result;
        try {
            result = task.get(REQUEST_MILLIS, TimeUnit.MILLISECONDS);
        } catch (Exception failure) {
            result = error(errorCode(failure, writeStarted.get()));
            task.cancel(true);
        }
        protocol.write(result, 0, result.length);
        protocol.flush();
        System.exit(0);
    }

    private static Request readRequest() throws IOException, Failure {
        InputStream input = new BufferedInputStream(System.in);
        ByteArrayOutputStream line = new ByteArrayOutputStream();
        int next;
        while ((next = input.read()) != '\n') {
            if (next < 0 || (next != '\t' && (next < 32 || next > 126))) {
                throw new Failure("INVALID_REQUEST");
            }
            if (line.size() == MAX_INPUT) throw new Failure("LIMIT_EXCEEDED");
            line.write(next);
        }
        // Six is the largest number of operation arguments; retain the final empty field.
        String[] fields = line.toString(StandardCharsets.US_ASCII).split("\t", 16);
        int arguments = switch (fields[0]) {
            case "health", "topics", "groups" -> 0;
            case "topic", "configs", "group", "deleteTopic", "deleteGroup", "schema" -> 1;
            case "createTopic" -> 3;
            case "fetch" -> 5;
            case "produce", "receive" -> 6;
            default -> throw new Failure("INVALID_REQUEST");
        };
        if (fields.length != 9 + arguments) throw new Failure("INVALID_REQUEST");
        byte[][] data = new byte[fields.length - 1][];
        for (int i = 0; i < data.length; i++) {
            try {
                data[i] = DECODER.decode(fields[i + 1]);
            } catch (IllegalArgumentException invalid) {
                throw new Failure("INVALID_REQUEST");
            }
        }
        return new Request(fields[0], data);
    }

    private record Request(String operation, byte[][] data) {
        String field(int i, int limit) throws Failure {
            if (data[i].length > limit) throw new Failure("LIMIT_EXCEEDED");
            return text(data[i]);
        }

        String arg(int i, int limit) throws Failure {
            return field(8 + i, limit);
        }

        byte[] bytes(int i) throws Failure {
            byte[] value = data[8 + i];
            if (value.length > MAX_BYTES) throw new Failure("RECORD_TOO_LARGE");
            return value;
        }
    }

    private static final class Operation {
        private final long deadline = System.nanoTime() + TimeUnit.SECONDS.toNanos(16);
        private final Request request;
        private final AtomicBoolean writeStarted;
        private final Reply reply = new Reply();

        Operation(Request request, AtomicBoolean writeStarted) {
            this.request = request;
            this.writeStarted = writeStarted;
        }

        byte[] run() throws Exception {
            if (request.operation().equals("schema")) {
                schema();
            } else {
                verifyDriver();
                Map<String, Object> config = configuration(request);
                switch (request.operation()) {
                    case "fetch", "receive" -> readRecords(config);
                    case "produce" -> produce(config);
                    default -> {
                        // Read-only calls may need protocol/coordinator fallback (including classic groups).
                        // Administrative writes are never retried.
                        config.put("retries", switch (request.operation()) {
                            case "createTopic", "deleteTopic", "deleteGroup" -> 0;
                            default -> 2;
                        });
                        Object admin = invoke(ADMIN, null, "create", signature(Map.class), config);
                        try {
                            administer(admin);
                        } finally {
                            close(ADMIN, admin);
                        }
                    }
                }
            }
            return reply.finish();
        }

        private void administer(Object admin) throws Exception {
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
            Object options = construct(optionName, NONE);
            invoke(optionName, options, "listInternal", signature(boolean.class), true);
            Collection<?> listings = collection(adminResult(admin, "listTopics", signature(type(optionName)),
                    "ListTopicsResult", "listings", options));
            checkSize(listings.size(), MAX_ROWS);
            for (Object listing : listings) {
                String owner = ADMIN_PKG + "TopicListing";
                reply.row("topic", string(call(owner, listing, "name")), string(call(owner, listing, "isInternal")));
            }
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
            Collection<?> groups = collection(adminResult(admin, "listConsumerGroups", NONE,
                    "ListConsumerGroupsResult", "all"));
            checkSize(groups.size(), MAX_ROWS);
            String owner = ADMIN_PKG + "ConsumerGroupListing";
            for (Object group : groups) {
                Optional<?> state = (Optional<?>) call(owner, group, "state");
                reply.row("group", string(call(owner, group, "groupId")), string(state.orElse(null)));
            }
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

        private void produce(Map<String, Object> config) throws Exception {
            String topic = topicName(request.arg(0, 249));
            Integer partition = partition(request.arg(1, 12));
            boolean keyNull = bool(request.arg(2, 5));
            boolean valueNull = bool(request.arg(3, 5));
            byte[] key = request.bytes(4);
            byte[] value = request.bytes(5);
            if ((keyNull && key.length != 0) || (valueNull && value.length != 0)) {
                throw new Failure("INVALID_REQUEST");
            }
            // Check existence first so a typo does not trigger the producer's auto-create metadata request.
            Map<String, Object> readConfig = new HashMap<>(config);
            readConfig.put("retries", 2);
            Object admin = invoke(ADMIN, null, "create", signature(Map.class), readConfig);
            try {
                Collection<?> partitions = topicPartitions(admin, topic);
                if (partition != null && partition >= partitions.size()) throw new Failure("INVALID_REQUEST");
            } finally {
                close(ADMIN, admin);
            }
            config.put("key.serializer", BYTE_SERIALIZER);
            config.put("value.serializer", BYTE_SERIALIZER);
            config.put("acks", "all");
            config.put("retries", 0);
            config.put("enable.idempotence", false);
            config.put("max.request.size", 2 * MAX_BYTES + 16 * 1024);
            config.put("max.block.ms", API_MILLIS);
            config.put("delivery.timeout.ms", 7_000);
            config.put("linger.ms", 0);
            String recordClass = PRODUCER_PKG + "ProducerRecord";
            Object record = construct(recordClass, signature(String.class, Integer.class, Object.class, Object.class),
                    topic, partition, keyNull ? null : key, valueNull ? null : value);
            Object producer = construct(PRODUCER_PKG + "KafkaProducer", signature(Map.class), config);
            try {
                // A fresh producer sends exactly one record; no subsequent batch or write retry can follow it.
                writeStarted.set(true);
                Future<?> future = (Future<?>) invoke(PRODUCER, producer, "send", signature(type(recordClass)), record);
                Object metadata = future.get(remaining(8_000), TimeUnit.MILLISECONDS);
                String owner = PRODUCER_PKG + "RecordMetadata";
                reply.row("produced", string(call(owner, metadata, "partition")), string(call(owner, metadata, "offset")),
                        string(call(owner, metadata, "timestamp")));
            } finally {
                close(PRODUCER, producer);
            }
        }

        private void readRecords(Map<String, Object> config) throws Exception {
            boolean receive = request.operation().equals("receive");
            String name = topicName(request.arg(0, 249));
            Integer selected = partition(request.arg(1, 12));
            String mode = request.arg(2, 8);
            String position = request.arg(3, 20);
            long point = switch (mode) {
                case "earliest", "latest" -> {
                    if (!position.isEmpty()) throw new Failure("INVALID_REQUEST");
                    yield 0L;
                }
                case "time", "offset" -> number(position, 0, Long.MAX_VALUE);
                default -> throw new Failure("INVALID_REQUEST");
            };
            int limit = (int) number(request.arg(4, 6), 1, MAX_FETCH);
            Map<Integer, Long> cursors = receive ? parseCursors(request.arg(5, MAX_PARTITIONS * 31), selected) : Map.of();
            config.put("key.deserializer", BYTE_DESERIALIZER);
            config.put("value.deserializer", BYTE_DESERIALIZER);
            config.put("enable.auto.commit", false);
            config.put("allow.auto.create.topics", false);
            config.put("auto.offset.reset", "none");
            config.put("isolation.level", "read_committed");
            config.put("max.poll.records", limit);
            config.put("fetch.max.bytes", 4 * MIB);
            config.put("max.partition.fetch.bytes", MIB);
            Object consumer = construct(CONSUMER_PKG + "KafkaConsumer", signature(Map.class), config);
            try {
                readRecords(consumer, name, selected, mode, point, limit, receive, cursors);
            } finally {
                close(CONSUMER, consumer);
            }
        }

        private void readRecords(Object consumer, String topic, Integer selected, String mode, long point, int limit,
                                 boolean receive, Map<Integer, Long> cursors) throws Exception {
            Collection<?> info = collection(invoke(CONSUMER, consumer, "partitionsFor",
                    signature(String.class, Duration.class), topic, duration(API_MILLIS)));
            if (info.isEmpty()) throw new Failure("TOPIC_NOT_FOUND");
            Map<Object, Span> spans = new LinkedHashMap<>();
            List<Integer> ids = new ArrayList<>();
            for (Object p : info) {
                int id = (int) call(COMMON + "PartitionInfo", p, "partition");
                if (selected == null || id == selected) ids.add(id);
            }
            if (ids.isEmpty()) throw new Failure("TOPIC_NOT_FOUND");
            checkSize(ids.size(), MAX_PARTITIONS);
            if (!cursors.isEmpty() && !new HashSet<>(ids).containsAll(cursors.keySet())) {
                throw new Failure("OFFSET_OUT_OF_RANGE");
            }
            ids.sort(Comparator.naturalOrder());
            for (int id : ids) spans.put(topicPartition(topic, id), new Span(id));
            Set<Object> partitions = spans.keySet();
            Map<?, ?> starts = consumerOffsets(consumer, "beginningOffsets", partitions);
            Map<?, ?> ends = consumerOffsets(consumer, "endOffsets", partitions);
            Map<?, ?> times = Map.of();
            if (mode.equals("time")) {
                Map<Object, Long> query = new HashMap<>();
                spans.forEach((p, span) -> {
                    if (!cursors.containsKey(span.partition)) query.put(p, point);
                });
                if (!query.isEmpty()) {
                    times = map(invoke(CONSUMER, consumer, "offsetsForTimes", signature(Map.class, Duration.class),
                            query, duration(API_MILLIS)));
                }
            }
            for (Map.Entry<Object, Span> entry : spans.entrySet()) {
                Object p = entry.getKey();
                Span span = entry.getValue();
                span.first = (long) starts.get(p);
                span.end = (long) ends.get(p);
                Long cursor = cursors.get(span.partition);
                if (cursor != null) {
                    // Never silently rewind a saved cursor or skip records removed by retention.
                    if (cursor < span.first || cursor > span.end) throw new Failure("OFFSET_OUT_OF_RANGE");
                    span.next = cursor;
                    continue;
                }
                long desired = switch (mode) {
                    case "latest" -> span.end;
                    case "offset" -> point;
                    case "time" -> times.get(p) == null ? span.end
                            : (long) call(CONSUMER_PKG + "OffsetAndTimestamp", times.get(p), "offset");
                    default -> span.first;
                };
                if (receive) {
                    if (span.first > span.end || (mode.equals("offset") && desired > span.end)) {
                        throw new Failure("OFFSET_OUT_OF_RANGE");
                    }
                    // A timestamp lookup can race the snapshot or see uncommitted data past the stable end.
                    desired = Math.min(desired, span.end);
                }
                span.next = Math.max(span.first, desired);
            }
            if (!receive && mode.equals("latest")) {
                // Allocate a total of at most limit tail positions, sharing them across live partitions.
                // Compacted/transactional gaps can leave fewer actual records than requested.
                int remaining = limit;
                boolean changed = true;
                while (remaining > 0 && changed) {
                    changed = false;
                    for (Span span : spans.values()) {
                        if (remaining > 0 && span.next > span.first) {
                            span.next--;
                            remaining--;
                            changed = true;
                        }
                    }
                }
            }
            pollRecords(consumer, topic, spans, limit, receive);
            if (receive) {
                for (Span span : spans.values()) {
                    reply.row("cursor", Integer.toString(span.partition), Long.toString(span.next));
                }
            }
        }

        private void pollRecords(Object consumer, String topic, Map<Object, Span> spans, int limit, boolean receive)
                throws Exception {
            Set<Object> active = new HashSet<>();
            for (Map.Entry<Object, Span> entry : spans.entrySet()) {
                if (entry.getValue().next < entry.getValue().end) active.add(entry.getKey());
            }
            if (active.isEmpty()) return;
            invoke(CONSUMER, consumer, "assign", signature(Collection.class), active);
            Class<?> partitionClass = type(TOPIC_PARTITION);
            for (Object p : active) {
                invoke(CONSUMER, consumer, "seek", signature(partitionClass, long.class), p, spans.get(p).next);
            }
            int count = 0;
            // A worst-case cursor for every partition fits even when record rows exhaust the byte budget.
            long cursorReserve = receive ? spans.size() * Reply.encodedSize("cursor", bytes(Integer.MAX_VALUE),
                    bytes(Long.MAX_VALUE)) : 0;
            long cutoff = Math.min(deadline, System.nanoTime() + TimeUnit.SECONDS.toNanos(receive ? 1 : 3));
            while (!active.isEmpty()) {
                long millis = Math.min(250, TimeUnit.NANOSECONDS.toMillis(cutoff - System.nanoTime()));
                if (millis <= 0) break;
                Iterable<?> batch = (Iterable<?>) invoke(CONSUMER, consumer, "poll", signature(Duration.class),
                        Duration.ofMillis(millis));
                for (Object record : batch) {
                    String owner = CONSUMER_PKG + "ConsumerRecord";
                    int id = (int) call(owner, record, "partition");
                    long offset = (long) call(owner, record, "offset");
                    Span span = spans.get(topicPartition(topic, id));
                    if (offset < span.next || offset >= span.end) continue;
                    byte[] key = (byte[]) call(owner, record, "key");
                    byte[] value = (byte[]) call(owner, record, "value");
                    if ((key != null && key.length > MAX_BYTES) || (value != null && value.length > MAX_BYTES)) {
                        if (receive && count > 0) return; // Return the prefix; leave the oversized record pending.
                        throw new Failure("RECORD_TOO_LARGE");
                    }
                    if (!reply.tryRow(cursorReserve, "record", bytes(id), bytes(offset), bytes(call(owner, record, "timestamp")),
                            key == null ? EMPTY : key, value == null ? EMPTY : value, bytes(key == null),
                            bytes(value == null), bytes(headers(call(owner, record, "headers"))))) return;
                    if (receive) span.next = offset + 1;
                    if (++count == limit) return;
                }
                // Only a fully processed poll may advance through compacted offsets and transactional gaps.
                // On a count or size cutoff the consumer position may include records we did not emit.
                Set<Object> finished = new HashSet<>();
                for (Object p : active) {
                    long offset = (long) invoke(CONSUMER, consumer, "position", signature(partitionClass, Duration.class),
                            p, Duration.ZERO);
                    Span span = spans.get(p);
                    if (receive) span.next = Math.max(span.next, Math.min(span.end, offset));
                    if (offset >= span.end) finished.add(p);
                }
                if (!finished.isEmpty()) {
                    invoke(CONSUMER, consumer, "pause", signature(Collection.class), finished);
                    active.removeAll(finished);
                }
            }
            if (!receive && count == 0 && !active.isEmpty()) throw new TimeoutException();
        }

        private Map<?, ?> consumerOffsets(Object consumer, String method, Collection<?> partitions) throws Exception {
            return map(invoke(CONSUMER, consumer, method, signature(Collection.class, Duration.class),
                    partitions, duration(API_MILLIS)));
        }

        private void schema() throws Exception {
            long id = number(request.arg(0, 10), 0, Integer.MAX_VALUE);
            URI endpoint = schemaEndpoint(request.field(7, 4_096), id);
            try (HttpClient client = HttpClient.newBuilder().connectTimeout(duration(3_000))
                    .followRedirects(HttpClient.Redirect.NEVER).proxy(ProxySelector.of(null)).build()) {
                HttpRequest query = HttpRequest.newBuilder(endpoint).GET().timeout(duration(5_000))
                        .header("Accept", "application/vnd.schemaregistry.v1+json, application/json").build();
                HttpResponse<InputStream> response = client.send(query, HttpResponse.BodyHandlers.ofInputStream());
                try (InputStream body = response.body()) {
                    if (response.statusCode() == 404) throw new Failure("REGISTRY_NOT_FOUND");
                    if (response.statusCode() != 200) throw new Failure("REGISTRY_FAILED");
                    byte[] raw = body.readNBytes(MIB + 1);
                    if (raw.length > MIB) throw new Failure("LIMIT_EXCEEDED");
                    String json;
                    try {
                        json = text(raw).strip();
                    } catch (Failure invalidEncoding) {
                        throw new Failure("REGISTRY_FAILED");
                    }
                    if (!json.startsWith("{") || !json.endsWith("}")) throw new Failure("REGISTRY_FAILED");
                    if (!reply.tryRow("schema", raw)) throw new Failure("LIMIT_EXCEEDED");
                }
            } catch (IOException failure) {
                throw new Failure(failure instanceof java.net.http.HttpTimeoutException ? "TIMEOUT" : "REGISTRY_FAILED");
            }
        }

        private Object await(Object future) throws Exception {
            return await(future, API_MILLIS);
        }

        private Object await(Object future, long maxMillis) throws Exception {
            long millis = maxMillis == 0 ? 0 : remaining(maxMillis);
            return invoke(COMMON + "KafkaFuture", future, "get", signature(long.class, TimeUnit.class),
                    millis, TimeUnit.MILLISECONDS);
        }

        private long remaining(long maxMillis) throws TimeoutException {
            long millis = TimeUnit.NANOSECONDS.toMillis(deadline - System.nanoTime());
            if (millis <= 0) throw new TimeoutException();
            return Math.min(maxMillis, millis);
        }

        private Duration duration(long maxMillis) throws TimeoutException {
            return Duration.ofMillis(remaining(maxMillis));
        }
    }

    private static final class Span {
        final int partition;
        long first;
        long next;
        long end;

        Span(int partition) {
            this.partition = partition;
        }
    }

    private static void verifyDriver() throws Exception {
        Object version = call(COMMON + "utils.AppInfoParser", null, "getVersion");
        if (!CLIENT_VERSION.equals(version)) throw new Failure("DRIVER_VERSION");
    }

    private static Map<String, Object> configuration(Request request) throws Failure {
        String bootstrap = request.field(0, 8_192);
        String protocol = request.field(1, 16);
        String mechanism = request.field(2, 16);
        String username = request.field(3, 4_096);
        String password = request.field(4, 4_096);
        String ca = request.field(5, 256 * 1024);
        String pkcs12 = request.field(6, 4_096);
        if (bootstrap.isBlank() || hasControls(bootstrap)) throw new Failure("INVALID_REQUEST");
        boolean ssl = protocol.equals("SSL") || protocol.equals("SASL_SSL");
        boolean sasl = protocol.equals("SASL_PLAINTEXT") || protocol.equals("SASL_SSL");
        if (!ssl && !sasl && !protocol.equals("PLAINTEXT")) throw new Failure("INVALID_SECURITY");
        if ((!ssl && (!ca.isEmpty() || !pkcs12.isEmpty())) || (sasl && !pkcs12.isEmpty())
                || (!sasl && (!mechanism.isEmpty() || !username.isEmpty() || (pkcs12.isEmpty() && !password.isEmpty())))) {
            throw new Failure("INVALID_SECURITY");
        }
        Map<String, Object> config = new HashMap<>();
        config.put("bootstrap.servers", bootstrap);
        config.put("security.protocol", protocol);
        config.put("client.id", "fastshell-kafka");
        config.put("request.timeout.ms", 4_000);
        config.put("default.api.timeout.ms", 5_000);
        config.put("socket.connection.setup.timeout.ms", 3_000);
        config.put("socket.connection.setup.timeout.max.ms", 4_000);
        if (sasl) {
            if (username.isEmpty() || hasControls(username) || hasControls(password)) throw new Failure("INVALID_SECURITY");
            String module = switch (mechanism) {
                case "PLAIN" -> "plain.PlainLoginModule";
                case "SCRAM-SHA-256", "SCRAM-SHA-512" -> "scram.ScramLoginModule";
                default -> throw new Failure("INVALID_SECURITY");
            };
            config.put("sasl.mechanism", mechanism);
            config.put("sasl.jaas.config", COMMON + "security." + module + " required username=" + jaas(username)
                    + " password=" + jaas(password) + ";");
        }
        if (ssl) {
            config.put("ssl.endpoint.identification.algorithm", "https");
            if (!ca.isEmpty()) {
                config.put("ssl.truststore.type", "PEM");
                config.put("ssl.truststore.certificates", ca);
            }
            if (!pkcs12.isEmpty()) clientCertificate(config, pkcs12, password);
        }
        return config;
    }

    private static void clientCertificate(Map<String, Object> config, String name, String password) throws Failure {
        char[] secret = password.toCharArray();
        byte[] contents = null;
        byte[] encoded = null;
        try {
            Path path = Path.of(name);
            if (!path.isAbsolute()) throw new Failure("INVALID_CLIENT_CERT");
            BasicFileAttributes info = Files.readAttributes(path, BasicFileAttributes.class, LinkOption.NOFOLLOW_LINKS);
            if (!info.isRegularFile() || info.size() > MIB) throw new Failure("INVALID_CLIENT_CERT");
            try (InputStream input = Files.newInputStream(path, StandardOpenOption.READ, LinkOption.NOFOLLOW_LINKS)) {
                contents = input.readNBytes(MIB + 1);
            }
            if (contents.length > MIB) throw new Failure("INVALID_CLIENT_CERT");
            KeyStore store = KeyStore.getInstance("PKCS12");
            store.load(new ByteArrayInputStream(contents), secret);
            // Convert in memory: Kafka otherwise reopens the supplied path after its safety checks.
            String alias = null;
            var aliases = store.aliases();
            while (aliases.hasMoreElements()) {
                String candidate = aliases.nextElement();
                if (store.entryInstanceOf(candidate, KeyStore.PrivateKeyEntry.class)) {
                    if (alias != null) throw new Failure("INVALID_CLIENT_CERT");
                    alias = candidate;
                }
            }
            if (alias == null || !(store.getKey(alias, secret) instanceof PrivateKey key)
                    || !"PKCS#8".equals(key.getFormat())) throw new Failure("INVALID_CLIENT_CERT");
            encoded = key.getEncoded();
            Certificate[] chain = store.getCertificateChain(alias);
            if (encoded == null || chain == null || chain.length == 0 || chain.length > 16) {
                throw new Failure("INVALID_CLIENT_CERT");
            }
            StringBuilder certificates = new StringBuilder();
            for (Certificate certificate : chain) certificates.append(pem("CERTIFICATE", certificate.getEncoded()));
            config.put("ssl.keystore.type", "PEM");
            config.put("ssl.keystore.key", pem("PRIVATE KEY", encoded));
            config.put("ssl.keystore.certificate.chain", certificates.toString());
        } catch (Exception failure) {
            throw new Failure("INVALID_CLIENT_CERT");
        } finally {
            Arrays.fill(secret, '\0');
            if (contents != null) Arrays.fill(contents, (byte) 0);
            if (encoded != null) Arrays.fill(encoded, (byte) 0);
        }
    }

    private static String pem(String label, byte[] data) {
        return "-----BEGIN " + label + "-----\n" + Base64.getMimeEncoder(64, new byte[]{'\n'}).encodeToString(data)
                + "\n-----END " + label + "-----\n";
    }

    private static URI schemaEndpoint(String input, long id) throws Failure {
        try {
            URI uri = URI.create(input);
            String host = uri.getHost();
            boolean https = "https".equalsIgnoreCase(uri.getScheme());
            boolean loopback = "http".equalsIgnoreCase(uri.getScheme()) && ("127.0.0.1".equals(host) || "[::1]".equals(host));
            if (host == null || (!https && !loopback) || uri.getRawUserInfo() != null || uri.getRawQuery() != null
                    || uri.getRawFragment() != null || uri.getPort() == 0 || uri.getPort() > 65535) {
                throw new Failure("REGISTRY_INVALID_URL");
            }
            String base = uri.toASCIIString();
            if (base.endsWith("/")) base = base.substring(0, base.length() - 1);
            return URI.create(base + "/schemas/ids/" + id);
        } catch (IllegalArgumentException invalid) {
            throw new Failure("REGISTRY_INVALID_URL");
        }
    }

    private static String headers(Object headers) throws Exception {
        StringBuilder summary = new StringBuilder();
        for (Object header : (Iterable<?>) headers) {
            if (summary.length() >= MAX_HEADERS - 4) break;
            String name = (String) call(COMMON + "header.Header", header, "key");
            byte[] value = (byte[]) call(COMMON + "header.Header", header, "value");
            if (!summary.isEmpty()) summary.append(", ");
            for (int i = 0; i < name.length() && i < 128; i++) {
                char ch = name.charAt(i);
                summary.append(Character.isISOControl(ch) || ch == ',' || ch == '=' || Character.isSurrogate(ch) ? '?' : ch);
            }
            if (name.length() > 128) summary.append('…');
            summary.append('=');
            if (value == null) {
                summary.append("null");
            } else {
                summary.append("b64:").append(BASE64.encodeToString(Arrays.copyOf(value, Math.min(value.length, 48))));
                if (value.length > 48) summary.append('…');
            }
        }
        if (summary.length() > MAX_HEADERS) return summary.substring(0, MAX_HEADERS - 1) + "…";
        return summary.toString();
    }

    private static String jaas(String value) {
        return '"' + value.replace("\\", "\\\\").replace("\"", "\\\"") + '"';
    }

    private static boolean hasControls(String value) {
        return value.codePoints().anyMatch(Character::isISOControl);
    }

    private static String topicName(String name) throws Failure {
        if (name.isEmpty() || name.equals(".") || name.equals("..") || !name.matches("[a-zA-Z0-9._-]+")) {
            throw new Failure("INVALID_REQUEST");
        }
        return name;
    }

    private static String groupName(String name) throws Failure {
        if (name.isBlank() || hasControls(name)) throw new Failure("INVALID_REQUEST");
        return name;
    }

    private static Integer partition(String value) throws Failure {
        return value.isEmpty() ? null : (int) number(value, 0, Integer.MAX_VALUE);
    }

    private static Map<Integer, Long> parseCursors(String csv, Integer selected) throws Failure {
        if (csv.isEmpty()) return Map.of();
        String[] entries = csv.split(",", -1);
        checkSize(entries.length, MAX_PARTITIONS);
        Map<Integer, Long> cursors = new HashMap<>();
        int previous = -1;
        for (String entry : entries) {
            int colon = entry.indexOf(':');
            if (colon < 1 || colon > 10 || entry.length() - colon > 20) throw new Failure("INVALID_REQUEST");
            int id = (int) number(entry.substring(0, colon), 0, Integer.MAX_VALUE);
            long offset = number(entry.substring(colon + 1), 0, Long.MAX_VALUE);
            if (id <= previous || (selected != null && id != selected)) throw new Failure("INVALID_REQUEST");
            cursors.put(id, offset);
            previous = id;
        }
        return cursors;
    }

    private static long number(String value, long min, long max) throws Failure {
        if (value.matches("[0-9]+")) {
            try {
                long parsed = Long.parseLong(value);
                if (parsed >= min && parsed <= max) return parsed;
            } catch (NumberFormatException ignored) {
                // Do not echo input in diagnostics.
            }
        }
        throw new Failure("INVALID_REQUEST");
    }

    private static boolean bool(String value) throws Failure {
        return switch (value) {
            case "true" -> true;
            case "false" -> false;
            default -> throw new Failure("INVALID_REQUEST");
        };
    }

    private static void checkSize(int count, int max) throws Failure {
        if (count > max) throw new Failure("LIMIT_EXCEEDED");
    }

    private static Object topicPartition(String topic, int part) throws Exception {
        return construct(TOPIC_PARTITION, signature(String.class, int.class), topic, part);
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

    private static Collection<?> collection(Object value) {
        return (Collection<?>) value;
    }

    private static Map<?, ?> map(Object value) {
        return (Map<?, ?>) value;
    }

    private static String text(byte[] utf8) throws Failure {
        try {
            return StandardCharsets.UTF_8.newDecoder().decode(ByteBuffer.wrap(utf8)).toString();
        } catch (CharacterCodingException invalid) {
            throw new Failure("INVALID_REQUEST");
        }
    }

    private static String string(Object value) {
        return value == null ? "" : value.toString();
    }

    private static byte[] bytes(Object value) {
        return string(value).getBytes(StandardCharsets.UTF_8);
    }

    private static Class<?> type(String name) throws ClassNotFoundException {
        return Class.forName(name);
    }

    private static Class<?>[] signature(Class<?>... types) {
        return types;
    }

    private static Object call(String owner, Object receiver, String name) throws Exception {
        return invoke(owner, receiver, name, NONE);
    }

    private static Object invoke(String owner, Object receiver, String name, Class<?>[] types, Object... args)
            throws Exception {
        // Never reflect through receiver.getClass(): many clients/futures/headers are hidden implementation classes.
        return type(owner).getMethod(name, types).invoke(receiver, args);
    }

    private static Object construct(String owner, Class<?>[] types, Object... args) throws Exception {
        return type(owner).getConstructor(types).newInstance(args);
    }

    private static void close(String owner, Object client) {
        try {
            invoke(owner, client, "close", signature(Duration.class), Duration.ZERO);
        } catch (Exception ignored) {
            // No flush/retry on teardown and no sensitive diagnostics.
        }
    }

    private static byte[] error(String code) {
        return ("ERROR\t" + BASE64.encodeToString(bytes(code)) + "\n").getBytes(StandardCharsets.US_ASCII);
    }

    private static String errorCode(Throwable failure, boolean writing) {
        String code = "KAFKA_ERROR";
        for (int depth = 0; failure != null && depth < 24; depth++, failure = failure.getCause()) {
            if (failure instanceof Failure safe) return safe.code;
            if (failure instanceof TimeoutException || failure instanceof InterruptedException) {
                return writing ? "WRITE_OUTCOME_UNKNOWN" : "TIMEOUT";
            }
            if (failure instanceof NoSuchMethodException || failure instanceof IllegalAccessException
                    || failure instanceof ClassNotFoundException || failure instanceof LinkageError) {
                code = "DRIVER_UNAVAILABLE";
            }
            if (failure instanceof InvocationTargetException) continue;
            String known = switch (failure.getClass().getSimpleName()) {
                case "TimeoutException", "DisconnectException", "NetworkException" -> writing ? "WRITE_OUTCOME_UNKNOWN" : "TIMEOUT";
                case "SslAuthenticationException", "SSLException", "SSLHandshakeException", "CertificateException" -> "TLS_FAILED";
                case "SaslAuthenticationException", "AuthenticationException", "UnsupportedSaslMechanismException",
                     "IllegalSaslStateException" -> "AUTHENTICATION_FAILED";
                case "AuthorizationException", "TopicAuthorizationException", "GroupAuthorizationException",
                     "ClusterAuthorizationException" -> "AUTHORIZATION_FAILED";
                case "UnknownTopicOrPartitionException", "UnknownTopicIdException" -> "TOPIC_NOT_FOUND";
                case "TopicExistsException" -> "TOPIC_EXISTS";
                case "GroupIdNotFoundException" -> "GROUP_NOT_FOUND";
                case "GroupNotEmptyException" -> "GROUP_NOT_EMPTY";
                case "ConfigException", "InvalidConfigurationException", "InvalidPartitionsException",
                     "InvalidReplicationFactorException", "PolicyViolationException", "InvalidTopicException",
                     "InvalidGroupIdException" -> "INVALID_CONFIGURATION";
                case "RecordTooLargeException", "RecordBatchTooLargeException" -> "RECORD_TOO_LARGE";
                case "OffsetOutOfRangeException", "NoOffsetForPartitionException" -> "OFFSET_OUT_OF_RANGE";
                case "BrokerNotAvailableException", "LeaderNotAvailableException", "NotLeaderOrFollowerException",
                     "CoordinatorNotAvailableException", "NotEnoughReplicasException" -> "BROKER_UNAVAILABLE";
                case "NotEnoughReplicasAfterAppendException" -> "WRITE_OUTCOME_UNKNOWN";
                default -> null;
            };
            if (known != null) return known;
        }
        return code;
    }

    private static final class Failure extends Exception {
        private static final long serialVersionUID = 1L;
        private final String code;

        Failure(String code) {
            this.code = code;
        }
    }

    private static final class Reply {
        private final ByteArrayOutputStream output = new ByteArrayOutputStream();
        private int count;

        void row(String type, String... fields) throws Failure {
            byte[][] raw = new byte[fields.length][];
            for (int i = 0; i < fields.length; i++) raw[i] = bytes(fields[i]);
            if (!tryRow(type, raw)) throw new Failure("LIMIT_EXCEEDED");
        }

        static long encodedSize(String type, byte[]... fields) {
            long size = type.length() + 1L;
            for (byte[] value : fields) size += 1L + 4L * ((value.length + 2L) / 3L);
            return size;
        }

        boolean tryRow(String type, byte[]... fields) {
            return tryRow(0, type, fields);
        }

        boolean tryRow(long reservedBytes, String type, byte[]... fields) {
            if (count == MAX_ROWS || output.size() + encodedSize(type, fields) + reservedBytes + 3L > MAX_OUTPUT) {
                return false;
            }
            count++;
            output.writeBytes(bytes(type));
            for (byte[] field : fields) {
                output.write('\t');
                output.writeBytes(BASE64.encode(field));
            }
            output.write('\n');
            return true;
        }

        byte[] finish() {
            output.writeBytes(bytes("OK\n"));
            return output.toByteArray();
        }
    }
}
