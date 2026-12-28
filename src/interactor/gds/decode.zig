//! Stream bytes in, one `Record` at a time out: the four header bytes (a big-endian `u16` length
//! that counts them, even and at least 4; the type byte; the data-type byte) checked in this order,
//! then the payload checked against the type's shape before it is read. No copy: records borrow the
//! stream. Every malformed record is an error, never a crash.

const std = @import("std");
const assert = std.debug.assert;
const text = @import("../../entity/text/text.zig");
const record = @import("record.zig");
const err = @import("err.zig");
const Record = record.Record;
const Diag = err.Diag;
const Error = err.Error;

/// A read position in a stream.
pub const Reader = struct {
    bytes: []const u8,
    pos: usize = 0,

    /// Reads the next record.
    pub fn next(r: *Reader, diag: *Diag) Error!Record {
        const start = r.pos;
        const n = std.mem.readInt(u16, (try r.take(2, diag))[0..2], .big);
        if (n < 4 or n % 2 != 0) return diag.fail(.{ .record_len = n });
        const len = n - 4;
        assert(len % 2 == 0);
        const tb = (try r.take(1, diag))[0];
        const rtype = record.RecordType.fromByte(tb) orelse
            return diag.fail(.{ .invalid_record_type = tb });
        const shape = record.shapes[tb] orelse return diag.fail(.{ .invalid_record_type = tb });
        const db = (try r.take(1, diag))[0];
        if (db >= 7) return diag.fail(.{ .invalid_data_type = db });
        const dtype: record.DataType = @fromBackingInt(@intCast(db));
        if (dtype != shape.dtype or (shape.len != null and shape.len.? != len)) {
            return diag.fail(.{ .record_decode = .{ .rtype = rtype, .dtype = dtype, .len = len } });
        }
        var data = try r.take(len, diag);
        if (dtype == .string) {
            // One NUL pad dropped; an empty string record is "" (upstream panicked on it).
            if (data.len > 0 and data[data.len - 1] == 0) data = data[0 .. data.len - 1];
            if (text.utf8.validate(data)) |u| return diag.fail(.{ .utf8 = u });
        }
        assert(r.pos == start + 4 + len);
        assert(data.len <= len);
        return .{ .rtype = rtype, .data = data };
    }

    /// The next `n` bytes, or the end-of-file error.
    fn take(r: *Reader, n: usize, diag: *Diag) Error![]const u8 {
        assert(r.pos <= r.bytes.len);
        if (r.bytes.len - r.pos < n) return diag.fail(.eof);
        const out = r.bytes[r.pos..][0..n];
        r.pos += n;
        assert(out.len == n);
        return out;
    }
};
