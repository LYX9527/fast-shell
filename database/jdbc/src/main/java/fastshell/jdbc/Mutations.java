package fastshell.jdbc;

import java.io.*;
import java.sql.*;
import java.util.*;

import fastshell.jdbc.Rows.Cell;
import fastshell.jdbc.Snapshots.Snapshot;
import fastshell.jdbc.TableShape.*;

import static fastshell.jdbc.MutationRules.*;
import static fastshell.jdbc.Protocol.*;
import static fastshell.jdbc.Rows.utf8Length;
import static fastshell.jdbc.Snapshots.SNAPSHOT_TTL;
import static fastshell.jdbc.TableShape.baseTable;
import static fastshell.jdbc.Values.decimal;
import static fastshell.jdbc.Values.sameValue;

/** Plans and verifies cell edits and row mutations, and owns their transaction boundaries. */
final class Mutations {
    private static final Set<String> MUTATION_CONFLICT_STATES = Set.of("40001", "40P01", "42P01", "42703", "42S02", "42S22", "55P03");

    private record Edit(TableShape shape, List<Cell> row, List<Object> keys, int column, Object value, Object expected,
                        String where, String sql) {}
    private sealed interface Mutation permits Insert, Delete {
        TableShape shape();
        String sql();
    }
    private record Insert(TableShape shape, Map<Integer, Object> supplied, String sql) implements Mutation {}
    private record DeleteRow(List<Cell> originals, List<Object> keys, String token) {}
    private record Delete(TableShape shape, List<DeleteRow> rows, String where, String sql, long snapshotCreatedAt) implements Mutation {}
    private record MutationPlan(int applyOp, byte[] payload, Mutation mutation, long createdAt) {}

    private final Session session;
    private final Catalog catalog;
    private final Snapshots snapshots;
    private final Values values;
    private final Rows rowReader;
    private final MutationRules rules;
    private MutationPlan mutationPlan;

    Mutations(Session session, Catalog catalog, Snapshots snapshots, Values values, Rows rowReader, MutationRules rules) {
        this.session = session;
        this.catalog = catalog;
        this.snapshots = snapshots;
        this.values = values;
        this.rowReader = rowReader;
        this.rules = rules;
    }

    void clearPlan() { mutationPlan = null; }

    void clearBrowseState() {
        snapshots.clear();
        mutationPlan = null;
    }

    void mutate(DataInputStream in, DataOutputStream out, int op) throws IOException, SQLException, Rejected {
        MutationPlan pending = mutationPlan;
        mutationPlan = null; // Never retry or replay an apply, including after a failed transaction.
        if (!session.editContext()) throw new Rejected(ERROR_MUTATION_UNAVAILABLE);
        byte[] payload = in.readAllBytes();
        boolean apply = op == APPLY_INSERT || op == APPLY_DELETE;
        try {
            if (apply) {
                if (pending == null || pending.applyOp != op || !Arrays.equals(payload, pending.payload)
                        || System.nanoTime() - pending.createdAt > SNAPSHOT_TTL) {
                    throw new Rejected(ERROR_EDIT_SNAPSHOT);
                }
                clearBrowseState();
                out.writeLong(applyMutation(pending.mutation));
            } else {
                session.connection().clearWarnings();
                var input = new DataInputStream(new ByteArrayInputStream(payload));
                Mutation mutation = op == PLAN_INSERT ? planInsert(input) : planDelete(input);
                rejectWarnings(null, null);
                text(out, mutation.sql());
                // Planning a delete must not extend the lifetime of its browse snapshot.
                long createdAt = mutation instanceof Delete delete ? delete.snapshotCreatedAt : System.nanoTime();
                mutationPlan = new MutationPlan(op == PLAN_INSERT ? APPLY_INSERT : APPLY_DELETE, payload, mutation, createdAt);
            }
        } catch (EOFException ex) {
            throw new Rejected(ERROR_INVALID);
        } catch (SQLException ex) {
            if (ex.getSQLState() != null && MUTATION_CONFLICT_STATES.contains(ex.getSQLState())) {
                throw new Rejected(ERROR_EDIT_CONFLICT);
            }
            throw ex;
        }
    }

