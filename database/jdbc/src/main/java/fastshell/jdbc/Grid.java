package fastshell.jdbc;

import java.io.*;
import java.sql.SQLException;
import java.sql.SQLFeatureNotSupportedException;
import java.sql.Statement;
import java.util.*;

import fastshell.jdbc.Rows.Cell;
import fastshell.jdbc.Rows.QueryResult;
import fastshell.jdbc.TableShape.*;

import static fastshell.jdbc.MutationRules.editSource;
import static fastshell.jdbc.Protocol.*;
import static fastshell.jdbc.Rows.writeResult;

/** Raw queries and table pages, including grid filters and edit eligibility flags. */
final class Grid {
    private record Filter(int column, int op, String first, String second) {}
    private record Sort(int column, boolean ascending) {}

    private final Session session;
    private final Catalog catalog;
    private final Snapshots snapshots;
    private final Values values;
    private final Rows rows;
    private final MutationRules rules;

    Grid(Session session, Catalog catalog, Snapshots snapshots, Values values, Rows rows, MutationRules rules) {
        this.session = session;
        this.catalog = catalog;
        this.snapshots = snapshots;
        this.values = values;
        this.rows = rows;
        this.rules = rules;
    }

    QueryResult preview(ObjectRef object) throws SQLException, Rejected, IOException {
        String table = catalog.qualifiedName(object);
        String sql = switch (session.engine) {
            case SQLSERVER -> "SELECT TOP (101) * FROM " + table;
            case ORACLE -> "SELECT * FROM " + table + " FETCH FIRST 101 ROWS ONLY";
            case DM -> "SELECT * FROM " + table + " WHERE ROWNUM <= 101";
            default -> "SELECT * FROM " + table + " LIMIT 101";
        };
        return execute(sql, true);
    }

    private void streamRows(Statement statement) throws SQLException {
        // Connector/J otherwise buffers every row of a page, even once the byte budget has been reached.
        if (session.engine == Engine.MYSQL) statement.setFetchSize(Integer.MIN_VALUE);
    }

    QueryResult execute(String sql, boolean preview) throws SQLException, Rejected, IOException {
        if (sql.isBlank()) throw new Rejected(ERROR_INVALID);
        boolean sqlite = session.engine == Engine.SQLITE;
        if (sqlite && !sql.stripLeading().matches("(?is)(SELECT|WITH)\\b.*")) throw new Rejected(ERROR_READ_ONLY);
        int limit = preview ? 100 : ROW_MAX;
        try (var statement = session.connection().createStatement()) {
            if (!preview || !session.engine.importedDriver()) {
                try { statement.setMaxRows(limit + 1); }
                catch (SQLFeatureNotSupportedException ex) { if (!session.engine.importedDriver()) throw ex; }
            }
            session.queryTimeout(statement);
            if (preview) streamRows(statement);
            if (sqlite) try (var result = statement.executeQuery(sql)) { return rows.records(result, limit); }
            if (!statement.execute(sql)) return new QueryResult(List.of(), List.of(), false, statement.getLargeUpdateCount());
            try (var result = statement.getResultSet()) { return rows.records(result, limit); }
        }
    }

