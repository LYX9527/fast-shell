package fastshell.jdbc;

import java.io.DataOutputStream;
import java.io.IOException;
import java.io.Reader;
import java.sql.*;
import java.util.*;

import static fastshell.jdbc.Protocol.*;

/** Reads JDBC values within the grid byte budget and encodes result bodies. */
final class Rows {
    private final Engine engine;

    Rows(Engine engine) { this.engine = engine; }

    record Cell(int kind, String value) {}
    private static final Cell OVERSIZED_CELL = new Cell(4, "");
    record QueryResult(List<String> columns, List<List<Cell>> rows, boolean more, long updates) {}

    QueryResult records(ResultSet set, int limit) throws SQLException, IOException, Rejected {
        return records(set, limit, 0, null, null);
    }

    QueryResult records(ResultSet set, int limit, int reserved, List<BitSet> completeCells, List<String> deleteTokens)
            throws SQLException, IOException, Rejected {
        var metadata = set.getMetaData();
        int hidden = deleteTokens == null ? 0 : 1;
        int count = metadata.getColumnCount() - hidden;
        if (count > COL_MAX) throw new Rejected(ERROR_RANGE);
        var columns = new ArrayList<String>();
        var rows = new ArrayList<List<Cell>>();
        boolean more = false;
        int budget = GRID_REPLY_MAX - 32 - reserved;
        for (int i = 1; i <= count; i++) {
            String name = metadata.getColumnLabel(i + hidden);
            if (name == null) name = "";
            columns.add(name);
            budget -= 4 + utf8Length(name);
            if (budget < 0) throw new Rejected(ERROR_GRID_ROW_SIZE);
        }
        while (set.next()) {
            if (rows.size() == limit) { more = true; break; }
            var row = new ArrayList<Cell>(count);
            String token = deleteTokens == null ? null : set.getString(1);
            BitSet complete = completeCells == null ? null : new BitSet(count);
            for (int i = 1; i <= count; i++) {
                // SQLite's types are per value; re-read metadata on the active row rather than assuming the first row's type.
                Cell field = readCell(set, metadata.getColumnType(i + hidden), i + hidden, CELL_MAX);
                if (complete != null && field.kind != 4) complete.set(i - 1);
                budget -= 5 + utf8Length(field.value);
                if (budget < 0) {
                    // Cut only between rows. A first row that cannot fit must not become an empty, unpageable result.
                    if (rows.isEmpty()) throw new Rejected(ERROR_GRID_ROW_SIZE);
                    more = true;
                    break;
                }
                row.add(field);
            }
            if (more) break;
            if (completeCells != null) completeCells.add(complete);
            if (deleteTokens != null) deleteTokens.add(token);
            rows.add(row);
        }
        return new QueryResult(columns, rows, more, -1);
    }

    Cell readCell(ResultSet set, int type, int index, int limit) throws SQLException {
        try {
            return switch (type) {
                case Types.BLOB, Types.BINARY, Types.VARBINARY, Types.LONGVARBINARY -> {
                    try (var stream = set.getBinaryStream(index)) {
                        if (stream == null) yield cell(2, "");
                        byte[] bytes = stream.readNBytes(limit / 2 + 1);
                        yield bytes.length > limit / 2 ? OVERSIZED_CELL : cell(3, HexFormat.of().formatHex(bytes));
                    }
                }
                case Types.TINYINT, Types.SMALLINT, Types.INTEGER, Types.BIGINT, Types.NUMERIC,
                     Types.DECIMAL, Types.FLOAT, Types.REAL, Types.DOUBLE -> boundedCell(1, set.getString(index), limit);
                // Connector/J implements getCharacterStream via byte conversion, which these types may reject.
                case Types.BOOLEAN, Types.DATE, Types.TIME, Types.TIME_WITH_TIMEZONE,
                     Types.TIMESTAMP, Types.TIMESTAMP_WITH_TIMEZONE -> boundedCell(0, set.getString(index), limit);
                case Types.BIT -> {
                    String value = set.getString(index);
                    // Connector/J renders the top half of BIT(64) as a signed long. Do not change signed TINYINT(1).
                    if (engine == Engine.MYSQL && value != null && value.startsWith("-") && set.getMetaData().getPrecision(index) == Long.SIZE) {
                        value = Long.toUnsignedString(Long.parseLong(value));
                    }
                    yield boundedCell(0, value, limit);
                }
                default -> {
                    try (Reader reader = set.getCharacterStream(index)) {
                        if (reader == null) yield cell(2, "");
                        var text = new StringBuilder();
                        char[] chars = new char[1024];
                        while (text.length() <= limit) {
                            int count = reader.read(chars, 0, Math.min(chars.length, limit + 1 - text.length()));
                            if (count < 0) break;
                            if (count == 0) throw new IOException("JDBC reader made no progress");
                            text.append(chars, 0, count);
                        }
                        yield text.length() > limit ? OVERSIZED_CELL : boundedCell(0, text.toString(), limit);
                    } catch (SQLDataException | SQLFeatureNotSupportedException ex) {
                        yield boundedCell(0, set.getString(index), limit);
                    }
                }
            };
        } catch (IOException ex) {
            throw new SQLException("Unable to read the complete JDBC value", "58030", ex);
        }
    }

    private static Cell boundedCell(int kind, String value, int limit) throws SQLException {
        return value != null && (value.length() > limit || utf8Length(value) > limit) ? OVERSIZED_CELL : cell(kind, value);
    }

    static int utf8Length(String value) throws SQLException {
        int bytes = 0;
        for (int i = 0; i < value.length(); i++) {
            char c = value.charAt(i);
            if (c < 0x80) bytes++;
            else if (c < 0x800) bytes += 2;
            else if (!Character.isSurrogate(c)) bytes += 3;
            else if (Character.isHighSurrogate(c) && i + 1 < value.length() && Character.isLowSurrogate(value.charAt(++i))) bytes += 4;
            else throw new SQLException("Invalid Unicode in JDBC result", "22021");
        }
        return bytes;
    }

    static Cell cell(int kind, String value) { return value == null ? new Cell(2, "") : new Cell(kind, value); }

    static void writeResult(DataOutputStream out, QueryResult result) throws IOException {
        out.writeBoolean(result.more); out.writeLong(result.updates);
        out.writeInt(result.columns.size());
        for (String column : result.columns) text(out, column);
        out.writeInt(result.rows.size());
        for (var row : result.rows) for (var cell : row) { out.writeByte(cell.kind); text(out, cell.value); }
    }
}