    private Insert planInsert(DataInputStream in) throws IOException, SQLException, Rejected {
        ObjectRef object = catalog.object(in.readInt());
        if (!baseTable(object)) throw new Rejected(ERROR_MUTATION_UNAVAILABLE);
        int count = bounded(in.readInt(), 0, COL_MAX);
        TableShape shape = catalog.shape(object);
        byte[] columns = rules.insertColumns(shape);
        if (columns.length == 0 || !rules.completeMutationShape(shape)) throw new Rejected(ERROR_MUTATION_UNAVAILABLE);
        var supplied = new TreeMap<Integer, Object>();
        for (int n = 0; n < count; n++) {
            int col = bounded(in.readInt(), 0, columns.length - 1);
            if (supplied.containsKey(col)) throw new Rejected(ERROR_INVALID);
            boolean isNull = bool(in);
            if ((columns[col] & INSERT_VALUE) == 0) throw new Rejected(ERROR_MUTATION_UNAVAILABLE);
            if (isNull && (columns[col] & INSERT_NULL) == 0) throw new Rejected(ERROR_INSERT_REQUIRED);
            Column column = shape.columns().get(col);
            String input = isNull ? null : text(in, VALUE_MAX);
            Object typed = isNull ? null : values.value(column, input);
            if ((typed instanceof Float f && f == 0.0f || typed instanceof Double d && d == 0.0)
                    && decimal(input).signum() != 0) throw new Rejected(ERROR_FILTER_VALUE);
            supplied.put(col, typed);
        }
        requireEnd(in);
        for (int i = 0; i < columns.length; i++) {
            if ((columns[i] & INSERT_OMIT) == 0 && !supplied.containsKey(i)) throw new Rejected(ERROR_INSERT_REQUIRED);
        }
        String sql = "INSERT INTO " + shape.qualified();
        if (supplied.isEmpty()) sql += session.engine.isMySqlFamily() ? " () VALUES ()" : " DEFAULT VALUES";
        else {
            String names = String.join(", ", supplied.keySet().stream().map(shape::column).toList());
            sql += " (" + names + ") VALUES (" + String.join(", ", Collections.nCopies(count, "?")) + ")";
        }
        if (session.engine == Engine.POSTGRES) {
            // Keep the physical tuple location to check AFTER triggers did not subsequently
            // delete or replace the tuple. Only regular PostgreSQL tables reach this path.
            var returning = new StringJoiner(", ");
            for (int col : supplied.keySet()) returning.add(shape.projection(col));
            returning.add("ctid");
            sql += " RETURNING " + returning;
        }
        return new Insert(shape, Collections.unmodifiableMap(supplied), sql);
    }

    private Delete planDelete(DataInputStream in) throws IOException, SQLException, Rejected {
        int id = in.readInt();
        int count = bounded(in.readInt(), 1, 200);
        var indices = new BitSet(200);
        for (int n = 0; n < count; n++) {
            int row = bounded(in.readInt(), 0, 199);
            if (indices.get(row)) throw new Rejected(ERROR_INVALID);
            indices.set(row);
        }
        requireEnd(in);
        Snapshot snapshot = snapshots.get(id);
        if (snapshot == null || System.nanoTime() - snapshot.createdAt() > SNAPSHOT_TTL) {
            snapshots.remove(id);
            throw new Rejected(ERROR_EDIT_SNAPSHOT);
        }
        TableShape shape = snapshot.shape();
        var rows = new ArrayList<DeleteRow>(count);
        for (int row = indices.nextSetBit(0); row >= 0; row = indices.nextSetBit(row + 1)) {
            if (!snapshot.deletable().get(row)) throw new Rejected(ERROR_MUTATION_UNAVAILABLE);
            List<Cell> originals = snapshot.rows().get(row);
            String token = snapshot.deleteTokens() == null ? null : snapshot.deleteTokens().get(row);
            rows.add(new DeleteRow(originals, values.keys(shape, originals), token));
        }
        String where = keyWhere(shape);
        var delete = new Delete(shape, rows, where, "DELETE FROM " + editSource(session.engine, shape) + " WHERE " + where,
                snapshot.createdAt());
        verifyMutationShape(shape);
        try (var verify = deleteVerification(delete, false)) {
            for (DeleteRow row : rows) verifyDeleteRow(shape, verify, row);
        }
        return delete;
    }

    private static String keyWhere(TableShape shape) {
        return String.join(" AND ", shape.key().stream().map(i -> shape.column(i) + " = ?").toList());
    }

