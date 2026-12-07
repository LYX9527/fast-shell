package fastshell.jdbc;

import java.io.*;
import java.sql.SQLException;
import java.sql.SQLTimeoutException;
import java.util.jar.Attributes;
import java.util.jar.JarFile;

import static fastshell.jdbc.Protocol.*;
import static fastshell.jdbc.Rows.writeResult;

/** One worker, one JDBC driver and one session. The versioned protocol uses only inherited pipes. */
public final class Worker {
    private final Session session;
    private final Catalog catalog;
    private final Grid grid;
    private final Mutations mutations;

    private Worker(Engine engine) {
        session = new Session(engine);
        catalog = new Catalog(session);
        var snapshots = new Snapshots();
        var values = new Values(engine);
        var rows = new Rows(engine);
        var rules = new MutationRules(session, values);
        grid = new Grid(session, catalog, snapshots, values, rows, rules);
        mutations = new Mutations(session, catalog, snapshots, values, rows, rules);
    }

    public static void main(String[] args) throws IOException {
        if (args.length == 3 && args[0].equals("--inspect-driver")) {
            System.exit(inspectDriver(args[1], args[2]) ? 0 : 1);
        }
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

    // The probe's JVM classpath contains only FastShellJDBC.jar. Inspect the selected archive without loading its classes.
    private static boolean inspectDriver(String name, String path) {
        try (var jar = new JarFile(path, false)) {
            var engine = Engine.valueOf(name);
            if (!engine.importedDriver() || jar.size() > 50_000) return false;
            var entry = jar.getJarEntry(engine.driverClass.replace('.', '/') + ".class");
            if (entry == null || entry.getSize() < 8) return false;
            try (var in = new DataInputStream(jar.getInputStream(entry))) {
                if (in.readInt() != 0xcafebabe) return false;
                in.readUnsignedShort(); // minor class-file version
                if (in.readUnsignedShort() > Runtime.version().feature() + 44) return false;
            }
            // Match the JDK's case-insensitive manifest fallback, and reject ambiguous archive layouts.
            java.util.jar.JarEntry manifest = null;
            var entries = jar.entries();
            while (entries.hasMoreElements()) {
                var candidate = entries.nextElement();
                if (!candidate.getName().equalsIgnoreCase(JarFile.MANIFEST_NAME)) continue;
                if (manifest != null) return false;
                manifest = candidate;
            }
            if (manifest == null) return true;
            if (manifest.getSize() < 0 || manifest.getSize() > 65_536) return false;
            // Oracle's standalone driver can list optional sibling jars. Only allow plain local basenames, and keep
            // the imported driver in a directory containing no other JARs. Never follow paths or URL dependencies.
            var manifestBytes = jar.getInputStream(manifest);
            try (manifestBytes) {
                var bytes = manifestBytes.readNBytes(65_537);
                if (bytes.length > 65_536) return false;
                var attributes = new java.util.jar.Manifest(new ByteArrayInputStream(bytes)).getMainAttributes();
                String classPath = attributes.getValue(Attributes.Name.CLASS_PATH);
                if (classPath != null) for (String component : classPath.strip().split("\\s+")) {
                    if (!component.isEmpty() && !component.matches("[A-Za-z0-9_][A-Za-z0-9_.-]*\\.jar")) return false;
                }
            }
            return true;
        } catch (IOException | RuntimeException ex) { return false; }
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
                    if (request != CONNECT && session.connection() == null) throw new Rejected(ERROR_INVALID);
                    bytes = reply(id, 0);
                    var body = new DataOutputStream(bytes);
                    switch (request) {
                        case CONNECT -> {
                            String host = text(in, 1024);
                            int port = in.readUnsignedShort();
                            String database = text(in, 4096), user = text(in, 512), password = text(in, 4096);
                            int tls = in.readUnsignedByte();
                            if (session.connection() != null) throw new Rejected(ERROR_INVALID);
                            session.connect(host, port, database, user, password, tls, in);
                        }
                        case OBJECTS, OBJECT_PAGE -> {
                            boolean paging = request == OBJECT_PAGE;
                            if (paging) bounded(in.available(), Long.BYTES, Long.BYTES);
                            long cursor = paging ? in.readLong() : 0;
                            boolean comments = paging || (in.available() > 0 && bool(in));
                            requireEnd(in);
                            catalog.writeObjects(body, comments, cursor, paging);
                            if (cursor == 0) mutations.clearBrowseState();
                        }
                        case COLUMNS, DDL -> {
                            bounded(in.available(), Integer.BYTES, Integer.BYTES + 1);
                            int handle = in.readInt();
                            boolean preserve = in.available() > 0 && bool(in);
                            requireEnd(in);
                            if (!preserve) mutations.clearBrowseState();
                            if (request == COLUMNS) catalog.writeColumns(body, catalog.object(handle));
                            else catalog.writeDDL(body, catalog.object(handle));
                        }
                        case MYSQL_AI_SCHEMA -> {
                            int handle = in.readInt();
                            requireEnd(in);
                            MySqlAISchema.write(session, catalog.object(handle), body);
                        }
                        case PREVIEW -> { int handle = in.readInt(); requireEnd(in); writeResult(body, grid.preview(catalog.object(handle))); }
                        case EXECUTE -> {
                            String sql = text(in, 64 * 1024);
                            requireEnd(in);
                            mutations.clearBrowseState();
                            session.disableEdits();
                            writeResult(body, grid.execute(sql, false));
                        }
                        case CLOSE -> requireEnd(in);
                        case DATABASES, DATABASE_PAGE -> {
                            boolean paging = request == DATABASE_PAGE;
                            if (paging) bounded(in.available(), Long.BYTES, Long.BYTES);
                            long cursor = paging ? in.readLong() : 0;
                            requireEnd(in);
                            catalog.writeDatabases(body, cursor, paging);
                            if (cursor == 0) mutations.clearBrowseState();
                        }
                        case TABLE_DATA -> { mutations.clearPlan(); grid.tableData(in, body); }
                        case PLAN_EDIT, APPLY_EDIT -> {
                            if (!session.engine.supportsGridWrites()) throw new Rejected(ERROR_EDIT_UNAVAILABLE);
                            mutations.clearPlan();
                            mutations.edit(in, body, request == APPLY_EDIT);
                        }
                        case PLAN_INSERT, APPLY_INSERT, PLAN_DELETE, APPLY_DELETE -> {
                            if (!session.engine.supportsGridWrites()) throw new Rejected(ERROR_MUTATION_UNAVAILABLE);
                            mutations.mutate(in, body, request);
                        }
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
            session.close();
        }
    }
}
