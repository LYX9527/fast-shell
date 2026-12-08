package fastshell.jdbc;

import java.io.DataOutputStream;
import java.io.IOException;
import java.math.BigDecimal;
import java.sql.SQLException;
import java.sql.Statement;
import java.util.*;
import java.util.regex.Pattern;

import fastshell.jdbc.TableShape.ObjectRef;

import static fastshell.jdbc.Protocol.*;

/** Bounded metadata and a separate fixed, read-only sampling lane for ordinary MySQL tables. */
final class MySqlAISchema {
    static final int COLUMN_CAP = 80;
    private static final int KEY_ROW_CAP = 128, KEY_CAP = 32, KEY_WIDTH = 6;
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

    private static String database(Session session) throws SQLException, Rejected {
        if (session.engine != Engine.MYSQL) throw new Rejected(ERROR_INVALID);
        String database = session.database();
        if (!identifier(database) || SYSTEM.contains(database.toLowerCase(Locale.ROOT)) ||
                !database.equals(session.connection().getCatalog())) throw new Rejected(ERROR_INVALID);
        return database;
    }

    private static void requireTable(ObjectRef table, String database) throws Rejected {
        if (!database.equals(table.catalog()) || (table.schema() != null && !table.schema().isEmpty()) ||
                !TYPES.contains(table.type()) || !identifier(table.name())) throw new Rejected(ERROR_INVALID);
    }

