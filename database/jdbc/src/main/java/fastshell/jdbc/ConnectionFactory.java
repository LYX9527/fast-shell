package fastshell.jdbc;

import java.io.*;
import java.net.IDN;
import java.nio.charset.StandardCharsets;
import java.nio.file.*;
import java.nio.file.attribute.PosixFilePermissions;
import java.security.GeneralSecurityException;
import java.security.KeyStore;
import java.security.cert.*;
import java.sql.*;
import java.util.*;
import javax.net.ssl.SSLException;
import javax.net.ssl.SSLPeerUnverifiedException;

import static fastshell.jdbc.Protocol.*;

/** Driver setup, connection validation, and TLS error classification. */
final class ConnectionFactory {
    private ConnectionFactory() {}

    private static final int TLS_VERIFY = 1, TLS_LOOPBACK_PLAINTEXT = 2, TLS_MYSQL_ENCRYPT_ONLY = 3, TLS_AUTOMATIC = 4;
    private static final int CA_MAX = 16 * 1024;
    // Integrity password for a temporary store containing only public material; not a credential.
    private static final String CA_STORE_PASSWORD = "fastshell-public-ca";

    static X509Certificate readCustomCa(Engine engine, DataInputStream in, int tls) throws IOException, Rejected {
        if (in.available() == 0) return null; // Legacy CONNECT has no extension.
        if (engine == Engine.SQLITE || engine.importedDriver() || tls != TLS_VERIFY || in.available() < Integer.BYTES) {
            throw new Rejected(ERROR_CUSTOM_CA);
        }
        int length = in.readInt(); // A u32 above Integer.MAX_VALUE is also out of range.
        if (length < 1 || length > CA_MAX || length != in.available()) throw new Rejected(ERROR_CUSTOM_CA);
        byte[] encoded = in.readNBytes(length);
        if (!hasDerLengths(encoded)) throw new Rejected(ERROR_CUSTOM_CA);
        var input = new ByteArrayInputStream(encoded);
        try {
            var ca = (X509Certificate) CertificateFactory.getInstance("X.509").generateCertificate(input);
            if (input.available() != 0 || !Arrays.equals(encoded, ca.getEncoded()) || ca.getBasicConstraints() < 0) {
                throw new Rejected(ERROR_CUSTOM_CA);
            }
            boolean[] usage = ca.getKeyUsage();
            if (usage != null && (usage.length <= 5 || !usage[5])) throw new Rejected(ERROR_CUSTOM_CA); // keyCertSign
            ca.checkValidity(); // PKIX need not check the validity of the trust anchor itself.
            return ca;
        } catch (CertificateException ex) { throw new Rejected(ERROR_CUSTOM_CA); }
    }

    // CertificateFactory also accepts BER and can preserve nested BER bytes in getEncoded().
    // Enforce definite, minimal DER lengths in the certificate structure before handing it to X.509.
    private static boolean hasDerLengths(byte[] encoded) {
        if (encoded[0] != 0x30) return false; // Certificate SEQUENCE, not PEM.
        var ends = new ArrayDeque<Integer>();
        ends.push(encoded.length);
        for (int offset = 0; !ends.isEmpty(); ) {
            int end = ends.peek();
            if (offset == end) { ends.pop(); continue; }
            int tag = encoded[offset++] & 0xff;
            if (tag == 0 || offset == end) return false;
            if ((tag & 0x1f) == 0x1f) {
                int first = encoded[offset] & 0xff;
                if (first < 31 || first == 0x80) return false;
                while (offset < end && (encoded[offset++] & 0x80) != 0) { }
                if (offset == end) return false;
            }
            int length = encoded[offset++] & 0xff;
            if (length >= 128) {
                int count = length & 0x7f;
                if (count == 0 || count > 2 || count > end - offset || encoded[offset] == 0) return false;
                length = 0;
                for (int i = 0; i < count; i++) length = (length << 8) | (encoded[offset++] & 0xff);
                if (length < 128) return false;
            }
            if (length > end - offset) return false;
            if ((tag & 0x20) != 0) ends.push(offset + length); // Constructed value: scan its children.
            else offset += length;
        }
        return true;
    }