    private void verifyMutationShape(TableShape expected) throws SQLException, Rejected {
        final TableShape current;
        try { current = catalog.shape(expected.object()); }
        catch (Rejected ex) { throw new Rejected(ERROR_EDIT_CONFLICT); }
        if (!expected.equals(current) || !rules.completeMutationShape(current)) throw new Rejected(ERROR_EDIT_CONFLICT);
    }

    private void lockMutationRelation(TableShape shape) throws SQLException, Rejected {
        if (session.engine == Engine.POSTGRES) {
            try (var statement = session.prepared("LOCK TABLE ONLY " + shape.qualified() + " IN ROW EXCLUSIVE MODE")) {
                statement.execute();
                rejectWarnings(statement, null);
            }
        } else {
            // Even LIMIT 0 resolves and opens the table; its metadata lock is held to transaction end.
            try (var statement = session.prepared("SELECT 1 FROM " + shape.qualified() + " LIMIT 0"); var rows = statement.executeQuery()) {
                rejectWarnings(statement, rows);
            }
        }
    }

    private long applyMutation(Mutation mutation) throws SQLException, Rejected, IOException {
        int restoreIsolation = Connection.TRANSACTION_NONE;
        try {
            session.connection().clearWarnings();
            if (session.engine.isMySqlFamily() && mutation instanceof Insert insert && generatedKey(insert.shape) < 0) {
                // Lock the gap where the explicit key will go. Otherwise an INSERT trigger that
                // redirects the key could make a concurrent insert look like our own read-back.
                int isolation = session.connection().getTransactionIsolation();
                if (isolation != Connection.TRANSACTION_REPEATABLE_READ && isolation != Connection.TRANSACTION_SERIALIZABLE) {
                    if (isolation == Connection.TRANSACTION_NONE) throw new Rejected(ERROR_MUTATION_UNAVAILABLE);
                    session.connection().setTransactionIsolation(Connection.TRANSACTION_REPEATABLE_READ);
                    restoreIsolation = isolation;
                }
            }
            session.connection().setAutoCommit(false);
        } catch (SQLException ex) { session.discardEditConnection(ex); throw ex; }
        boolean committed = false;
        try {
            lockMutationRelation(mutation.shape());
            verifyMutationShape(mutation.shape());
            long affected = switch (mutation) {
                case Insert insert -> applyInsert(insert);
                case Delete delete -> applyDelete(delete);
            };
            rejectWarnings(null, null);
            session.connection().commit();
            committed = true;
            return affected;
        } finally {
            try {
                if (!committed) session.connection().rollback();
                session.connection().setAutoCommit(true);
                if (restoreIsolation != Connection.TRANSACTION_NONE) session.connection().setTransactionIsolation(restoreIsolation);
            } catch (SQLException ex) {
                // Do not accidentally commit via setAutoCommit(true) after a failed rollback.
                session.discardEditConnection(ex);
                if (!committed) throw ex;
            }
        }
    }

    private void rejectWarnings(Statement statement, ResultSet rows) throws SQLException, Rejected {
        if ((rows != null && rows.getWarnings() != null) || (statement != null && statement.getWarnings() != null)
                || session.connection().getWarnings() != null) throw new Rejected(ERROR_EDIT_CONFLICT);
    }

