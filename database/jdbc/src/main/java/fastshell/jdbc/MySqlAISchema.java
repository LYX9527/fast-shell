package fastshell.jdbc;

import java.io.DataOutputStream;
import java.io.IOException;
import java.sql.SQLException;
import java.util.*;
import java.util.regex.Pattern;

import fastshell.jdbc.TableShape.ObjectRef;

import static fastshell.jdbc.Protocol.*;

/** Metadata for a session-local, ordinary MySQL table. This path never reads business rows. */
final class MySqlAISchema {
    private static final int COLUMN_CAP = 80, KEY_ROW_CAP = 128, KEY_CAP = 32, KEY_WIDTH = 6;
    private static final Set<String> TYPES = Set.of("TABLE", "BASE TABLE");
    private static final Set<String> SYSTEM = Set.of("information_schema", "performance_schema", "mysql", "sys");
    private static final Set<String> NUMERIC = Set.of("tinyint", "smallint", "mediumint", "int", "integer",
            "bigint", "decimal", "numeric", "float", "double", "real");
    // Only DATA_TYPE goes on the wire as the column type.
    private static final Pattern NATIVE_TYPE = Pattern.compile("[a-z][a-z0-9_]{0,31}");
    private static final String STATUS_TOKEN = "'[A-Za-z0-9][A-Za-z0-9_-]{0,31}'";
    private static final Pattern STATUS_ENUM = Pattern.compile("enum\\(" + STATUS_TOKEN + "(?:," + STATUS_TOKEN + "){0,15}\\)");

    private record Column(String name, String type, String comment, List<String> declaredStatusValues) {}
    private record Pair(String from, String to) {}
    private record Key(String target, TreeMap<Integer, Pair> pairs) {}

    private MySqlAISchema() {}

