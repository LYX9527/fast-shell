package fastshell.jdbc;

import java.sql.SQLException;
import java.util.ArrayList;
import java.util.TreeMap;

import fastshell.jdbc.TableShape.*;

import static fastshell.jdbc.Protocol.*;
import static fastshell.jdbc.TableShape.*;

/** PostgreSQL relation discovery and structural DDL reconstruction. */
final class PostgresDialect implements CatalogDialect {
    @Override
    public String qualifier(ObjectRef object) { return object.schema(); }

    @Override
    public boolean systemObject(ObjectRef object) {
        String schema = object.schema();
        return schema != null && (schema.startsWith("pg_") || schema.equals("information_schema"));
    }

    @Override
    public void readDdl(Session session, ObjectRef object, DdlBuffer ddl) throws SQLException, Rejected {
        String kind = switch (object.type()) {
            case "TABLE", "BASE TABLE" -> "r";
            case "PARTITIONED TABLE" -> "p";
            case "VIEW" -> "v";
            case "MATERIALIZED VIEW" -> "m";
            default -> throw new Rejected(ERROR_DDL_UNSUPPORTED);
        };
        String name = qualifiedName(session, object);
        long oid;
        String partitionKey;
        try (var statement = session.connection().prepareStatement("""
                SELECT c.oid, c.relpersistence,
                       CASE WHEN c.relkind = 'p' THEN pg_catalog.pg_get_partkeydef(c.oid) END,
                       CASE WHEN c.relispartition THEN pg_catalog.pg_get_expr(c.relpartbound, c.oid) END,
                       CASE WHEN c.relkind IN ('v', 'm') THEN pg_catalog.pg_get_viewdef(c.oid) END,
                       pn.nspname, p.relname
                FROM pg_catalog.pg_class c
                JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
                LEFT JOIN pg_catalog.pg_inherits i ON c.relispartition AND i.inhrelid = c.oid
                LEFT JOIN pg_catalog.pg_class p ON p.oid = i.inhparent
                LEFT JOIN pg_catalog.pg_namespace pn ON pn.oid = p.relnamespace
                WHERE n.nspname = ? AND c.relname = ? AND c.relkind = CAST(? AS pg_catalog."char")
                """)) {
            statement.setQueryTimeout(15);
            statement.setString(1, object.schema());
            statement.setString(2, object.name());
            statement.setString(3, kind);
            try (var rows = statement.executeQuery()) {
                if (!rows.next()) throw new Rejected(ERROR_QUERY);
                if (kind.equals("v") || kind.equals("m")) {
                    String definition = rows.getString(5);
                    if (definition == null) throw new Rejected(ERROR_QUERY);
                    ddl.append((kind.equals("m") ? "CREATE MATERIALIZED VIEW " : "CREATE VIEW ") + name + " AS\n");
                    ddl.append(definition);
                    if (!definition.stripTrailing().endsWith(";")) ddl.append(";");
                    return;
                }
                oid = rows.getLong(1);
                ddl.append(("u".equals(rows.getString(2)) ? "CREATE UNLOGGED TABLE " : "CREATE TABLE ") + name);
                partitionKey = rows.getString(3);
                String partitionBound = rows.getString(4);
                if (partitionBound != null) {
                    String parentSchema = rows.getString(6), parentName = rows.getString(7);
                    if (parentSchema == null || parentName == null) throw new Rejected(ERROR_QUERY);
                    // A partition inherits its columns. Local overrides are not reconstructed.
                    ddl.append(" PARTITION OF " + quote(parentSchema, "\"") + "." + quote(parentName, "\"") + " ");
                    ddl.append(partitionBound);
                    appendPartitionKey(ddl, partitionKey);
                    return;
                }
            }
        }
        // This is a structural approximation, not pg_dump: e.g. indexes outside constraints,
        // storage options, inheritance, ownership and identity sequence settings are not reconstructed.
        ddl.append(" (");
        boolean empty = postgresConstraints(session, oid, ddl, postgresColumns(session, oid, ddl));
        ddl.append(empty ? ")" : "\n)");
        appendPartitionKey(ddl, partitionKey);
    }