    private long applyInsert(Insert insert) throws SQLException, Rejected, IOException {
        TableShape shape = insert.shape;
        if (session.engine == Engine.POSTGRES) {
            String tuple;
            try (var statement = session.prepared(insert.sql)) {
                values.bindKeys(statement, 1, new ArrayList<>(insert.supplied.values()));
                try (var rows = statement.executeQuery()) {
                    if (!rows.next()) throw new Rejected(ERROR_EDIT_CONFLICT);
                    verifyInsertedValues(insert, rows);
                    tuple = rows.getString(insert.supplied.size() + 1);
                    if (tuple == null || rows.next()) throw new Rejected(ERROR_EDIT_CONFLICT);
                    rejectWarnings(statement, rows);
                }
            }
            flushDeferredConstraints();
            String condition = "ctid = CAST(? AS pg_catalog.tid)";
            verifyInsertedRow(insert, "ONLY " + shape.qualified(), condition, List.of(tuple), false);
        } else {
            int generated = generatedKey(shape);
            var keyValues = new ArrayList<Object>();
            String where = keyWhere(shape);
            for (int key : shape.key()) keyValues.add(insert.supplied.get(key));
            if (generated < 0) {
                try (var missing = missingRowStatement(shape.qualified(), where)) { requireMissingRow(missing, keyValues); }
            }
            try (var statement = session.prepared(insert.sql, generated >= 0)) {
                values.bindKeys(statement, 1, new ArrayList<>(insert.supplied.values()));
                if (statement.executeLargeUpdate() != 1) throw new Rejected(ERROR_EDIT_CONFLICT);
                rejectWarnings(statement, null);
                if (generated >= 0) {
                    try (var keys = statement.getGeneratedKeys()) {
                        if (!keys.next()) throw new Rejected(ERROR_EDIT_CONFLICT);
                        String key = keys.getString(1);
                        if (key == null || keys.next()) throw new Rejected(ERROR_EDIT_CONFLICT);
                        Object value;
                        try { value = values.value(shape.columns().get(generated), key); }
                        catch (Rejected ex) { throw new Rejected(ERROR_EDIT_CONFLICT); }
                        keyValues.set(shape.key().indexOf(generated), value);
                        rejectWarnings(statement, keys);
                    }
                }
            }
            verifyInsertedRow(insert, shape.qualified(), where, keyValues, true);
        }
        return 1;
    }

    private static int generatedKey(TableShape shape) {
        for (int key : shape.key()) if (shape.columns().get(key).generatedKey()) return key;
        return -1;
    }

    private void verifyInsertedRow(Insert insert, String relation, String where, List<Object> locator, boolean lock)
            throws SQLException, Rejected, IOException {
        String columns = insert.supplied.isEmpty() ? "1" :
                String.join(", ", insert.supplied.keySet().stream().map(insert.shape::projection).toList());
        String sql = "SELECT " + columns + " FROM " + relation + " WHERE " + where + " LIMIT 2" + (lock ? " FOR UPDATE" : "");
        try (var statement = session.prepared(sql)) {
            values.bindKeys(statement, 1, locator);
            try (var rows = statement.executeQuery()) {
                if (!rows.next()) throw new Rejected(ERROR_EDIT_CONFLICT);
                verifyInsertedValues(insert, rows);
                if (rows.next()) throw new Rejected(ERROR_EDIT_CONFLICT);
                rejectWarnings(statement, rows);
            }
        }
    }

    private void verifyInsertedValues(Insert insert, ResultSet rows) throws SQLException, Rejected, IOException {
        var metadata = rows.getMetaData();
        int i = 1;
        for (var entry : insert.supplied.entrySet()) {
            Cell current = rowReader.readCell(rows, metadata.getColumnType(i), i++, VALUE_MAX);
            if (current.kind() == 3 || current.kind() == 4) throw new Rejected(ERROR_EDIT_CONFLICT);
            Object stored;
            try {
                stored = current.kind() == 2 ? null : values.value(insert.shape.columns().get(entry.getKey()), current.value());
            } catch (Rejected ex) { throw new Rejected(ERROR_EDIT_CONFLICT); }
            if (!sameValue(entry.getValue(), stored)) throw new Rejected(ERROR_EDIT_CONFLICT);
        }
    }

    private long applyDelete(Delete delete) throws SQLException, Rejected, IOException {
        try (var verify = deleteVerification(delete, true); var statement = session.prepared(delete.sql)) {
            for (DeleteRow row : delete.rows) verifyDeleteRow(delete.shape, verify, row);
            boolean first = true;
            for (DeleteRow row : delete.rows) {
                // An earlier delete's trigger may have modified another selected row despite the locks.
                if (!first) verifyDeleteRow(delete.shape, verify, row);
                first = false;
                values.bindKeys(statement, 1, row.keys);
                if (statement.executeLargeUpdate() != 1) throw new Rejected(ERROR_EDIT_CONFLICT);
                rejectWarnings(statement, null);
            }
        }
        flushDeferredConstraints();
        try (var missing = missingRowStatement(editSource(session.engine, delete.shape), delete.where)) {
            for (DeleteRow row : delete.rows) requireMissingRow(missing, row.keys);
        }
        return delete.rows.size();
    }