    static Connection open(Session session, String host, int port, String database, String user, String password, int tls, X509Certificate ca)
            throws SQLException, Rejected {
        Engine engine = session.engine;
        if (tls == TLS_MYSQL_ENCRYPT_ONLY && engine != Engine.MYSQL) throw new Rejected(ERROR_INVALID);
        var properties = new Properties();
        String url = engine == Engine.SQLITE ? sqliteUrl(database, properties)
                : networkUrl(engine, host, port, database, user, password, tls, ca, properties);
        Path trustStore = null;
        Connection opened = null;
        boolean tracked = false, accepted = false;
        try {
            if (engine == Engine.MYSQL && ca != null) {
                trustStore = mysqlTrustStore(ca);
                properties.setProperty("trustCertificateKeyStoreUrl", trustStore.toUri().toASCIIString());
                properties.setProperty("trustCertificateKeyStoreType", "PKCS12");
                properties.setProperty("trustCertificateKeyStorePassword", CA_STORE_PASSWORD);
                properties.setProperty("fallbackToSystemTrustStore", "false");
            }
            Driver driver = loadDriver(engine);
            session.checkCancelled();
            opened = engine == Engine.MARIADB ? connectMariaDb(session, driver, url, properties, tls)
                    : driver.connect(url, properties);
            if (opened == null) throw new Rejected(ERROR_DRIVER);
            tracked = session.track(opened);
            session.checkCancelled();
            initializeConnection(engine, opened, database);
            session.checkCancelled();
            if (!opened.isValid(8)) throw new Rejected(ERROR_CONNECT);
            accepted = true;
            return opened;
        } catch (SQLException ex) {
            if (engine == Engine.MYSQL && mysqlPublicKeyUnavailable(ex)) throw new Rejected(ERROR_AUTH_PUBLIC_KEY);
            if (engine != Engine.SQLITE && tls != TLS_LOOPBACK_PLAINTEXT) {
                int code = tlsFailure(engine, ex, ca != null);
                if (code != 0) throw new Rejected(code);
            }
            throw ex;
        } finally {
            properties.remove("password");
            deleteTrustStore(trustStore);
            if (opened != null && !accepted) {
                if (!tracked) Session.abort(opened); // The lane closed before the driver returned its connection.
                else try { session.closeTracked(opened); } catch (SQLException ignored) { }
            }
        }
    }

    private static String sqliteUrl(String database, Properties properties) throws Rejected {
        try {
            Path path = Path.of(database);
            if (!path.isAbsolute() || !Files.isRegularFile(path, LinkOption.NOFOLLOW_LINKS)) throw new Rejected(ERROR_CONNECT);
            try (var file = Files.newInputStream(path, LinkOption.NOFOLLOW_LINKS)) {
                byte[] header = "SQLite format 3\0".getBytes(StandardCharsets.US_ASCII);
                if (!Arrays.equals(header, file.readNBytes(header.length))) throw new Rejected(ERROR_CONNECT);
            }
            // Generate the URI locally; caller-provided ?/#/% characters are encoded as filename bytes.
            String url = "jdbc:sqlite:" + path.toUri().toASCIIString() + "?mode=ro";
            properties.setProperty("open_mode", "65"); // SQLITE_OPEN_READONLY | SQLITE_OPEN_URI
            properties.setProperty("enable_load_extension", "false");
            properties.setProperty("busy_timeout", "2500");
            return url;
        } catch (IOException | InvalidPathException ex) { throw new Rejected(ERROR_CONNECT); }
    }

