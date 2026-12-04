package fastshell.jdbc;

import java.io.DataInputStream;
import java.io.IOException;
import java.sql.*;

import static fastshell.jdbc.Protocol.Rejected;

/** Owns the active connection and edit safety state for the life of the worker. */
final class Session {
    final Engine engine;
    private Connection connection;
    private boolean editsDisabled;

    Session(Engine engine) { this.engine = engine; }

    Connection connection() { return connection; }

    void connect(String host, int port, String database, String user, String password, int tls, DataInputStream in)
            throws IOException, SQLException, Rejected {
        var ca = ConnectionFactory.readCustomCa(engine, in, tls);
        connection = ConnectionFactory.open(engine, host, port, database, user, password, tls, ca);
    }

    void close() {
        if (connection != null) try { connection.close(); } catch (SQLException ignored) { }
    }

    // SQL BEGIN or session settings are not reliably reflected in JDBC getAutoCommit().
    void disableEdits() { editsDisabled = true; }

    boolean editContext() throws SQLException {
        return engine != Engine.SQLITE && !editsDisabled && connection.getAutoCommit() && !connection.isReadOnly();
    }

    PreparedStatement prepared(String sql) throws SQLException { return prepared(sql, false); }

    PreparedStatement prepared(String sql, boolean generatedKeys) throws SQLException {
        PreparedStatement statement = generatedKeys ? connection.prepareStatement(sql, Statement.RETURN_GENERATED_KEYS)
                : connection.prepareStatement(sql);
        try {
            statement.setQueryTimeout(15);
            return statement;
        } catch (SQLException ex) {
            try { statement.close(); } catch (SQLException close) { ex.addSuppressed(close); }
            throw ex;
        }
    }

    void discardEditConnection(SQLException failure) {
        editsDisabled = true;
        try { connection.close(); } catch (SQLException close) { failure.addSuppressed(close); }
        connection = null;
    }
}
