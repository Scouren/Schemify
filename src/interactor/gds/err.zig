//! Why a stream could not be read or written: an error from `Error` plus a `Diag` holding its
//! payload, and `formatError`, which prints the `GdsError` text (its `Debug`, which is also its
//! `Display`) byte for byte. The tests pin those texts (tests/fixtures/gds).
//!
//! A `Diag` borrows: the record it names points into the stream bytes passed to `read`, so
//! format it before freeing them.

const std = @import("std");
const assert = std.debug.assert;
const text = @import("../../entity/text/text.zig");
const record = @import("record.zig");
const Record = record.Record;
const RecordType = record.RecordType;
const DataType = record.DataType;
const Writer = std.Io.Writer;

/// Every way reading or writing fails; the `Diag` says more.
pub const Error = error{
    RecordDecode,
    RecordLen,
    InvalidDataType,
    InvalidRecordType,
    Unsupported,
    Parse,
    Eof,
    Utf8,
    Uninitialized,
    Str,
    StreamTooLong,
    OutOfMemory,
    WriteFailed,
};

/// The parse context, for error texts only.
pub const Context = enum(u8) {
    library,
    @"struct",
    struct_ref,
    array_ref,
    boundary,
    box,
    path,
    text,
    node,
    property,

    fn rustName(c: Context) []const u8 {
        const names = [_][]const u8{
            "Library", "Struct", "StructRef", "ArrayRef", "Boundary",
            "Box",     "Path",   "Text",      "Node",     "Property",
        };
        assert(names.len == @typeInfo(Context).@"enum".field_names.len);
        return names[@backingInt(c)];
    }
};

/// The deepest context stack: library, structure, element, property.
pub const ctx_depth_max = 4;

/// A record out of place or a bad date, where the parser stopped.
pub const Parse = struct {
    msg: []const u8,
    record: Record,
    recordnum: usize,
    bytepos: u64,
    ctx: [ctx_depth_max]Context = undefined,
    ctx_len: u8 = 0,
};

/// The payload of the last error. `Error.OutOfMemory` and `Error.WriteFailed` leave `none`.
pub const Diag = union(enum) {
    none,
    record_decode: struct { rtype: RecordType, dtype: DataType, len: u16 },
    record_len: usize,
    invalid_data_type: u8,
    invalid_record_type: u8,
    /// A library record this reader does not take (always in the library context).
    unsupported: Record,
    parse: Parse,
    eof,
    utf8: text.utf8.Utf8Error,
    /// The required field's name.
    uninitialized: []const u8,
    str: []const u8,
    stream_too_long,

    /// Stores `d` and returns its error.
    pub fn fail(diag: *Diag, d: Diag) Error {
        @branchHint(.cold);
        assert(d != .none);
        diag.* = d;
        assert(diag.* != .none);
        return switch (d) {
            .none => unreachable,
            .record_decode => error.RecordDecode,
            .record_len => error.RecordLen,
            .invalid_data_type => error.InvalidDataType,
            .invalid_record_type => error.InvalidRecordType,
            .unsupported => error.Unsupported,
            .parse => error.Parse,
            .eof => error.Eof,
            .utf8 => error.Utf8,
            .uninitialized => error.Uninitialized,
            .str => error.Str,
            .stream_too_long => error.StreamTooLong,
        };
    }
};

/// Writes the text for `diag` (`GdsError`'s Debug).
pub fn formatError(diag: *const Diag, w: *Writer) Writer.Error!void {
    assert(diag.* != .none);
    switch (diag.*) {
        .none => unreachable,
        .record_decode => |d| try w.print("RecordDecode({s}, {s}, {d})", .{
            d.rtype.rustName(), d.dtype.rustName(), d.len,
        }),
        .record_len => |n| try w.print("RecordLen({d})", .{n}),
        .invalid_data_type => |b| try w.print("InvalidDataType({d})", .{b}),
        .invalid_record_type => |b| try w.print("InvalidRecordType({d})", .{b}),
        .unsupported => |r| {
            try w.writeAll("Unsupported(Some(");
            try formatRecord(r, w);
            try w.writeAll("), Some(Library))");
        },
        .parse => |p| try formatParse(&p, w),
        .eof => try w.writeAll("Boxed(Error { kind: UnexpectedEof, " ++
            "message: \"failed to fill whole buffer\" })"),
        .utf8 => |u| {
            try w.print("Boxed(Utf8Error {{ valid_up_to: {d}, error_len: ", .{u.valid_up_to});
            if (u.error_len) |n| try w.print("Some({d}) }})", .{n}) else try w.writeAll("None })");
        },
        .uninitialized => |f| try w.print("Boxed(UninitializedField(\"{s}\"))", .{f}),
        .str => |s| try w.print("Str(\"{s}\")", .{s}),
        .stream_too_long => try w.writeAll("Str(\"GDS stream longer than 4 GiB\")"),
    }
}