    private void flushDeferredConstraints() throws SQLException, Rejected {
        if (session.engine != Engine.POSTGRES) return;
        // Fire deferred constraint triggers before validating the final state, not implicitly at commit.
        try (var statement = session.prepared("SET CONSTRAINTS ALL IMMEDIATE")) {
            statement.execute();
            rejectWarnings(statement, null);
        }
    }

    private PreparedStatement deleteVerification(Delete delete, boolean lock) throws SQLException {
        TableShape shape = delete.shape;
        var projection = new StringJoiner(", ");
        for (int i = 0; i < shape.columns().size(); i++) projection.add(shape.projection(i));
        if (delete.rows.getFirst().token != null) projection.add(rules.deleteToken(shape));
        String sql = "SELECT " + projection + " FROM " + editSource(session.engine, shape) + " WHERE " + delete.where + " LIMIT 2"
                + (lock ? " FOR UPDATE" : "");
        return session.prepared(sql);
    }

    private void verifyDeleteRow(TableShape shape, PreparedStatement statement, DeleteRow row) throws SQLException, Rejected, IOException {
        values.bindKeys(statement, 1, row.keys);
        try (var rows = statement.executeQuery()) {
            if (!rows.next()) throw new Rejected(ERROR_EDIT_CONFLICT);
            var metadata = rows.getMetaData();
            for (int i = 1; i <= shape.columns().size(); i++) {
                Cell current = rowReader.readCell(rows, metadata.getColumnType(i), i, CELL_MAX);
                if (!current.equals(row.originals.get(i - 1))) throw new Rejected(ERROR_EDIT_CONFLICT);
            }
            if (row.token != null && !row.token.equals(rows.getString(shape.columns().size() + 1))) {
                throw new Rejected(ERROR_EDIT_CONFLICT);
            }
            if (rows.next()) throw new Rejected(ERROR_EDIT_CONFLICT);
            rejectWarnings(statement, rows);
        }
    }

    private PreparedStatement missingRowStatement(String relation, String where) throws SQLException {
        return session.prepared("SELECT 1 FROM " + relation + " WHERE " + where + " LIMIT 1 FOR UPDATE");
    }

    private void requireMissingRow(PreparedStatement statement, List<Object> locator) throws SQLException, Rejected {
        values.bindKeys(statement, 1, locator);
        try (var rows = statement.executeQuery()) {
            if (rows.next()) throw new Rejected(ERROR_EDIT_CONFLICT);
            rejectWarnings(statement, rows);
        }
    }

