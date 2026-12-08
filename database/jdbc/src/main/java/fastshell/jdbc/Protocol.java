package fastshell.jdbc;

import java.io.*;
import java.nio.charset.StandardCharsets;
import java.util.Arrays;

/** Wire framing, error codes, limits, and primitive encodings for the inherited pipes. */
final class Protocol {
    private Protocol() {}

    static final int VERSION = 3, HEADER_SIZE = 10;
    static final int REQUEST_MAX = 256 * 1024, REPLY_MAX = 1024 * 1024;
    // Match JDBCGridLimits in the app. A cell is sent whole or explicitly unavailable, never as a prefix.
    static final int CELL_MAX = 4 * 1024 * 1024, GRID_REPLY_MAX = 8 * 1024 * 1024;
    static final int EDIT_REQUEST_MAX = CELL_MAX + HEADER_SIZE + 17; // Three indexes, NULL flag, string length.
    static final int ROW_MAX = 500, OBJECT_MAX = 1000, COL_MAX = 128, TEXT_MAX = 512, DDL_MAX = 64 * 1024;
    static final int CONNECT = 1, OBJECTS = 2, COLUMNS = 3, PREVIEW = 4, EXECUTE = 5, CLOSE = 6,
            DATABASES = 7, DDL = 8, TABLE_DATA = 9, PLAN_EDIT = 10, APPLY_EDIT = 11,
            PLAN_INSERT = 12, APPLY_INSERT = 13, PLAN_DELETE = 14, APPLY_DELETE = 15;
    // Page request: i64 cursor (0 starts a new listing). Reply: bool limited, i64 next (0 at end), i32 count, rows.
    static final int OBJECT_PAGE = 16, DATABASE_PAGE = 17, MYSQL_AI_SCHEMA = 18, MYSQL_AI_DISCOVER = 19;
    // Opcode 20 is retired: older workers used an incompatible fixed-size sample format.
    // Request: u32 object, u16 row limit, u8 column count, names. Reply: i64 rows, bool hasMore,
    // u8 column count, then (u8 request index, i64 nulls, i64 distinct, u8 signs) per eligible column.
    static final int MYSQL_AI_SAMPLE = 21;
    static final int ERROR_INVALID = 1, ERROR_DRIVER = 2, ERROR_CONNECT = 3,
            ERROR_QUERY = 4, ERROR_RANGE = 5, ERROR_TIMEOUT = 6, ERROR_READ_ONLY = 7, ERROR_DDL_UNSUPPORTED = 8,
            ERROR_CUSTOM_CA = 9, ERROR_CERTIFICATE = 10, ERROR_TLS = 11, ERROR_AUTH_PUBLIC_KEY = 12,
            ERROR_EDIT_UNAVAILABLE = 13, ERROR_EDIT_CONFLICT = 14, ERROR_FILTER_VALUE = 15, ERROR_EDIT_SNAPSHOT = 16,
            ERROR_MUTATION_UNAVAILABLE = 17, ERROR_INSERT_REQUIRED = 18, ERROR_GRID_ROW_SIZE = 19,
            ERROR_EDIT_AMBIGUOUS = 20, ERROR_EDIT_DUPLICATE = 21, ERROR_BUSY = 22, ERROR_LANE_CLOSED = 23;
    static final int VALUE_MAX = 4096, COMMENT_MAX = 512;

    static final class Rejected extends Exception {
        private static final long serialVersionUID = 1L;
        final int code;
        Rejected(int code) { this.code = code; }
    }

    static int bounded(int value, int min, int max) throws Rejected {
        if (value < min || value > max) throw new Rejected(ERROR_INVALID);
        return value;
    }

    static boolean bool(DataInputStream in) throws IOException, Rejected {
        return bounded(in.readUnsignedByte(), 0, 1) == 1;
    }

    static boolean isGridReply(int operation) {
        return operation == TABLE_DATA || operation == EXECUTE || operation == PREVIEW;
    }

    static ByteArrayOutputStream reply(int id, int session, int code) {
        var bytes = new ByteArrayOutputStream();
        bytes.write(VERSION);
        for (int shift = 24; shift >= 0; shift -= 8) bytes.write(id >>> shift);
        for (int shift = 24; shift >= 0; shift -= 8) bytes.write(session >>> shift);
        bytes.write(code);
        return bytes;
    }

    static String text(DataInputStream in, int limit) throws IOException, Rejected { return text(in, limit, false); }

    static String text(DataInputStream in, int limit, boolean allowNUL) throws IOException, Rejected {
        int size = in.readInt();
        if (size < 0 || size > limit) throw new Rejected(ERROR_INVALID);
        byte[] bytes = in.readNBytes(size);
        if (bytes.length != size) throw new Rejected(ERROR_INVALID);
        String value = new String(bytes, StandardCharsets.UTF_8);
        if ((!allowNUL && value.indexOf(0) >= 0) || !Arrays.equals(bytes, value.getBytes(StandardCharsets.UTF_8))) {
            throw new Rejected(ERROR_INVALID);
        }
        return value;
    }

    static int encodedSize(String value) { return 4 + (value == null ? 0 : value.getBytes(StandardCharsets.UTF_8).length); }

    static void text(DataOutputStream out, String value) throws IOException {
        byte[] bytes = value == null ? new byte[0] : value.getBytes(StandardCharsets.UTF_8);
        out.writeInt(bytes.length);
        out.write(bytes);
    }

    static void requireEnd(DataInputStream in) throws IOException, Rejected {
        if (in.read() != -1) throw new Rejected(ERROR_INVALID);
    }
}