    private static String networkUrl(Engine engine, String host, int port, String database, String user, String password,
                                     int tls, X509Certificate ca, Properties properties) throws Rejected {
        if (port == 0 || user.isBlank() || !validHost(host)
                || (tls != TLS_VERIFY && tls != TLS_LOOPBACK_PLAINTEXT && tls != TLS_MYSQL_ENCRYPT_ONLY && tls != TLS_AUTOMATIC)) {
            throw new Rejected(ERROR_INVALID);
        }
        boolean local = tls == TLS_LOOPBACK_PLAINTEXT;
        if (local && !Set.of("127.0.0.1", "::1").contains(host)) throw new Rejected(ERROR_INVALID);
        if (engine.importedDriver()) validateImported(engine, host, database, user, tls, ca);
        properties.setProperty("user", user);
        properties.setProperty("password", password);
        String endpoint = (host.contains(":") ? "[" + host + "]" : host) + ":" + port;
        return switch (engine) {
            case POSTGRES -> postgresUrl(endpoint, database, tls, ca, properties);
            case MYSQL -> mysqlUrl(endpoint, database, tls, properties);
            case MARIADB -> mariaDbUrl(endpoint, tls, ca, properties);
            case SQLSERVER -> sqlServerUrl(host, port, endpoint, database, local, properties);
            case ORACLE -> oracleUrl(host, port, database, local, properties);
            case CLICKHOUSE -> clickHouseUrl(endpoint, database, local, properties);
            case DM -> "jdbc:dm://" + endpoint;
            case KINGBASE -> kingbaseUrl(endpoint, database, properties);
            case SQLITE -> throw new Rejected(ERROR_INVALID);
        };
    }

    private static String postgresUrl(String endpoint, String database, int tls, X509Certificate ca, Properties properties)
            throws Rejected {
        // PostgreSQL needs a database even for server discovery; do not fall back to other databases.
        String url = "jdbc:postgresql://" + endpoint + "/" + percentEncode(database.isEmpty() ? "postgres" : database);
        properties.setProperty("sslmode", switch (tls) {
            case TLS_LOOPBACK_PLAINTEXT -> "disable";
            case TLS_AUTOMATIC -> "prefer";
            default -> "verify-full";
        });
        if (ca != null) {
            // The pinned factory uses this one PKIX anchor; pgJDBC still checks the endpoint in verify-full.
            properties.setProperty("sslfactory", "org.postgresql.ssl.SingleCertValidatingFactory");
            properties.setProperty("sslfactoryarg", pem(ca));
        } else if (tls == TLS_VERIFY) {
            properties.setProperty("sslfactory", "org.postgresql.ssl.DefaultJavaSSLFactory");
        }
        properties.setProperty("connectTimeout", "8");
        properties.setProperty("socketTimeout", "20");
        properties.setProperty("gssEncMode", "disable");
        return url;
    }

    private static String mysqlUrl(String endpoint, String database, int tls, Properties properties) {
        String url = "jdbc:mysql://" + endpoint + "/" + (database.isEmpty() ? "" : percentEncode(database));
        properties.setProperty("sslMode", switch (tls) {
            case TLS_LOOPBACK_PLAINTEXT -> "DISABLED";
            case TLS_MYSQL_ENCRYPT_ONLY -> "REQUIRED";
            case TLS_AUTOMATIC -> "PREFERRED";
            default -> "VERIFY_IDENTITY";
        });
        // A default MySQL account may require RSA key retrieval for full authentication without TLS.
        // This opt-in is reachable only with an explicit literal loopback endpoint.
        properties.setProperty("allowPublicKeyRetrieval", Boolean.toString(tls == TLS_LOOPBACK_PLAINTEXT));
        properties.setProperty("allowMultiQueries", "false");
        properties.setProperty("allowLoadLocalInfile", "false");
        properties.setProperty("allowUrlInLocalInfile", "false");
        properties.setProperty("autoDeserialize", "false");
        properties.setProperty("connectTimeout", "8000");
        properties.setProperty("socketTimeout", "20000");
        return url;
    }

    private static String mariaDbUrl(String endpoint, int tls, X509Certificate ca, Properties properties) throws Rejected {
        // Unlike the others MariaDB's URL parser does not consistently decode escaped catalog names.
        String url = "jdbc:mariadb://" + endpoint + "/";
        properties.setProperty("sslMode", switch (tls) {
            case TLS_LOOPBACK_PLAINTEXT -> "disable";
            case TLS_AUTOMATIC -> "trust";
            default -> "verify-full";
        });
        if (ca != null) {
            // With an explicit anchor the pinned driver uses normal PKIX, not its ephemeral-cert path.
            properties.setProperty("serverSslCert", pem(ca));
            properties.setProperty("fallbackToSystemTrustStore", "false");
        }
        properties.setProperty("allowLocalInfile", "false");
        properties.setProperty("allowMultiQueries", "false");
        properties.setProperty("connectTimeout", "8000");
        properties.setProperty("socketTimeout", "20000");
        return url;
    }

