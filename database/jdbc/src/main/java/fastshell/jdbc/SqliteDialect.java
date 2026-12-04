package fastshell.jdbc;

import java.sql.SQLException;
import java.util.ArrayList;
import java.util.Locale;
import java.util.TreeMap;

import fastshell.jdbc.TableShape.*;

import static fastshell.jdbc.Protocol.*;
import static fastshell.jdbc.TableShape.addColumn;

/** SQLite metadata for the read-only main database. */
final class SqliteDialect implements CatalogDialect {
    @Override
    public String qualifier(ObjectRef object) { return "main"; }

    @Override
    public boolean systemObject(ObjectRef object) { return object.name().startsWith("sqlite_"); }

    @Override
    public void readDdl(Session session, ObjectRef object, DdlBuffer ddl) throws SQLException, Rejected {
        String kind = switch (object.type()) {
            case "TABLE", "BASE TABLE" -> "table";
            case "VIEW" -> "view";
            default -> throw new Rejected(ERROR_DDL_UNSUPPORTED);
        };
        try (var statement = session.connection().prepareStatement("""
                SELECT sql FROM main.sqlite_schema WHERE name = ? AND type = ?
                """)) {
            statement.setQueryTimeout(15);
            statement.setString(1, object.name());
            statement.setString(2, kind);
            try (var rows = statement.executeQuery()) {
                if (rows.next()) {
                    String definition = rows.getString(1);
                    if (definition != null) ddl.append(definition);
                }
            }
        }
    }

    @Override
    public Details inspect(Session session, ObjectRef object, String qualified) throws SQLException, Rejected {
        var columns = new ArrayList<Column>();
        var keyNames = new TreeMap<Integer, String>();
        try (var statement = session.prepared("""
                SELECT cid, name, type, pk FROM pragma_table_xinfo(?, 'main') WHERE hidden <> 1 ORDER BY cid
                """)) {
            statement.setString(1, object.name());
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
        return new Details("", columns, keyNames, false, false);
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
}
