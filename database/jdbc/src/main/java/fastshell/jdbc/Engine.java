package fastshell.jdbc;

enum Engine {
    POSTGRES("org.postgresql.Driver"), MYSQL("com.mysql.cj.jdbc.Driver"), MARIADB("org.mariadb.jdbc.Driver"),
    SQLITE("org.sqlite.JDBC"), SQLSERVER("com.microsoft.sqlserver.jdbc.SQLServerDriver"),
    ORACLE("oracle.jdbc.OracleDriver"), CLICKHOUSE("com.clickhouse.jdbc.ClickHouseDriver"),
    DM("dm.jdbc.driver.DmDriver"), KINGBASE("com.kingbase8.Driver");

    final String driverClass;
    Engine(String driverClass) { this.driverClass = driverClass; }

    boolean isMySqlFamily() { return this == MYSQL || this == MARIADB; }
    boolean supportsGridWrites() { return this == POSTGRES || isMySqlFamily(); }
    boolean importedDriver() {
        return switch (this) {
            case SQLSERVER, ORACLE, CLICKHOUSE, DM, KINGBASE -> true;
            default -> false;
        };
    }
}