fn formatParse(p: *const Parse, w: *Writer) Writer.Error!void {
    assert(p.ctx_len <= ctx_depth_max);
    assert(p.msg.len > 0);
    try w.print("Parse {{ msg: \"{s}\", record: ", .{p.msg});
    try formatRecord(p.record, w);
    try w.print(", recordnum: {d}, bytepos: {d}, ctx: [", .{ p.recordnum, p.bytepos });
    for (p.ctx[0..p.ctx_len], 0..) |c, i| {
        if (i > 0) try w.writeAll(", ");
        try w.writeAll(c.rustName());
    }
    try w.writeAll("] }");
}

/// The `GdsRecord` Debug: `Path`, `Layer(1)`, `Units(0.001, 1e-9)`, `Xy([0, 1])`, `LibName("a")`,
/// `Header { version: 600 }`, `ColRow { cols: 2, rows: 3 }`.
fn formatRecord(r: Record, w: *Writer) Writer.Error!void {
    const shape = record.shapes[@backingInt(r.rtype)].?;
    assert(shape.len == null or shape.len.? == r.data.len);
    assert(r.data.len <= 65531);
    try w.writeAll(r.rtype.rustName());
    switch (r.rtype) {
        .header => return w.print(" {{ version: {d} }}", .{r.int16(0)}),
        .bgn_lib, .bgn_struct => {
            try w.writeAll(" { dates: [");
            try ints(r, r.data.len / 2, w);
            return w.writeAll("] }");
        },
        .col_row => return w.print(" {{ cols: {d}, rows: {d} }}", .{ r.int16(0), r.int16(1) }),
        .tape_code, .xy => {
            try w.writeAll("([");
            try ints(r, if (r.rtype == .xy) r.data.len / 4 else r.data.len / 2, w);
            return w.writeAll("])");
        },
        else => {},
    }
    switch (shape.dtype) {
        .no_data => {},
        .bit_array => try w.print("({d}, {d})", .{ r.data[0], r.data[1] }),
        .int16 => try w.print("({d})", .{r.int16(0)}),
        .int32 => try w.print("({d})", .{r.int32(0)}),
        .real64 => {
            try w.writeByte('(');
            for (0..r.data.len / 8) |k| {
                if (k > 0) try w.writeAll(", ");
                try debugF64(r.real(k), w);
            }
            try w.writeByte(')');
        },
        .string => try w.print("({f})", .{text.unicode.DebugStr{ .s = r.data }}),
        .real32 => unreachable,
    }
}

/// `n` numbers of an `i16` or `i32` record, comma separated.
fn ints(r: Record, n: usize, w: *Writer) Writer.Error!void {
    assert(n <= r.data.len / 2);
    const wide = record.shapes[@backingInt(r.rtype)].?.dtype == .int32;
    assert(!wide or n <= r.data.len / 4);
    for (0..n) |k| {
        if (k > 0) try w.writeAll(", ");
        try w.print("{d}", .{if (wide) r.int32(k) else r.int16(k)});
    }
}

/// Rust's f64 Debug: `{:e}` when `x != 0` and `|x| < 1e-4` or `|x| >= 1e16`, else `{}`
/// with at least one decimal (`90.0`, `-0.0`).
pub fn debugF64(x: f64, w: *Writer) Writer.Error!void {
    assert(!std.math.isNan(x));
    const a = @abs(x);
    if (a >= 1e16 or (x != 0 and a < 1e-4)) {
        var buf: [text.float.lower_exp_max]u8 = undefined;
        return w.writeAll(text.float.formatLowerExp(&buf, x));
    }
    var buf: [text.float.display_max]u8 = undefined;
    const s = text.float.formatDisplay(&buf, x);
    assert(s.len > 0);
    try w.writeAll(s);
    if (std.mem.indexOfScalar(u8, s, '.') == null) try w.writeAll(".0");
}
