package fastshell.jdbc;

import java.io.DataOutputStream;
import java.io.IOException;
import java.nio.charset.StandardCharsets;
import java.sql.ResultSet;
import java.sql.SQLException;
import java.util.*;

import fastshell.jdbc.CatalogDialect.DdlBuffer;
import fastshell.jdbc.Rows.Cell;
import fastshell.jdbc.Rows.QueryResult;
import fastshell.jdbc.TableShape.ObjectRef;

import static fastshell.jdbc.Protocol.*;
import static fastshell.jdbc.Rows.cell;
import static fastshell.jdbc.Rows.writeResult;

/** Tracks browsable object handles and serves the metadata commands. */
final class Catalog {
    private static final Set<String> TYPES = Set.of("TABLE", "BASE TABLE", "PARTITIONED TABLE", "VIEW",
            "MATERIALIZED VIEW", "FOREIGN TABLE");

    private final Session session;
    private final CatalogDialect dialect;
    // JDBC metadata does not offer a portable seek key or cursor. Capture one bounded result,
    // close its JDBC resources, then page the captured rows without querying a changing catalog.
    private static final int LIST_MAX = 16_000, LIST_BYTES = 8 * 1024 * 1024;
    private static final int PAGE_HEADER = HEADER_SIZE + 1 + Long.BYTES + Integer.BYTES;
    private final RetainedMemory memory;
    private Listing<String> databases = new Listing<>();
    private Listing<Relation> objects = new Listing<>();
    private long firstHandle, nextHandle, lastCursor;
    private boolean objectComments;

    private record Relation(ObjectRef object, String comment) {}
    private record Sized<T>(T item, int bytes) {}

    private static final class Listing<T> {
        final List<Sized<T>> rows = new ArrayList<>();
        boolean limited;
        int bytes, emitted;
        long next;

        // Charge both character storage and the per-row records, strings and collection entries.
        long retainedBytes() { return 2L * bytes + 240L * rows.size(); }

        boolean add(T item, int size) throws Rejected {
            if (size > REPLY_MAX - PAGE_HEADER) throw new Rejected(ERROR_RANGE);
            if (rows.size() == LIST_MAX || size > LIST_BYTES - bytes) {
                limited = true;
                return false;
            }
            rows.add(new Sized<>(item, size));
            bytes += size;
            return true;
        }
    }

    @FunctionalInterface
    private interface WriteRow<T> {
        void write(T item, int index) throws IOException;
    }

    Catalog(Session session, RetainedMemory memory) {
        this.session = session;
        this.memory = memory;
        dialect = CatalogDialect.forEngine(session.engine);
    }

    void clear() {
        memory.release(databases.retainedBytes() + objects.retainedBytes());
        databases = new Listing<>();
        objects = new Listing<>();
    }

    String qualifiedName(ObjectRef object) throws SQLException, Rejected {
        return dialect.qualifiedName(session, object);
    }

    private String catalog() throws SQLException {
        return switch (session.engine) {
            case SQLITE, ORACLE, DM, CLICKHOUSE -> null;
            default -> session.connection().getCatalog();
        };
    }

    void writeDatabases(DataOutputStream out, long cursor, boolean paging) throws SQLException, IOException, Rejected {
        if (cursor == 0) {
            var listing = readDatabases();
            memory.replace(databases.retainedBytes(), listing.retainedBytes());
            databases = listing;
        }
        writePage(out, databases, cursor, paging, (name, index) -> text(out, name));
    }

    private Listing<String> readDatabases() throws SQLException, Rejected {
        if (session.engine != Engine.POSTGRES) {
            try (var catalogs = session.connection().getMetaData().getCatalogs()) { return readCatalogs(catalogs); }
        }
        try (var statement = session.connection().createStatement()) {
            statement.setQueryTimeout(15);
            statement.setMaxRows(LIST_MAX + 1);
            try (var catalogs = statement.executeQuery("""
                    SELECT datname FROM pg_catalog.pg_database
                    WHERE NOT datistemplate AND datallowconn
                      AND pg_catalog.has_database_privilege(oid, 'CONNECT')
                    ORDER BY datname
                    """)) { return readCatalogs(catalogs); }
        }
    }

    private static Listing<String> readCatalogs(ResultSet catalogs) throws SQLException, Rejected {
        var listing = new Listing<String>();
        var seen = new HashSet<String>();
        while (catalogs.next()) {
            String name = catalogs.getString(1);
            if (name == null || name.isEmpty() || !seen.add(name)) continue;
            if (!listing.add(name, encodedSize(name))) break;
        }
        return listing;
    }

