package fastshell.kafka;

import java.util.Map;
import java.util.concurrent.Future;
import java.util.concurrent.TimeUnit;
import java.util.concurrent.atomic.AtomicBoolean;

import fastshell.kafka.Protocol.Failure;
import fastshell.kafka.Protocol.Reply;
import fastshell.kafka.Protocol.Request;

import static fastshell.kafka.Deadline.API_MILLIS;
import static fastshell.kafka.KafkaArguments.partition;
import static fastshell.kafka.KafkaArguments.topicName;
import static fastshell.kafka.KafkaDriver.COMMON;
import static fastshell.kafka.KafkaDriver.call;
import static fastshell.kafka.KafkaDriver.close;
import static fastshell.kafka.KafkaDriver.construct;
import static fastshell.kafka.KafkaDriver.invoke;
import static fastshell.kafka.KafkaDriver.signature;
import static fastshell.kafka.KafkaDriver.type;
import static fastshell.kafka.Protocol.MAX_BYTES;
import static fastshell.kafka.Protocol.bool;
import static fastshell.kafka.Protocol.string;

/** Validates and sends exactly one record. A fresh producer never retries a write. */
final class Producer {
    private static final String PRODUCER_PKG = "org.apache.kafka.clients.producer.";
    private static final String PRODUCER = PRODUCER_PKG + "Producer";
    private static final String BYTE_SERIALIZER = COMMON + "serialization.ByteArraySerializer";
    private final Deadline deadline;
    private final Reply reply;
    private final Admin admin;
    private final AtomicBoolean writeStarted;

    Producer(Deadline deadline, Reply reply, Admin admin, AtomicBoolean writeStarted) {
        this.deadline = deadline;
        this.reply = reply;
        this.admin = admin;
        this.writeStarted = writeStarted;
    }

    void run(Request request, Map<String, Object> config) throws Exception {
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
        admin.checkProduceTarget(config, topic, partition);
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
            Object metadata = future.get(deadline.remaining(8_000), TimeUnit.MILLISECONDS);
            String owner = PRODUCER_PKG + "RecordMetadata";
            reply.row("produced", string(call(owner, metadata, "partition")), string(call(owner, metadata, "offset")),
                    string(call(owner, metadata, "timestamp")));
        } finally {
            close(PRODUCER, producer);
        }
    }
}
