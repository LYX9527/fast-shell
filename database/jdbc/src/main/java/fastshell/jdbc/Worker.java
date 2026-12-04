package fastshell.jdbc;

import java.io.*;
import java.math.BigDecimal;
import java.math.BigInteger;
import java.net.IDN;
import java.nio.charset.StandardCharsets;
import java.nio.file.*;
import java.nio.file.attribute.PosixFilePermissions;
import java.security.GeneralSecurityException;
import java.security.KeyStore;
import java.security.cert.*;
import java.sql.*;
import java.time.*;
import java.time.format.DateTimeParseException;
import java.util.*;
import java.util.concurrent.TimeUnit;
import java.util.regex.Pattern;
import javax.net.ssl.SSLException;
import javax.net.ssl.SSLPeerUnverifiedException;

/** One worker, one JDBC driver and one session. The versioned protocol uses only inherited pipes. */
public final class Worker {
    private static final int VERSION = 2, REQUEST_MAX = 256 * 1024, REPLY_MAX = 1024 * 1024;
    // Match JDBCGridLimits in the app. A cell is sent whole or explicitly unavailable, never as a prefix.
    private static final int CELL_MAX = 4 * 1024 * 1024, GRID_REPLY_MAX = 8 * 1024 * 1024;
    private static final int EDIT_REQUEST_MAX = CELL_MAX + 23; // Header, three indexes, NULL flag, string length.
    private static final int ROW_MAX = 500, OBJECT_MAX = 1000, COL_MAX = 128, TEXT_MAX = 512, DDL_MAX = 64 * 1024;
    private static final int CONNECT = 1, OBJECTS = 2, COLUMNS = 3, PREVIEW = 4, EXECUTE = 5, CLOSE = 6,
            DATABASES = 7, DDL = 8, TABLE_DATA = 9, PLAN_EDIT = 10, APPLY_EDIT = 11,
            PLAN_INSERT = 12, APPLY_INSERT = 13, PLAN_DELETE = 14, APPLY_DELETE = 15;
    private static final int ERROR_INVALID = 1, ERROR_DRIVER = 2, ERROR_CONNECT = 3,
            ERROR_QUERY = 4, ERROR_RANGE = 5, ERROR_TIMEOUT = 6, ERROR_READ_ONLY = 7, ERROR_DDL_UNSUPPORTED = 8,
            ERROR_CUSTOM_CA = 9, ERROR_CERTIFICATE = 10, ERROR_TLS = 11, ERROR_AUTH_PUBLIC_KEY = 12,
            ERROR_EDIT_UNAVAILABLE = 13, ERROR_EDIT_CONFLICT = 14, ERROR_FILTER_VALUE = 15, ERROR_EDIT_SNAPSHOT = 16,
            ERROR_MUTATION_UNAVAILABLE = 17, ERROR_INSERT_REQUIRED = 18, ERROR_GRID_ROW_SIZE = 19,
            ERROR_EDIT_AMBIGUOUS = 20, ERROR_EDIT_DUPLICATE = 21;
    private static final int VALUE_MAX = 4096, SNAPSHOT_MAX = 4, COMMENT_MAX = 512;
    private static final int INSERT_VALUE = 1, INSERT_NULL = 2, INSERT_OMIT = 4;
    private static final Set<String> MUTATION_CONFLICT_STATES = Set.of("40001", "40P01", "42P01", "42703", "42S02", "42S22", "55P03");
    private static final Pattern MYSQL_DDL_COLUMN = Pattern.compile("^  (`(?:``|[^`]){0,128}+`|\"(?:\"\"|[^\"]){0,128}+\") ");
    private static final long SNAPSHOT_TTL = TimeUnit.MINUTES.toNanos(5);
    private static final int TLS_VERIFY = 1, TLS_LOOPBACK_PLAINTEXT = 2, TLS_MYSQL_ENCRYPT_ONLY = 3, TLS_AUTOMATIC = 4;
    private static final int CA_MAX = 16 * 1024;
    // Integrity password for a temporary store containing only public material; not a credential.
    private static final String CA_STORE_PASSWORD = "fastshell-public-ca";
    private static final Set<String> TYPES = Set.of("TABLE", "BASE TABLE", "PARTITIONED TABLE", "VIEW",
            "MATERIALIZED VIEW", "FOREIGN TABLE");

    private enum Engine {
        POSTGRES("org.postgresql.Driver"), MYSQL("com.mysql.cj.jdbc.Driver"), MARIADB("org.mariadb.jdbc.Driver"),
        SQLITE("org.sqlite.JDBC");

        final String driverClass;
        Engine(String driverClass) { this.driverClass = driverClass; }
    }

    private record ObjectRef(String catalog, String schema, String name, String type) {}
    private record Cell(int kind, String value) {}
    private static final Cell OVERSIZED_CELL = new Cell(4, "");
    private record QueryResult(List<String> columns, List<List<Cell>> rows, boolean more, long updates) {}
    private enum ValueType { TEXT, MYSQL_JSON, INTEGER, TINYINT_BOOLEAN, DECIMAL, REAL, DOUBLE, BOOLEAN, DATE, TIME,
                             DATETIME, OFFSET_TIMESTAMP, UUID, UNKNOWN }
    private record Column(String name, int position, ValueType type, int integerBits, boolean unsigned,
                          boolean writable, boolean nullable, String descriptor, String defaultFingerprint,
                          String generationFingerprint, boolean generatedKey, boolean sequenceDefault) {
        boolean omittable() { return !writable || nullable || defaultFingerprint != null; }

        boolean usableKey() {
            return switch (type) {
                case TEXT, INTEGER, TINYINT_BOOLEAN, DECIMAL, BOOLEAN, DATE, UUID -> true;
                default -> false;
            };
        }
    }
    private record Shape(ObjectRef object, String qualified, String quote, String identity, List<Column> columns,
                         List<Integer> key, boolean editCapable, boolean mutationTable) {
        String column(int index) { return Worker.quote(columns.get(index).name, quote); }
        String projection(int index) {
            String column = column(index);
            // MySQL-family JDBC drivers may otherwise expose TINYINT(1) as a lossy boolean.
            return columns.get(index).type == ValueType.TINYINT_BOOLEAN ? "CAST(" + column + " AS SIGNED) AS " + column : column;
        }
    }
    private record Filter(int column, int op, String first, String second) {}
    private record Sort(int column, boolean ascending) {}
    private record Snapshot(Shape shape, List<List<Cell>> rows, List<BitSet> eligible, BitSet deletable,
                            List<String> deleteTokens, long createdAt) {}
    private record Edit(Shape shape, List<Cell> row, List<Object> keys, int column, Object value, Object expected,
                        String where, String sql) {}
    private sealed interface Mutation permits Insert, Delete {
        Shape shape();
        String sql();
    }
    private record Insert(Shape shape, Map<Integer, Object> supplied, String sql) implements Mutation {}
    private record DeleteRow(List<Cell> originals, List<Object> keys, String token) {}
    private record Delete(Shape shape, List<DeleteRow> rows, String where, String sql, long snapshotCreatedAt) implements Mutation {}
    private record MutationPlan(int applyOp, byte[] payload, Mutation mutation, long createdAt) {}
    private static final class Rejected extends Exception {
        private static final long serialVersionUID = 1L;
        final int code;
        Rejected(int code) { this.code = code; }
    }

    private final Engine engine;
    private Connection connection;
    private List<ObjectRef> objects = List.of();
    private final Map<Integer, Snapshot> snapshots = new LinkedHashMap<>();
    private MutationPlan mutationPlan;
    private int nextSnapshot = 1;
    private boolean editsDisabled;

    private Worker(Engine engine) { this.engine = engine; }

    public static void main(String[] args) throws IOException {
        if (args.length != 1) return;
        final Engine engine;
        try { engine = Engine.valueOf(args[0]); } catch (IllegalArgumentException ex) { return; }
        var output = new DataOutputStream(new BufferedOutputStream(new FileOutputStream(FileDescriptor.out)));
        // JDBC implementations are not allowed to write to the data channel or expose SQL or credentials in logs.
        var discard = new PrintStream(OutputStream.nullOutputStream());
        System.setOut(discard);
        System.setErr(discard);
        // stdin EOF is only processed between commands. Reap the child even if the host quits mid-query.
        ProcessHandle.current().parent().ifPresent(parent -> Thread.ofPlatform().daemon().start(() -> {
            try {
                while (parent.isAlive()) Thread.sleep(250);
                Runtime.getRuntime().halt(0);
            } catch (InterruptedException ignored) {
                Thread.currentThread().interrupt();
            }
        }));
        new Worker(engine).run(new DataInputStream(new BufferedInputStream(System.in)), output);
    }

    private void run(DataInputStream pipe, DataOutputStream output) throws IOException {
        try {
            while (true) {
                final int size;
                try { size = pipe.readInt(); } catch (EOFException ex) { return; }
                if (size < 6 || size > EDIT_REQUEST_MAX) return;
                byte[] header = pipe.readNBytes(6);
                if (header.length != 6) return;
                var envelope = new DataInputStream(new ByteArrayInputStream(header));
                if (envelope.readUnsignedByte() != VERSION) return;
                int id = envelope.readInt(), request = envelope.readUnsignedByte();
                boolean cellEdit = request == PLAN_EDIT || request == APPLY_EDIT;
                if (!cellEdit && size > REQUEST_MAX) return;
                byte[] frame = pipe.readNBytes(size - 6);
                if (frame.length != size - 6) return;
                var in = new DataInputStream(new ByteArrayInputStream(frame));
                ByteArrayOutputStream bytes;
                try {
                    if (request != CONNECT && connection == null) throw new Rejected(ERROR_INVALID);
                    bytes = reply(id, 0);
                    var body = new DataOutputStream(bytes);
                    switch (request) {
                        case CONNECT -> {
                            String host = text(in, 1024);
                            int port = in.readUnsignedShort();
                            String database = text(in, 4096), user = text(in, 512), password = text(in, 4096);
                            int tls = in.readUnsignedByte();
                            if (connection != null) throw new Rejected(ERROR_INVALID);
                            X509Certificate ca = readCustomCa(in, tls);
                            connect(host, port, database, user, password, tls, ca);
                        }
                        case OBJECTS -> {
                            boolean comments = in.available() > 0 && bool(in);
                            requireEnd(in);
                            clearBrowseState();
                            writeObjects(body, comments);
                        }
                        case COLUMNS, DDL -> {
                            bounded(in.available(), Integer.BYTES, Integer.BYTES + 1);
                            int handle = in.readInt();
                            boolean preserve = in.available() > 0 && bool(in);
                            requireEnd(in);
                            if (!preserve) clearBrowseState();
                            if (request == COLUMNS) writeColumns(body, object(handle));
                            else writeDDL(body, object(handle));
                        }
                        case PREVIEW -> { int handle = in.readInt(); requireEnd(in); writeResult(body, execute(preview(object(handle)), true)); }
                        case EXECUTE -> {
                            String sql = text(in, 64 * 1024);
                            requireEnd(in);
                            clearBrowseState();
                            // SQL BEGIN or session settings are not reliably reflected in JDBC getAutoCommit().
                            editsDisabled = true;
                            writeResult(body, execute(sql, false));
                        }
                        case CLOSE -> requireEnd(in);
                        case DATABASES -> { requireEnd(in); clearBrowseState(); writeDatabases(body); }
                        case TABLE_DATA -> { mutationPlan = null; tableData(in, body); }
                        case PLAN_EDIT, APPLY_EDIT -> { mutationPlan = null; edit(in, body, request == APPLY_EDIT); }
                        case PLAN_INSERT, APPLY_INSERT, PLAN_DELETE, APPLY_DELETE -> mutate(in, body, request);
                        default -> throw new Rejected(ERROR_INVALID);
                    }
                    int replyLimit = request == TABLE_DATA || request == EXECUTE || request == PREVIEW ? GRID_REPLY_MAX : REPLY_MAX;
                    if (bytes.size() > replyLimit) throw new Rejected(ERROR_RANGE);
                } catch (Rejected ex) {
                    bytes = reply(id, ex.code);
                } catch (SQLTimeoutException ex) {
                    bytes = reply(id, ERROR_TIMEOUT);
                } catch (SQLException ex) {
                    bytes = reply(id, request == CONNECT ? ERROR_CONNECT : ERROR_QUERY);
                    // Never use SQLException#getMessage(): it can include the password, endpoint or complete SQL.
                    String state = ex.getSQLState();
                    if (state == null || !state.matches("[0-9A-Z]{5}")) state = "";
                    var body = new DataOutputStream(bytes);
                    text(body, state);
                    body.writeInt(ex.getErrorCode());
                } catch (LinkageError ex) {
                    bytes = reply(id, ERROR_DRIVER);
                }
                output.writeInt(bytes.size());
                bytes.writeTo(output);
                output.flush();
                if (request == CLOSE) return;
            }
        } finally {
            if (connection != null) try { connection.close(); } catch (SQLException ignored) { }
        }
    }

