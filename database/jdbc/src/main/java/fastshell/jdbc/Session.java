package fastshell.jdbc;

import java.io.DataInputStream;
import java.io.IOException;
import java.sql.*;

import static fastshell.jdbc.Protocol.Rejected;

/** Owns the active connection and edit safety state for the life of the worker. */
final class Session {
    final Engine engine;
    private Connection connection;
    private String database;
    private boolean editsDisabled;

    Session(Engine engine) { this.engine = engine; }

    Connection connection() { return connection; }
    String database() { return database; }

    void connect(String host, int port, String database, String user, String password, int tls, DataInputStream in)
            throws IOException, SQLException, Rejected {
        var ca = ConnectionFactory.readCustomCa(engine, in, tls);
        connection = ConnectionFactory.open(engine, host, port, database, user, password, tls, ca);
        this.database = database;
    }

    void close() {
        if (connection != null) try { connection.close(); } catch (SQLException ignored) { }
    }

    // SQL BEGIN or session settings are not reliably reflected in JDBC getAutoCommit().
    void disableEdits() { editsDisabled = true; }

    boolean editContext() throws SQLException {
        return engine.supportsGridWrites() && !editsDisabled && connection.getAutoCommit() && !connection.isReadOnly();
    }

    PreparedStatement prepared(String sql) throws SQLException { return prepared(sql, false); }

    PreparedStatement prepared(String sql, boolean generatedKeys) throws SQLException {
        PreparedStatement statement = generatedKeys ? connection.prepareStatement(sql, Statement.RETURN_GENERATED_KEYS)
                : connection.prepareStatement(sql);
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
            // The native pipe deadline still terminates the worker, including stalled metadata calls.
        }
    }

    void discardEditConnection(SQLException failure) {
        editsDisabled = true;
        try { connection.close(); } catch (SQLException close) { failure.addSuppressed(close); }
        connection = null;
    }
}