    void writeObjects(DataOutputStream out, boolean includeComments, long cursor, boolean paging)
            throws SQLException, IOException, Rejected {
        if (cursor == 0) {
            var listing = readObjects(includeComments);
            if (nextHandle + listing.rows.size() > (long) Integer.MAX_VALUE + 1) throw new Rejected(ERROR_RANGE);
            memory.replace(objects.retainedBytes(), listing.retainedBytes());
            firstHandle = nextHandle;
            nextHandle += listing.rows.size();
            objects = listing;
            objectComments = includeComments;
        } else if (includeComments != objectComments) {
            throw new Rejected(ERROR_INVALID);
        }
        writePage(out, objects, cursor, paging, (relation, index) -> {
            var object = relation.object();
            out.writeInt((int) (firstHandle + index));
            text(out, object.catalog()); text(out, object.schema()); text(out, object.name()); text(out, object.type());
            if (includeComments) text(out, relation.comment());
        });
    }

    private Listing<Relation> readObjects(boolean includeComments) throws SQLException, Rejected {
        if (session.engine == Engine.CLICKHOUSE) {
            try (var statement = session.prepared("""
                    SELECT database AS TABLE_CAT, '' AS TABLE_SCHEM, name AS TABLE_NAME,
                           multiIf(engine = 'MaterializedView', 'MATERIALIZED VIEW', endsWith(engine, 'View'), 'VIEW', 'TABLE') AS TABLE_TYPE,
                           comment AS REMARKS
                    FROM system.tables WHERE database = ? ORDER BY name LIMIT %d
                    """.formatted(LIST_MAX + 1))) {
                statement.setString(1, session.database());
                try (var tables = statement.executeQuery()) { return readObjects(includeComments, tables, null); }
            }
        }
        var metadata = session.connection().getMetaData();
        String schema = switch (session.engine) {
            case ORACLE -> session.connection().getSchema();
            case DM -> session.database();
            default -> null;
        };
        if (session.engine == Engine.ORACLE && (schema == null || schema.isEmpty())) throw new SQLException("No current Oracle schema");
        String schemaPattern = schema == null ? null : pattern(schema, metadata.getSearchStringEscape());
        try (var tables = metadata.getTables(catalog(), schemaPattern, "%", TYPES.toArray(String[]::new))) {
            return readObjects(includeComments, tables, schema);
        }
    }

    private Listing<Relation> readObjects(boolean includeComments, ResultSet tables, String schema)
            throws SQLException, Rejected {
        var listing = new Listing<Relation>();
        var seen = new HashSet<ObjectRef>();
        while (tables.next()) {
            var object = new ObjectRef(tables.getString("TABLE_CAT"), tables.getString("TABLE_SCHEM"),
                    tables.getString("TABLE_NAME"), tables.getString("TABLE_TYPE"));
            if (schema != null && !schema.equals(object.schema())) continue;
            if (object.name() == null || object.type() == null || !TYPES.contains(object.type()) ||
                    dialect.systemObject(object) || !seen.add(object)) continue;
            String comment = includeComments ? singleLineComment(tables.getString("REMARKS")) : "";
            int size = 4 + encodedSize(object.catalog()) + encodedSize(object.schema()) + encodedSize(object.name()) + encodedSize(object.type());
            if (includeComments) size += encodedSize(comment);
            if (!listing.add(new Relation(object, comment), size)) break;
        }
        return listing;
    }

