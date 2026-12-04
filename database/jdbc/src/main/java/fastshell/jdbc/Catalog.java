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
    private List<ObjectRef> objects = List.of();

    Catalog(Session session) {
        this.session = session;
        dialect = CatalogDialect.forEngine(session.engine);
    }

    String qualifiedName(ObjectRef object) throws SQLException, Rejected {
        return dialect.qualifiedName(session, object);
    }

    private String catalog() throws SQLException {
        return session.engine == Engine.SQLITE ? null : session.connection().getCatalog();
    }

    void writeDatabases(DataOutputStream out) throws SQLException, IOException {
        if (session.engine != Engine.POSTGRES) {
            try (var catalogs = session.connection().getMetaData().getCatalogs()) { writeCatalogs(out, catalogs); }
            return;
        }
        try (var statement = session.connection().createStatement()) {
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

    void writeObjects(DataOutputStream out, boolean includeComments) throws SQLException, IOException {
        var metadata = session.connection().getMetaData();
        var next = new ArrayList<ObjectRef>();
        var comments = new ArrayList<String>();
        boolean more = false;
        int bytes = 0;
        try (var tables = metadata.getTables(catalog(), null, "%", TYPES.toArray(String[]::new))) {
            while (tables.next()) {
                var object = new ObjectRef(tables.getString("TABLE_CAT"), tables.getString("TABLE_SCHEM"),
                        tables.getString("TABLE_NAME"), tables.getString("TABLE_TYPE"));
                if (object.name() == null || object.type() == null || !TYPES.contains(object.type()) || dialect.systemObject(object)) continue;
                if (next.size() == OBJECT_MAX) { more = true; break; }
                String comment = includeComments ? singleLineComment(tables.getString("REMARKS")) : "";
                bytes += encodedSize(object.catalog()) + encodedSize(object.schema()) + encodedSize(object.name()) + encodedSize(object.type()) + 4;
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
            text(out, object.catalog()); text(out, object.schema()); text(out, object.name()); text(out, object.type());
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

    ObjectRef object(int handle) throws Rejected {
        if (handle < 0 || handle >= objects.size()) throw new Rejected(ERROR_INVALID);
        return objects.get(handle);
    }

    private static String pattern(String name, String escape) {
        return name == null || escape == null || escape.isEmpty() ? name :
                name.replace(escape, escape + escape).replace("%", escape + "%").replace("_", escape + "_");
    }

    void writeColumns(DataOutputStream out, ObjectRef object) throws SQLException, IOException, Rejected {
        var rows = new ArrayList<List<Cell>>();
        boolean more = false;
        var metadata = session.connection().getMetaData();
        String escape = metadata.getSearchStringEscape();
        var headings = List.of("Name", "Type", "Nullable", "Position", "Comment");
        int bytes = 6 + 1 + 8 + 4 + 4 + headings.stream().mapToInt(Protocol::encodedSize).sum();
        try (var columns = metadata.getColumns(object.catalog(), pattern(object.schema(), escape), pattern(object.name(), escape), "%")) {
            while (columns.next()) {
                if (!object.name().equals(columns.getString("TABLE_NAME"))) continue;
                if (rows.size() == ROW_MAX) { more = true; break; }
                String comment = columns.getString("REMARKS");
                var row = List.of(cell(0, columns.getString("COLUMN_NAME")), cell(0, columns.getString("TYPE_NAME")),
                        cell(0, columns.getString("IS_NULLABLE")), cell(1, columns.getString("ORDINAL_POSITION")),
                        encodedSize(comment) > VALUE_MAX + 4 ? new Cell(4, "") : cell(0, comment));
                for (var field : row) bytes += 1 + encodedSize(field.value());
                if (bytes > REPLY_MAX) { more = true; break; }
                rows.add(row);
            }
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
        return new TableShape(object, qualified, quote, details.identity(), List.copyOf(columns), List.copyOf(key),
                editCapable, details.mutationTable());
    }
}
