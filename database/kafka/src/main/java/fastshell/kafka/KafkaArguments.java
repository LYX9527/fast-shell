package fastshell.kafka;

import fastshell.kafka.Protocol.Failure;

import static fastshell.kafka.Protocol.number;

/** Fields shared by multiple Kafka operations. */
final class KafkaArguments {
    static final int MAX_PARTITIONS = 1_000;

    private KafkaArguments() { }

    static boolean hasControls(String value) {
        return value.codePoints().anyMatch(Character::isISOControl);
    }

    static String topicName(String name) throws Failure {
        if (name.isEmpty() || name.equals(".") || name.equals("..") || !name.matches("[a-zA-Z0-9._-]+")) {
            throw new Failure("INVALID_REQUEST");
        }
        return name;
    }

    static String groupName(String name) throws Failure {
        if (name.isBlank() || hasControls(name)) throw new Failure("INVALID_REQUEST");
        return name;
    }

    static Integer partition(String value) throws Failure {
        return value.isEmpty() ? null : (int) number(value, 0, Integer.MAX_VALUE);
    }

}