    private static String sqlServerUrl(String host, int port, String endpoint, String database, boolean local, Properties properties) {
        // The Microsoft JDBC URL parser uses semicolon-delimited properties. Keep the database and credentials out of it.
        boolean ipv6 = host.contains(":");
        String url = "jdbc:sqlserver://" + (ipv6 ? "" : endpoint);
        if (ipv6) {
            properties.setProperty("serverName", host);
            properties.setProperty("portNumber", Integer.toString(port));
        }
        properties.setProperty("databaseName", database);
        properties.setProperty("encrypt", Boolean.toString(!local));
        properties.setProperty("trustServerCertificate", "false");
        properties.setProperty("loginTimeout", "8");
        properties.setProperty("socketTimeout", "20000");
        return url;
    }

    private static String oracleUrl(String host, int port, String database, boolean local, Properties properties) {
        // A service name only: never accept a SID URL, TNS alias or caller-provided Oracle Net descriptor.
        String protocol = local ? "TCP" : "TCPS";
        String url = "jdbc:oracle:thin:@(DESCRIPTION=(ADDRESS=(PROTOCOL=" + protocol + ")(HOST=" + host +
                ")(PORT=" + port + "))(CONNECT_DATA=(SERVICE_NAME=" + database + "))" +
                (local ? "" : "(SECURITY=(SSL_SERVER_DN_MATCH=YES))") + ")";
        properties.setProperty("oracle.net.ssl_server_dn_match", "true");
        properties.setProperty("oracle.net.CONNECT_TIMEOUT", "8000");
        properties.setProperty("oracle.jdbc.ReadTimeout", "20000");
        return url;
    }

    private static String clickHouseUrl(String endpoint, String database, boolean local, Properties properties) {
        // The shaded ClickHouse JDBC v2 driver uses HTTP(S), not the native TCP protocol.
        properties.setProperty("sslmode", "strict");
        properties.setProperty("connection_timeout", "8000");
        properties.setProperty("socket_timeout", "20000");
        properties.setProperty("clickhouse.jdbc.v1", "false");
        return "jdbc:clickhouse:" + (local ? "http" : "https") + "://" + endpoint + "/" + database;
    }

    private static String kingbaseUrl(String endpoint, String database, Properties properties) {
        properties.setProperty("sslmode", "disable");
        properties.setProperty("connectTimeout", "8");
        properties.setProperty("socketTimeout", "20");
        return "jdbc:kingbase8://" + endpoint + "/" + database;
    }

    private static Driver loadDriver(Engine engine) throws Rejected {
        try { return Class.forName(engine.driverClass).asSubclass(Driver.class).getDeclaredConstructor().newInstance(); }
        catch (ReflectiveOperationException | ClassCastException ex) { throw new Rejected(ERROR_DRIVER); }
    }

    private static Connection connectMariaDb(Session session, Driver driver, String url, Properties properties, int tls)
            throws SQLException {
        try {
            return driver.connect(url, properties);
        } catch (SQLException ex) {
            // MariaDB has no TLS preference mode. Only retry a greeting that explicitly lacked TLS,
            // not a TLS or authentication failure after the exchange began.
            if (tls != TLS_AUTOMATIC || !missingMariaDbTls(ex)) throw ex;
            session.checkCancelled();
            properties.setProperty("sslMode", "disable");
            return driver.connect(url, properties);
        }
    }

    private static void initializeConnection(Engine engine, Connection opened, String database) throws SQLException {
        if (engine == Engine.MARIADB && !database.isEmpty()) opened.setCatalog(database);
        if (engine == Engine.SQLITE) try (Statement statement = opened.createStatement()) {
            statement.execute("PRAGMA query_only = ON");
            statement.execute("PRAGMA trusted_schema = OFF");
            statement.execute("PRAGMA temp_store = MEMORY");
            try (ResultSet schema = statement.executeQuery("SELECT count(*) FROM sqlite_schema")) { schema.next(); }
        }
    }

