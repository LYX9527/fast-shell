package fastshell.jdbc;

import java.sql.SQLException;
import java.sql.Types;
import java.util.*;

import fastshell.jdbc.TableShape.Details;
import fastshell.jdbc.TableShape.ObjectRef;

import static fastshell.jdbc.Protocol.*;
import static fastshell.jdbc.TableShape.quote;

/** Vendor-specific metadata discovery; Catalog handles object IDs and wire encoding. */
interface CatalogDialect {
    static CatalogDialect forEngine(Engine engine) {
        return switch (engine) {
            case MYSQL, MARIADB -> new MySqlDialect();
            case POSTGRES -> new PostgresDialect();
            case SQLITE -> new SqliteDialect();
            case SQLSERVER, ORACLE, CLICKHOUSE, DM, KINGBASE -> new BrowseOnlyDialect(engine);
        };
    }

    Details inspect(Session session, ObjectRef object, String qualified) throws SQLException, Rejected;
    void readDdl(Session session, ObjectRef object, DdlBuffer ddl) throws SQLException, Rejected;
    String qualifier(ObjectRef object);
    default boolean systemObject(ObjectRef object) { return false; }

    static String identifierQuote(Session session) throws SQLException, Rejected {
        switch (session.engine) {
            case SQLSERVER: return "["; // Independent of SET QUOTED_IDENTIFIER.
            case CLICKHOUSE: return "`";
            case ORACLE, DM, KINGBASE: return "\"";
            default: break;
        }
        String quote = session.connection().getMetaData().getIdentifierQuoteString().strip();
        if (!Set.of("\"", "`").contains(quote)) throw new Rejected(ERROR_QUERY);
        return quote;
    }

    default String qualifiedName(Session session, ObjectRef object) throws SQLException, Rejected {
        return qualifiedName(object, identifierQuote(session));
    }

    default String qualifiedName(ObjectRef object, String quote) {
        String qualifier = qualifier(object);
        return (qualifier == null ? "" : quote(qualifier, quote) + ".") + quote(object.name(), quote);
    }

    /** Basic metadata/browse support only; never declares a relation writable. */
    final class BrowseOnlyDialect implements CatalogDialect {
        private final Engine engine;
        BrowseOnlyDialect(Engine engine) { this.engine = engine; }

        @Override public String qualifier(ObjectRef object) {
            return object.schema();
        }

        @Override public String qualifiedName(ObjectRef object, String quote) {
            if (engine == Engine.CLICKHOUSE) {
                return quote(object.catalog(), quote, engine) + "." + quote(object.name(), quote, engine);
            }
            String name = CatalogDialect.super.qualifiedName(object, quote);
            return engine == Engine.SQLSERVER ? quote(object.catalog(), quote) + "." + name : name;
        }

        @Override public boolean systemObject(ObjectRef object) {
            if (engine == Engine.CLICKHOUSE) return object.catalog() == null || object.catalog().isEmpty();
            String schema = object.schema();
            if (schema == null || schema.isEmpty() || engine == Engine.SQLSERVER &&
                    (object.catalog() == null || object.catalog().isEmpty())) return true;
            if (engine == Engine.SQLSERVER || engine == Engine.KINGBASE) {
                String name = schema.toLowerCase(Locale.ROOT);
                return name.equals("information_schema") || name.equals("sys") || name.startsWith("pg_") || name.startsWith("sys_");
            }
            return false;
        }

        @Override public Details inspect(Session session, ObjectRef object, String qualified) throws SQLException, Rejected {
            var columns = new ArrayList<TableShape.Column>();
            try (var statement = session.prepared("SELECT * FROM " + qualified + " WHERE 1 = 0");
                 var empty = statement.executeQuery()) {
                var metadata = empty.getMetaData();
                for (int i = 1; i <= metadata.getColumnCount(); i++) {
                    int type = metadata.getColumnType(i);
                    var valueType = switch (type) {
                        case Types.CHAR, Types.VARCHAR, Types.NCHAR, Types.NVARCHAR -> TableShape.ValueType.TEXT;
                        case Types.TINYINT, Types.SMALLINT, Types.INTEGER, Types.BIGINT, Types.NUMERIC, Types.DECIMAL -> TableShape.ValueType.DECIMAL;
                        case Types.FLOAT, Types.REAL, Types.DOUBLE -> TableShape.ValueType.DOUBLE;
                        case Types.BIT, Types.BOOLEAN -> TableShape.ValueType.BOOLEAN;
                        default -> TableShape.ValueType.UNKNOWN;
                    };
                    // Labels on a bare projection match the displayed identifiers, including aliased view columns.
                    TableShape.addColumn(columns, new TableShape.Column(metadata.getColumnLabel(i), i, valueType, 0,
                            false, false, true, "", null, null, false, false));
                }
            }
            var keyNames = new TreeMap<Integer, String>();
            if (engine != Engine.CLICKHOUSE && TableShape.baseTable(object)) {
                try (var keys = session.connection().getMetaData().getPrimaryKeys(object.catalog(), object.schema(), object.name())) {
                    while (keys.next()) {
                        if (!Catalog.sameObject(keys, object)) continue;
                        String name = keys.getString("COLUMN_NAME");
                        int position = keys.getInt("KEY_SEQ");
                        if (name == null || keyNames.size() == COL_MAX || keyNames.put(position, name) != null) {
                            keyNames.clear();
                            break;
                        }
                    }
                } catch (SQLException ex) {
                    // The JDBC driver may not implement key discovery or the login may lack permission. Sorting remains optional.
                    keyNames.clear();
                }
            }
            return new Details("", columns, keyNames, false, false);
        }

        @Override public void readDdl(Session session, ObjectRef object, DdlBuffer ddl) throws Rejected {
            throw new Rejected(ERROR_DDL_UNSUPPORTED);
        }
    }

    // Bound reconstruction before encoding as well. One extra UTF-16 unit is enough to detect overflow.
    final class DdlBuffer {
        final StringBuilder value = new StringBuilder();
        boolean full() { return value.length() > DDL_MAX; }
        void append(String text) {
            value.append(text, 0, Math.min(text.length(), DDL_MAX + 1 - value.length()));
        }
    }
}
