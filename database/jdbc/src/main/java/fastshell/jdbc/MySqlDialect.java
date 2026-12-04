package fastshell.jdbc;

import java.sql.SQLException;
import java.util.ArrayList;
import java.util.Locale;
import java.util.StringJoiner;
import java.util.TreeMap;
import java.util.regex.Pattern;

import fastshell.jdbc.TableShape.*;

import static fastshell.jdbc.Protocol.*;
import static fastshell.jdbc.TableShape.*;

/** Metadata and vendor-specific grid SQL shared by MySQL and MariaDB. */
final class MySqlDialect implements CatalogDialect {
    private static final Pattern MYSQL_DDL_COLUMN = Pattern.compile("^  (`(?:``|[^`]){0,128}+`|\"(?:\"\"|[^\"]){0,128}+\") ");

    @Override
    public String qualifier(ObjectRef object) { return object.catalog(); }

    @Override
    public void readDdl(Session session, ObjectRef object, DdlBuffer ddl) throws SQLException, Rejected {
        String command = switch (object.type()) {
            case "TABLE", "BASE TABLE" -> "SHOW CREATE TABLE ";
            case "VIEW" -> "SHOW CREATE VIEW ";
            default -> throw new Rejected(ERROR_DDL_UNSUPPORTED);
        };
        String name = qualifiedName(session, object);
        try (var statement = session.connection().createStatement()) {
            statement.setQueryTimeout(15);
            try (var rows = statement.executeQuery(command + name)) {
                if (rows.next()) {
                    String definition = rows.getString(2);
                    if (definition != null) ddl.append(definition);
                }
            }
        }
    }

    @Override
    public Details inspect(Session session, ObjectRef object, String qualified) throws SQLException, Rejected {
        var columns = new ArrayList<Column>();
        var keyNames = new TreeMap<Integer, String>();
        String identity = "";
        boolean editCapable = false;
        String catalog = object.catalog();
        try (var statement = session.prepared("""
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
            statement.setString(2, object.name());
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
                    addColumn(columns, new Column(name, rows.getInt(5), mysqlType(session.engine, nativeType, detail), integerBits(nativeType),
                            detail.contains("unsigned"), writable, "YES".equals(rows.getString(9)),
                            detail + ":" + rows.getString(8) + ":" + extra, rows.getString(12), rows.getString(13), autoIncrement, false));
                }
            }
        }
        if (baseTable(object) && !columns.isEmpty()) {
            // SHOW INDEX reports the whole key, even if column-level visibility omits columns above.
            try (var statement = session.connection().createStatement()) {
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
        return new Details(identity, columns, keyNames, editCapable, editCapable);
    }

    private static ValueType mysqlType(Engine engine, String name, String detail) {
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

    static boolean completeMutationShape(Session session, TableShape shape) throws SQLException {
        for (int i = 0; i < shape.columns().size(); i++) if (shape.columns().get(i).position() != i + 1) return false;
        // information_schema.COLUMNS can omit columns on restricted accounts. SELECT * also
        // skips invisible columns, so use the complete server definition to cross-check names.
        // Fail closed for unusual DDL formatting or oversized definitions.
        try (var setting = session.prepared("SELECT @@session.sql_quote_show_create"); var result = setting.executeQuery()) {
            if (!result.next() || !result.getBoolean(1)) return false;
        }
        try (var statement = session.prepared("SHOW CREATE TABLE " + shape.qualified()); var result = statement.executeQuery()) {
            if (!result.next()) return false;
            String ddl = result.getString(2);
            if (ddl == null || ddl.length() > DDL_MAX || !ddl.startsWith("CREATE TABLE ")) return false;
            int i = 0;
            for (String line : ddl.lines().toList()) {
                if (!line.startsWith("  `") && !line.startsWith("  \"")) continue;
                var matcher = MYSQL_DDL_COLUMN.matcher(line);
                if (i >= shape.columns().size() || !matcher.find()) return false;
                String token = matcher.group(1);
                if (!token.equals(quote(shape.columns().get(i++).name(), token.substring(0, 1)))) return false;
            }
            return i == shape.columns().size();
        }
    }

    static String deleteToken(TableShape shape) {
        // MySQL TIMESTAMP is stored in UTC but its text can lose the distinction between
        // repeated local times. UNIX_TIMESTAMP(timestamp_column) reads the native instant.
        var tokens = new StringJoiner(", ", "CONCAT_WS(':', ", ")").setEmptyValue("");
        for (int i = 0; i < shape.columns().size(); i++) {
            Column column = shape.columns().get(i);
            if (column.type() == ValueType.DATETIME && column.descriptor().startsWith("timestamp")) {
                tokens.add("COALESCE(CAST(UNIX_TIMESTAMP(" + shape.column(i) + ") AS CHAR), '-')");
            }
        }
        return tokens.toString();
    }

    static String fullRowWhere(TableShape shape) {
        var conditions = new StringJoiner(" AND ");
        for (int i = 0; i < shape.columns().size(); i++) {
            String column = shape.column(i);
            ValueType type = shape.columns().get(i).type();
            // Use bytes in a common character set, rather than a collation that folds distinct text.
            conditions.add(type == ValueType.TEXT || type == ValueType.MYSQL_JSON
                    ? "CAST(CAST(" + column + " AS CHAR CHARACTER SET utf8mb4) AS BINARY) <=> CAST(? AS BINARY)"
                    : column + " <=> ?");
        }
        return conditions.toString();
    }
}
