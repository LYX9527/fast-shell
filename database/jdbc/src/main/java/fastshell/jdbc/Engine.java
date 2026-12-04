package fastshell.jdbc;

enum Engine {
    POSTGRES("org.postgresql.Driver"), MYSQL("com.mysql.cj.jdbc.Driver"), MARIADB("org.mariadb.jdbc.Driver"),
    SQLITE("org.sqlite.JDBC");

    final String driverClass;
    Engine(String driverClass) { this.driverClass = driverClass; }

    boolean isMySqlFamily() { return this == MYSQL || this == MARIADB; }
}