    void edit(DataInputStream in, DataOutputStream out, boolean apply) throws IOException, SQLException, Rejected {
        int id, rowIndex, columnIndex;
        boolean isNull;
        String replacement;
        try {
            id = in.readInt();
            rowIndex = in.readInt();
            columnIndex = in.readInt();
            isNull = bool(in);
            replacement = text(in, CELL_MAX, true);
            requireEnd(in);
        } catch (EOFException ex) { throw new Rejected(ERROR_INVALID); }
        Snapshot snapshot = snapshots.get(id);
        if (id <= 0 || !session.editContext()) {
            snapshots.remove(id);
            throw new Rejected(ERROR_EDIT_UNAVAILABLE);
        }
        if (snapshot == null || System.nanoTime() - snapshot.createdAt() > SNAPSHOT_TTL) {
            snapshots.remove(id);
            throw new Rejected(ERROR_EDIT_SNAPSHOT);
        }
        TableShape shape = snapshot.shape();
        if (rowIndex < 0 || rowIndex >= snapshot.rows().size() || columnIndex < 0 || columnIndex >= shape.columns().size()
                || !snapshot.eligible().get(rowIndex).get(columnIndex)) {
            throw new Rejected(ERROR_EDIT_UNAVAILABLE);
        }
        Column column = shape.columns().get(columnIndex);
        List<Cell> row = snapshot.rows().get(rowIndex);
        if (isNull && (!column.nullable() || !replacement.isEmpty())) throw new Rejected(ERROR_FILTER_VALUE);
        boolean longText = column.type() == ValueType.TEXT || column.type() == ValueType.MYSQL_JSON;
        if (!longText && (utf8Length(replacement) > VALUE_MAX || replacement.indexOf(0) >= 0)) throw new Rejected(ERROR_FILTER_VALUE);
        Object replacementValue = isNull ? null : values.value(column, replacement);
        Object expected = !isNull && column.type() == ValueType.MYSQL_JSON ? normalizeMySQLJSON(replacement) : replacementValue;
        boolean fullRow = !rules.hasPrimaryLocator(shape, row);
        if (!rules.writable(shape, columnIndex) || (fullRow && (!session.engine.isMySqlFamily() || !shape.mutationTable() || !rules.canLocateFullRow(shape, row)))) {
            throw new Rejected(ERROR_EDIT_UNAVAILABLE);
        }
        String where = fullRow ? MySqlDialect.fullRowWhere(shape) : keyWhere(shape);
        var edit = new Edit(shape, row, fullRow ? fullRowValues(shape, row) : values.keys(shape, row), columnIndex, replacementValue, expected, where,
                "UPDATE " + editSource(session.engine, shape) + " SET " + shape.column(columnIndex) + " = ? WHERE " + where + (fullRow ? " LIMIT 1" : ""));
        try {
            if (apply) {
                // Full-row matches are checked in the transaction. Known wholly rolled-back matches
                // can be corrected without requiring the user to discard the draft.
                out.writeLong(fullRow ? applyFullRowEdit(edit) : applyEdit(edit));
                snapshots.clear();
            } else {
                if (fullRow) {
                    verifyMutationShape(shape);
                    verifyFullRow(edit, edit.keys, false, false);
                } else {
                    verifyShape(edit);
                    verifyEditRow(edit, edit.keys, false, false);
                }
                text(out, edit.sql);
            }
        } catch (SQLException ex) {
            if (apply) snapshots.clear();
            String state = ex.getSQLState();
            if (state != null && MUTATION_CONFLICT_STATES.contains(state)) {
                snapshots.remove(id);
                throw new Rejected(ERROR_EDIT_CONFLICT);
            }
            throw ex;
        } catch (Rejected ex) {
            if (ex.code == ERROR_EDIT_CONFLICT) snapshots.remove(id);
            throw ex;
        }
    }

    private List<Object> fullRowValues(TableShape shape, List<Cell> row) throws Rejected {
        var bindings = new ArrayList<Object>(row.size());
        for (int i = 0; i < row.size(); i++) {
            Cell cell = row.get(i);
            bindings.add(cell.kind() == 2 ? null : values.value(shape.columns().get(i), cell.value()));
        }
        return bindings;
    }

    private int beginCellTransaction(boolean gapLocks) throws SQLException, Rejected {
        int restoreIsolation = Connection.TRANSACTION_NONE;
        try {
            if (gapLocks) {
                int isolation = session.connection().getTransactionIsolation();
                if (isolation == Connection.TRANSACTION_NONE) throw new Rejected(ERROR_EDIT_UNAVAILABLE);
                if (isolation != Connection.TRANSACTION_REPEATABLE_READ && isolation != Connection.TRANSACTION_SERIALIZABLE) {
                    session.connection().setTransactionIsolation(Connection.TRANSACTION_REPEATABLE_READ);
                    restoreIsolation = isolation;
                }
            }
            session.connection().clearWarnings();
            session.connection().setAutoCommit(false);
            return restoreIsolation;
        } catch (SQLException ex) { session.discardEditConnection(ex); throw ex; }
    }

    private void endCellTransaction(boolean committed, int restoreIsolation) throws SQLException {
        try {
            if (!committed) session.connection().rollback();
            session.connection().setAutoCommit(true);
            if (restoreIsolation != Connection.TRANSACTION_NONE) session.connection().setTransactionIsolation(restoreIsolation);
        } catch (SQLException ex) {
            session.discardEditConnection(ex);
            if (!committed) throw ex;
        }
    }

