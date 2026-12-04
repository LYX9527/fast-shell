package fastshell.kafka;

import java.time.Duration;
import java.util.Collection;
import java.util.Map;

import fastshell.kafka.Protocol.Failure;

/** Reflects only against the public API of the separately installed, pinned Kafka client. */
final class KafkaDriver {
    private static final String CLIENT_VERSION = "4.1.2";
    static final String COMMON = "org.apache.kafka.common.";
    static final String CONSUMER_PKG = "org.apache.kafka.clients.consumer.";
    static final String TOPIC_PARTITION = COMMON + "TopicPartition";
    private static final Class<?>[] NONE = new Class<?>[0];

    private KafkaDriver() { }

    static void verify() throws Exception {
        Object version = call(COMMON + "utils.AppInfoParser", null, "getVersion");
        if (!CLIENT_VERSION.equals(version)) throw new Failure("DRIVER_VERSION");
    }

    static Object topicPartition(String topic, int part) throws Exception {
        return construct(TOPIC_PARTITION, signature(String.class, int.class), topic, part);
    }

    static Collection<?> collection(Object value) {
        return (Collection<?>) value;
    }

    static Map<?, ?> map(Object value) {
        return (Map<?, ?>) value;
    }

    static Class<?> type(String name) throws ClassNotFoundException {
        return Class.forName(name);
    }

    static Class<?>[] signature(Class<?>... types) {
        return types;
    }

    static Object call(String owner, Object receiver, String name) throws Exception {
        return invoke(owner, receiver, name, NONE);
    }

    static Object invoke(String owner, Object receiver, String name, Class<?>[] types, Object... args)
            throws Exception {
        // Never reflect through receiver.getClass(): many clients/futures/headers are hidden implementation classes.
        return type(owner).getMethod(name, types).invoke(receiver, args);
    }

    static Object construct(String owner, Class<?>[] types, Object... args) throws Exception {
        return type(owner).getConstructor(types).newInstance(args);
    }

    static void close(String owner, Object client) {
        try {
            invoke(owner, client, "close", signature(Duration.class), Duration.ZERO);
        } catch (Exception ignored) {
            // No flush/retry on teardown and no sensitive diagnostics.
        }
    }
}