    private X509Certificate readCustomCa(DataInputStream in, int tls) throws IOException, Rejected {
        if (in.available() == 0) return null; // Legacy CONNECT has no extension.
        if (engine == Engine.SQLITE || tls != TLS_VERIFY || in.available() < Integer.BYTES) {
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

    private void connect(String host, int port, String database, String user, String password, int tls, X509Certificate ca)
            throws SQLException, Rejected {
        if (tls == TLS_MYSQL_ENCRYPT_ONLY && engine != Engine.MYSQL) throw new Rejected(ERROR_INVALID);
        String url;
        var properties = new Properties();
        if (engine == Engine.SQLITE) {
            try {
                Path path = Path.of(database);
                if (!path.isAbsolute() || !Files.isRegularFile(path, LinkOption.NOFOLLOW_LINKS)) throw new Rejected(ERROR_CONNECT);
                try (var file = Files.newInputStream(path, LinkOption.NOFOLLOW_LINKS)) {
                    byte[] header = "SQLite format 3\0".getBytes(StandardCharsets.US_ASCII);
                    if (!Arrays.equals(header, file.readNBytes(header.length))) throw new Rejected(ERROR_CONNECT);
                }
                // Generate the URI locally; caller-provided ?/#/% characters are encoded as filename bytes.
                url = "jdbc:sqlite:" + path.toUri().toASCIIString() + "?mode=ro";
                properties.setProperty("open_mode", "65"); // SQLITE_OPEN_READONLY | SQLITE_OPEN_URI
                properties.setProperty("enable_load_extension", "false");
                properties.setProperty("busy_timeout", "2500");
            } catch (IOException | InvalidPathException ex) { throw new Rejected(ERROR_CONNECT); }
        } else {
            if (port == 0 || user.isBlank() || !validHost(host)
                    || (tls != TLS_VERIFY && tls != TLS_LOOPBACK_PLAINTEXT && tls != TLS_MYSQL_ENCRYPT_ONLY && tls != TLS_AUTOMATIC)) {
                throw new Rejected(ERROR_INVALID);
            }
            boolean local = tls == TLS_LOOPBACK_PLAINTEXT;
            if (local && !Set.of("127.0.0.1", "::1").contains(host)) throw new Rejected(ERROR_INVALID);
            properties.setProperty("user", user);
            properties.setProperty("password", password);
            String endpoint = (host.contains(":") ? "[" + host + "]" : host) + ":" + port;
            // PostgreSQL needs a database even for server discovery; do not fall back to other databases.
            switch (engine) {
                case POSTGRES -> {
                    url = "jdbc:postgresql://" + endpoint + "/" + percentEncode(database.isEmpty() ? "postgres" : database);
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
                }
                case MYSQL -> {
                    url = "jdbc:mysql://" + endpoint + "/" + (database.isEmpty() ? "" : percentEncode(database));
                    properties.setProperty("sslMode", switch (tls) {
                        case TLS_LOOPBACK_PLAINTEXT -> "DISABLED";
                        case TLS_MYSQL_ENCRYPT_ONLY -> "REQUIRED";
                        case TLS_AUTOMATIC -> "PREFERRED";
                        default -> "VERIFY_IDENTITY";
                    });
                    // A default MySQL account may require RSA key retrieval for full authentication without TLS.
                    // This opt-in is reachable only with an explicit literal loopback endpoint.
                    properties.setProperty("allowPublicKeyRetrieval", Boolean.toString(local));
                    properties.setProperty("allowMultiQueries", "false");
                    properties.setProperty("allowLoadLocalInfile", "false");
                    properties.setProperty("allowUrlInLocalInfile", "false");
                    properties.setProperty("autoDeserialize", "false");
                    properties.setProperty("connectTimeout", "8000");
                    properties.setProperty("socketTimeout", "20000");
                }
                case MARIADB -> {
                    // Unlike the others MariaDB's URL parser does not consistently decode escaped catalog names.
                    url = "jdbc:mariadb://" + endpoint + "/";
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
                }
                default -> throw new Rejected(ERROR_INVALID);
            }
        }
        Path trustStore = null;
        Connection opened = null;
        try {
            if (engine == Engine.MYSQL && ca != null) {
                trustStore = mysqlTrustStore(ca);
                properties.setProperty("trustCertificateKeyStoreUrl", trustStore.toUri().toASCIIString());
                properties.setProperty("trustCertificateKeyStoreType", "PKCS12");
                properties.setProperty("trustCertificateKeyStorePassword", CA_STORE_PASSWORD);
                properties.setProperty("fallbackToSystemTrustStore", "false");
            }
            Driver driver;
            try { driver = (Driver) Class.forName(engine.driverClass).getDeclaredConstructor().newInstance(); }
            catch (ReflectiveOperationException ex) { throw new Rejected(ERROR_DRIVER); }
            try {
                opened = driver.connect(url, properties);
            } catch (SQLException ex) {
                // MariaDB has no TLS preference mode. Only retry a greeting that explicitly lacked TLS,
                // not a TLS or authentication failure after the exchange began.
                if (engine != Engine.MARIADB || tls != TLS_AUTOMATIC || !missingMariaDbTls(ex)) throw ex;
                properties.setProperty("sslMode", "disable");
                opened = driver.connect(url, properties);
            }
            if (opened == null) throw new Rejected(ERROR_DRIVER);
            if (engine == Engine.MARIADB && !database.isEmpty()) opened.setCatalog(database);
            if (engine == Engine.SQLITE) try (Statement statement = opened.createStatement()) {
                statement.execute("PRAGMA query_only = ON");
                statement.execute("PRAGMA trusted_schema = OFF");
                statement.execute("PRAGMA temp_store = MEMORY");
                try (ResultSet schema = statement.executeQuery("SELECT count(*) FROM sqlite_schema")) { schema.next(); }
            }
            if (!opened.isValid(8)) throw new Rejected(ERROR_CONNECT);
            connection = opened;
        } catch (SQLException ex) {
            if (engine == Engine.MYSQL && mysqlPublicKeyUnavailable(ex)) throw new Rejected(ERROR_AUTH_PUBLIC_KEY);
            if (engine != Engine.SQLITE && tls != TLS_LOOPBACK_PLAINTEXT) {
                int code = tlsFailure(ex, ca != null);
                if (code != 0) throw new Rejected(code);
            }
            throw ex;
        } finally {
            properties.remove("password");
            deleteTrustStore(trustStore);
            if (opened != null && connection == null) try { opened.close(); } catch (SQLException ignored) { }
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

    private int tlsFailure(SQLException failure, boolean customCa) {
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

    private String catalog() throws SQLException {
        return engine == Engine.SQLITE ? null : connection.getCatalog();
    }

    private void writeDatabases(DataOutputStream out) throws SQLException, IOException {
        if (engine != Engine.POSTGRES) {
            try (var catalogs = connection.getMetaData().getCatalogs()) { writeCatalogs(out, catalogs); }
            return;
        }
        try (var statement = connection.createStatement()) {
            statement.setQueryTimeout(15);
            statement.setMaxRows(OBJECT_MAX + 1);
            try (var catalogs = statement.executeQuery("""
                    SELECT datname FROM pg_catalog.pg_database
                    WHERE NOT datistemplate AND datallowconn
                      AND pg_catalog.has_database_privilege(oid, 'CONNECT')
                    ORDER BY datname
                    """)) { writeCatalogs(out, catalogs); }
        }
    }

    private static void writeCatalogs(DataOutputStream out, ResultSet catalogs) throws SQLException, IOException {
        var names = new ArrayList<String>();
        boolean truncated = false;
        int bytes = 6 + 1 + 4; // response header, truncation flag, count
        while (catalogs.next()) {
            String name = catalogs.getString(1);
            if (name == null || name.isEmpty()) continue;
            if (names.size() == OBJECT_MAX || (bytes += encodedSize(name)) > REPLY_MAX) {
                truncated = true;
                break;
            }
            names.add(name);
        }
        out.writeBoolean(truncated);
        out.writeInt(names.size());
        for (String name : names) text(out, name);
    }

    private void writeObjects(DataOutputStream out, boolean includeComments) throws SQLException, IOException {
        var metadata = connection.getMetaData();
        var next = new ArrayList<ObjectRef>();
        var comments = new ArrayList<String>();
        boolean more = false;
        int bytes = 0;
        try (var tables = metadata.getTables(catalog(), null, "%", TYPES.toArray(String[]::new))) {
            while (tables.next()) {
                var object = new ObjectRef(tables.getString("TABLE_CAT"), tables.getString("TABLE_SCHEM"),
                        tables.getString("TABLE_NAME"), tables.getString("TABLE_TYPE"));
                if (object.name == null || object.type == null || !TYPES.contains(object.type) || systemObject(object)) continue;
                if (next.size() == OBJECT_MAX) { more = true; break; }
                String comment = includeComments ? singleLineComment(tables.getString("REMARKS")) : "";
                bytes += encodedSize(object.catalog) + encodedSize(object.schema) + encodedSize(object.name) + encodedSize(object.type) + 4;
                if (includeComments) bytes += encodedSize(comment);
                if (bytes > REPLY_MAX - 16) { more = true; break; }
                next.add(object);
                if (includeComments) comments.add(comment);
            }
        }
        objects = List.copyOf(next);
        out.writeBoolean(more);
        out.writeInt(objects.size());
        for (int i = 0; i < objects.size(); i++) {
            var object = objects.get(i);
            out.writeInt(i);
            text(out, object.catalog); text(out, object.schema); text(out, object.name); text(out, object.type);
            if (includeComments) text(out, comments.get(i));
        }
    }

    private static String singleLineComment(String value) {
        if (value == null) return "";
        var comment = new StringBuilder();
        boolean space = false;
        int bytes = 0;
        for (int offset = 0; offset < value.length(); ) {
            int c = value.codePointAt(offset);
            offset += Character.charCount(c);
            if (Character.isWhitespace(c) || Character.isSpaceChar(c) || Character.isISOControl(c)) {
                space = !comment.isEmpty();
                continue;
            }
            bytes += (c <= 0x7f ? 1 : c <= 0x7ff ? 2 : c <= 0xffff ? 3 : 4) + (space ? 1 : 0);
            if (bytes > COMMENT_MAX) break;
            if (space) comment.append(' ');
            comment.appendCodePoint(c);
            space = false;
        }
        return comment.toString();
    }

    private boolean systemObject(ObjectRef object) {
        if (engine == Engine.SQLITE) return object.name.startsWith("sqlite_");
        if (object.schema == null) return false;
        return engine == Engine.POSTGRES && (object.schema.startsWith("pg_") || object.schema.equals("information_schema"));
    }

    private ObjectRef object(int handle) throws Rejected {
        if (handle < 0 || handle >= objects.size()) throw new Rejected(ERROR_INVALID);
        return objects.get(handle);
    }

    private static String pattern(String name, String escape) {
        return name == null || escape == null || escape.isEmpty() ? name :
                name.replace(escape, escape + escape).replace("%", escape + "%").replace("_", escape + "_");
    }

    private void writeColumns(DataOutputStream out, ObjectRef object) throws SQLException, IOException, Rejected {
        var rows = new ArrayList<List<Cell>>();
        boolean more = false;
        var metadata = connection.getMetaData();
        String escape = metadata.getSearchStringEscape();
        var headings = List.of("Name", "Type", "Nullable", "Position", "Comment");
        int bytes = 6 + 1 + 8 + 4 + 4 + headings.stream().mapToInt(Worker::encodedSize).sum();
        try (var columns = metadata.getColumns(object.catalog, pattern(object.schema, escape), pattern(object.name, escape), "%")) {
            while (columns.next()) {
                if (!object.name.equals(columns.getString("TABLE_NAME"))) continue;
                if (rows.size() == ROW_MAX) { more = true; break; }
                String comment = columns.getString("REMARKS");
                var row = List.of(cell(0, columns.getString("COLUMN_NAME")), cell(0, columns.getString("TYPE_NAME")),
                        cell(0, columns.getString("IS_NULLABLE")), cell(1, columns.getString("ORDINAL_POSITION")),
                        encodedSize(comment) > VALUE_MAX + 4 ? new Cell(4, "") : cell(0, comment));
                for (var field : row) bytes += 1 + encodedSize(field.value);
                if (bytes > REPLY_MAX) { more = true; break; }
                rows.add(row);
            }
        }
        writeResult(out, new QueryResult(headings, rows, more, -1));
    }

    private void writeDDL(DataOutputStream out, ObjectRef object) throws SQLException, IOException, Rejected {
        var ddl = new DdlBuffer();
        switch (engine) {
            case SQLITE -> sqliteDDL(object, ddl);
            case MYSQL, MARIADB -> mysqlDDL(object, ddl);
            case POSTGRES -> postgresDDL(object, ddl);
        }
        if (ddl.value.isEmpty()) throw new Rejected(ERROR_QUERY);
        byte[] bytes = ddl.value.toString().getBytes(StandardCharsets.UTF_8);
        int length = Math.min(bytes.length, DDL_MAX);
        if (length < bytes.length) {
            // If the first omitted byte is a continuation, omit the whole code point.
            while ((bytes[length] & 0xc0) == 0x80) length--;
        }
        out.writeBoolean(engine == Engine.POSTGRES);
        out.writeBoolean(length < bytes.length);
        out.writeInt(length);
        out.write(bytes, 0, length);
    }

    // Bound reconstruction before encoding as well. One extra UTF-16 unit is enough to detect overflow.
    private static final class DdlBuffer {
        final StringBuilder value = new StringBuilder();
        boolean full() { return value.length() > DDL_MAX; }
        void append(String text) {
            value.append(text, 0, Math.min(text.length(), DDL_MAX + 1 - value.length()));
        }
    }

    private void sqliteDDL(ObjectRef object, DdlBuffer ddl) throws SQLException, Rejected {
        String kind = switch (object.type) {
            case "TABLE", "BASE TABLE" -> "table";
            case "VIEW" -> "view";
            default -> throw new Rejected(ERROR_DDL_UNSUPPORTED);
        };
        try (var statement = connection.prepareStatement("""
                SELECT sql FROM main.sqlite_schema WHERE name = ? AND type = ?
                """)) {
            statement.setQueryTimeout(15);
            statement.setString(1, object.name);
            statement.setString(2, kind);
            try (var rows = statement.executeQuery()) {
                if (rows.next()) {
                    String definition = rows.getString(1);
                    if (definition != null) ddl.append(definition);
                }
            }
        }
    }

    private void mysqlDDL(ObjectRef object, DdlBuffer ddl) throws SQLException, Rejected {
        String command = switch (object.type) {
            case "TABLE", "BASE TABLE" -> "SHOW CREATE TABLE ";
            case "VIEW" -> "SHOW CREATE VIEW ";
            default -> throw new Rejected(ERROR_DDL_UNSUPPORTED);
        };
        String name = qualifiedName(object);
        try (var statement = connection.createStatement()) {
            statement.setQueryTimeout(15);
            try (var rows = statement.executeQuery(command + name)) {
                if (rows.next()) {
                    String definition = rows.getString(2);
                    if (definition != null) ddl.append(definition);
                }
            }
        }
    }

    private void postgresDDL(ObjectRef object, DdlBuffer ddl) throws SQLException, Rejected {
        String kind = switch (object.type) {
            case "TABLE", "BASE TABLE" -> "r";
            case "PARTITIONED TABLE" -> "p";
            case "VIEW" -> "v";
            case "MATERIALIZED VIEW" -> "m";
            default -> throw new Rejected(ERROR_DDL_UNSUPPORTED);
        };
        String name = qualifiedName(object);
        long oid;
        String partitionKey;
        try (var statement = connection.prepareStatement("""
                SELECT c.oid, c.relpersistence,
                       CASE WHEN c.relkind = 'p' THEN pg_catalog.pg_get_partkeydef(c.oid) END,
                       CASE WHEN c.relispartition THEN pg_catalog.pg_get_expr(c.relpartbound, c.oid) END,
                       CASE WHEN c.relkind IN ('v', 'm') THEN pg_catalog.pg_get_viewdef(c.oid) END,
                       pn.nspname, p.relname
                FROM pg_catalog.pg_class c
                JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
                LEFT JOIN pg_catalog.pg_inherits i ON c.relispartition AND i.inhrelid = c.oid
                LEFT JOIN pg_catalog.pg_class p ON p.oid = i.inhparent
                LEFT JOIN pg_catalog.pg_namespace pn ON pn.oid = p.relnamespace
                WHERE n.nspname = ? AND c.relname = ? AND c.relkind = CAST(? AS pg_catalog."char")
                """)) {
            statement.setQueryTimeout(15);
            statement.setString(1, object.schema);
            statement.setString(2, object.name);
            statement.setString(3, kind);
            try (var rows = statement.executeQuery()) {
                if (!rows.next()) throw new Rejected(ERROR_QUERY);
                if (kind.equals("v") || kind.equals("m")) {
                    String definition = rows.getString(5);
                    if (definition == null) throw new Rejected(ERROR_QUERY);
                    ddl.append((kind.equals("m") ? "CREATE MATERIALIZED VIEW " : "CREATE VIEW ") + name + " AS\n");
                    ddl.append(definition);
                    if (!definition.stripTrailing().endsWith(";")) ddl.append(";");
                    return;
                }
                oid = rows.getLong(1);
                ddl.append(("u".equals(rows.getString(2)) ? "CREATE UNLOGGED TABLE " : "CREATE TABLE ") + name);
                partitionKey = rows.getString(3);
                String partitionBound = rows.getString(4);
                if (partitionBound != null) {
                    String parentSchema = rows.getString(6), parentName = rows.getString(7);
                    if (parentSchema == null || parentName == null) throw new Rejected(ERROR_QUERY);
                    // A partition inherits its columns. Local overrides are not reconstructed.
                    ddl.append(" PARTITION OF " + quote(parentSchema, "\"") + "." + quote(parentName, "\"") + " ");
                    ddl.append(partitionBound);
                    appendPartitionKey(ddl, partitionKey);
                    return;
                }
            }
        }
        // This is a structural approximation, not pg_dump: e.g. indexes outside constraints,
        // storage options, inheritance, ownership and identity sequence settings are not reconstructed.
        ddl.append(" (");
        boolean empty = postgresConstraints(oid, ddl, postgresColumns(oid, ddl));
        ddl.append(empty ? ")" : "\n)");
        appendPartitionKey(ddl, partitionKey);
    }

    private static void appendPartitionKey(DdlBuffer ddl, String partitionKey) {
        if (partitionKey != null) {
            ddl.append(" PARTITION BY ");
            ddl.append(partitionKey);
        }
        ddl.append(";");
    }

    private boolean postgresColumns(long oid, DdlBuffer ddl) throws SQLException, Rejected {
        boolean first = true;
        try (var statement = connection.prepareStatement("""
                SELECT a.attname, pg_catalog.format_type(a.atttypid, a.atttypmod), a.attnotnull,
                       pg_catalog.pg_get_expr(d.adbin, d.adrelid), a.attidentity, a.attgenerated,
                       cn.nspname, c.collname
                FROM pg_catalog.pg_attribute a
                JOIN pg_catalog.pg_type t ON t.oid = a.atttypid
                LEFT JOIN pg_catalog.pg_collation c ON c.oid = a.attcollation AND a.attcollation <> t.typcollation
                LEFT JOIN pg_catalog.pg_namespace cn ON cn.oid = c.collnamespace
                LEFT JOIN pg_catalog.pg_attrdef d ON d.adrelid = a.attrelid AND d.adnum = a.attnum
                WHERE a.attrelid = CAST(? AS pg_catalog.oid) AND a.attnum > 0 AND NOT a.attisdropped
                ORDER BY a.attnum
                """)) {
            statement.setQueryTimeout(15);
            statement.setLong(1, oid);
            try (var rows = statement.executeQuery()) {
                while (!ddl.full() && rows.next()) {
                    ddl.append(first ? "\n  " : ",\n  ");
                    first = false;
                    ddl.append(quote(rows.getString(1), "\"") + " " + rows.getString(2));
                    String collation = rows.getString(8);
                    if (collation != null) ddl.append(" COLLATE " + quote(rows.getString(7), "\"") + "." + quote(collation, "\""));
                    String expression = rows.getString(4);
                    switch (rows.getString(5)) {
                        case "a" -> ddl.append(" GENERATED ALWAYS AS IDENTITY");
                        case "d" -> ddl.append(" GENERATED BY DEFAULT AS IDENTITY");
                        default -> {
                            String generated = rows.getString(6);
                            if (generated.equals("s") || generated.equals("v")) {
                                if (expression == null) throw new Rejected(ERROR_QUERY);
                                ddl.append(" GENERATED ALWAYS AS (");
                                ddl.append(expression);
                                ddl.append(generated.equals("v") ? ") VIRTUAL" : ") STORED");
                            } else if (expression != null) {
                                ddl.append(" DEFAULT ");
                                ddl.append(expression);
                            }
                        }
                    }
                    if (rows.getBoolean(3)) ddl.append(" NOT NULL");
                }
            }
        }
        return first;
    }

    private boolean postgresConstraints(long oid, DdlBuffer ddl, boolean first) throws SQLException {
        if (ddl.full()) return first;
        try (var statement = connection.prepareStatement("""
                SELECT conname, pg_catalog.pg_get_constraintdef(oid)
                FROM pg_catalog.pg_constraint
                WHERE conrelid = CAST(? AS pg_catalog.oid) AND contype IN ('c', 'f', 'p', 'u', 'x')
                ORDER BY conname
                """)) {
            statement.setQueryTimeout(15);
            statement.setLong(1, oid);
            try (var rows = statement.executeQuery()) {
                while (!ddl.full() && rows.next()) {
                    ddl.append(first ? "\n  " : ",\n  ");
                    first = false;
                    ddl.append("CONSTRAINT " + quote(rows.getString(1), "\"") + " ");
                    ddl.append(rows.getString(2));
                }
            }
        }
        return first;
    }

    private Shape shape(ObjectRef object) throws SQLException, Rejected {
        String quote = identifierQuote();
        String qualified = qualifiedName(object, quote);
        var columns = new ArrayList<Column>();
        var keyNames = new TreeMap<Integer, String>();
        String identity = "";
        boolean editCapable = false, postgresMutationPolicy = false;
        switch (engine) {
            case POSTGRES -> {
                try (var statement = prepared("""
                        SELECT c.oid, c.relkind, c.relpersistence, c.relhasrules, c.relhassubclass,
                               a.attname, a.attnum, tn.nspname, t.typname, a.atttypid, a.atttypmod, a.attcollation,
                               a.attnotnull, a.attgenerated, a.attidentity, pk.seq, pk.indimmediate,
                               pg_catalog.md5(defaults.expression),
                               c.relrowsecurity OR NOT pg_catalog.has_table_privilege(c.oid, 'SELECT'),
                               pg_catalog.starts_with(defaults.expression, 'nextval(')
                                 OR pg_catalog.starts_with(defaults.expression, 'pg_catalog.nextval(')
                        FROM pg_catalog.pg_class c
                        JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
                        JOIN pg_catalog.pg_attribute a ON a.attrelid = c.oid AND a.attnum > 0 AND NOT a.attisdropped
                        JOIN pg_catalog.pg_type t ON t.oid = a.atttypid
                        JOIN pg_catalog.pg_namespace tn ON tn.oid = t.typnamespace
                        LEFT JOIN pg_catalog.pg_attrdef d ON d.adrelid = a.attrelid AND d.adnum = a.attnum
                        LEFT JOIN LATERAL (SELECT pg_catalog.pg_get_expr(d.adbin, d.adrelid) AS expression) defaults ON true
                        LEFT JOIN LATERAL (
                            SELECT k.seq, i.indimmediate FROM pg_catalog.pg_index i,
                                 pg_catalog.unnest(i.indkey) WITH ORDINALITY AS k(attnum, seq)
                            WHERE i.indrelid = c.oid AND i.indisprimary AND i.indisvalid
                              AND k.seq <= i.indnkeyatts AND k.attnum = a.attnum
                        ) pk ON true
                        WHERE n.nspname = ? AND c.relname = ?
                        ORDER BY a.attnum
                        """)) {
                    statement.setString(1, object.schema);
                    statement.setString(2, object.name);
                    try (var rows = statement.executeQuery()) {
                        boolean immediateKey = true;
                        while (rows.next()) {
                            identity = rows.getString(1) + ":" + rows.getString(2) + ":" + rows.getString(3);
                            editCapable = baseTable(object) && "r".equals(rows.getString(2)) && !"t".equals(rows.getString(3))
                                    && !rows.getBoolean(4) && !rows.getBoolean(5);
                            String name = rows.getString(6), nativeType = rows.getString(9);
                            int ordinal = rows.getInt(7), keyPosition = rows.getInt(16);
                            ValueType type = "pg_catalog".equals(rows.getString(8)) ? postgresType(nativeType) : ValueType.UNKNOWN;
                            String generated = rows.getString(14), identityColumn = rows.getString(15);
                            postgresMutationPolicy = rows.getBoolean(19);
                            addColumn(columns, new Column(name, ordinal, type, integerBits(nativeType), false,
                                    generated.isEmpty() && identityColumn.isEmpty(), !rows.getBoolean(13),
                                    rows.getString(10) + ":" + rows.getInt(11) + ":" + rows.getString(12) + ":" + generated + ":" + identityColumn,
                                    rows.getString(18), null, false, rows.getBoolean(20)));
                            if (keyPosition > 0) {
                                keyNames.put(keyPosition, name);
                                immediateKey &= rows.getBoolean(17);
                            }
                        }
                        editCapable &= immediateKey;
                    }
                }
            }
            case MYSQL, MARIADB -> {
                String catalog = object.catalog;
                try (var statement = prepared("""
                        SELECT t.TABLE_TYPE, t.ENGINE, t.CREATE_TIME, c.COLUMN_NAME, c.ORDINAL_POSITION,
                               c.DATA_TYPE, c.COLUMN_TYPE, c.COLLATION_NAME, c.IS_NULLABLE, c.EXTRA,
                               c.GENERATION_EXPRESSION <> '', MD5(c.COLUMN_DEFAULT), MD5(c.GENERATION_EXPRESSION)
                        FROM information_schema.COLUMNS c
                        JOIN information_schema.TABLES t
                          ON BINARY t.TABLE_SCHEMA = BINARY c.TABLE_SCHEMA AND BINARY t.TABLE_NAME = BINARY c.TABLE_NAME
                        WHERE BINARY c.TABLE_SCHEMA = BINARY ? AND BINARY c.TABLE_NAME = BINARY ?
                        ORDER BY c.ORDINAL_POSITION
                        """)) {
                    statement.setString(1, catalog);
                    statement.setString(2, object.name);
                    try (var rows = statement.executeQuery()) {
                        while (rows.next()) {
                            String kind = rows.getString(1), storage = rows.getString(2);
                            identity = kind + ":" + storage + ":" + rows.getString(3);
                            editCapable = catalog != null && !catalog.isEmpty() && baseTable(object)
                                    && "BASE TABLE".equals(kind) && "InnoDB".equalsIgnoreCase(storage);
                            String name = rows.getString(4), nativeType = rows.getString(6);
                            String detail = rows.getString(7), extra = rows.getString(10).toLowerCase(Locale.ROOT);
                            boolean autoIncrement = extra.contains("auto_increment");
                            boolean writable = !rows.getBoolean(11) && !autoIncrement && !extra.contains("generated always")
                                    && !extra.contains("virtual generated") && !extra.contains("stored generated");
                            addColumn(columns, new Column(name, rows.getInt(5), mysqlType(nativeType, detail), integerBits(nativeType),
                                    detail.contains("unsigned"), writable, "YES".equals(rows.getString(9)),
                                    detail + ":" + rows.getString(8) + ":" + extra, rows.getString(12), rows.getString(13), autoIncrement, false));
                        }
                    }
                }
                if (baseTable(object) && !columns.isEmpty()) {
                    // SHOW INDEX reports the whole key, even if column-level visibility omits columns above.
                    try (var statement = connection.createStatement()) {
                        statement.setQueryTimeout(15);
                        try (var rows = statement.executeQuery("SHOW INDEX FROM " + qualified + " WHERE Key_name = 'PRIMARY'")) {
                            while (rows.next()) {
                                int seq = rows.getInt("Seq_in_index");
                                String name = rows.getString("Column_name");
                                if (seq <= 0 || seq > COL_MAX || name == null || keyNames.containsKey(seq)
                                        || rows.getString("Sub_part") != null) { keyNames.clear(); break; }
                                keyNames.put(seq, name);
                            }
                        }
                    }
                }
            }
            case SQLITE -> {
                try (var statement = prepared("""
                        SELECT cid, name, type, pk FROM pragma_table_xinfo(?, 'main') WHERE hidden <> 1 ORDER BY cid
                        """)) {
                    statement.setString(1, object.name);
                    try (var rows = statement.executeQuery()) {
                        while (rows.next()) {
                            String name = rows.getString(2), nativeType = rows.getString(3);
                            addColumn(columns, new Column(name, rows.getInt(1) + 1, sqliteType(nativeType), 64, false, false, true,
                                    nativeType, null, null, false, false));
                            int position = rows.getInt(4);
                            if (position > 0) keyNames.put(position, name);
                        }
                    }
                }
            }
        }
        if (columns.isEmpty()) throw new Rejected(ERROR_QUERY);
        var byName = new HashMap<String, Integer>();
        for (int i = 0; i < columns.size(); i++) byName.put(columns.get(i).name, i);
        var key = new ArrayList<Integer>();
        for (var entry : keyNames.entrySet()) {
            Integer index = byName.get(entry.getValue());
            if (index == null || entry.getKey() != key.size() + 1 || key.contains(index)) { key.clear(); break; }
            key.add(index);
        }
        // RLS can hide a reinserted row; the PostgreSQL version check also needs table SELECT.
        boolean mutationTable = editCapable && !postgresMutationPolicy;
        editCapable &= !key.isEmpty() && key.stream().allMatch(i -> columns.get(i).usableKey());
        return new Shape(object, qualified, quote, identity, List.copyOf(columns), List.copyOf(key), editCapable, mutationTable);
    }

    private static void addColumn(List<Column> columns, Column column) throws Rejected {
        if (columns.size() == COL_MAX || column.name == null || encodedSize(column.name) > VALUE_MAX
                || column.position <= 0 || (!columns.isEmpty() && column.position <= columns.getLast().position)) {
            throw new Rejected(ERROR_RANGE);
        }
        columns.add(column);
    }

    private static boolean baseTable(ObjectRef object) { return "TABLE".equals(object.type) || "BASE TABLE".equals(object.type); }

    private static ValueType postgresType(String name) {
        return switch (name) {
            case "text", "varchar", "bpchar" -> ValueType.TEXT;
            case "int2", "int4", "int8" -> ValueType.INTEGER;
            case "numeric" -> ValueType.DECIMAL;
            case "float4" -> ValueType.REAL;
            case "float8" -> ValueType.DOUBLE;
            case "bool" -> ValueType.BOOLEAN;
            case "date" -> ValueType.DATE;
            case "time" -> ValueType.TIME;
            case "timestamp" -> ValueType.DATETIME;
            case "timestamptz" -> ValueType.OFFSET_TIMESTAMP;
            case "uuid" -> ValueType.UUID;
            default -> ValueType.UNKNOWN;
        };
    }

    private ValueType mysqlType(String name, String detail) {
        return switch (name) {
            case "char", "varchar", "tinytext", "text", "mediumtext", "longtext" -> ValueType.TEXT;
            case "json" -> engine == Engine.MYSQL ? ValueType.MYSQL_JSON : ValueType.TEXT;
            case "tinyint" -> detail.equals("tinyint(1)") ? ValueType.TINYINT_BOOLEAN : ValueType.INTEGER;
            case "smallint", "mediumint", "int", "bigint" -> ValueType.INTEGER;
            case "decimal" -> ValueType.DECIMAL;
            case "float" -> ValueType.REAL;
            case "double" -> ValueType.DOUBLE;
            case "date" -> ValueType.DATE;
            case "time" -> ValueType.TIME;
            case "datetime", "timestamp" -> ValueType.DATETIME;
            default -> ValueType.UNKNOWN;
        };
    }

    private static ValueType sqliteType(String name) {
        String type = name.toUpperCase(Locale.ROOT).strip();
        // SQLite columns have affinity, not strict types, unless declared in a STRICT table.
        if (type.contains("INT")) return ValueType.INTEGER;
        if (type.contains("CHAR") || type.contains("CLOB") || type.contains("TEXT")) return ValueType.TEXT;
        if (type.isEmpty() || type.contains("BLOB") || type.equals("ANY")) return ValueType.UNKNOWN;
        if (type.contains("REAL") || type.contains("FLOA") || type.contains("DOUB")) return ValueType.DOUBLE;
        return switch (type) {
            case "BOOLEAN", "BOOL" -> ValueType.BOOLEAN;
            case "DATE" -> ValueType.DATE;
            case "TIME" -> ValueType.TIME;
            case "DATETIME", "TIMESTAMP" -> ValueType.DATETIME;
            default -> ValueType.DECIMAL;
        };
    }

    private static int integerBits(String name) {
        return switch (name) {
            case "tinyint" -> 8;
            case "smallint", "int2" -> 16;
            case "mediumint" -> 24;
            case "int", "int4" -> 32;
            default -> 64;
        };
    }

    private void tableData(DataInputStream in, DataOutputStream out) throws IOException, SQLException, Rejected {
        ObjectRef object;
        int offset, size;
        boolean any, includeSQL, includeCellFlags, includeMutations;
        var filters = new ArrayList<Filter>();
        var sorts = new ArrayList<Sort>();
        try {
            object = object(in.readInt());
            offset = bounded(in.readInt(), 0, 1_000_000);
            size = bounded(in.readInt(), 1, 200);
            any = bool(in);
            for (int n = bounded(in.readInt(), 0, 16); n > 0; n--) {
                filters.add(new Filter(in.readInt(), bounded(in.readUnsignedByte(), 0, 12), text(in, VALUE_MAX), text(in, VALUE_MAX)));
            }
            for (int n = bounded(in.readInt(), 0, 8); n > 0; n--) sorts.add(new Sort(in.readInt(), bool(in)));
            // Optional flags keep the original browse response usable by older clients.
            includeSQL = in.available() > 0 && bool(in);
            includeCellFlags = in.available() > 0 && bool(in);
            includeMutations = in.available() > 0 && bool(in);
            requireEnd(in);
        } catch (EOFException ex) { throw new Rejected(ERROR_INVALID); }

        Shape shape = shape(object);
        var names = new StringJoiner(", ");
        for (int i = 0; i < shape.columns.size(); i++) names.add(shape.projection(i));
        var sql = new StringBuilder("SELECT ").append(names).append(" FROM ").append(editSource(shape));
        var values = new ArrayList<Object>();
        if (!filters.isEmpty()) {
            var conditions = new StringJoiner(any ? " OR " : " AND ", " WHERE (", ")");
            for (Filter f : filters) conditions.add(filter(shape, f, values));
            sql.append(conditions);
        }
        var order = new StringJoiner(", ", " ORDER BY ", "").setEmptyValue("");
        var ordered = new BitSet();
        for (Sort sort : sorts) {
            int column = bounded(sort.column, 0, shape.columns.size() - 1);
            if (!ordered.get(column)) order.add(shape.column(column) + (sort.ascending ? " ASC" : " DESC"));
            ordered.set(column);
        }
        for (int key : shape.key) if (!ordered.get(key)) order.add(shape.column(key) + " ASC");
        String statementSQL = sql.append(order).append(" LIMIT ? OFFSET ?").toString();
        int previewSize = includeSQL ? encodedSize(statementSQL) : 0;
        if (previewSize > REPLY_MAX / 2) throw new Rejected(ERROR_RANGE);
        var writable = new BitSet(shape.columns.size());
        boolean context = (shape.editCapable || (shape.mutationTable && (mysqlFamily() || includeMutations))) && editContext();
        boolean fullMutationShape = context && shape.mutationTable && (mysqlFamily() || includeMutations) && browseMutationShape(shape);
        boolean fullRowEdits = fullMutationShape && mysqlFamily();
        if (context && (shape.editCapable || fullRowEdits)) {
            for (int i = 0; i < shape.columns.size(); i++) if (writable(shape, i)) writable.set(i);
        }
        byte[] insertColumns = includeMutations && fullMutationShape ? insertColumns(shape) : new byte[0];
        boolean mayDelete = includeMutations && fullMutationShape && shape.editCapable;
        boolean maySnapshot = !writable.isEmpty() || mayDelete;
        var completeCells = new ArrayList<BitSet>(size);
        String deleteToken = mayDelete ? deleteToken(shape) : "";
        List<String> deleteTokens = deleteToken.isEmpty() ? null : new ArrayList<>(size);
        int reserved = 8 + (maySnapshot ? shape.columns.size() : 0) + previewSize;
        if (includeCellFlags) reserved += 4 + (maySnapshot ? size * shape.columns.size() : 0);
        if (includeMutations) reserved += 9 + insertColumns.length + (mayDelete ? size : 0);
        QueryResult result;
        String browseSQL = deleteTokens == null ? statementSQL : "SELECT " + deleteToken + ", " + statementSQL.substring(7);
        try (var statement = prepared(browseSQL)) {
            streamRows(statement);
            int parameter = 1;
            for (Object value : values) bind(statement, parameter++, value);
            statement.setInt(parameter++, size + 1);
            statement.setInt(parameter, offset);
            try (var rows = statement.executeQuery()) {
                result = records(rows, size, reserved, completeCells, deleteTokens);
            }
        }
        int columns = shape.columns.size();
        if (result.columns.size() != columns) throw new Rejected(ERROR_QUERY);
        for (int i = 0; i < columns; i++) {
            if (!result.columns.get(i).equals(shape.columns.get(i).name)) {
                writable.clear();
                insertColumns = new byte[0];
                mayDelete = false;
                break;
            }
        }
        var anyEditable = new BitSet(columns);
        var deletable = new BitSet(size);
        for (int i = 0; i < completeCells.size(); i++) {
            BitSet cells = completeCells.get(i);
            List<Cell> row = result.rows.get(i);
            boolean primary = hasPrimaryLocator(shape, row);
            boolean complete = cells.cardinality() == columns;
            boolean fullRow = fullRowEdits && complete && canLocateFullRow(shape, row);
            if (mayDelete && primary && complete && (deleteTokens == null || deleteTokens.get(i) != null)
                    && verifiableRow(shape, row)) deletable.set(i);
            if ((!primary && !fullRow) || (!includeCellFlags && !complete)) cells.clear();
            cells.and(writable);
            for (int col = cells.nextSetBit(0); col >= 0; col = cells.nextSetBit(col + 1)) {
                if (!usableOriginal(shape.columns.get(col), row.get(col))) cells.clear(col);
            }
            anyEditable.or(cells);
        }
        int id = anyEditable.isEmpty() && deletable.isEmpty() ? 0
                : cache(shape, result.rows, completeCells, deletable, deleteTokens);
        out.writeInt(id);
        out.writeInt(id == 0 ? 0 : columns);
        if (id != 0) for (int i = 0; i < columns; i++) out.writeBoolean((includeCellFlags ? anyEditable : writable).get(i));
        if (includeSQL) text(out, statementSQL);
        if (includeCellFlags) {
            out.writeInt(id == 0 ? 0 : completeCells.size());
            if (id != 0) for (BitSet row : completeCells) {
                for (int i = 0; i < columns; i++) out.writeBoolean(row.get(i));
            }
        }
        if (includeMutations) {
            out.writeBoolean(insertColumns.length != 0);
            out.writeInt(insertColumns.length);
            out.write(insertColumns);
            boolean canDelete = id != 0 && !deletable.isEmpty();
            out.writeInt(canDelete ? result.rows.size() : 0);
            if (canDelete) for (int i = 0; i < result.rows.size(); i++) out.writeBoolean(deletable.get(i));
        }
        writeResult(out, result);
    }

    private String filter(Shape shape, Filter f, List<Object> values) throws Rejected {
        int index = bounded(f.column, 0, shape.columns.size() - 1);
        Column column = shape.columns.get(index);
        if (column.type == ValueType.MYSQL_JSON && f.op != 9 && f.op != 10) throw new Rejected(ERROR_FILTER_VALUE);
        String name = shape.column(index);
        return switch (f.op) {
            case 9 -> name + " IS NULL";
            case 10 -> name + " IS NOT NULL";
            case 6, 7, 8, 12 -> {
                if (column.type != ValueType.TEXT) throw new Rejected(ERROR_FILTER_VALUE);
                String value = f.first.replace("!", "!!").replace("%", "!%").replace("_", "!_");
                values.add((f.op == 7 ? "" : "%") + value + (f.op == 8 ? "" : "%"));
                yield name + (f.op == 12 ? " NOT LIKE ? ESCAPE '!'" : " LIKE ? ESCAPE '!'");
            }
            case 11 -> {
                values.add(value(column, f.first));
                values.add(value(column, f.second));
                yield name + " BETWEEN ? AND ?";
            }
            default -> {
                values.add(value(column, f.first));
                yield name + switch (f.op) {
                    case 0 -> " = ?";
                    case 1 -> " <> ?";
                    case 2 -> " < ?";
                    case 3 -> " <= ?";
                    case 4 -> " > ?";
                    case 5 -> " >= ?";
                    default -> throw new Rejected(ERROR_INVALID);
                };
            }
        };
    }

    private static int bounded(int value, int min, int max) throws Rejected {
        if (value < min || value > max) throw new Rejected(ERROR_INVALID);
        return value;
    }

    private static boolean bool(DataInputStream in) throws IOException, Rejected {
        return bounded(in.readUnsignedByte(), 0, 1) == 1;
    }

    private boolean editContext() throws SQLException {
        return engine != Engine.SQLITE && !editsDisabled && connection.getAutoCommit() && !connection.isReadOnly();
    }

    private boolean writable(Shape shape, int index) {
        Column column = shape.columns.get(index);
        return (column.writable || (mysqlFamily() && column.generatedKey)) && column.type != ValueType.UNKNOWN
                && (mysqlFamily() || !shape.key.contains(index));
    }

    private boolean hasPrimaryLocator(Shape shape, List<Cell> row) {
        if (!shape.editCapable) return false;
        try { keys(shape, row); return true; }
        catch (Rejected ex) { return false; }
    }

    private boolean canLocateFullRow(Shape shape, List<Cell> row) {
        for (int i = 0; i < row.size(); i++) {
            Column column = shape.columns.get(i);
            if (column.type == ValueType.UNKNOWN || !usableOriginal(column, row.get(i))) return false;
        }
        return true;
    }

    private boolean usableOriginal(Column column, Cell cell) {
        if (cell.kind == 2) return true;
        if (cell.kind == 3 || cell.kind == 4) return false;
        if (column.type != ValueType.TEXT && column.type != ValueType.MYSQL_JSON
                && (cell.value.length() > VALUE_MAX || encodedSize(cell.value) - 4 > VALUE_MAX)) return false;
        try { value(column, cell.value); return true; }
        catch (Rejected ex) { return false; }
    }

    private boolean mysqlFamily() { return engine == Engine.MYSQL || engine == Engine.MARIADB; }

    private boolean browseMutationShape(Shape shape) throws SQLException {
        try { return completeMutationShape(shape); }
        catch (SQLFeatureNotSupportedException ex) { return false; }
        catch (SQLException ex) {
            // Optional metadata must not break browsing for a column-restricted account.
            // The mutation handlers themselves still require the full check to succeed.
            String state = ex.getSQLState();
            if ("0A000".equals(state) || "42501".equals(state) || (mysqlFamily() && switch (ex.getErrorCode()) {
                case 1044, 1142, 1143, 1227, 1235 -> true;
                default -> false;
            })) return false;
            throw ex;
        }
    }

    private boolean completeMutationShape(Shape shape) throws SQLException {
        if (!mysqlFamily()) return true; // PostgreSQL reads pg_attribute directly, not an ACL-filtered view.
        for (int i = 0; i < shape.columns.size(); i++) if (shape.columns.get(i).position != i + 1) return false;
        // information_schema.COLUMNS can omit columns on restricted accounts. SELECT * also
        // skips invisible columns, so use the complete server definition to cross-check names.
        // Fail closed for unusual DDL formatting or oversized definitions.
        try (var setting = prepared("SELECT @@session.sql_quote_show_create"); var result = setting.executeQuery()) {
            if (!result.next() || !result.getBoolean(1)) return false;
        }
        try (var statement = prepared("SHOW CREATE TABLE " + shape.qualified); var result = statement.executeQuery()) {
            if (!result.next()) return false;
            String ddl = result.getString(2);
            if (ddl == null || ddl.length() > DDL_MAX || !ddl.startsWith("CREATE TABLE ")) return false;
            int i = 0;
            for (String line : ddl.lines().toList()) {
                if (!line.startsWith("  `") && !line.startsWith("  \"")) continue;
                var matcher = MYSQL_DDL_COLUMN.matcher(line);
                if (i >= shape.columns.size() || !matcher.find()) return false;
                String token = matcher.group(1);
                if (!token.equals(quote(shape.columns.get(i++).name, token.substring(0, 1)))) return false;
            }
            return i == shape.columns.size();
        }
    }

    private byte[] insertColumns(Shape shape) {
        if (!shape.mutationTable || (mysqlFamily() && !shape.editCapable)) return new byte[0];
        var flags = new byte[shape.columns.size()];
        for (int i = 0; i < flags.length; i++) {
            Column column = shape.columns.get(i);
            // A PostgreSQL serial column is an ordinary default, not attidentity.
            boolean supply = column.writable && !column.sequenceDefault && column.type != ValueType.UNKNOWN
                    && column.type != ValueType.MYSQL_JSON; // Native JSON normalization is supported by cell updates.
            boolean omit = column.omittable();
            if (mysqlFamily() && shape.key.contains(i) && !column.generatedKey) {
                // No INSERT RETURNING in the shared dialect: without a generated key, the
                // complete primary key must be supplied to identify the inserted row.
                if (!supply) return new byte[0];
                omit = false;
            }
            if (!supply && !omit) return new byte[0];
            flags[i] = (byte) ((supply ? INSERT_VALUE : 0) | (supply && column.nullable ? INSERT_NULL : 0)
                    | (omit ? INSERT_OMIT : 0));
        }
        return flags;
    }

    private boolean verifiableRow(Shape shape, List<Cell> row) {
        for (int i = 0; i < row.size(); i++) {
            Column column = shape.columns.get(i);
            Cell cell = row.get(i);
            // A complete binary sample is exact; unknown non-binary driver conversions are not.
            if (cell.kind != 3 && !usableOriginal(column, cell)) return false;
        }
        return true;
    }

    private String deleteToken(Shape shape) {
        if (engine == Engine.POSTGRES) {
            // Distinguish tuple versions even when the server rounded a type's text output.
            return "xmin::pg_catalog.text || ':' || ctid::pg_catalog.text";
        }
        // MySQL TIMESTAMP is stored in UTC but its text can lose the distinction between
        // repeated local times. UNIX_TIMESTAMP(timestamp_column) reads the native instant.
        var tokens = new StringJoiner(", ", "CONCAT_WS(':', ", ")").setEmptyValue("");
        for (int i = 0; i < shape.columns.size(); i++) {
            Column column = shape.columns.get(i);
            if (column.type == ValueType.DATETIME && column.descriptor.startsWith("timestamp")) {
                tokens.add("COALESCE(CAST(UNIX_TIMESTAMP(" + shape.column(i) + ") AS CHAR), '-')");
            }
        }
        return tokens.toString();
    }

    private String editSource(Shape shape) {
        // PostgreSQL inheritance can otherwise make a PK unique only within each physical table.
        return (engine == Engine.POSTGRES && shape.editCapable ? "ONLY " : "") + shape.qualified;
    }

    private PreparedStatement prepared(String sql) throws SQLException { return prepared(sql, false); }

    private PreparedStatement prepared(String sql, boolean generatedKeys) throws SQLException {
        PreparedStatement statement = generatedKeys ? connection.prepareStatement(sql, Statement.RETURN_GENERATED_KEYS)
                : connection.prepareStatement(sql);
        try {
            statement.setQueryTimeout(15);
            return statement;
        } catch (SQLException ex) {
            try { statement.close(); } catch (SQLException close) { ex.addSuppressed(close); }
            throw ex;
        }
    }

    private void clearBrowseState() {
        snapshots.clear();
        mutationPlan = null;
    }

    private int cache(Shape shape, List<List<Cell>> rows, List<BitSet> eligible, BitSet deletable, List<String> deleteTokens) {
        long now = System.nanoTime();
        snapshots.values().removeIf(snapshot -> now - snapshot.createdAt > SNAPSHOT_TTL);
        if (snapshots.size() == SNAPSHOT_MAX) snapshots.remove(snapshots.keySet().iterator().next());
        if (nextSnapshot <= 0) return 0; // Never reuse a snapshot ID on this connection.
        int id = nextSnapshot++;
        snapshots.put(id, new Snapshot(shape, rows, eligible, deletable, deleteTokens, now));
        return id;
    }

    private List<Object> keys(Shape shape, List<Cell> row) throws Rejected {
        var keys = new ArrayList<Object>();
        for (int index : shape.key) {
            Cell cell = row.get(index);
            if (cell.kind != 0 && cell.kind != 1 || cell.value.length() > TEXT_MAX) throw new Rejected(ERROR_EDIT_UNAVAILABLE);
            try { keys.add(value(shape.columns.get(index), cell.value)); }
            catch (Rejected ex) { throw new Rejected(ERROR_EDIT_UNAVAILABLE); }
        }
        return keys;
    }

    private Object value(Column column, String text) throws Rejected {
        try {
            return switch (column.type) {
                case TEXT, MYSQL_JSON -> text;
                case INTEGER -> integer(column, text);
                case TINYINT_BOOLEAN -> switch (text.toLowerCase(Locale.ROOT)) {
                    case "true", "t" -> BigInteger.ONE;
                    case "false", "f" -> BigInteger.ZERO;
                    default -> integer(column, text);
                };
                case DECIMAL -> {
                    BigDecimal v = decimal(text);
                    if ((engine == Engine.SQLITE && !Double.isFinite(v.doubleValue())) || (column.unsigned && v.signum() < 0)) {
                        throw new Rejected(ERROR_FILTER_VALUE);
                    }
                    yield v;
                }
                case REAL -> {
                    float v = decimal(text).floatValue();
                    if (!Float.isFinite(v) || (column.unsigned && v < 0)) throw new Rejected(ERROR_FILTER_VALUE);
                    yield v;
                }
                case DOUBLE -> {
                    double v = decimal(text).doubleValue();
                    if (!Double.isFinite(v) || (column.unsigned && v < 0)) throw new Rejected(ERROR_FILTER_VALUE);
                    yield v;
                }
                case BOOLEAN -> switch (text.toLowerCase(Locale.ROOT)) {
                    case "true", "t", "1" -> true;
                    case "false", "f", "0" -> false;
                    default -> throw new Rejected(ERROR_FILTER_VALUE);
                };
                case DATE -> LocalDate.parse(text);
                case TIME -> LocalTime.parse(text);
                case DATETIME -> LocalDateTime.parse(isoDateTime(text));
                case OFFSET_TIMESTAMP -> OffsetDateTime.parse(isoDateTime(text).replaceFirst("([+-][0-9]{2})$", "$1:00"));
                case UUID -> {
                    UUID id = UUID.fromString(text);
                    if (!id.toString().equalsIgnoreCase(text)) throw new Rejected(ERROR_FILTER_VALUE);
                    yield id;
                }
                case UNKNOWN -> throw new Rejected(ERROR_FILTER_VALUE);
            };
        } catch (IllegalArgumentException | DateTimeParseException ex) { throw new Rejected(ERROR_FILTER_VALUE); }
    }

    private static String isoDateTime(String text) { return text.replace(' ', 'T'); }

    private static BigInteger integer(Column column, String text) throws Rejected {
        if (!text.matches("[+-]?[0-9]{1,20}")) throw new Rejected(ERROR_FILTER_VALUE);
        var value = new BigInteger(text);
        if ((column.unsigned && value.signum() < 0) || value.bitLength() > column.integerBits - (column.unsigned ? 0 : 1)) {
            throw new Rejected(ERROR_FILTER_VALUE);
        }
        return value;
    }

    private static BigDecimal decimal(String text) throws Rejected {
        BigDecimal value = new BigDecimal(text);
        if (Math.abs((long) value.scale()) > 16_383 || (long) value.precision() - value.scale() > VALUE_MAX) {
            throw new Rejected(ERROR_FILTER_VALUE);
        }
        return value;
    }

    private void bind(PreparedStatement statement, int index, Object value) throws SQLException {
        switch (value) {
            case null -> statement.setNull(index, Types.NULL);
            case String s -> statement.setString(index, s);
            case BigInteger n when n.bitLength() <= 63 -> statement.setLong(index, n.longValue());
            case BigInteger n -> statement.setBigDecimal(index, new BigDecimal(n));
            case BigDecimal n when engine == Engine.SQLITE -> {
                // SQLite stores NUMERIC affinity as a signed integer or double; don't bind a text literal.
                try { statement.setLong(index, n.longValueExact()); }
                catch (ArithmeticException ex) { statement.setDouble(index, n.doubleValue()); }
            }
            case BigDecimal n -> statement.setBigDecimal(index, n);
            case Float n -> statement.setFloat(index, n);
            case Double n -> statement.setDouble(index, n);
            case Boolean b -> statement.setBoolean(index, b);
            case LocalDate d when engine == Engine.SQLITE -> statement.setString(index, d.toString());
            case LocalTime t when engine == Engine.SQLITE -> statement.setString(index, sqliteTime(t));
            case LocalDateTime t when engine == Engine.SQLITE -> statement.setString(index, t.toLocalDate() + " " + sqliteTime(t.toLocalTime()));
            default -> statement.setObject(index, value);
        }
    }

    private static String sqliteTime(LocalTime time) {
        String text = time.toString();
        return text.length() == 5 ? text + ":00" : text;
    }

    private void mutate(DataInputStream in, DataOutputStream out, int op) throws IOException, SQLException, Rejected {
        MutationPlan pending = mutationPlan;
        mutationPlan = null; // Never retry or replay an apply, including after a failed transaction.
        if (!editContext()) throw new Rejected(ERROR_MUTATION_UNAVAILABLE);
        byte[] payload = in.readAllBytes();
        boolean apply = op == APPLY_INSERT || op == APPLY_DELETE;
        try {
            if (apply) {
                if (pending == null || pending.applyOp != op || !Arrays.equals(payload, pending.payload)
                        || System.nanoTime() - pending.createdAt > SNAPSHOT_TTL) {
                    throw new Rejected(ERROR_EDIT_SNAPSHOT);
                }
                clearBrowseState();
                out.writeLong(applyMutation(pending.mutation));
            } else {
                connection.clearWarnings();
                var input = new DataInputStream(new ByteArrayInputStream(payload));
                Mutation mutation = op == PLAN_INSERT ? planInsert(input) : planDelete(input);
                rejectWarnings(null, null);
                text(out, mutation.sql());
                // Planning a delete must not extend the lifetime of its browse snapshot.
                long createdAt = mutation instanceof Delete delete ? delete.snapshotCreatedAt : System.nanoTime();
                mutationPlan = new MutationPlan(op == PLAN_INSERT ? APPLY_INSERT : APPLY_DELETE, payload, mutation, createdAt);
            }
        } catch (EOFException ex) {
            throw new Rejected(ERROR_INVALID);
        } catch (SQLException ex) {
            if (ex.getSQLState() != null && MUTATION_CONFLICT_STATES.contains(ex.getSQLState())) {
                throw new Rejected(ERROR_EDIT_CONFLICT);
            }
            throw ex;
        }
    }

    private Insert planInsert(DataInputStream in) throws IOException, SQLException, Rejected {
        ObjectRef object = object(in.readInt());
        if (!baseTable(object)) throw new Rejected(ERROR_MUTATION_UNAVAILABLE);
        int count = bounded(in.readInt(), 0, COL_MAX);
        Shape shape = shape(object);
        byte[] columns = insertColumns(shape);
        if (columns.length == 0 || !completeMutationShape(shape)) throw new Rejected(ERROR_MUTATION_UNAVAILABLE);
        var supplied = new TreeMap<Integer, Object>();
        for (int n = 0; n < count; n++) {
            int col = bounded(in.readInt(), 0, columns.length - 1);
            if (supplied.containsKey(col)) throw new Rejected(ERROR_INVALID);
            boolean isNull = bool(in);
            if ((columns[col] & INSERT_VALUE) == 0) throw new Rejected(ERROR_MUTATION_UNAVAILABLE);
            if (isNull && (columns[col] & INSERT_NULL) == 0) throw new Rejected(ERROR_INSERT_REQUIRED);
            Column column = shape.columns.get(col);
            String input = isNull ? null : text(in, VALUE_MAX);
            Object typed = isNull ? null : value(column, input);
            if ((typed instanceof Float f && f == 0.0f || typed instanceof Double d && d == 0.0)
                    && decimal(input).signum() != 0) throw new Rejected(ERROR_FILTER_VALUE);
            supplied.put(col, typed);
        }
        requireEnd(in);
        for (int i = 0; i < columns.length; i++) {
            if ((columns[i] & INSERT_OMIT) == 0 && !supplied.containsKey(i)) throw new Rejected(ERROR_INSERT_REQUIRED);
        }
        String sql = "INSERT INTO " + shape.qualified;
        if (supplied.isEmpty()) sql += mysqlFamily() ? " () VALUES ()" : " DEFAULT VALUES";
        else {
            String names = String.join(", ", supplied.keySet().stream().map(shape::column).toList());
            sql += " (" + names + ") VALUES (" + String.join(", ", Collections.nCopies(count, "?")) + ")";
        }
        if (engine == Engine.POSTGRES) {
            // Keep the physical tuple location to check AFTER triggers did not subsequently
            // delete or replace the tuple. Only regular PostgreSQL tables reach this path.
            var returning = new StringJoiner(", ");
            for (int col : supplied.keySet()) returning.add(shape.projection(col));
            returning.add("ctid");
            sql += " RETURNING " + returning;
        }
        return new Insert(shape, Collections.unmodifiableMap(supplied), sql);
    }

    private Delete planDelete(DataInputStream in) throws IOException, SQLException, Rejected {
        int id = in.readInt();
        int count = bounded(in.readInt(), 1, 200);
        var indices = new BitSet(200);
        for (int n = 0; n < count; n++) {
            int row = bounded(in.readInt(), 0, 199);
            if (indices.get(row)) throw new Rejected(ERROR_INVALID);
            indices.set(row);
        }
        requireEnd(in);
        Snapshot snapshot = snapshots.get(id);
        if (snapshot == null || System.nanoTime() - snapshot.createdAt > SNAPSHOT_TTL) {
            snapshots.remove(id);
            throw new Rejected(ERROR_EDIT_SNAPSHOT);
        }
        Shape shape = snapshot.shape;
        var rows = new ArrayList<DeleteRow>(count);
        for (int row = indices.nextSetBit(0); row >= 0; row = indices.nextSetBit(row + 1)) {
            if (!snapshot.deletable.get(row)) throw new Rejected(ERROR_MUTATION_UNAVAILABLE);
            List<Cell> originals = snapshot.rows.get(row);
            String token = snapshot.deleteTokens == null ? null : snapshot.deleteTokens.get(row);
            rows.add(new DeleteRow(originals, keys(shape, originals), token));
        }
        String where = keyWhere(shape);
        var delete = new Delete(shape, rows, where, "DELETE FROM " + editSource(shape) + " WHERE " + where,
                snapshot.createdAt);
        verifyMutationShape(shape);
        try (var verify = deleteVerification(delete, false)) {
            for (DeleteRow row : rows) verifyDeleteRow(shape, verify, row);
        }
        return delete;
    }

    private static String keyWhere(Shape shape) {
        return String.join(" AND ", shape.key.stream().map(i -> shape.column(i) + " = ?").toList());
    }

    private void verifyMutationShape(Shape expected) throws SQLException, Rejected {
        final Shape current;
        try { current = shape(expected.object); }
        catch (Rejected ex) { throw new Rejected(ERROR_EDIT_CONFLICT); }
        if (!expected.equals(current) || !completeMutationShape(current)) throw new Rejected(ERROR_EDIT_CONFLICT);
    }

    private void lockMutationRelation(Shape shape) throws SQLException, Rejected {
        if (engine == Engine.POSTGRES) {
            try (var statement = prepared("LOCK TABLE ONLY " + shape.qualified + " IN ROW EXCLUSIVE MODE")) {
                statement.execute();
                rejectWarnings(statement, null);
            }
        } else {
            // Even LIMIT 0 resolves and opens the table; its metadata lock is held to transaction end.
            try (var statement = prepared("SELECT 1 FROM " + shape.qualified + " LIMIT 0"); var rows = statement.executeQuery()) {
                rejectWarnings(statement, rows);
            }
        }
    }

    private long applyMutation(Mutation mutation) throws SQLException, Rejected, IOException {
        int restoreIsolation = Connection.TRANSACTION_NONE;
        try {
            connection.clearWarnings();
            if (mysqlFamily() && mutation instanceof Insert insert && generatedKey(insert.shape) < 0) {
                // Lock the gap where the explicit key will go. Otherwise an INSERT trigger that
                // redirects the key could make a concurrent insert look like our own read-back.
                int isolation = connection.getTransactionIsolation();
                if (isolation != Connection.TRANSACTION_REPEATABLE_READ && isolation != Connection.TRANSACTION_SERIALIZABLE) {
                    if (isolation == Connection.TRANSACTION_NONE) throw new Rejected(ERROR_MUTATION_UNAVAILABLE);
                    connection.setTransactionIsolation(Connection.TRANSACTION_REPEATABLE_READ);
                    restoreIsolation = isolation;
                }
            }
            connection.setAutoCommit(false);
        } catch (SQLException ex) { discardEditConnection(ex); throw ex; }
        boolean committed = false;
        try {
            lockMutationRelation(mutation.shape());
            verifyMutationShape(mutation.shape());
            long affected = switch (mutation) {
                case Insert insert -> applyInsert(insert);
                case Delete delete -> applyDelete(delete);
            };
            rejectWarnings(null, null);
            connection.commit();
            committed = true;
            return affected;
        } finally {
            try {
                if (!committed) connection.rollback();
                connection.setAutoCommit(true);
                if (restoreIsolation != Connection.TRANSACTION_NONE) connection.setTransactionIsolation(restoreIsolation);
            } catch (SQLException ex) {
                // Do not accidentally commit via setAutoCommit(true) after a failed rollback.
                discardEditConnection(ex);
                if (!committed) throw ex;
            }
        }
    }

    private void rejectWarnings(Statement statement, ResultSet rows) throws SQLException, Rejected {
        if ((rows != null && rows.getWarnings() != null) || (statement != null && statement.getWarnings() != null)
                || connection.getWarnings() != null) throw new Rejected(ERROR_EDIT_CONFLICT);
    }

    private long applyInsert(Insert insert) throws SQLException, Rejected, IOException {
        Shape shape = insert.shape;
        if (engine == Engine.POSTGRES) {
            String tuple;
            try (var statement = prepared(insert.sql)) {
                bindKeys(statement, 1, new ArrayList<>(insert.supplied.values()));
                try (var rows = statement.executeQuery()) {
                    if (!rows.next()) throw new Rejected(ERROR_EDIT_CONFLICT);
                    verifyInsertedValues(insert, rows);
                    tuple = rows.getString(insert.supplied.size() + 1);
                    if (tuple == null || rows.next()) throw new Rejected(ERROR_EDIT_CONFLICT);
                    rejectWarnings(statement, rows);
                }
            }
            flushDeferredConstraints();
            String condition = "ctid = CAST(? AS pg_catalog.tid)";
            verifyInsertedRow(insert, "ONLY " + shape.qualified, condition, List.of(tuple), false);
        } else {
            int generated = generatedKey(shape);
            var keyValues = new ArrayList<Object>();
            String where = keyWhere(shape);
            for (int key : shape.key) keyValues.add(insert.supplied.get(key));
            if (generated < 0) {
                try (var missing = missingRowStatement(shape.qualified, where)) { requireMissingRow(missing, keyValues); }
            }
            try (var statement = prepared(insert.sql, generated >= 0)) {
                bindKeys(statement, 1, new ArrayList<>(insert.supplied.values()));
                if (statement.executeLargeUpdate() != 1) throw new Rejected(ERROR_EDIT_CONFLICT);
                rejectWarnings(statement, null);
                if (generated >= 0) {
                    try (var keys = statement.getGeneratedKeys()) {
                        if (!keys.next()) throw new Rejected(ERROR_EDIT_CONFLICT);
                        String key = keys.getString(1);
                        if (key == null || keys.next()) throw new Rejected(ERROR_EDIT_CONFLICT);
                        Object value;
                        try { value = value(shape.columns.get(generated), key); }
                        catch (Rejected ex) { throw new Rejected(ERROR_EDIT_CONFLICT); }
                        keyValues.set(shape.key.indexOf(generated), value);
                        rejectWarnings(statement, keys);
                    }
                }
            }
            verifyInsertedRow(insert, shape.qualified, where, keyValues, true);
        }
        return 1;
    }

    private static int generatedKey(Shape shape) {
        for (int key : shape.key) if (shape.columns.get(key).generatedKey) return key;
        return -1;
    }

    private void verifyInsertedRow(Insert insert, String relation, String where, List<Object> locator, boolean lock)
            throws SQLException, Rejected, IOException {
        String columns = insert.supplied.isEmpty() ? "1" :
                String.join(", ", insert.supplied.keySet().stream().map(insert.shape::projection).toList());
        String sql = "SELECT " + columns + " FROM " + relation + " WHERE " + where + " LIMIT 2" + (lock ? " FOR UPDATE" : "");
        try (var statement = prepared(sql)) {
            bindKeys(statement, 1, locator);
            try (var rows = statement.executeQuery()) {
                if (!rows.next()) throw new Rejected(ERROR_EDIT_CONFLICT);
                verifyInsertedValues(insert, rows);
                if (rows.next()) throw new Rejected(ERROR_EDIT_CONFLICT);
                rejectWarnings(statement, rows);
            }
        }
    }

    private void verifyInsertedValues(Insert insert, ResultSet rows) throws SQLException, Rejected, IOException {
        var metadata = rows.getMetaData();
        int i = 1;
        for (var entry : insert.supplied.entrySet()) {
            Cell current = readCell(rows, metadata.getColumnType(i), i++, VALUE_MAX);
            if (current.kind == 3 || current.kind == 4) throw new Rejected(ERROR_EDIT_CONFLICT);
            Object stored;
            try {
                stored = current.kind == 2 ? null : value(insert.shape.columns.get(entry.getKey()), current.value);
            } catch (Rejected ex) { throw new Rejected(ERROR_EDIT_CONFLICT); }
            if (!sameValue(entry.getValue(), stored)) throw new Rejected(ERROR_EDIT_CONFLICT);
        }
    }

    private long applyDelete(Delete delete) throws SQLException, Rejected, IOException {
        try (var verify = deleteVerification(delete, true); var statement = prepared(delete.sql)) {
            for (DeleteRow row : delete.rows) verifyDeleteRow(delete.shape, verify, row);
            boolean first = true;
            for (DeleteRow row : delete.rows) {
                // An earlier delete's trigger may have modified another selected row despite the locks.
                if (!first) verifyDeleteRow(delete.shape, verify, row);
                first = false;
                bindKeys(statement, 1, row.keys);
                if (statement.executeLargeUpdate() != 1) throw new Rejected(ERROR_EDIT_CONFLICT);
                rejectWarnings(statement, null);
            }
        }
        flushDeferredConstraints();
        try (var missing = missingRowStatement(editSource(delete.shape), delete.where)) {
            for (DeleteRow row : delete.rows) requireMissingRow(missing, row.keys);
        }
        return delete.rows.size();
    }

    private void flushDeferredConstraints() throws SQLException, Rejected {
        if (engine != Engine.POSTGRES) return;
        // Fire deferred constraint triggers before validating the final state, not implicitly at commit.
        try (var statement = prepared("SET CONSTRAINTS ALL IMMEDIATE")) {
            statement.execute();
            rejectWarnings(statement, null);
        }
    }

    private PreparedStatement deleteVerification(Delete delete, boolean lock) throws SQLException {
        Shape shape = delete.shape;
        var projection = new StringJoiner(", ");
        for (int i = 0; i < shape.columns.size(); i++) projection.add(shape.projection(i));
        if (delete.rows.getFirst().token != null) projection.add(deleteToken(shape));
        String sql = "SELECT " + projection + " FROM " + editSource(shape) + " WHERE " + delete.where + " LIMIT 2"
                + (lock ? " FOR UPDATE" : "");
        return prepared(sql);
    }

    private void verifyDeleteRow(Shape shape, PreparedStatement statement, DeleteRow row) throws SQLException, Rejected, IOException {
        bindKeys(statement, 1, row.keys);
        try (var rows = statement.executeQuery()) {
            if (!rows.next()) throw new Rejected(ERROR_EDIT_CONFLICT);
            var metadata = rows.getMetaData();
            for (int i = 1; i <= shape.columns.size(); i++) {
                Cell current = readCell(rows, metadata.getColumnType(i), i, CELL_MAX);
                if (!current.equals(row.originals.get(i - 1))) throw new Rejected(ERROR_EDIT_CONFLICT);
            }
            if (row.token != null && !row.token.equals(rows.getString(shape.columns.size() + 1))) {
                throw new Rejected(ERROR_EDIT_CONFLICT);
            }
            if (rows.next()) throw new Rejected(ERROR_EDIT_CONFLICT);
            rejectWarnings(statement, rows);
        }
    }

    private PreparedStatement missingRowStatement(String relation, String where) throws SQLException {
        return prepared("SELECT 1 FROM " + relation + " WHERE " + where + " LIMIT 1 FOR UPDATE");
    }

    private void requireMissingRow(PreparedStatement statement, List<Object> locator) throws SQLException, Rejected {
        bindKeys(statement, 1, locator);
        try (var rows = statement.executeQuery()) {
            if (rows.next()) throw new Rejected(ERROR_EDIT_CONFLICT);
            rejectWarnings(statement, rows);
        }
    }

    private void edit(DataInputStream in, DataOutputStream out, boolean apply) throws IOException, SQLException, Rejected {
        int id, rowIndex, columnIndex;
        boolean isNull;
        String replacement;
        try {
            id = in.readInt();
            rowIndex = in.readInt();
            columnIndex = in.readInt();
            isNull = bool(in);
            replacement = text(in, CELL_MAX, true);
            requireEnd(in);
        } catch (EOFException ex) { throw new Rejected(ERROR_INVALID); }
        Snapshot snapshot = snapshots.get(id);
        if (id <= 0 || !editContext()) {
            snapshots.remove(id);
            throw new Rejected(ERROR_EDIT_UNAVAILABLE);
        }
        if (snapshot == null || System.nanoTime() - snapshot.createdAt > SNAPSHOT_TTL) {
            snapshots.remove(id);
            throw new Rejected(ERROR_EDIT_SNAPSHOT);
        }
        Shape shape = snapshot.shape;
        if (rowIndex < 0 || rowIndex >= snapshot.rows.size() || columnIndex < 0 || columnIndex >= shape.columns.size()
                || !snapshot.eligible.get(rowIndex).get(columnIndex)) {
            throw new Rejected(ERROR_EDIT_UNAVAILABLE);
        }
        Column column = shape.columns.get(columnIndex);
        List<Cell> row = snapshot.rows.get(rowIndex);
        if (isNull && (!column.nullable || !replacement.isEmpty())) throw new Rejected(ERROR_FILTER_VALUE);
        boolean longText = column.type == ValueType.TEXT || column.type == ValueType.MYSQL_JSON;
        if (!longText && (utf8Length(replacement) > VALUE_MAX || replacement.indexOf(0) >= 0)) throw new Rejected(ERROR_FILTER_VALUE);
        Object replacementValue = isNull ? null : value(column, replacement);
        Object expected = !isNull && column.type == ValueType.MYSQL_JSON ? normalizeMySQLJSON(replacement) : replacementValue;
        boolean fullRow = !hasPrimaryLocator(shape, row);
        if (!writable(shape, columnIndex) || (fullRow && (!mysqlFamily() || !shape.mutationTable || !canLocateFullRow(shape, row)))) {
            throw new Rejected(ERROR_EDIT_UNAVAILABLE);
        }
        String where = fullRow ? fullRowWhere(shape) : keyWhere(shape);
        var edit = new Edit(shape, row, fullRow ? fullRowValues(shape, row) : keys(shape, row), columnIndex, replacementValue, expected, where,
                "UPDATE " + editSource(shape) + " SET " + shape.column(columnIndex) + " = ? WHERE " + where + (fullRow ? " LIMIT 1" : ""));
        try {
            if (apply) {
                // Full-row matches are checked in the transaction. Known wholly rolled-back matches
                // can be corrected without requiring the user to discard the draft.
                out.writeLong(fullRow ? applyFullRowEdit(edit) : applyEdit(edit));
                snapshots.clear();
            } else {
                if (fullRow) {
                    verifyMutationShape(shape);
                    verifyFullRow(edit, edit.keys, false, false);
                } else {
                    verifyShape(edit);
                    verifyEditRow(edit, edit.keys, false, false);
                }
                text(out, edit.sql);
            }
        } catch (SQLException ex) {
            if (apply) snapshots.clear();
            String state = ex.getSQLState();
            if (state != null && Set.of("40001", "40P01", "42P01", "42703", "42S02", "42S22", "55P03").contains(state)) {
                snapshots.remove(id);
                throw new Rejected(ERROR_EDIT_CONFLICT);
            }
            throw ex;
        } catch (Rejected ex) {
            if (ex.code == ERROR_EDIT_CONFLICT) snapshots.remove(id);
            throw ex;
        }
    }

    private static String fullRowWhere(Shape shape) {
        var conditions = new StringJoiner(" AND ");
        for (int i = 0; i < shape.columns.size(); i++) {
            String column = shape.column(i);
            ValueType type = shape.columns.get(i).type;
            // Use bytes in a common character set, rather than a collation that folds distinct text.
            conditions.add(type == ValueType.TEXT || type == ValueType.MYSQL_JSON
                    ? "CAST(CAST(" + column + " AS CHAR CHARACTER SET utf8mb4) AS BINARY) <=> CAST(? AS BINARY)"
                    : column + " <=> ?");
        }
        return conditions.toString();
    }

    private List<Object> fullRowValues(Shape shape, List<Cell> row) throws Rejected {
        var values = new ArrayList<Object>(row.size());
        for (int i = 0; i < row.size(); i++) {
            Cell cell = row.get(i);
            values.add(cell.kind == 2 ? null : value(shape.columns.get(i), cell.value));
        }
        return values;
    }

    private int beginCellTransaction(boolean gapLocks) throws SQLException, Rejected {
        int restoreIsolation = Connection.TRANSACTION_NONE;
        try {
            if (gapLocks) {
                int isolation = connection.getTransactionIsolation();
                if (isolation == Connection.TRANSACTION_NONE) throw new Rejected(ERROR_EDIT_UNAVAILABLE);
                if (isolation != Connection.TRANSACTION_REPEATABLE_READ && isolation != Connection.TRANSACTION_SERIALIZABLE) {
                    connection.setTransactionIsolation(Connection.TRANSACTION_REPEATABLE_READ);
                    restoreIsolation = isolation;
                }
            }
            connection.clearWarnings();
            connection.setAutoCommit(false);
            return restoreIsolation;
        } catch (SQLException ex) { discardEditConnection(ex); throw ex; }
    }

    private void endCellTransaction(boolean committed, int restoreIsolation) throws SQLException {
        try {
            if (!committed) connection.rollback();
            connection.setAutoCommit(true);
            if (restoreIsolation != Connection.TRANSACTION_NONE) connection.setTransactionIsolation(restoreIsolation);
        } catch (SQLException ex) {
            discardEditConnection(ex);
            if (!committed) throw ex;
        }
    }

    private long applyFullRowEdit(Edit edit) throws SQLException, Rejected {
        int restoreIsolation = beginCellTransaction(true);
        boolean committed = false;
        try {
            lockMutationRelation(edit.shape);
            verifyMutationShape(edit.shape);
            verifyFullRow(edit, edit.keys, false, true);
            var updatedKeys = new ArrayList<>(edit.keys);
            Object old = updatedKeys.set(edit.column, edit.expected);
            if (!sameValue(old, edit.expected)) {
                // Lock the expected destination too. A pre-existing match must not be mistaken
                // for our own write if a trigger diverts the update to a different value.
                try (var statement = missingRowStatement(editSource(edit.shape), edit.where)) {
                    bindKeys(statement, 1, updatedKeys);
                    try (var rows = statement.executeQuery()) {
                        if (rows.next()) throw new Rejected(ERROR_EDIT_DUPLICATE);
                        rejectWarnings(statement, rows);
                    }
                }
            }
            try (var statement = prepared(edit.sql)) {
                bind(statement, 1, edit.value);
                bindKeys(statement, 2, edit.keys);
                if (statement.executeLargeUpdate() != 1) throw new Rejected(ERROR_EDIT_CONFLICT);
                rejectWarnings(statement, null);
            }
            verifyFullRow(edit, updatedKeys, true, true);
            connection.commit();
            committed = true;
            return 1;
        } finally {
            endCellTransaction(committed, restoreIsolation);
        }
    }

    private void verifyFullRow(Edit edit, List<Object> locator, boolean updated, boolean lock) throws SQLException, Rejected {
        var projection = new StringJoiner(", ");
        for (int i = 0; i < edit.row.size(); i++) projection.add(edit.shape.projection(i));
        String sql = "SELECT " + projection + " FROM " + editSource(edit.shape) + " WHERE " + edit.where + " LIMIT 2"
                + (lock ? " FOR UPDATE" : "");
        try (var statement = prepared(sql)) {
            bindKeys(statement, 1, locator);
            try (var rows = statement.executeQuery()) {
                if (!rows.next()) throw new Rejected(ERROR_EDIT_CONFLICT);
                var metadata = rows.getMetaData();
                for (int i = 0; i < edit.row.size(); i++) {
                    Cell current = readCell(rows, metadata.getColumnType(i + 1), i + 1, CELL_MAX);
                    if (updated && i == edit.column) {
                        if (current.kind == 3 || current.kind == 4) throw new Rejected(ERROR_EDIT_CONFLICT);
                        Object stored;
                        try { stored = current.kind == 2 ? null : value(edit.shape.columns.get(i), current.value); }
                        catch (Rejected ex) { throw new Rejected(ERROR_EDIT_CONFLICT); }
                        if (!sameValue(edit.expected, stored)) throw new Rejected(ERROR_EDIT_CONFLICT);
                    } else if (!current.equals(edit.row.get(i))) {
                        throw new Rejected(ERROR_EDIT_CONFLICT);
                    }
                }
                if (rows.next()) throw new Rejected(updated ? ERROR_EDIT_CONFLICT : ERROR_EDIT_AMBIGUOUS);
                rejectWarnings(statement, rows);
            }
        }
    }

    private String normalizeMySQLJSON(String replacement) throws SQLException, Rejected, IOException {
        // MySQL stores native JSON in binary form; its own parser determines whitespace and key order.
        // Bind the user's text unchanged and verify the resulting value against that same normalization.
        try (var statement = prepared("SELECT CAST(CAST(? AS JSON) AS CHAR CHARACTER SET utf8mb4)")) {
            statement.setString(1, replacement);
            try (var rows = statement.executeQuery()) {
                if (!rows.next()) throw new Rejected(ERROR_FILTER_VALUE);
                Cell normalized = readCell(rows, Types.VARCHAR, 1, CELL_MAX);
                if (normalized.kind == 4) throw new Rejected(ERROR_GRID_ROW_SIZE);
                rejectWarnings(statement, rows);
                return normalized.value;
            }
        } catch (SQLException ex) {
            if (ex.getErrorCode() == 3140 || ex.getErrorCode() == 3141) throw new Rejected(ERROR_FILTER_VALUE);
            throw ex;
        }
    }

    private void verifyShape(Edit edit) throws SQLException, Rejected {
        final Shape current;
        try { current = shape(edit.shape.object); }
        catch (Rejected ex) { throw new Rejected(ERROR_EDIT_CONFLICT); }
        if (!edit.shape.equals(current)) throw new Rejected(ERROR_EDIT_CONFLICT);
    }

    private long applyEdit(Edit edit) throws SQLException, Rejected, IOException {
        // Only a pristine, idle browse session can enter here. Never commit or toggle
        // auto-commit on an unrelated JDBC or raw-SQL transaction.
        int keyPosition = edit.shape.key.indexOf(edit.column);
        int restoreIsolation = beginCellTransaction(keyPosition >= 0);
        boolean committed = false;
        try {
            verifyEditRow(edit, edit.keys, true, false); // Holds the row and relation locks until commit/rollback.
            verifyShape(edit); // Recheck identity, full PK, columns and InnoDB under the relation lock.
            List<Object> resultKeys = edit.keys;
            if (keyPosition >= 0) {
                resultKeys = new ArrayList<>(edit.keys);
                resultKeys.set(keyPosition, edit.expected);
                verifyKeyDestination(edit, resultKeys);
            }
            long affected;
            try (var statement = prepared(edit.sql)) {
                bind(statement, 1, edit.value);
                bindKeys(statement, 2, edit.keys);
                affected = statement.executeLargeUpdate();
                if (affected != 1 || statement.getWarnings() != null) throw new Rejected(ERROR_EDIT_CONFLICT);
            }
            // In permissive SQL modes, reject silent coercion or substitution rather than
            // committing a different value from the requested correction.
            flushDeferredConstraints();
            verifyEditRow(edit, resultKeys, false, true);
            connection.commit();
            committed = true;
            return affected;
        } finally {
            endCellTransaction(committed, restoreIsolation);
        }
    }

    private void verifyKeyDestination(Edit edit, List<Object> resultKeys) throws SQLException, Rejected {
        var columns = new StringJoiner(", ");
        for (int key : edit.shape.key) columns.add(edit.shape.projection(key));
        String sql = "SELECT " + columns + " FROM " + editSource(edit.shape) + " WHERE " + edit.where + " LIMIT 2 FOR UPDATE";
        try (var statement = prepared(sql)) {
            bindKeys(statement, 1, resultKeys);
            try (var result = statement.executeQuery()) {
                if (result.next()) {
                    var metadata = result.getMetaData();
                    int i = 1;
                    for (int key : edit.shape.key) {
                        Cell current = readCell(result, metadata.getColumnType(i), i++, 4 * TEXT_MAX);
                        if (!current.equals(edit.row.get(key))) throw new Rejected(ERROR_EDIT_DUPLICATE);
                    }
                    if (result.next()) throw new Rejected(ERROR_EDIT_DUPLICATE);
                }
                rejectWarnings(statement, result);
            }
        }
    }

    private void discardEditConnection(SQLException failure) {
        editsDisabled = true;
        try { connection.close(); } catch (SQLException close) { failure.addSuppressed(close); }
        connection = null;
    }

    private void bindKeys(PreparedStatement statement, int parameter, List<Object> keys) throws SQLException {
        for (Object key : keys) bind(statement, parameter++, key);
    }

    private void verifyEditRow(Edit edit, List<Object> locator, boolean lock, boolean checkReplacement) throws SQLException, Rejected, IOException {
        Shape shape = edit.shape;
        var projection = new StringJoiner(", ");
        for (int key : shape.key) projection.add(shape.projection(key));
        projection.add(shape.projection(edit.column));
        String sql = "SELECT " + projection + " FROM " + editSource(shape) + " WHERE " + edit.where + " LIMIT 2"
                + (lock ? " FOR UPDATE" : "");
        try (var statement = prepared(sql)) {
            bindKeys(statement, 1, locator);
            try (var result = statement.executeQuery()) {
                if (!result.next()) throw new Rejected(ERROR_EDIT_CONFLICT);
                var metadata = result.getMetaData();
                int i = 1;
                for (int key : shape.key) {
                    if (checkReplacement && key == edit.column) { i++; continue; } // Checked in the target projection below.
                    Cell current = readCell(result, metadata.getColumnType(i), i++, 4 * TEXT_MAX);
                    if (!current.equals(edit.row.get(key))) throw new Rejected(ERROR_EDIT_CONFLICT);
                }
                Cell current = readCell(result, metadata.getColumnType(i), i, CELL_MAX);
                if (current.kind == 4 || result.next()) throw new Rejected(ERROR_EDIT_CONFLICT);
                rejectWarnings(statement, result);
                if (!checkReplacement) {
                    if (!current.equals(edit.row.get(edit.column))) throw new Rejected(ERROR_EDIT_CONFLICT);
                } else {
                    Object stored;
                    try { stored = current.kind == 2 ? null : value(shape.columns.get(edit.column), current.value); }
                    catch (Rejected ex) { throw new Rejected(ERROR_EDIT_CONFLICT); }
                    if (!sameValue(edit.expected, stored)) throw new Rejected(ERROR_EDIT_CONFLICT);
                }
            }
        }
    }

    private static boolean sameValue(Object expected, Object stored) {
        if (expected instanceof BigDecimal a && stored instanceof BigDecimal b) return a.compareTo(b) == 0;
        if (expected instanceof OffsetDateTime a && stored instanceof OffsetDateTime b) return a.isEqual(b);
        return Objects.equals(expected, stored);
    }

    private String preview(ObjectRef object) throws SQLException, Rejected {
        return "SELECT * FROM " + qualifiedName(object) + " LIMIT 101";
    }

    private String identifierQuote() throws SQLException, Rejected {
        String quote = connection.getMetaData().getIdentifierQuoteString().strip();
        if (!Set.of("\"", "`").contains(quote)) throw new Rejected(ERROR_QUERY);
        return quote;
    }

    private String qualifiedName(ObjectRef object) throws SQLException, Rejected {
        return qualifiedName(object, identifierQuote());
    }

    private String qualifiedName(ObjectRef object, String quote) {
        String qualifier = switch (engine) {
            case SQLITE -> "main";
            case MYSQL, MARIADB -> object.catalog;
            default -> object.schema;
        };
        return (qualifier == null ? "" : quote(qualifier, quote) + ".") + quote(object.name, quote);
    }

    private static String quote(String value, String quote) { return quote + value.replace(quote, quote + quote) + quote; }

    private void streamRows(Statement statement) throws SQLException {
        // Connector/J otherwise buffers every row of a page, even once the byte budget has been reached.
        if (engine == Engine.MYSQL) statement.setFetchSize(Integer.MIN_VALUE);
    }

    private QueryResult execute(String sql, boolean preview) throws SQLException, Rejected, IOException {
        if (sql.isBlank()) throw new Rejected(ERROR_INVALID);
        boolean sqlite = engine == Engine.SQLITE;
        if (sqlite && !sql.stripLeading().matches("(?is)(SELECT|WITH)\\b.*")) throw new Rejected(ERROR_READ_ONLY);
        int limit = preview ? 100 : ROW_MAX;
        try (var statement = connection.createStatement()) {
            statement.setMaxRows(limit + 1);
            statement.setQueryTimeout(15);
            if (preview) streamRows(statement);
            if (sqlite) try (var result = statement.executeQuery(sql)) { return records(result, limit); }
            if (!statement.execute(sql)) return new QueryResult(List.of(), List.of(), false, statement.getLargeUpdateCount());
            try (var result = statement.getResultSet()) { return records(result, limit); }
        }
    }

    private QueryResult records(ResultSet set, int limit) throws SQLException, IOException, Rejected {
        return records(set, limit, 0, null, null);
    }

    private QueryResult records(ResultSet set, int limit, int reserved, List<BitSet> completeCells, List<String> deleteTokens)
            throws SQLException, IOException, Rejected {
        var metadata = set.getMetaData();
        int hidden = deleteTokens == null ? 0 : 1;
        int count = metadata.getColumnCount() - hidden;
        if (count > COL_MAX) throw new Rejected(ERROR_RANGE);
        var columns = new ArrayList<String>();
        var rows = new ArrayList<List<Cell>>();
        boolean more = false;
        int budget = GRID_REPLY_MAX - 32 - reserved;
        for (int i = 1; i <= count; i++) {
            String name = metadata.getColumnLabel(i + hidden);
            if (name == null) name = "";
            columns.add(name);
            budget -= 4 + utf8Length(name);
            if (budget < 0) throw new Rejected(ERROR_GRID_ROW_SIZE);
        }
        while (set.next()) {
            if (rows.size() == limit) { more = true; break; }
            var row = new ArrayList<Cell>(count);
            String token = deleteTokens == null ? null : set.getString(1);
            BitSet complete = completeCells == null ? null : new BitSet(count);
            for (int i = 1; i <= count; i++) {
                // SQLite's types are per value; re-read metadata on the active row rather than assuming the first row's type.
                Cell field = readCell(set, metadata.getColumnType(i + hidden), i + hidden, CELL_MAX);
                if (complete != null && field.kind != 4) complete.set(i - 1);
                budget -= 5 + utf8Length(field.value);
                if (budget < 0) {
                    // Cut only between rows. A first row that cannot fit must not become an empty, unpageable result.
                    if (rows.isEmpty()) throw new Rejected(ERROR_GRID_ROW_SIZE);
                    more = true;
                    break;
                }
                row.add(field);
            }
            if (more) break;
            if (completeCells != null) completeCells.add(complete);
            if (deleteTokens != null) deleteTokens.add(token);
            rows.add(row);
        }
        return new QueryResult(columns, rows, more, -1);
    }

    private Cell readCell(ResultSet set, int type, int index, int limit) throws SQLException {
        try {
            return switch (type) {
                case Types.BLOB, Types.BINARY, Types.VARBINARY, Types.LONGVARBINARY -> {
                    try (var stream = set.getBinaryStream(index)) {
                        if (stream == null) yield cell(2, "");
                        byte[] bytes = stream.readNBytes(limit / 2 + 1);
                        yield bytes.length > limit / 2 ? OVERSIZED_CELL : cell(3, HexFormat.of().formatHex(bytes));
                    }
                }
                case Types.TINYINT, Types.SMALLINT, Types.INTEGER, Types.BIGINT, Types.NUMERIC,
                     Types.DECIMAL, Types.FLOAT, Types.REAL, Types.DOUBLE -> boundedCell(1, set.getString(index), limit);
                // Connector/J implements getCharacterStream via byte conversion, which these types may reject.
                case Types.BOOLEAN, Types.DATE, Types.TIME, Types.TIME_WITH_TIMEZONE,
                     Types.TIMESTAMP, Types.TIMESTAMP_WITH_TIMEZONE -> boundedCell(0, set.getString(index), limit);
                case Types.BIT -> {
                    String value = set.getString(index);
                    // Connector/J renders the top half of BIT(64) as a signed long. Do not change signed TINYINT(1).
                    if (engine == Engine.MYSQL && value != null && value.startsWith("-") && set.getMetaData().getPrecision(index) == Long.SIZE) {
                        value = Long.toUnsignedString(Long.parseLong(value));
                    }
                    yield boundedCell(0, value, limit);
                }
                default -> {
                    try (Reader reader = set.getCharacterStream(index)) {
                        if (reader == null) yield cell(2, "");
                        var text = new StringBuilder();
                        char[] chars = new char[1024];
                        while (text.length() <= limit) {
                            int count = reader.read(chars, 0, Math.min(chars.length, limit + 1 - text.length()));
                            if (count < 0) break;
                            if (count == 0) throw new IOException("JDBC reader made no progress");
                            text.append(chars, 0, count);
                        }
                        yield text.length() > limit ? OVERSIZED_CELL : boundedCell(0, text.toString(), limit);
                    } catch (SQLDataException | SQLFeatureNotSupportedException ex) {
                        yield boundedCell(0, set.getString(index), limit);
                    }
                }
            };
        } catch (IOException ex) {
            throw new SQLException("Unable to read the complete JDBC value", "58030", ex);
        }
    }

    private static Cell boundedCell(int kind, String value, int limit) throws SQLException {
        return value != null && (value.length() > limit || utf8Length(value) > limit) ? OVERSIZED_CELL : cell(kind, value);
    }

    private static int utf8Length(String value) throws SQLException {
        int bytes = 0;
        for (int i = 0; i < value.length(); i++) {
            char c = value.charAt(i);
            if (c < 0x80) bytes++;
            else if (c < 0x800) bytes += 2;
            else if (!Character.isSurrogate(c)) bytes += 3;
            else if (Character.isHighSurrogate(c) && i + 1 < value.length() && Character.isLowSurrogate(value.charAt(++i))) bytes += 4;
            else throw new SQLException("Invalid Unicode in JDBC result", "22021");
        }
        return bytes;
    }

    private static Cell cell(int kind, String value) { return value == null ? new Cell(2, "") : new Cell(kind, value); }

    private static void writeResult(DataOutputStream out, QueryResult result) throws IOException {
        out.writeBoolean(result.more); out.writeLong(result.updates);
        out.writeInt(result.columns.size());
        for (String column : result.columns) text(out, column);
        out.writeInt(result.rows.size());
        for (var row : result.rows) for (var cell : row) { out.writeByte(cell.kind); text(out, cell.value); }
    }

    private static ByteArrayOutputStream reply(int id, int code) throws IOException {
        var bytes = new ByteArrayOutputStream();
        var data = new DataOutputStream(bytes);
        data.writeByte(VERSION); data.writeInt(id); data.writeByte(code);
        return bytes;
    }

    private static String text(DataInputStream in, int limit) throws IOException, Rejected { return text(in, limit, false); }

    private static String text(DataInputStream in, int limit, boolean allowNUL) throws IOException, Rejected {
        int size = in.readInt();
        if (size < 0 || size > limit) throw new Rejected(ERROR_INVALID);
        byte[] bytes = in.readNBytes(size);
        if (bytes.length != size) throw new Rejected(ERROR_INVALID);
        String value = new String(bytes, StandardCharsets.UTF_8);
        if ((!allowNUL && value.indexOf(0) >= 0) || !Arrays.equals(bytes, value.getBytes(StandardCharsets.UTF_8))) {
            throw new Rejected(ERROR_INVALID);
        }
        return value;
    }

    private static int encodedSize(String value) { return 4 + (value == null ? 0 : value.getBytes(StandardCharsets.UTF_8).length); }

    private static void text(DataOutputStream out, String value) throws IOException {
        byte[] bytes = value == null ? new byte[0] : value.getBytes(StandardCharsets.UTF_8);
        out.writeInt(bytes.length);
        out.write(bytes);
    }

    private static void requireEnd(DataInputStream in) throws IOException, Rejected {
        if (in.read() != -1) throw new Rejected(ERROR_INVALID);
    }
}