    private long applyFullRowEdit(Edit edit) throws SQLException, Rejected {
        int restoreIsolation = beginCellTransaction(true);
        boolean committed = false;
        try {
            lockMutationRelation(edit.shape);
            verifyMutationShape(edit.shape);
            verifyFullRow(edit, edit.keys, false, true);
            var updatedKeys = new ArrayList<>(edit.keys);
            Object old = updatedKeys.set(edit.column, edit.expected);
            if (!sameValue(old, edit.expected)) {
                // Lock the expected destination too. A pre-existing match must not be mistaken
                // for our own write if a trigger diverts the update to a different value.
                try (var statement = missingRowStatement(editSource(session.engine, edit.shape), edit.where)) {
                    values.bindKeys(statement, 1, updatedKeys);
                    try (var rows = statement.executeQuery()) {
                        if (rows.next()) throw new Rejected(ERROR_EDIT_DUPLICATE);
                        rejectWarnings(statement, rows);
                    }
                }
            }
            try (var statement = session.prepared(edit.sql)) {
                values.bind(statement, 1, edit.value);
                values.bindKeys(statement, 2, edit.keys);
                if (statement.executeLargeUpdate() != 1) throw new Rejected(ERROR_EDIT_CONFLICT);
                rejectWarnings(statement, null);
            }
            verifyFullRow(edit, updatedKeys, true, true);
            session.connection().commit();
            committed = true;
            return 1;
        } finally {
            endCellTransaction(committed, restoreIsolation);
        }
    }

    private void verifyFullRow(Edit edit, List<Object> locator, boolean updated, boolean lock) throws SQLException, Rejected {
        var projection = new StringJoiner(", ");
        for (int i = 0; i < edit.row.size(); i++) projection.add(edit.shape.projection(i));
        String sql = "SELECT " + projection + " FROM " + editSource(session.engine, edit.shape) + " WHERE " + edit.where + " LIMIT 2"
                + (lock ? " FOR UPDATE" : "");
        try (var statement = session.prepared(sql)) {
            values.bindKeys(statement, 1, locator);
            try (var rows = statement.executeQuery()) {
                if (!rows.next()) throw new Rejected(ERROR_EDIT_CONFLICT);
                var metadata = rows.getMetaData();
                for (int i = 0; i < edit.row.size(); i++) {
                    Cell current = rowReader.readCell(rows, metadata.getColumnType(i + 1), i + 1, CELL_MAX);
                    if (updated && i == edit.column) {
                        if (current.kind() == 3 || current.kind() == 4) throw new Rejected(ERROR_EDIT_CONFLICT);
                        Object stored;
                        try { stored = current.kind() == 2 ? null : values.value(edit.shape.columns().get(i), current.value()); }
                        catch (Rejected ex) { throw new Rejected(ERROR_EDIT_CONFLICT); }
                        if (!sameValue(edit.expected, stored)) throw new Rejected(ERROR_EDIT_CONFLICT);
                    } else if (!current.equals(edit.row.get(i))) {
                        throw new Rejected(ERROR_EDIT_CONFLICT);
                    }
                }
                if (rows.next()) throw new Rejected(updated ? ERROR_EDIT_CONFLICT : ERROR_EDIT_AMBIGUOUS);
                rejectWarnings(statement, rows);
            }
        }
    }

    private String normalizeMySQLJSON(String replacement) throws SQLException, Rejected, IOException {
        // MySQL stores native JSON in binary form; its own parser determines whitespace and key order.
        // Bind the user's text unchanged and verify the resulting value against that same normalization.
        try (var statement = session.prepared("SELECT CAST(CAST(? AS JSON) AS CHAR CHARACTER SET utf8mb4)")) {
            statement.setString(1, replacement);
            try (var rows = statement.executeQuery()) {
                if (!rows.next()) throw new Rejected(ERROR_FILTER_VALUE);
                Cell normalized = rowReader.readCell(rows, Types.VARCHAR, 1, CELL_MAX);
                if (normalized.kind() == 4) throw new Rejected(ERROR_GRID_ROW_SIZE);
                rejectWarnings(statement, rows);
                return normalized.value();
            }
        } catch (SQLException ex) {
            if (ex.getErrorCode() == 3140 || ex.getErrorCode() == 3141) throw new Rejected(ERROR_FILTER_VALUE);
            throw ex;
        }
    }

    private void verifyShape(Edit edit) throws SQLException, Rejected {
        final TableShape current;
        try { current = catalog.shape(edit.shape.object()); }
        catch (Rejected ex) { throw new Rejected(ERROR_EDIT_CONFLICT); }
        if (!edit.shape.equals(current)) throw new Rejected(ERROR_EDIT_CONFLICT);
    }