    private static void appendPartitionKey(DdlBuffer ddl, String partitionKey) {
        if (partitionKey != null) {
            ddl.append(" PARTITION BY ");
            ddl.append(partitionKey);
        }
        ddl.append(";");
    }

    private static boolean postgresColumns(Session session, long oid, DdlBuffer ddl) throws SQLException, Rejected {
        boolean first = true;
        try (var statement = session.connection().prepareStatement("""
                SELECT a.attname, pg_catalog.format_type(a.atttypid, a.atttypmod), a.attnotnull,
                       pg_catalog.pg_get_expr(d.adbin, d.adrelid), a.attidentity, a.attgenerated,
                       cn.nspname, c.collname
                FROM pg_catalog.pg_attribute a
                JOIN pg_catalog.pg_type t ON t.oid = a.atttypid
                LEFT JOIN pg_catalog.pg_collation c ON c.oid = a.attcollation AND a.attcollation <> t.typcollation
                LEFT JOIN pg_catalog.pg_namespace cn ON cn.oid = c.collnamespace
                LEFT JOIN pg_catalog.pg_attrdef d ON d.adrelid = a.attrelid AND d.adnum = a.attnum
                WHERE a.attrelid = CAST(? AS pg_catalog.oid) AND a.attnum > 0 AND NOT a.attisdropped
                ORDER BY a.attnum
                """)) {
            statement.setQueryTimeout(15);
            statement.setLong(1, oid);
            try (var rows = statement.executeQuery()) {
                while (!ddl.full() && rows.next()) {
                    ddl.append(first ? "\n  " : ",\n  ");
                    first = false;
                    ddl.append(quote(rows.getString(1), "\"") + " " + rows.getString(2));
                    String collation = rows.getString(8);
                    if (collation != null) ddl.append(" COLLATE " + quote(rows.getString(7), "\"") + "." + quote(collation, "\""));
                    String expression = rows.getString(4);
                    switch (rows.getString(5)) {
                        case "a" -> ddl.append(" GENERATED ALWAYS AS IDENTITY");
                        case "d" -> ddl.append(" GENERATED BY DEFAULT AS IDENTITY");
                        default -> {
                            String generated = rows.getString(6);
                            if (generated.equals("s") || generated.equals("v")) {
                                if (expression == null) throw new Rejected(ERROR_QUERY);
                                ddl.append(" GENERATED ALWAYS AS (");
                                ddl.append(expression);
                                ddl.append(generated.equals("v") ? ") VIRTUAL" : ") STORED");
                            } else if (expression != null) {
                                ddl.append(" DEFAULT ");
                                ddl.append(expression);
                            }
                        }
                    }
                    if (rows.getBoolean(3)) ddl.append(" NOT NULL");
                }
            }
        }
        return first;
    }

    private static boolean postgresConstraints(Session session, long oid, DdlBuffer ddl, boolean first) throws SQLException {
        if (ddl.full()) return first;
        try (var statement = session.connection().prepareStatement("""
                SELECT conname, pg_catalog.pg_get_constraintdef(oid)
                FROM pg_catalog.pg_constraint
                WHERE conrelid = CAST(? AS pg_catalog.oid) AND contype IN ('c', 'f', 'p', 'u', 'x')
                ORDER BY conname
                """)) {
            statement.setQueryTimeout(15);
            statement.setLong(1, oid);
            try (var rows = statement.executeQuery()) {
                while (!ddl.full() && rows.next()) {
                    ddl.append(first ? "\n  " : ",\n  ");
                    first = false;
                    ddl.append("CONSTRAINT " + quote(rows.getString(1), "\"") + " ");
                    ddl.append(rows.getString(2));
                }
            }
        }
        return first;
    }