    static void write(Session session, ObjectRef table, DataOutputStream out) throws SQLException, IOException, Rejected {
        String database = database(session);
        requireTable(table, database);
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

    private record Clue(String table, String column, String type, int key) {}

    // Schema-only shortlist. Bound fallback and match scans separately so either can return useful hints.
    static void discover(Session session, List<ObjectRef> fallback, List<String> terms, DataOutputStream out)
            throws SQLException, IOException, Rejected {
        String database = database(session);
        var clues = new LinkedHashSet<Clue>();
        var tables = new ArrayList<String>();
        for (var table : fallback) {
            requireTable(table, database);
            tables.add(table.name());
        }
        if (terms.stream().anyMatch(term -> !identifier(term) || encodedSize(term) > 64)) throw new Rejected(ERROR_INVALID);
        boolean limited = false;
        if (!tables.isEmpty()) {
            var predicate = "c.TABLE_NAME IN (" + String.join(",", Collections.nCopies(tables.size(), "?")) + ")";
            limited = clues(session, database, predicate, tables, clues, 192);
        }
        if (!terms.isEmpty()) {
            var predicate = "(" + String.join(" OR ", Collections.nCopies(terms.size(), "LOCATE(?, LOWER(c.COLUMN_NAME)) > 0")) + ")";
            limited |= clues(session, database, predicate, terms, clues, 160);
        }
        out.writeBoolean(limited);
        out.writeInt(clues.size());
        for (var clue : clues) {
            text(out, clue.table()); text(out, clue.column()); text(out, clue.type()); out.writeByte(clue.key());
        }
    }

    private static boolean clues(Session session, String database, String predicate, List<String> inputs,
                                 Set<Clue> clues, int cap) throws SQLException, Rejected {
        // `predicate` is built only from fixed SQL and placeholder counts. All input terms/names are bound.
        String sql = """
                SELECT /*+ MAX_EXECUTION_TIME(1300) */ c.TABLE_NAME, c.COLUMN_NAME, c.DATA_TYPE, c.COLUMN_KEY, c.EXTRA
                FROM information_schema.COLUMNS c JOIN information_schema.TABLES t
                  ON c.TABLE_SCHEMA = t.TABLE_SCHEMA AND c.TABLE_NAME = t.TABLE_NAME
                 AND CAST(c.TABLE_SCHEMA AS BINARY) = CAST(t.TABLE_SCHEMA AS BINARY)
                 AND CAST(c.TABLE_NAME AS BINARY) = CAST(t.TABLE_NAME AS BINARY)
                WHERE c.TABLE_SCHEMA = ? AND CAST(c.TABLE_SCHEMA AS BINARY) = CAST(? AS BINARY)
                  AND CAST(c.TABLE_SCHEMA AS BINARY) = CAST(DATABASE() AS BINARY) AND t.TABLE_TYPE = 'BASE TABLE'
                  AND
                """ + predicate + " LIMIT " + (cap + 1);
        try (var statement = session.prepared(sql)) {
            statement.setQueryTimeout(2);
            statement.setString(1, database);
            statement.setString(2, database);
            for (int i = 0; i < inputs.size(); i++) statement.setString(i + 3, inputs.get(i));
            try (var rows = statement.executeQuery()) {
                int count = 0;
                while (rows.next()) {
                    if (++count > cap) return true;
                    String table = rows.getString(1), column = rows.getString(2), type = rows.getString(3);
                    String key = rows.getString(4), extra = rows.getString(5);
                    if (!identifier(table) || !identifier(column) || type == null || !NATIVE_TYPE.matcher(type).matches() || !storedColumn(extra)) continue;
                    clues.add(new Clue(table, column, type, "PRI".equals(key) ? 1 : "UNI".equals(key) || "MUL".equals(key) ? 2 : 0));
                }
            }
        }
        return false;
    }

    private static boolean storedColumn(String extra) {
        return extra != null && !extra.contains("VIRTUAL GENERATED") && !extra.contains("STORED GENERATED") && !extra.contains("INVISIBLE");
    }

    private static final Set<String> TEMPORAL = Set.of("date", "datetime", "timestamp");
    private static final Pattern PRIVATE_FIELD = Pattern.compile(
            "password|passwd|credential|secret|token|salt|hash|key|email|phone|mobile|address|ssn|identity|passport|card|account|latitude|longitude|(^|_)id($|_)", Pattern.CASE_INSENSITIVE);

    private record SampleColumn(String name, String type) {}
    private static String quote(String name) { return "`" + name.replace("`", "``") + "`"; }

    private static List<SampleColumn> sampleColumns(Session session, String database, String table, List<String> requested)
            throws SQLException, Rejected {
        var found = new ArrayList<SampleColumn>();
        // Only InnoDB can enter this lane. STATISTICS also catches non-leading index columns omitted by COLUMN_KEY.
        try (var statement = session.prepared("""
                SELECT /*+ MAX_EXECUTION_TIME(1200) */ c.COLUMN_NAME, c.DATA_TYPE, c.EXTRA, c.COLUMN_KEY,
                       EXISTS (
                           SELECT 1 FROM information_schema.STATISTICS s
                           WHERE s.TABLE_SCHEMA = c.TABLE_SCHEMA AND s.TABLE_NAME = c.TABLE_NAME
                             AND CAST(s.TABLE_SCHEMA AS BINARY) = CAST(c.TABLE_SCHEMA AS BINARY)
                             AND CAST(s.TABLE_NAME AS BINARY) = CAST(c.TABLE_NAME AS BINARY)
                             AND CAST(s.COLUMN_NAME AS BINARY) = CAST(c.COLUMN_NAME AS BINARY)
                       )
                FROM information_schema.COLUMNS c JOIN information_schema.TABLES t
                  ON c.TABLE_SCHEMA = t.TABLE_SCHEMA AND c.TABLE_NAME = t.TABLE_NAME
                 AND CAST(c.TABLE_SCHEMA AS BINARY) = CAST(t.TABLE_SCHEMA AS BINARY)
                 AND CAST(c.TABLE_NAME AS BINARY) = CAST(t.TABLE_NAME AS BINARY)
                WHERE c.TABLE_SCHEMA = ? AND c.TABLE_NAME = ?
                  AND CAST(c.TABLE_SCHEMA AS BINARY) = CAST(? AS BINARY)
                  AND CAST(c.TABLE_NAME AS BINARY) = CAST(? AS BINARY)
                  AND CAST(c.TABLE_SCHEMA AS BINARY) = CAST(DATABASE() AS BINARY)
                  AND t.TABLE_TYPE = 'BASE TABLE' AND t.ENGINE = 'InnoDB'
                ORDER BY c.ORDINAL_POSITION LIMIT 81
                """)) {
            statement.setQueryTimeout(2);
            for (int i : new int[] {1, 3}) statement.setString(i, database);
            for (int i : new int[] {2, 4}) statement.setString(i, table);
            try (var rows = statement.executeQuery()) {
                int count = 0;
                while (rows.next()) {
                    if (++count > COLUMN_CAP) throw new Rejected(ERROR_RANGE);
                    String name = rows.getString(1), type = rows.getString(2);
                    if (!requested.contains(name) || !identifier(name) || type == null || !storedColumn(rows.getString(3)) ||
                            !"".equals(rows.getString(4)) || rows.getBoolean(5) || PRIVATE_FIELD.matcher(name).find()) continue;
                    if (NUMERIC.contains(type) || TEMPORAL.contains(type) || "enum".equals(type)) {
                        found.add(new SampleColumn(name, type));
                    }
                }
            }
        }
        found.sort(Comparator.comparingInt(column -> requested.indexOf(column.name())));
        return found;
    }

    static void sample(Session session, ObjectRef table, List<String> columns, int rowLimit, DataOutputStream out)
            throws SQLException, IOException, Rejected {
        String database = database(session);
        requireTable(table, database);
        var connection = session.connection();
        if (!connection.getAutoCommit() || columns.size() != new HashSet<>(columns).size() || columns.stream().anyMatch(name -> !identifier(name))) {
            throw new Rejected(ERROR_INVALID);
        }
        try (var control = connection.createStatement()) {
            control.setQueryTimeout(2);
            control.execute("START TRANSACTION READ ONLY");
            try {
                var eligible = sampleColumns(session, database, table.name(), columns);
                if (eligible.isEmpty()) {
                    out.writeLong(0); out.writeBoolean(false); out.writeByte(0);
                    return;
                }
                var qualified = quote(database) + "." + quote(table.name());
                // Take a transaction-duration metadata lock without reading any row. Then recheck the
                // locked relation to prevent a concurrent rename to a view or a different column shape.
                try (var lock = control.executeQuery("SELECT /*+ MAX_EXECUTION_TIME(1200) */ 1 FROM " + qualified + " LIMIT 0")) {
                    if (lock.next()) throw new Rejected(ERROR_QUERY);
                }
                if (!eligible.equals(sampleColumns(session, database, table.name(), columns))) throw new Rejected(ERROR_QUERY);
                var projections = new ArrayList<String>();
                var distinct = new ArrayList<Set<BigDecimal>>();
                var nulls = new int[eligible.size()];
                var range = new int[eligible.size()];
                for (var column : eligible) {
                    var name = quote(column.name());
                    // Only numeric values, enum positions or day buckets ever reach the driver. No free text.
                    projections.add(TEMPORAL.contains(column.type()) ? "CASE WHEN " + name + " IS NOT NULL THEN COALESCE(TO_DAYS(" + name + "),0) END"
                            : "enum".equals(column.type()) ? "(" + name + "+0)" : name);
                    distinct.add(new HashSet<>());
                }
                if (rowLimit == 0) {
                    profile(control, qualified, columns, eligible, projections, out);
                    return;
                }
                int count = 0;
                boolean hasMore;
                try (var rows = control.executeQuery("SELECT /*+ MAX_EXECUTION_TIME(1200) */ " + String.join(",", projections) +
                        " FROM " + qualified + " LIMIT " + (rowLimit + 1))) {
                    while (count < rowLimit && rows.next()) {
                        count++;
                        for (int i = 0; i < eligible.size(); i++) {
                            var value = rows.getBigDecimal(i + 1);
                            if (value == null) { nulls[i]++; continue; }
                            distinct.get(i).add(value.stripTrailingZeros());
                            if (NUMERIC.contains(eligible.get(i).type())) range[i] |= 1 << (value.signum() + 1);
                        }
                    }
                    hasMore = count == rowLimit && rows.next();
                }
                out.writeLong(count);
                out.writeBoolean(hasMore);
                out.writeByte(eligible.size());
                for (int i = 0; i < eligible.size(); i++) {
                    out.writeByte(columns.indexOf(eligible.get(i).name()));
                    out.writeLong(nulls[i]); out.writeLong(distinct.get(i).size()); out.writeByte(range[i]);
                }
            } finally {
                try { control.execute("ROLLBACK"); }
                catch (SQLException failure) { session.close(); throw failure; }
            }
        }
    }

    /** No row budget for this aggregate. The server cancels it on the same statement deadline as previews. */
    private static void profile(Statement control, String qualified, List<String> requested, List<SampleColumn> eligible,
                                List<String> projections, DataOutputStream out) throws SQLException, IOException, Rejected {
        var expressions = new ArrayList<String>();
        expressions.add("COUNT(*)");
        for (int i = 0; i < eligible.size(); i++) {
            var projection = projections.get(i);
            expressions.add("COUNT(*) - COUNT(" + projection + ")");
            expressions.add("COUNT(DISTINCT " + projection + ")");
            expressions.add(NUMERIC.contains(eligible.get(i).type())
                    ? "COALESCE(MAX((" + projection + ") < 0),0) + 2*COALESCE(MAX((" + projection
                      + ") = 0),0) + 4*COALESCE(MAX((" + projection + ") > 0),0)" : "0");
        }
        // No row values, minima, maxima or raw enum values are returned to the worker for a full profile.
        try (var result = control.executeQuery("SELECT /*+ MAX_EXECUTION_TIME(1200) */ " + String.join(",", expressions)
                + " FROM " + qualified)) {
            if (!result.next()) throw new Rejected(ERROR_QUERY);
            out.writeLong(result.getLong(1));
            out.writeBoolean(false);
            out.writeByte(eligible.size());
            for (int i = 0; i < eligible.size(); i++) {
                out.writeByte(requested.indexOf(eligible.get(i).name()));
                out.writeLong(result.getLong(2 + i * 3));
                out.writeLong(result.getLong(3 + i * 3));
                out.writeByte(result.getInt(4 + i * 3));
            }
            if (result.next()) throw new Rejected(ERROR_QUERY);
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