    private static void validateImported(Engine engine, String host, String database, String user, int tls, X509Certificate ca)
            throws Rejected {
        if (tls != TLS_VERIFY && tls != TLS_LOOPBACK_PLAINTEXT) throw new Rejected(ERROR_INVALID);
        // These variants have no verified TLS configuration in this slice. Never silently downgrade an external connection.
        if ((engine == Engine.DM || engine == Engine.KINGBASE) && tls != TLS_LOOPBACK_PLAINTEXT) throw new Rejected(ERROR_INVALID);
        if (ca != null) throw new Rejected(ERROR_CUSTOM_CA);
        if (user.codePoints().anyMatch(Character::isISOControl) || database.isBlank() || encodedSize(database) > 516
                || database.codePoints().anyMatch(Character::isISOControl)) throw new Rejected(ERROR_INVALID);
        if ((engine == Engine.ORACLE || engine == Engine.CLICKHOUSE || engine == Engine.KINGBASE)
                && !database.matches("[A-Za-z0-9_][A-Za-z0-9_.-]*")) throw new Rejected(ERROR_INVALID);
        if (host.contains(":")) {
            // A colon can reach this lookup only in the already validated literal IPv6 alphabet. No DNS lookup occurs.
            try { java.net.InetAddress.getByName(host); }
            catch (java.net.UnknownHostException ex) { throw new Rejected(ERROR_INVALID); }
        }
    }

    private static String pem(X509Certificate ca) throws Rejected {
        try {
            return "-----BEGIN CERTIFICATE-----\n"
                    + Base64.getMimeEncoder(64, new byte[]{'\n'}).encodeToString(ca.getEncoded())
                    + "\n-----END CERTIFICATE-----\n";
        } catch (CertificateEncodingException ex) { throw new Rejected(ERROR_CUSTOM_CA); }
    }

    private static Path mysqlTrustStore(X509Certificate ca) throws Rejected {
        Path file = null;
        boolean written = false;
        try {
            var store = KeyStore.getInstance("PKCS12");
            store.load(null, null);
            store.setCertificateEntry("connection-ca", ca);
            file = Files.createTempFile(Path.of(System.getProperty("java.io.tmpdir")), "jdbc-ca-", ".p12",
                    PosixFilePermissions.asFileAttribute(PosixFilePermissions.fromString("rw-------")));
            try (var out = Files.newOutputStream(file, StandardOpenOption.WRITE, LinkOption.NOFOLLOW_LINKS)) {
                store.store(out, CA_STORE_PASSWORD.toCharArray());
            }
            written = true;
            return file;
        } catch (IOException | GeneralSecurityException | RuntimeException ex) {
            throw new Rejected(ERROR_CUSTOM_CA);
        } finally {
            if (!written) deleteTrustStore(file);
        }
    }

    private static void deleteTrustStore(Path file) {
        if (file == null) return;
        try { Files.deleteIfExists(file); }
        catch (IOException | SecurityException ex) {
            // The application also removes the private worker directory after the process exits.
            try { file.toFile().deleteOnExit(); } catch (SecurityException ignored) { }
        }
    }

    private static boolean missingMariaDbTls(SQLException failure) {
        for (Throwable ex = failure; ex != null; ex = ex.getCause()) {
            if (ex instanceof SQLException sql && "08000".equals(sql.getSQLState())
                    && atDriverMethod(ex, "org.mariadb.jdbc.client.impl.StandardClient", "validateServerSslCapability")) return true;
        }
        return false;
    }

    private static boolean mysqlPublicKeyUnavailable(SQLException failure) {
        for (Throwable ex = failure; ex != null; ex = ex.getCause()) {
            if ("Public Key Retrieval is not allowed".equals(ex.getMessage())
                    && (atDriverMethod(ex, "com.mysql.cj.protocol.a.authentication.CachingSha2PasswordPlugin", "nextAuthenticationStep")
                    || atDriverMethod(ex, "com.mysql.cj.protocol.a.authentication.Sha256PasswordPlugin", "nextAuthenticationStep"))) return true;
        }
        return false;
    }