    void tableData(DataInputStream in, DataOutputStream out) throws IOException, SQLException, Rejected {
        ObjectRef object;
        int offset, size;
        boolean any, includeSQL, includeCellFlags, includeMutations;
        var filters = new ArrayList<Filter>();
        var sorts = new ArrayList<Sort>();
        try {
            object = catalog.object(in.readInt());
            offset = bounded(in.readInt(), 0, 1_000_000);
            size = bounded(in.readInt(), 1, 200);
            any = bool(in);
            for (int n = bounded(in.readInt(), 0, 16); n > 0; n--) {
                filters.add(new Filter(in.readInt(), bounded(in.readUnsignedByte(), 0, 12), text(in, VALUE_MAX), text(in, VALUE_MAX)));
            }
            for (int n = bounded(in.readInt(), 0, 8); n > 0; n--) sorts.add(new Sort(in.readInt(), bool(in)));
            // Optional flags keep the original browse response usable by older clients.
            includeSQL = in.available() > 0 && bool(in);
            includeCellFlags = in.available() > 0 && bool(in);
            includeMutations = in.available() > 0 && bool(in);
            requireEnd(in);
        } catch (EOFException ex) { throw new Rejected(ERROR_INVALID); }

        TableShape shape = catalog.shape(object);
        var names = new StringJoiner(", ");
        for (int i = 0; i < shape.columns().size(); i++) names.add(shape.projection(i));
        var sql = new StringBuilder("SELECT ").append(names).append(" FROM ").append(editSource(session.engine, shape));
        var bindings = new ArrayList<Object>();
        if (!filters.isEmpty()) {
            var conditions = new StringJoiner(any ? " OR " : " AND ", " WHERE (", ")");
            for (Filter f : filters) conditions.add(filter(shape, f, bindings));
            sql.append(conditions);
        }
        var order = new StringJoiner(", ", " ORDER BY ", "").setEmptyValue("");
        var ordered = new BitSet();
        for (Sort sort : sorts) {
            int column = bounded(sort.column, 0, shape.columns().size() - 1);
            if (!ordered.get(column)) order.add(shape.column(column) + (sort.ascending ? " ASC" : " DESC"));
            ordered.set(column);
        }
        for (int key : shape.key()) if (!ordered.get(key)) order.add(shape.column(key) + " ASC");
        String statementSQL = pageSQL(sql.toString(), order.toString(), names.toString(), shape, size + 1, offset);
        int previewSize = includeSQL ? encodedSize(statementSQL) : 0;
        if (previewSize > REPLY_MAX / 2) throw new Rejected(ERROR_RANGE);
        var writable = new BitSet(shape.columns().size());
        boolean context = (shape.editCapable() || (shape.mutationTable() && (session.engine.isMySqlFamily() || includeMutations))) && session.editContext();
        boolean fullMutationShape = context && shape.mutationTable() && (session.engine.isMySqlFamily() || includeMutations) && rules.browseMutationShape(shape);
        boolean fullRowEdits = fullMutationShape && session.engine.isMySqlFamily();
        if (context && (shape.editCapable() || fullRowEdits)) {
            for (int i = 0; i < shape.columns().size(); i++) if (rules.writable(shape, i)) writable.set(i);
        }
        byte[] insertColumns = includeMutations && fullMutationShape ? rules.insertColumns(shape) : new byte[0];
        boolean mayDelete = includeMutations && fullMutationShape && shape.editCapable();
        boolean maySnapshot = !writable.isEmpty() || mayDelete;
        var completeCells = new ArrayList<BitSet>(size);
        String deleteToken = mayDelete ? rules.deleteToken(shape) : "";
        List<String> deleteTokens = deleteToken.isEmpty() ? null : new ArrayList<>(size);
        int reserved = 8 + (maySnapshot ? shape.columns().size() : 0) + previewSize;
        if (includeCellFlags) reserved += 4 + (maySnapshot ? size * shape.columns().size() : 0);
        if (includeMutations) reserved += 9 + insertColumns.length + (mayDelete ? size : 0);
        QueryResult result;
        String browseSQL = deleteTokens == null ? statementSQL : "SELECT " + deleteToken + ", " + statementSQL.substring(7);
        try (var statement = session.prepared(browseSQL)) {
            streamRows(statement);
            int parameter = 1;
            for (Object value : bindings) values.bind(statement, parameter++, value);
            if (!session.engine.importedDriver()) {
                statement.setInt(parameter++, size + 1);
                statement.setInt(parameter, offset);
            }
            try (var resultSet = statement.executeQuery()) {
                result = rows.records(resultSet, size, reserved, maySnapshot ? completeCells : null, deleteTokens);
            }
        }
        int columns = shape.columns().size();
        if (result.columns().size() != columns) throw new Rejected(ERROR_QUERY);
        for (int i = 0; i < columns; i++) {
            if (!result.columns().get(i).equals(shape.columns().get(i).name())) {
                writable.clear();
                insertColumns = new byte[0];
                mayDelete = false;
                break;
            }
        }
        var anyEditable = new BitSet(columns);
        var deletable = new BitSet(size);
        for (int i = 0; i < completeCells.size(); i++) {
            BitSet cells = completeCells.get(i);
            List<Cell> row = result.rows().get(i);
            boolean primary = rules.hasPrimaryLocator(shape, row);
            boolean complete = cells.cardinality() == columns;
            boolean fullRow = fullRowEdits && complete && rules.canLocateFullRow(shape, row);
            if (mayDelete && primary && complete && (deleteTokens == null || deleteTokens.get(i) != null)
                    && rules.verifiableRow(shape, row)) deletable.set(i);
            if ((!primary && !fullRow) || (!includeCellFlags && !complete)) cells.clear();
            cells.and(writable);
            for (int col = cells.nextSetBit(0); col >= 0; col = cells.nextSetBit(col + 1)) {
                if (!rules.usableOriginal(shape.columns().get(col), row.get(col))) cells.clear(col);
            }
            anyEditable.or(cells);
        }
        int id = anyEditable.isEmpty() && deletable.isEmpty() ? 0
                : snapshots.cache(shape, result.rows(), completeCells, deletable, deleteTokens);
        out.writeInt(id);
        out.writeInt(id == 0 ? 0 : columns);
        if (id != 0) for (int i = 0; i < columns; i++) out.writeBoolean((includeCellFlags ? anyEditable : writable).get(i));
        if (includeSQL) text(out, statementSQL);
        if (includeCellFlags) {
            out.writeInt(id == 0 ? 0 : completeCells.size());
            if (id != 0) for (BitSet row : completeCells) {
                for (int i = 0; i < columns; i++) out.writeBoolean(row.get(i));
            }
        }
        if (includeMutations) {
            out.writeBoolean(insertColumns.length != 0);
            out.writeInt(insertColumns.length);
            out.write(insertColumns);
            boolean canDelete = id != 0 && !deletable.isEmpty();
            out.writeInt(canDelete ? result.rows().size() : 0);
            if (canDelete) for (int i = 0; i < result.rows().size(); i++) out.writeBoolean(deletable.get(i));
        }
        writeResult(out, result);
    }

