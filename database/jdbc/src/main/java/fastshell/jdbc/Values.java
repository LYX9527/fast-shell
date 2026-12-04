package fastshell.jdbc;

import java.math.BigDecimal;
import java.math.BigInteger;
import java.sql.PreparedStatement;
import java.sql.SQLException;
import java.sql.Types;
import java.time.*;
import java.time.format.DateTimeParseException;
import java.util.*;

import fastshell.jdbc.Rows.Cell;
import fastshell.jdbc.TableShape.Column;

import static fastshell.jdbc.Protocol.*;

/** Loss-aware conversion and binding for filters, keys, and mutation values. */
final class Values {
    private final Engine engine;

    Values(Engine engine) { this.engine = engine; }

    List<Object> keys(TableShape shape, List<Cell> row) throws Rejected {
        var keys = new ArrayList<Object>();
        for (int index : shape.key()) {
            Cell cell = row.get(index);
            if (cell.kind() != 0 && cell.kind() != 1 || cell.value().length() > TEXT_MAX) throw new Rejected(ERROR_EDIT_UNAVAILABLE);
            try { keys.add(value(shape.columns().get(index), cell.value())); }
            catch (Rejected ex) { throw new Rejected(ERROR_EDIT_UNAVAILABLE); }
        }
        return keys;
    }

    Object value(Column column, String text) throws Rejected {
        try {
            return switch (column.type()) {
                case TEXT, MYSQL_JSON -> text;
                case INTEGER -> integer(column, text);
                case TINYINT_BOOLEAN -> switch (text.toLowerCase(Locale.ROOT)) {
                    case "true", "t" -> BigInteger.ONE;
                    case "false", "f" -> BigInteger.ZERO;
                    default -> integer(column, text);
                };
                case DECIMAL -> {
                    BigDecimal v = decimal(text);
                    if ((engine == Engine.SQLITE && !Double.isFinite(v.doubleValue())) || (column.unsigned() && v.signum() < 0)) {
                        throw new Rejected(ERROR_FILTER_VALUE);
                    }
                    yield v;
                }
                case REAL -> {
                    float v = decimal(text).floatValue();
                    if (!Float.isFinite(v) || (column.unsigned() && v < 0)) throw new Rejected(ERROR_FILTER_VALUE);
                    yield v;
                }
                case DOUBLE -> {
                    double v = decimal(text).doubleValue();
                    if (!Double.isFinite(v) || (column.unsigned() && v < 0)) throw new Rejected(ERROR_FILTER_VALUE);
                    yield v;
                }
                case BOOLEAN -> switch (text.toLowerCase(Locale.ROOT)) {
                    case "true", "t", "1" -> true;
                    case "false", "f", "0" -> false;
                    default -> throw new Rejected(ERROR_FILTER_VALUE);
                };
                case DATE -> LocalDate.parse(text);
                case TIME -> LocalTime.parse(text);
                case DATETIME -> LocalDateTime.parse(isoDateTime(text));
                case OFFSET_TIMESTAMP -> OffsetDateTime.parse(isoDateTime(text).replaceFirst("([+-][0-9]{2})$", "$1:00"));
                case UUID -> {
                    UUID id = UUID.fromString(text);
                    if (!id.toString().equalsIgnoreCase(text)) throw new Rejected(ERROR_FILTER_VALUE);
                    yield id;
                }
                case UNKNOWN -> throw new Rejected(ERROR_FILTER_VALUE);
            };
        } catch (IllegalArgumentException | DateTimeParseException ex) { throw new Rejected(ERROR_FILTER_VALUE); }
    }

    private static String isoDateTime(String text) { return text.replace(' ', 'T'); }

    private static BigInteger integer(Column column, String text) throws Rejected {
        if (!text.matches("[+-]?[0-9]{1,20}")) throw new Rejected(ERROR_FILTER_VALUE);
        var value = new BigInteger(text);
        if ((column.unsigned() && value.signum() < 0) || value.bitLength() > column.integerBits() - (column.unsigned() ? 0 : 1)) {
            throw new Rejected(ERROR_FILTER_VALUE);
        }
        return value;
    }

    static BigDecimal decimal(String text) throws Rejected {
        BigDecimal value = new BigDecimal(text);
        if (Math.abs((long) value.scale()) > 16_383 || (long) value.precision() - value.scale() > VALUE_MAX) {
            throw new Rejected(ERROR_FILTER_VALUE);
        }
        return value;
    }

    void bind(PreparedStatement statement, int index, Object value) throws SQLException {
        switch (value) {
            case null -> statement.setNull(index, Types.NULL);
            case String s -> statement.setString(index, s);
            case BigInteger n when n.bitLength() <= 63 -> statement.setLong(index, n.longValue());
            case BigInteger n -> statement.setBigDecimal(index, new BigDecimal(n));
            case BigDecimal n when engine == Engine.SQLITE -> {
                // SQLite stores NUMERIC affinity as a signed integer or double; don't bind a text literal.
                try { statement.setLong(index, n.longValueExact()); }
                catch (ArithmeticException ex) { statement.setDouble(index, n.doubleValue()); }
            }
            case BigDecimal n -> statement.setBigDecimal(index, n);
            case Float n -> statement.setFloat(index, n);
            case Double n -> statement.setDouble(index, n);
            case Boolean b -> statement.setBoolean(index, b);
            case LocalDate d when engine == Engine.SQLITE -> statement.setString(index, d.toString());
            case LocalTime t when engine == Engine.SQLITE -> statement.setString(index, sqliteTime(t));
            case LocalDateTime t when engine == Engine.SQLITE -> statement.setString(index, t.toLocalDate() + " " + sqliteTime(t.toLocalTime()));
            default -> statement.setObject(index, value);
        }
    }

    private static String sqliteTime(LocalTime time) {
        String text = time.toString();
        return text.length() == 5 ? text + ":00" : text;
    }

    void bindKeys(PreparedStatement statement, int parameter, List<Object> keys) throws SQLException {
        for (Object key : keys) bind(statement, parameter++, key);
    }

    static boolean sameValue(Object expected, Object stored) {
        if (expected instanceof BigDecimal a && stored instanceof BigDecimal b) return a.compareTo(b) == 0;
        if (expected instanceof OffsetDateTime a && stored instanceof OffsetDateTime b) return a.isEqual(b);
        return Objects.equals(expected, stored);
    }
}
