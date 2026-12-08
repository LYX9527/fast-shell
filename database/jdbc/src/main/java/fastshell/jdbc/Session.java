package fastshell.jdbc;

import java.io.DataInputStream;
import java.io.IOException;
import java.sql.*;

import static fastshell.jdbc.Protocol.Rejected;

/** JDBC state owned by the lane, with a separate synchronized handoff for cancellation. */
final class Session {
    final Engine engine;
    private Connection connection;
    private String database;
    private boolean editsDisabled;

    private Connection owned; // Includes a connection that is still being initialized or validated.
    private Statement activeStatement;
    private volatile boolean cancelled;

    record Cancellation(Connection connection, Statement statement) {}

    record TrackedStatement<S extends Statement>(Session session, S statement) implements AutoCloseable {
        @Override public void close() throws SQLException {
            try { statement.close(); }
            finally { session.untrack(statement); }
        }
    }

    Session(Engine engine) { this.engine = engine; }

    boolean connected() { return connection != null; }
    String database() { return database; }

    void checkCancelled() throws SQLException {
        if (cancelled) throw new SQLException("Connection closed", "08003");
    }

    Connection connection() throws SQLException {
        checkCancelled();
        return connection;
    }

    void connect(String host, int port, String database, String user, String password, int tls, DataInputStream in)
            throws IOException, SQLException, Rejected {
        var ca = ConnectionFactory.readCustomCa(engine, in, tls);
        connection = ConnectionFactory.open(this, host, port, database, user, password, tls, ca);
        this.database = database;
    }

    // These handoffs must not call into JDBC while holding the monitor (the pipe reader can call cancel).
    synchronized boolean track(Connection opened) {
        if (cancelled) return false;
        owned = opened;
        return true;
    }

    synchronized Cancellation cancel() {
        cancelled = true;
        var cancellation = new Cancellation(owned, activeStatement);
        owned = null;
        activeStatement = null;
        return cancellation;
    }

    <S extends Statement> TrackedStatement<S> trackStatement(S statement) throws SQLException {
        synchronized (this) {
            if (!cancelled) {
                activeStatement = statement;
                return new TrackedStatement<>(this, statement);
            }
        }
        try (statement) { throw new SQLException("Connection closed", "08003"); }
    }

    private synchronized void untrack(Statement statement) {
        if (activeStatement == statement) activeStatement = null;
    }

    static void cancelStatement(Statement statement) {
        try { statement.cancel(); } catch (SQLException | LinkageError | RuntimeException ignored) { }
    }

    void closeTracked(Connection opened) throws SQLException {
        synchronized (this) { if (owned != opened) return; }
        // Leave it tracked while close runs so cancellation can still try to abort a stuck close.
        opened.close();
        synchronized (this) { if (owned == opened) owned = null; }
    }

    static void abort(Connection opened) {
        try {
            // Run driver cleanup callbacks here, not on the pipe reader or a request executor.
            opened.abort(Runnable::run);
            if (opened.isClosed()) return;
        } catch (SQLException | LinkageError | RuntimeException ignored) { }
        try { opened.close(); } catch (SQLException | LinkageError | RuntimeException ignored) { }
    }

    void close() {
        if (connection == null) return;
        try { closeTracked(connection); }
        catch (SQLException ignored) { }
        finally { connection = null; }
    }

    // SQL BEGIN or session settings are not reliably reflected in JDBC getAutoCommit().
    void disableEdits() { editsDisabled = true; }

    boolean editContext() throws SQLException {
        return engine.supportsGridWrites() && !editsDisabled && connection().getAutoCommit() && !connection().isReadOnly();
    }

    PreparedStatement prepared(String sql) throws SQLException { return prepared(sql, false); }

    PreparedStatement prepared(String sql, boolean generatedKeys) throws SQLException {
        var opened = connection();
        PreparedStatement statement = generatedKeys ? opened.prepareStatement(sql, Statement.RETURN_GENERATED_KEYS)
                : opened.prepareStatement(sql);
        try {
            queryTimeout(statement);
            return statement;
        } catch (SQLException ex) {
            try { statement.close(); } catch (SQLException close) { ex.addSuppressed(close); }
            throw ex;
        }
    }

    void queryTimeout(Statement statement) throws SQLException {
        try { statement.setQueryTimeout(15); }
        catch (SQLFeatureNotSupportedException ex) {
            if (!engine.importedDriver()) throw ex;
            // The host can still cancel the lane on its pipe deadline, including stalled metadata calls.
        }
    }

    void discardEditConnection(SQLException failure) {
        editsDisabled = true;
        try { closeTracked(connection); } catch (SQLException close) { failure.addSuppressed(close); }
        connection = null;
    }
}
