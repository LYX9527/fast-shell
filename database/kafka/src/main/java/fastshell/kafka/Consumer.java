package fastshell.kafka;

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
import java.util.Set;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.TimeoutException;

import fastshell.kafka.Protocol.Failure;
import fastshell.kafka.Protocol.Reply;
import fastshell.kafka.Protocol.Request;

import static fastshell.kafka.Deadline.API_MILLIS;
import static fastshell.kafka.KafkaArguments.MAX_PARTITIONS;
import static fastshell.kafka.KafkaArguments.partition;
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
import static fastshell.kafka.Protocol.MAX_BYTES;
import static fastshell.kafka.Protocol.MIB;
import static fastshell.kafka.Protocol.bytes;
import static fastshell.kafka.Protocol.checkSize;
import static fastshell.kafka.Protocol.number;

/** Read-only, manually assigned consumer with bounded snapshots and receive cursors. */
final class Consumer {
    private static final String CONSUMER = CONSUMER_PKG + "Consumer";
    private static final String BYTE_DESERIALIZER = COMMON + "serialization.ByteArrayDeserializer";
    private static final int MAX_FETCH = 500;
    private static final int MAX_HEADERS = 2_048;
    private static final byte[] EMPTY = new byte[0];
    private static final Base64.Encoder BASE64 = Base64.getEncoder();
    private final Deadline deadline;
    private final Reply reply;

    Consumer(Deadline deadline, Reply reply) {
        this.deadline = deadline;
        this.reply = reply;
    }

    void run(Request request, Map<String, Object> config) throws Exception {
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
                signature(String.class, Duration.class), topic, deadline.duration(API_MILLIS)));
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
                        query, deadline.duration(API_MILLIS)));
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
        long cutoff = deadline.cutoffAfterSeconds(receive ? 1 : 3);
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
                partitions, deadline.duration(API_MILLIS)));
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

    private static final class Span {
        final int partition;
        long first;
        long next;
        long end;

        Span(int partition) {
            this.partition = partition;
        }
    }
}
