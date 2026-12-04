package fastshell.jdbc;

import java.util.*;

import static fastshell.jdbc.Protocol.*;

/** The captured relation identity, column definitions, and validated primary key for the grid. */
record TableShape(ObjectRef object, String qualified, String quote, Engine engine, String identity, List<Column> columns,
                  List<Integer> key, boolean editCapable, boolean mutationTable) {
    String column(int index) { return quote(columns.get(index).name, quote, engine); }

    String projection(int index) {
        String column = column(index);
        // MySQL-family JDBC drivers may otherwise expose TINYINT(1) as a lossy boolean.
        return columns.get(index).type == ValueType.TINYINT_BOOLEAN ? "CAST(" + column + " AS SIGNED) AS " + column : column;
    }

    record ObjectRef(String catalog, String schema, String name, String type) {}

    enum ValueType { TEXT, MYSQL_JSON, INTEGER, TINYINT_BOOLEAN, DECIMAL, REAL, DOUBLE, BOOLEAN, DATE, TIME,
                     DATETIME, OFFSET_TIMESTAMP, UUID, UNKNOWN }

    record Column(String name, int position, ValueType type, int integerBits, boolean unsigned,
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

    record Details(String identity, List<Column> columns, SortedMap<Integer, String> keyNames,
                   boolean editCapable, boolean mutationTable) {}

    static void addColumn(List<Column> columns, Column column) throws Rejected {
        if (columns.size() == COL_MAX || column.name == null || encodedSize(column.name) > VALUE_MAX
                || column.position <= 0 || (!columns.isEmpty() && column.position <= columns.getLast().position)) {
            throw new Rejected(ERROR_RANGE);
        }
        columns.add(column);
    }

    static boolean baseTable(ObjectRef object) { return "TABLE".equals(object.type) || "BASE TABLE".equals(object.type); }

    static int integerBits(String name) {
        return switch (name) {
            case "tinyint" -> 8;
            case "smallint", "int2" -> 16;
            case "mediumint" -> 24;
            case "int", "int4" -> 32;
            default -> 64;
        };
    }

    static String quote(String value, String quote) {
        if (quote.equals("[")) return "[" + value.replace("]", "]]") + "]";
        return quote + value.replace(quote, quote + quote) + quote;
    }

    static String quote(String value, String quote, Engine engine) {
        return engine == Engine.CLICKHOUSE ? "`" + value.replace("\\", "\\\\").replace("`", "\\`") + "`" : quote(value, quote);
    }
}
