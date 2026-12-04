package fastshell.jdbc;

import java.sql.SQLException;
import java.sql.SQLFeatureNotSupportedException;
import java.util.List;

import fastshell.jdbc.Rows.Cell;
import fastshell.jdbc.TableShape.*;

import static fastshell.jdbc.Protocol.*;

/** Eligibility checks shared by browsing and mutation planning. */
final class MutationRules {
    static final int INSERT_VALUE = 1, INSERT_NULL = 2, INSERT_OMIT = 4;

    private final Session session;
    private final Values values;

    MutationRules(Session session, Values values) {
        this.session = session;
        this.values = values;
    }

    boolean writable(TableShape shape, int index) {
        Column column = shape.columns().get(index);
        return (column.writable() || (session.engine.isMySqlFamily() && column.generatedKey())) && column.type() != ValueType.UNKNOWN
                && (session.engine.isMySqlFamily() || !shape.key().contains(index));
    }

    boolean hasPrimaryLocator(TableShape shape, List<Cell> row) {
        if (!shape.editCapable()) return false;
        try { values.keys(shape, row); return true; }
        catch (Rejected ex) { return false; }
    }

    boolean canLocateFullRow(TableShape shape, List<Cell> row) {
        for (int i = 0; i < row.size(); i++) {
            Column column = shape.columns().get(i);
            if (column.type() == ValueType.UNKNOWN || !usableOriginal(column, row.get(i))) return false;
        }
        return true;
    }

    boolean usableOriginal(Column column, Cell cell) {
        if (cell.kind() == 2) return true;
        if (cell.kind() == 3 || cell.kind() == 4) return false;
        if (column.type() != ValueType.TEXT && column.type() != ValueType.MYSQL_JSON
                && (cell.value().length() > VALUE_MAX || encodedSize(cell.value()) - 4 > VALUE_MAX)) return false;
        try { values.value(column, cell.value()); return true; }
        catch (Rejected ex) { return false; }
    }

    boolean browseMutationShape(TableShape shape) throws SQLException {
        try { return completeMutationShape(shape); }
        catch (SQLFeatureNotSupportedException ex) { return false; }
        catch (SQLException ex) {
            // Optional metadata must not break browsing for a column-restricted account.
            // The mutation handlers themselves still require the full check to succeed.
            String state = ex.getSQLState();
            if ("0A000".equals(state) || "42501".equals(state) || (session.engine.isMySqlFamily() && switch (ex.getErrorCode()) {
                case 1044, 1142, 1143, 1227, 1235 -> true;
                default -> false;
            })) return false;
            throw ex;
        }
    }
    boolean completeMutationShape(TableShape shape) throws SQLException {
        // PostgreSQL reads pg_attribute directly, not an ACL-filtered view.
        return !session.engine.isMySqlFamily() || MySqlDialect.completeMutationShape(session, shape);
    }

    byte[] insertColumns(TableShape shape) {
        if (!shape.mutationTable() || (session.engine.isMySqlFamily() && !shape.editCapable())) return new byte[0];
        var flags = new byte[shape.columns().size()];
        for (int i = 0; i < flags.length; i++) {
            Column column = shape.columns().get(i);
            // A PostgreSQL serial column is an ordinary default, not attidentity.
            boolean supply = column.writable() && !column.sequenceDefault() && column.type() != ValueType.UNKNOWN
                    && column.type() != ValueType.MYSQL_JSON; // Native JSON normalization is supported by cell updates.
            boolean omit = column.omittable();
            if (session.engine.isMySqlFamily() && shape.key().contains(i) && !column.generatedKey()) {
                // No INSERT RETURNING in the shared dialect: without a generated key, the
                // complete primary key must be supplied to identify the inserted row.
                if (!supply) return new byte[0];
                omit = false;
            }
            if (!supply && !omit) return new byte[0];
            flags[i] = (byte) ((supply ? INSERT_VALUE : 0) | (supply && column.nullable() ? INSERT_NULL : 0)
                    | (omit ? INSERT_OMIT : 0));
        }
        return flags;
    }

    boolean verifiableRow(TableShape shape, List<Cell> row) {
        for (int i = 0; i < row.size(); i++) {
            Column column = shape.columns().get(i);
            Cell cell = row.get(i);
            // A complete binary sample is exact; unknown non-binary driver conversions are not.
            if (cell.kind() != 3 && !usableOriginal(column, cell)) return false;
        }
        return true;
    }

    String deleteToken(TableShape shape) {
        if (session.engine == Engine.POSTGRES) {
            // Distinguish tuple versions even when the server rounded a type's text output.
            return "xmin::pg_catalog.text || ':' || ctid::pg_catalog.text";
        }
        return MySqlDialect.deleteToken(shape);
    }

    static String editSource(Engine engine, TableShape shape) {
        // PostgreSQL inheritance can otherwise make a PK unique only within each physical table.
        return (engine == Engine.POSTGRES && shape.editCapable() ? "ONLY " : "") + shape.qualified();
    }
}
