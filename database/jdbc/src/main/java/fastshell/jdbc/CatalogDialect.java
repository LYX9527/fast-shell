package fastshell.jdbc;

import java.sql.SQLException;
import java.util.Set;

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
        };
    }

    Details inspect(Session session, ObjectRef object, String qualified) throws SQLException, Rejected;
    void readDdl(Session session, ObjectRef object, DdlBuffer ddl) throws SQLException, Rejected;
    String qualifier(ObjectRef object);
    default boolean systemObject(ObjectRef object) { return false; }

    static String identifierQuote(Session session) throws SQLException, Rejected {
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

    // Bound reconstruction before encoding as well. One extra UTF-16 unit is enough to detect overflow.
    final class DdlBuffer {
        final StringBuilder value = new StringBuilder();
        boolean full() { return value.length() > DDL_MAX; }
        void append(String text) {
            value.append(text, 0, Math.min(text.length(), DDL_MAX + 1 - value.length()));
        }
    }
}