    static void write(Session session, ObjectRef table, DataOutputStream out) throws SQLException, IOException, Rejected {
        if (session.engine != Engine.MYSQL) throw new Rejected(ERROR_INVALID);
        String database = session.database();
        if (!identifier(database) || SYSTEM.contains(database.toLowerCase(Locale.ROOT)) ||
                !database.equals(session.connection().getCatalog()) || !database.equals(table.catalog()) ||
                (table.schema() != null && !table.schema().isEmpty()) || !TYPES.contains(table.type()) || !identifier(table.name())) {
            throw new Rejected(ERROR_INVALID);
        }
        var columns = new LinkedHashMap<String, Column>();
        // Connector/J's getCatalog() can be stale after a SQL USE; also verify the server's current database.
        // The longest accepted enum declaration is 565 bytes (16 quoted 32-byte tokens plus delimiters).
        try (var statement = session.prepared("""
                SELECT c.COLUMN_NAME, c.DATA_TYPE, c.EXTRA, c.COLUMN_COMMENT,
                       CASE WHEN c.DATA_TYPE = 'enum' AND OCTET_LENGTH(c.COLUMN_TYPE) <= 565
                                 AND (CAST(LOWER(c.COLUMN_NAME) AS BINARY) IN ('status', 'state')
                                      OR CAST(LOWER(RIGHT(c.COLUMN_NAME, 7)) AS BINARY) = '_status'
                                      OR CAST(LOWER(RIGHT(c.COLUMN_NAME, 6)) AS BINARY) = '_state')
                            THEN c.COLUMN_TYPE END
                FROM information_schema.COLUMNS c JOIN information_schema.TABLES t
                  ON c.TABLE_SCHEMA = t.TABLE_SCHEMA AND c.TABLE_NAME = t.TABLE_NAME
                 AND CAST(c.TABLE_SCHEMA AS BINARY) = CAST(t.TABLE_SCHEMA AS BINARY)
                 AND CAST(c.TABLE_NAME AS BINARY) = CAST(t.TABLE_NAME AS BINARY)
                WHERE c.TABLE_SCHEMA = ? AND c.TABLE_NAME = ?
                  AND CAST(c.TABLE_SCHEMA AS BINARY) = CAST(? AS BINARY)
                  AND CAST(c.TABLE_NAME AS BINARY) = CAST(? AS BINARY)
                  AND CAST(c.TABLE_SCHEMA AS BINARY) = CAST(DATABASE() AS BINARY)
                  AND t.TABLE_TYPE = 'BASE TABLE'
                ORDER BY c.ORDINAL_POSITION LIMIT 81
                """)) {
            for (int i : new int[] {1, 3}) statement.setString(i, database);
            for (int i : new int[] {2, 4}) statement.setString(i, table.name());
            try (var rows = statement.executeQuery()) {
                int count = 0;
                while (rows.next()) {
                    if (++count > COLUMN_CAP) throw new Rejected(ERROR_RANGE);
                    String name = rows.getString(1), type = rows.getString(2), extra = rows.getString(3);
                    if (!identifier(name) || extra == null || extra.contains("VIRTUAL GENERATED") ||
                            extra.contains("STORED GENERATED") || extra.contains("INVISIBLE")) continue;
                    if (type == null || !NATIVE_TYPE.matcher(type).matches()) throw new Rejected(ERROR_QUERY);
                    String comment = singleLineComment(rows.getString(4));
                    String suffix = name.substring(name.lastIndexOf('_') + 1).toLowerCase(Locale.ROOT);
                    var values = "enum".equals(type) && ("status".equals(suffix) || "state".equals(suffix))
                            ? declaredStatusValues(rows.getString(5)) : List.<String>of();
                    if (columns.put(name, new Column(name, type, comment, values)) != null) throw new Rejected(ERROR_RANGE);
                }
            }
        }
        if (columns.isEmpty()) throw new Rejected(ERROR_QUERY);

        var primary = new HashMap<String, Integer>();
        var foreign = new LinkedHashMap<String, Key>();
        var unusable = new HashSet<String>();
        try (var statement = session.prepared("""
                SELECT CONSTRAINT_NAME, COLUMN_NAME, ORDINAL_POSITION, REFERENCED_TABLE_NAME, REFERENCED_COLUMN_NAME
                FROM information_schema.KEY_COLUMN_USAGE
                WHERE TABLE_SCHEMA = ? AND TABLE_NAME = ?
                  AND CAST(TABLE_SCHEMA AS BINARY) = CAST(? AS BINARY)
                  AND CAST(TABLE_NAME AS BINARY) = CAST(? AS BINARY)
                  AND CAST(TABLE_SCHEMA AS BINARY) = CAST(DATABASE() AS BINARY)
                  AND ((CONSTRAINT_NAME = 'PRIMARY' AND REFERENCED_TABLE_SCHEMA IS NULL)
                       OR (REFERENCED_TABLE_SCHEMA = ? AND CAST(REFERENCED_TABLE_SCHEMA AS BINARY) = CAST(? AS BINARY)))
                ORDER BY CONSTRAINT_NAME, ORDINAL_POSITION LIMIT 129
                """)) {
            for (int i : new int[] {1, 3, 5, 6}) statement.setString(i, database);
            for (int i : new int[] {2, 4}) statement.setString(i, table.name());
            try (var rows = statement.executeQuery()) {
                int count = 0;
                while (rows.next()) {
                    if (++count > KEY_ROW_CAP) throw new Rejected(ERROR_RANGE);
                    String constraint = rows.getString(1), from = rows.getString(2);
                    int position = rows.getInt(3);
                    String target = rows.getString(4), to = rows.getString(5);
                    if ("PRIMARY".equals(constraint) && target == null) {
                        if (!identifier(from) || position < 1 || position > COLUMN_CAP || primary.put(from, position) != null) {
                            throw new Rejected(ERROR_RANGE);
                        }
                        continue;
                    }
                    if (!identifier(constraint)) continue;
                    if (!columns.containsKey(from) || !identifier(target) || !identifier(to) || position < 1 || position > KEY_WIDTH ||
                            table.name().equals(target)) {
                        unusable.add(constraint);
                        continue;
                    }
                    var key = foreign.computeIfAbsent(constraint, ignored -> new Key(target, new TreeMap<>()));
                    if (!key.target().equals(target) || key.pairs().put(position, new Pair(from, to)) != null) unusable.add(constraint);
                }
            }
        }
        foreign.entrySet().removeIf(entry -> unusable.contains(entry.getKey()) || entry.getValue().pairs().isEmpty() ||
                entry.getValue().pairs().lastKey() != entry.getValue().pairs().size());
        if (foreign.size() > KEY_CAP) throw new Rejected(ERROR_RANGE);
        out.writeInt(columns.size());
        for (var column : columns.values()) {
            text(out, column.name());
            out.writeBoolean(NUMERIC.contains(column.type()));
            out.writeInt(primary.getOrDefault(column.name(), 0));
            text(out, column.type());
            text(out, column.comment());
            out.writeInt(column.declaredStatusValues().size());
            for (var value : column.declaredStatusValues()) text(out, value);
        }
        // The full key can include columns intentionally omitted above (e.g. INVISIBLE).
        out.writeInt(primary.size());
        out.writeInt(foreign.size());
        for (var key : foreign.values()) {
            text(out, key.target());
            out.writeInt(key.pairs().size());
            for (var pair : key.pairs().values()) { text(out, pair.from()); text(out, pair.to()); }
        }
    }

    private static List<String> declaredStatusValues(String declaration) {
        // Accept only the complete canonical form for plain tokens. Doubled quotes, backslash
        // escapes, commas inside literals, and any other unsupported syntax discard the entire list.
        if (declaration == null || declaration.length() > 565 || !STATUS_ENUM.matcher(declaration).matches()) return List.of();
        var values = List.of(declaration.substring("enum('".length(), declaration.length() - "')".length()).split("','"));
        return new HashSet<>(values).size() == values.size() ? values : List.of();
    }

    private static String singleLineComment(String value) {
        if (value == null) return "";
        var comment = new StringBuilder();
        boolean space = false;
        int bytes = 0;
        for (int offset = 0; offset < value.length(); ) {
            int c = value.codePointAt(offset);
            offset += Character.charCount(c);
            int category = Character.getType(c);
            if (Character.isWhitespace(c) || Character.isSpaceChar(c) || Character.isISOControl(c) ||
                    category == Character.FORMAT || category == Character.SURROGATE) {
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

    private static boolean identifier(String name) {
        return name != null && !name.isBlank() && encodedSize(name) <= 132 && name.codePoints().noneMatch(cp ->
                Character.isISOControl(cp) || Character.getType(cp) == Character.FORMAT ||
                Character.getType(cp) == Character.LINE_SEPARATOR || Character.getType(cp) == Character.PARAGRAPH_SEPARATOR || cp == '\\');
    }
}