    private static int tlsFailure(Engine engine, SQLException failure, boolean customCa) {
        int code = 0;
        var seen = Collections.newSetFromMap(new IdentityHashMap<Throwable, Boolean>());
        var pending = new ArrayDeque<Throwable>();
        pending.add(failure);
        while (!pending.isEmpty()) {
            Throwable ex = pending.removeFirst();
            if (!seen.add(ex)) continue;
            if (customCa && switch (engine) {
                case POSTGRES -> atDriverMethod(ex, "org.postgresql.core.SocketFactoryFactory", "getSslSocketFactory");
                case MYSQL -> ex.getClass().getName().equals("com.mysql.cj.exceptions.SSLParamsException")
                        && atDriverMethod(ex, "com.mysql.cj.protocol.ExportControlled$SslContextBuilder", "build");
                case MARIADB -> atDriverMethod(ex, "org.mariadb.jdbc.plugin.tls.main.DefaultTlsSocketPlugin", "getTrustManager");
                default -> false;
            }) return ERROR_CUSTOM_CA;
            if (ex instanceof CertificateException || ex instanceof CertPathValidatorException
                    || ex instanceof CertPathBuilderException || ex instanceof SSLPeerUnverifiedException) {
                code = ERROR_CERTIFICATE;
            } else if (ex instanceof SQLException sql) {
                // These pinned drivers discard the cause for their own hostname mismatch.
                String state = sql.getSQLState();
                if ("08006".equals(state) && switch (engine) {
                    case POSTGRES -> atDriverMethod(ex, "org.postgresql.ssl.MakeSSL", "verifyPeerName");
                    case MARIADB -> atDriverMethod(ex, "org.mariadb.jdbc.client.impl.StandardClient", "verifyHostname");
                    default -> false;
                }) code = ERROR_CERTIFICATE;
                else if (code == 0 && switch (engine) {
                    case POSTGRES -> ("08004".equals(state) || "08P01".equals(state))
                            && atDriverMethod(ex, "org.postgresql.core.v3.ConnectionFactoryImpl", "enableSSL");
                    case MARIADB -> "08000".equals(state)
                            && atDriverMethod(ex, "org.mariadb.jdbc.client.impl.StandardClient", "validateServerSslCapability");
                    default -> false;
                }) code = ERROR_TLS;
                if (sql.getNextException() != null) pending.add(sql.getNextException());
            } else if (code == 0 && (ex instanceof SSLException || (engine == Engine.MYSQL
                    && ex.getClass().getName().equals("com.mysql.cj.exceptions.UnableToConnectException")
                    && atDriverMethod(ex, "com.mysql.cj.protocol.a.NativeAuthenticationProvider", "connect")
                    // The same exception class and method also report unrelated capability errors.
                    && "SSL Connection required, but not provided by server.".equals(ex.getMessage())))) {
                code = ERROR_TLS;
            }
            if (ex.getCause() != null) pending.add(ex.getCause());
        }
        return code;
    }

    private static boolean atDriverMethod(Throwable ex, String className, String method) {
        for (StackTraceElement frame : ex.getStackTrace()) {
            if (className.equals(frame.getClassName()) && method.equals(frame.getMethodName())) return true;
        }
        return false;
    }

    private static String percentEncode(String value) {
        var out = new StringBuilder();
        for (byte b : value.getBytes(StandardCharsets.UTF_8)) {
            int ch = b & 255;
            if (ch >= 'a' && ch <= 'z' || ch >= 'A' && ch <= 'Z' || ch >= '0' && ch <= '9' || ch == '_' || ch == '-' || ch == '.') {
                out.append((char) ch);
            } else {
                out.append('%').append(Character.forDigit(ch >> 4, 16)).append(Character.forDigit(ch & 15, 16));
            }
        }
        return out.toString();
    }

    private static boolean validHost(String host) {
        if (host.contains(":")) {
            // A zone or URL delimiter is never a host field. The native form checks IP validity too.
            return host.length() <= 45 && host.matches("[0-9A-Fa-f:.]+");
        }
        try {
            return !host.isBlank() && host.equals(IDN.toASCII(host, IDN.USE_STD3_ASCII_RULES));
        } catch (IllegalArgumentException ex) { return false; }
    }
}