    private <T> void writePage(DataOutputStream out, Listing<T> listing, long cursor, boolean paging, WriteRow<T> row)
            throws IOException, Rejected {
        if (cursor != 0 && cursor != listing.next) throw new Rejected(ERROR_INVALID);
        int start = listing.emitted, end = start, bytes = PAGE_HEADER;
        while (end < listing.rows.size() && end - start < OBJECT_MAX) {
            bytes += listing.rows.get(end).bytes();
            if (bytes > REPLY_MAX) break;
            end++;
        }
        boolean more = end < listing.rows.size();
        if (paging && more && lastCursor == Long.MAX_VALUE) throw new Rejected(ERROR_RANGE);
        listing.next = paging && more ? ++lastCursor : 0;
        // The legacy request has no cursor; report all unreturned results as truncated.
        out.writeBoolean(paging ? !more && listing.limited : more || listing.limited);
        if (paging) out.writeLong(listing.next);
        out.writeInt(end - start);
        for (int i = start; i < end; i++) row.write(listing.rows.get(i).item(), i);
        listing.emitted = end;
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

    ObjectRef object(int handle) throws Rejected {
        long index = handle - firstHandle;
        if (index < 0 || index >= objects.emitted) throw new Rejected(ERROR_INVALID);
        return objects.rows.get((int) index).item().object();
    }

    private static String pattern(String name, String escape) {
        return name == null || escape == null || escape.isEmpty() ? name :
                name.replace(escape, escape + escape).replace("%", escape + "%").replace("_", escape + "_");
    }

    void writeColumns(DataOutputStream out, ObjectRef object) throws SQLException, IOException, Rejected {
        if (session.engine == Engine.CLICKHOUSE) {
            try (var statement = session.prepared("""
                    SELECT database AS TABLE_CAT, '' AS TABLE_SCHEM, table AS TABLE_NAME, name AS COLUMN_NAME,
                           type AS TYPE_NAME,
                           if(startsWith(type, 'Nullable(') OR startsWith(type, 'LowCardinality(Nullable('), 'YES', 'NO') AS IS_NULLABLE,
                           position AS ORDINAL_POSITION, comment AS REMARKS
                    FROM system.columns WHERE database = ? AND table = ? ORDER BY position LIMIT 501
                    """)) {
                statement.setString(1, object.catalog());
                statement.setString(2, object.name());
                try (var columns = statement.executeQuery()) { writeColumns(out, object, columns); }
            }
            return;
        }
        var metadata = session.connection().getMetaData();
        String escape = metadata.getSearchStringEscape();
        try (var columns = metadata.getColumns(object.catalog(), pattern(object.schema(), escape), pattern(object.name(), escape), "%")) {
            writeColumns(out, object, columns);
        }
    }

    static boolean sameObject(ResultSet metadata, ObjectRef object) throws SQLException {
        return object.name().equals(metadata.getString("TABLE_NAME")) &&
                Objects.equals(object.schema(), metadata.getString("TABLE_SCHEM")) &&
                Objects.equals(object.catalog(), metadata.getString("TABLE_CAT"));
    }

    private void writeColumns(DataOutputStream out, ObjectRef object, ResultSet columns) throws SQLException, IOException {
        var rows = new ArrayList<List<Cell>>();
        boolean more = false;
        var headings = List.of("Name", "Type", "Nullable", "Position", "Comment");
        int bytes = 6 + 1 + 8 + 4 + 4 + headings.stream().mapToInt(Protocol::encodedSize).sum();
        while (columns.next()) {
            if (session.engine.importedDriver() ? !sameObject(columns, object) : !object.name().equals(columns.getString("TABLE_NAME"))) continue;
            if (rows.size() == ROW_MAX) { more = true; break; }
            String comment = columns.getString("REMARKS");
            var row = List.of(cell(0, columns.getString("COLUMN_NAME")), cell(0, columns.getString("TYPE_NAME")),
                    cell(0, columns.getString("IS_NULLABLE")), cell(1, columns.getString("ORDINAL_POSITION")),
                    encodedSize(comment) > VALUE_MAX + 4 ? new Cell(4, "") : cell(0, comment));
            for (var field : row) bytes += 1 + encodedSize(field.value());
            if (bytes > REPLY_MAX) { more = true; break; }
            rows.add(row);
        }
        writeResult(out, new QueryResult(headings, rows, more, -1));
    }

    void writeDDL(DataOutputStream out, ObjectRef object) throws SQLException, IOException, Rejected {
        var ddl = new DdlBuffer();
        dialect.readDdl(session, object, ddl);
        if (ddl.value.isEmpty()) throw new Rejected(ERROR_QUERY);
        byte[] bytes = ddl.value.toString().getBytes(StandardCharsets.UTF_8);
        int length = Math.min(bytes.length, DDL_MAX);
        if (length < bytes.length) {
            // If the first omitted byte is a continuation, omit the whole code point.
            while ((bytes[length] & 0xc0) == 0x80) length--;
        }
        out.writeBoolean(session.engine == Engine.POSTGRES);
        out.writeBoolean(length < bytes.length);
        out.writeInt(length);
        out.write(bytes, 0, length);
    }

    TableShape shape(ObjectRef object) throws SQLException, Rejected {
        String quote = CatalogDialect.identifierQuote(session);
        String qualified = dialect.qualifiedName(object, quote);
        var details = dialect.inspect(session, object, qualified);
        var columns = details.columns();
        if (columns.isEmpty()) throw new Rejected(ERROR_QUERY);
        var byName = new HashMap<String, Integer>();
        for (int i = 0; i < columns.size(); i++) byName.put(columns.get(i).name(), i);
        var key = new ArrayList<Integer>();
        for (var entry : details.keyNames().entrySet()) {
            Integer index = byName.get(entry.getValue());
            if (index == null || entry.getKey() != key.size() + 1 || key.contains(index)) { key.clear(); break; }
            key.add(index);
        }
        boolean editCapable = details.editCapable() && !key.isEmpty() && key.stream().allMatch(i -> columns.get(i).usableKey());
        return new TableShape(object, qualified, quote, session.engine, details.identity(), List.copyOf(columns), List.copyOf(key),
                editCapable, details.mutationTable());
    }
}
