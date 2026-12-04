package fastshell.kafka;

import java.io.ByteArrayInputStream;
import java.io.InputStream;
import java.nio.file.Files;
import java.nio.file.LinkOption;
import java.nio.file.Path;
import java.nio.file.StandardOpenOption;
import java.nio.file.attribute.BasicFileAttributes;
import java.security.KeyStore;
import java.security.PrivateKey;
import java.security.cert.Certificate;
import java.util.Arrays;
import java.util.Base64;
import java.util.HashMap;
import java.util.Map;

import fastshell.kafka.Protocol.Failure;
import fastshell.kafka.Protocol.Request;

import static fastshell.kafka.KafkaDriver.COMMON;
import static fastshell.kafka.Protocol.MIB;
import static fastshell.kafka.KafkaArguments.hasControls;

/** Builds Kafka connection properties without passing credential or certificate paths to the driver. */
final class Connection {
    private Connection() { }

    static Map<String, Object> configuration(Request request) throws Failure {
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

    private static String jaas(String value) {
        return '"' + value.replace("\\", "\\\\").replace("\"", "\\\"") + '"';
    }
}
