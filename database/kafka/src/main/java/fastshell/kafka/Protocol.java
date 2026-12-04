package fastshell.kafka;

import java.io.BufferedInputStream;
import java.io.ByteArrayOutputStream;
import java.io.IOException;
import java.io.InputStream;
import java.lang.reflect.InvocationTargetException;
import java.nio.ByteBuffer;
import java.nio.charset.CharacterCodingException;
import java.nio.charset.StandardCharsets;
import java.util.Base64;
import java.util.concurrent.TimeoutException;

/** The bounded, single-request worker wire format and redacted error vocabulary. */
final class Protocol {
    static final int MIB = 1024 * 1024;
    private static final int MAX_INPUT = 3 * MIB;
    private static final int MAX_OUTPUT = 8 * MIB;
    static final int MAX_ROWS = 10_000;
    static final int MAX_BYTES = MIB;
    private static final Base64.Encoder BASE64 = Base64.getEncoder();
    private static final Base64.Decoder DECODER = Base64.getDecoder();

    private Protocol() { }

    static Request readRequest(InputStream source) throws IOException, Failure {
        InputStream input = new BufferedInputStream(source);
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

    record Request(String operation, byte[][] data) {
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

    static long number(String value, long min, long max) throws Failure {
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

    static boolean bool(String value) throws Failure {
        return switch (value) {
            case "true" -> true;
            case "false" -> false;
            default -> throw new Failure("INVALID_REQUEST");
        };
    }

    static void checkSize(int count, int max) throws Failure {
        if (count > max) throw new Failure("LIMIT_EXCEEDED");
    }

    static String text(byte[] utf8) throws Failure {
        try {
            return StandardCharsets.UTF_8.newDecoder().decode(ByteBuffer.wrap(utf8)).toString();
        } catch (CharacterCodingException invalid) {
            throw new Failure("INVALID_REQUEST");
        }
    }

    static String string(Object value) {
        return value == null ? "" : value.toString();
    }

    static byte[] bytes(Object value) {
        return string(value).getBytes(StandardCharsets.UTF_8);
    }

    static byte[] error(String code) {
        return ("ERROR\t" + BASE64.encodeToString(bytes(code)) + "\n").getBytes(StandardCharsets.US_ASCII);
    }

    static String errorCode(Throwable failure, boolean writing) {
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

    static final class Failure extends Exception {
        static final long serialVersionUID = 1L;
        private final String code;

        Failure(String code) {
            this.code = code;
        }
    }

    static final class Reply {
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
