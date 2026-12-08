package fastshell.jdbc;

import java.io.*;
import java.sql.SQLException;
import java.sql.SQLTimeoutException;
import java.util.ArrayList;
import java.util.jar.Attributes;
import java.util.jar.JarFile;

import static fastshell.jdbc.Protocol.*;
import static fastshell.jdbc.Rows.writeResult;

/** Worker entry point and the ordered JDBC command handlers for one session lane. */
public final class Worker {
    final Session session;
    private final Catalog catalog;
    private final Grid grid;
    private final Mutations mutations;
    private int aiReads;
    private boolean executedSQL;

    Worker(Engine engine, RetainedMemory memory) {
        session = new Session(engine);
        catalog = new Catalog(session, memory);
        var snapshots = new Snapshots(memory);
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
        new WorkerBroker(engine, output).run(new DataInputStream(new BufferedInputStream(System.in)));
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

    void clearRetainedState() {
        mutations.clearBrowseState();
        catalog.clear();
    }

    ByteArrayOutputStream handle(int id, int sessionID, int request, byte[] payload) throws IOException {
        var in = new DataInputStream(new ByteArrayInputStream(payload));
        try {
            session.checkCancelled();
            if (request != CONNECT && !session.connected()) throw new Rejected(ERROR_INVALID);
            var bytes = reply(id, sessionID, 0);
            var body = new DataOutputStream(bytes);
            switch (request) {
                case CONNECT -> {
                    String host = text(in, 1024);
                    int port = in.readUnsignedShort();
                    String database = text(in, 4096), user = text(in, 512), password = text(in, 4096);
                    int tls = in.readUnsignedByte();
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
                case MYSQL_AI_DISCOVER -> {
                    int tableCount = bounded(in.readUnsignedByte(), 0, 12);
                    var tables = new ArrayList<TableShape.ObjectRef>();
                    for (int i = 0; i < tableCount; i++) tables.add(catalog.object(in.readInt()));
                    int termCount = bounded(in.readUnsignedByte(), 0, 8);
                    var terms = new ArrayList<String>();
                    for (int i = 0; i < termCount; i++) terms.add(text(in, 60));
                    requireEnd(in);
                    MySqlAISchema.discover(session, tables, terms, body);
                }
                case MYSQL_AI_SAMPLE -> {
                    // Never use a session after arbitrary SQL (which could create a shadowing TEMPORARY table).
                    if (session.engine != Engine.MYSQL || executedSQL || aiReads >= 24) throw new Rejected(ERROR_INVALID);
                    var table = catalog.object(in.readInt());
                    int rowLimit = bounded(in.readUnsignedShort(), 0, 4_096);
                    int count = bounded(in.readUnsignedByte(), 1, MySqlAISchema.COLUMN_CAP);
                    var columns = new ArrayList<String>(count);
                    for (int i = 0; i < count; i++) columns.add(text(in, 128));
                    requireEnd(in);
                    // Bound total work on the assistant channel, not the number of reads per table.
                    aiReads++;
                    MySqlAISchema.sample(session, table, columns, rowLimit, body);
                }
                case PREVIEW -> { int handle = in.readInt(); requireEnd(in); writeResult(body, grid.preview(catalog.object(handle))); }
                case EXECUTE -> {
                    String sql = text(in, 64 * 1024);
                    requireEnd(in);
                    executedSQL = true;
                    mutations.clearBrowseState();
                    session.disableEdits();
                    writeResult(body, grid.execute(sql, false));
                }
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
            if (bytes.size() > (isGridReply(request) ? GRID_REPLY_MAX : REPLY_MAX)) throw new Rejected(ERROR_RANGE);
            return bytes;
        } catch (Rejected ex) {
            return reply(id, sessionID, ex.code);
        } catch (EOFException ex) {
            return reply(id, sessionID, ERROR_INVALID);
        } catch (SQLTimeoutException ex) {
            return reply(id, sessionID, ERROR_TIMEOUT);
        } catch (SQLException ex) {
            var bytes = reply(id, sessionID, request == CONNECT ? ERROR_CONNECT : ERROR_QUERY);
            // Never use SQLException#getMessage(): it can include the password, endpoint or complete SQL.
            String state = ex.getSQLState();
            if (state == null || !state.matches("[0-9A-Z]{5}")) state = "";
            var body = new DataOutputStream(bytes);
            text(body, state);
            body.writeInt(ex.getErrorCode());
            return bytes;
        } catch (LinkageError ex) {
            return reply(id, sessionID, ERROR_DRIVER);
        }
    }
}