    @Override
    public Details inspect(Session session, ObjectRef object, String qualified) throws SQLException, Rejected {
        var columns = new ArrayList<Column>();
        var keyNames = new TreeMap<Integer, String>();
        String identity = "";
        boolean editCapable = false, mutationRestricted = false;
        try (var statement = session.prepared("""
                SELECT c.oid, c.relkind, c.relpersistence, c.relhasrules, c.relhassubclass,
                       a.attname, a.attnum, tn.nspname, t.typname, a.atttypid, a.atttypmod, a.attcollation,
                       a.attnotnull, a.attgenerated, a.attidentity, pk.seq, pk.indimmediate,
                       pg_catalog.md5(defaults.expression),
                       c.relrowsecurity OR NOT pg_catalog.has_table_privilege(c.oid, 'SELECT'),
                       pg_catalog.starts_with(defaults.expression, 'nextval(')
                         OR pg_catalog.starts_with(defaults.expression, 'pg_catalog.nextval(')
                FROM pg_catalog.pg_class c
                JOIN pg_catalog.pg_namespace n ON n.oid = c.relnamespace
                JOIN pg_catalog.pg_attribute a ON a.attrelid = c.oid AND a.attnum > 0 AND NOT a.attisdropped
                JOIN pg_catalog.pg_type t ON t.oid = a.atttypid
                JOIN pg_catalog.pg_namespace tn ON tn.oid = t.typnamespace
                LEFT JOIN pg_catalog.pg_attrdef d ON d.adrelid = a.attrelid AND d.adnum = a.attnum
                LEFT JOIN LATERAL (SELECT pg_catalog.pg_get_expr(d.adbin, d.adrelid) AS expression) defaults ON true
                LEFT JOIN LATERAL (
                    SELECT k.seq, i.indimmediate FROM pg_catalog.pg_index i,
                         pg_catalog.unnest(i.indkey) WITH ORDINALITY AS k(attnum, seq)
                    WHERE i.indrelid = c.oid AND i.indisprimary AND i.indisvalid
                      AND k.seq <= i.indnkeyatts AND k.attnum = a.attnum
                ) pk ON true
                WHERE n.nspname = ? AND c.relname = ?
                ORDER BY a.attnum
                """)) {
            statement.setString(1, object.schema());
            statement.setString(2, object.name());
            try (var rows = statement.executeQuery()) {
                boolean immediateKey = true;
                while (rows.next()) {
                    identity = rows.getString(1) + ":" + rows.getString(2) + ":" + rows.getString(3);
                    editCapable = baseTable(object) && "r".equals(rows.getString(2)) && !"t".equals(rows.getString(3))
                            && !rows.getBoolean(4) && !rows.getBoolean(5);
                    String name = rows.getString(6), nativeType = rows.getString(9);
                    int ordinal = rows.getInt(7), keyPosition = rows.getInt(16);
                    ValueType type = "pg_catalog".equals(rows.getString(8)) ? postgresType(nativeType) : ValueType.UNKNOWN;
                    String generated = rows.getString(14), identityColumn = rows.getString(15);
                    mutationRestricted = rows.getBoolean(19);
                    addColumn(columns, new Column(name, ordinal, type, integerBits(nativeType), false,
                            generated.isEmpty() && identityColumn.isEmpty(), !rows.getBoolean(13),
                            rows.getString(10) + ":" + rows.getInt(11) + ":" + rows.getString(12) + ":" + generated + ":" + identityColumn,
                            rows.getString(18), null, false, rows.getBoolean(20)));
                    if (keyPosition > 0) {
                        keyNames.put(keyPosition, name);
                        immediateKey &= rows.getBoolean(17);
                    }
                }
                editCapable &= immediateKey;
            }
        }
        // RLS can hide a reinserted row; the version check also needs table SELECT.
        return new Details(identity, columns, keyNames, editCapable, editCapable && !mutationRestricted);
    }

    private static ValueType postgresType(String name) {
        return switch (name) {
            case "text", "varchar", "bpchar" -> ValueType.TEXT;
            case "int2", "int4", "int8" -> ValueType.INTEGER;
            case "numeric" -> ValueType.DECIMAL;
            case "float4" -> ValueType.REAL;
            case "float8" -> ValueType.DOUBLE;
            case "bool" -> ValueType.BOOLEAN;
            case "date" -> ValueType.DATE;
            case "time" -> ValueType.TIME;
            case "timestamp" -> ValueType.DATETIME;
            case "timestamptz" -> ValueType.OFFSET_TIMESTAMP;
            case "uuid" -> ValueType.UUID;
            default -> ValueType.UNKNOWN;
        };
    }
}