    private String pageSQL(String select, String order, String projection, TableShape shape, int limit, int offset) {
        // These two integers come from bounded protocol fields, never from free-form SQL.
        return switch (session.engine) {
            case SQLSERVER, ORACLE -> select +
                    (session.engine == Engine.SQLSERVER && order.isEmpty() ? " ORDER BY (SELECT NULL)" : order) +
                    " OFFSET " + offset + " ROWS FETCH NEXT " + limit + " ROWS ONLY";
            case DM -> {
                // DM's Oracle-compatible ROWNUM avoids depending on a LIMIT compatibility mode.
                // Pick an internal alias that cannot shadow a real column, even on case-insensitive installations.
                var names = new HashSet<String>();
                for (Column column : shape.columns()) names.add(column.name().toUpperCase(Locale.ROOT));
                String rowNumber = "FS$ROWNUM";
                for (int i = 1; names.contains(rowNumber); i++) rowNumber = "FS$ROWNUM" + i;
                String alias = TableShape.quote(rowNumber, shape.quote());
                yield "SELECT " + projection + " FROM (SELECT fs_source.*, ROWNUM " + alias +
                        " FROM (" + select + order + ") fs_source WHERE ROWNUM <= " + (offset + limit) +
                        ") fs_page WHERE " + alias + " > " + offset + " ORDER BY " + alias;
            }
            case CLICKHOUSE, KINGBASE -> select + order + " LIMIT " + limit + " OFFSET " + offset;
            default -> select + order + " LIMIT ? OFFSET ?";
        };
    }

    private String filter(TableShape shape, Filter f, List<Object> bindings) throws Rejected {
        int index = bounded(f.column, 0, shape.columns().size() - 1);
        Column column = shape.columns().get(index);
        if (column.type() == ValueType.MYSQL_JSON && f.op != 9 && f.op != 10) throw new Rejected(ERROR_FILTER_VALUE);
        String name = shape.column(index);
        return switch (f.op) {
            case 9 -> name + " IS NULL";
            case 10 -> name + " IS NOT NULL";
            case 6, 7, 8, 12 -> {
                if (column.type() != ValueType.TEXT) throw new Rejected(ERROR_FILTER_VALUE);
                boolean clickHouse = session.engine == Engine.CLICKHOUSE;
                String value = clickHouse ? f.first.replace("\\", "\\\\").replace("%", "\\%").replace("_", "\\_") :
                        f.first.replace("!", "!!").replace("%", "!%").replace("_", "!_");
                if (session.engine == Engine.SQLSERVER) value = value.replace("[", "![");
                bindings.add((f.op == 7 ? "" : "%") + value + (f.op == 8 ? "" : "%"));
                yield name + (f.op == 12 ? " NOT LIKE ?" : " LIKE ?") + (clickHouse ? "" : " ESCAPE '!'");
            }
            case 11 -> {
                bindings.add(values.value(column, f.first));
                bindings.add(values.value(column, f.second));
                yield name + " BETWEEN ? AND ?";
            }
            default -> {
                bindings.add(values.value(column, f.first));
                yield name + switch (f.op) {
                    case 0 -> " = ?";
                    case 1 -> " <> ?";
                    case 2 -> " < ?";
                    case 3 -> " <= ?";
                    case 4 -> " > ?";
                    case 5 -> " >= ?";
                    default -> throw new Rejected(ERROR_INVALID);
                };
            }
        };
    }
}