    private long applyEdit(Edit edit) throws SQLException, Rejected, IOException {
        // Only a pristine, idle browse session can enter here. Never commit or toggle
        // auto-commit on an unrelated JDBC or raw-SQL transaction.
        int keyPosition = edit.shape.key().indexOf(edit.column);
        int restoreIsolation = beginCellTransaction(keyPosition >= 0);
        boolean committed = false;
        try {
            verifyEditRow(edit, edit.keys, true, false); // Holds the row and relation locks until commit/rollback.
            verifyShape(edit); // Recheck identity, full PK, columns and InnoDB under the relation lock.
            List<Object> resultKeys = edit.keys;
            if (keyPosition >= 0) {
                resultKeys = new ArrayList<>(edit.keys);
                resultKeys.set(keyPosition, edit.expected);
                verifyKeyDestination(edit, resultKeys);
            }
            long affected;
            try (var statement = session.prepared(edit.sql)) {
                values.bind(statement, 1, edit.value);
                values.bindKeys(statement, 2, edit.keys);
                affected = statement.executeLargeUpdate();
                if (affected != 1 || statement.getWarnings() != null) throw new Rejected(ERROR_EDIT_CONFLICT);
            }
            // In permissive SQL modes, reject silent coercion or substitution rather than
            // committing a different value from the requested correction.
            flushDeferredConstraints();
            verifyEditRow(edit, resultKeys, false, true);
            session.connection().commit();
            committed = true;
            return affected;
        } finally {
            endCellTransaction(committed, restoreIsolation);
        }
    }

    private void verifyKeyDestination(Edit edit, List<Object> resultKeys) throws SQLException, Rejected {
        var columns = new StringJoiner(", ");
        for (int key : edit.shape.key()) columns.add(edit.shape.projection(key));
        String sql = "SELECT " + columns + " FROM " + editSource(session.engine, edit.shape) + " WHERE " + edit.where + " LIMIT 2 FOR UPDATE";
        try (var statement = session.prepared(sql)) {
            values.bindKeys(statement, 1, resultKeys);
            try (var result = statement.executeQuery()) {
                if (result.next()) {
                    var metadata = result.getMetaData();
                    int i = 1;
                    for (int key : edit.shape.key()) {
                        Cell current = rowReader.readCell(result, metadata.getColumnType(i), i++, 4 * TEXT_MAX);
                        if (!current.equals(edit.row.get(key))) throw new Rejected(ERROR_EDIT_DUPLICATE);
                    }
                    if (result.next()) throw new Rejected(ERROR_EDIT_DUPLICATE);
                }
                rejectWarnings(statement, result);
            }
        }
    }

    private void verifyEditRow(Edit edit, List<Object> locator, boolean lock, boolean checkReplacement) throws SQLException, Rejected, IOException {
        TableShape shape = edit.shape;
        var projection = new StringJoiner(", ");
        for (int key : shape.key()) projection.add(shape.projection(key));
        projection.add(shape.projection(edit.column));
        String sql = "SELECT " + projection + " FROM " + editSource(session.engine, shape) + " WHERE " + edit.where + " LIMIT 2"
                + (lock ? " FOR UPDATE" : "");
        try (var statement = session.prepared(sql)) {
            values.bindKeys(statement, 1, locator);
            try (var result = statement.executeQuery()) {
                if (!result.next()) throw new Rejected(ERROR_EDIT_CONFLICT);
                var metadata = result.getMetaData();
                int i = 1;
                for (int key : shape.key()) {
                    if (checkReplacement && key == edit.column) { i++; continue; } // Checked in the target projection below.
                    Cell current = rowReader.readCell(result, metadata.getColumnType(i), i++, 4 * TEXT_MAX);
                    if (!current.equals(edit.row.get(key))) throw new Rejected(ERROR_EDIT_CONFLICT);
                }
                Cell current = rowReader.readCell(result, metadata.getColumnType(i), i, CELL_MAX);
                if (current.kind() == 4 || result.next()) throw new Rejected(ERROR_EDIT_CONFLICT);
                rejectWarnings(statement, result);
                if (!checkReplacement) {
                    if (!current.equals(edit.row.get(edit.column))) throw new Rejected(ERROR_EDIT_CONFLICT);
                } else {
                    Object stored;
                    try { stored = current.kind() == 2 ? null : values.value(shape.columns().get(edit.column), current.value()); }
                    catch (Rejected ex) { throw new Rejected(ERROR_EDIT_CONFLICT); }
                    if (!sameValue(edit.expected, stored)) throw new Rejected(ERROR_EDIT_CONFLICT);
                }
            }
        }
    }
}
