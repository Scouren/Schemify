//! Plugin ABI, host side: every number and name host and guest agree on, the snapshot tables, and
//! the line-record codec both directions speak: ABI v1. Imports only `std` and `text`
//! (Rust's `str` Debug table). The guest SDKs under `sdk/` are built by their own tools.

const std = @import("std");
const assert = std.debug.assert;

/// Codes, capabilities, kinds, levels, edit modes.
pub const vocab = @import("vocab.zig");
/// Snapshot table ids, column ids and types.
pub const schema = @import("schema.zig");
/// The line-record lexer and writer.
pub const text = @import("text.zig");
/// The event codec.
pub const event = @import("event.zig");
/// The output record codec and builder.
pub const output = @import("output.zig");
/// The snapshot tables.
pub const snapshot = @import("snapshot.zig");

/// ABI version host and guests speak; any other guest version is `E_VERSION`. The guest SDKs'
/// generated regions carry it too.
pub const abi_version: u32 = 1;
/// Fuel per `schemify_on_event` / `schemify_call` unless the user overrides it.
pub const fuel_default: u64 = 100_000_000;
/// Linear-memory cap per plugin; a `memory.grow` past it returns -1.
pub const memory_bytes_max: usize = 256 << 20;
/// Export names a guest provides; `call` is optional, the rest are required.
pub const exports = struct {
    /// `() -> u32`: the guest's ABI version.
    pub const abi: []const u8 = "schemify_abi";
    /// `(len: u32) -> u32`: buffer for host-written input; 0 = out of memory.
    pub const alloc: []const u8 = "schemify_alloc";
    /// `(ptr: u32, len: u32) -> u64`: event in, packed output buffer out.
    pub const on_event: []const u8 = "schemify_on_event";
    /// `(fn_id: u32, ptr: u32, len: u32) -> u64`: pure expression function.
    pub const call: []const u8 = "schemify_call";
    /// The guest's linear memory.
    pub const memory: []const u8 = "memory";
};

const wasm_page_bytes = 64 << 10;

comptime {
    assert(memory_bytes_max % wasm_page_bytes == 0);
    assert(abi_version > 0);
}

/// A guest buffer named by the halves of a packed `u64`.
pub const Unpacked = struct { ptr: u32, len: u32 };

/// Packs a guest buffer into the `u64` `schemify_on_event` / `schemify_call` return.
/// `ptr == 0` means no buffer: for `on_event` no outputs (`len` 0); for `call` failure with
/// the `Code` in `len`.
pub fn pack(ptr: u32, len: u32) u64 {
    const packed_value = (@as(u64, ptr) << 32) | len;
    assert(unpack(packed_value).ptr == ptr);
    assert(unpack(packed_value).len == len);
    return packed_value;
}

/// Splits a value produced by `pack`.
pub fn unpack(p: u64) Unpacked {
    const u: Unpacked = .{ .ptr = @truncate(p >> 32), .len = @truncate(p) };
    assert(((@as(u64, u.ptr) << 32) | u.len) == p);
    assert(u.len == p & 0xffff_ffff);
    return u;
}

/// Rust's `{:?}` of a `str`, for `{f}`: what the fault texts quote guest strings with
/// (`"a\u{301}"`; tests/fixtures/abi/debug_str.txt is the golden).
pub const DebugStr = @import("../entity/text/text.zig").unicode.DebugStr;

/// Appends `bytes` with each maximal invalid UTF-8 subpart replaced by one U+FFFD (Rust's
/// `String::from_utf8_lossy`).
pub const appendLossy = @import("../entity/text/text.zig").utf8.appendLossy;

/// Appends Rust's `{:?}` of a string list (`["rm", "-rf", "/"]`); every item valid UTF-8.
// tidy: allow-fn(allocation-in-loop) escaped text of unknown length
pub fn debugStrings(
    out: *std.ArrayList(u8),
    gpa: std.mem.Allocator,
    items: []const []const u8,
) !void {
    const before = out.items.len;
    try out.append(gpa, '[');
    for (items, 0..) |item, i| {
        if (i > 0) try out.appendSlice(gpa, ", ");
        try out.print(gpa, "{f}", .{DebugStr{ .s = item }});
    }
    try out.append(gpa, ']');
    assert(out.items.len >= before + 2 + 2 * items.len);
}

/// Error codes.
pub const Code = vocab.Code;
/// The codes as a Zig error set.
pub const Error = vocab.Error;
/// The code of an error.
pub const codeOf = vocab.codeOf;
/// The error of a code.
pub const errorOf = vocab.errorOf;
/// Capabilities.
pub const Cap = vocab.Cap;
/// One parsed grant.
pub const Grant = vocab.Grant;
/// Parses one manifest grant.
pub const parseGrant = vocab.parseGrant;
/// Whether a name may follow `read:`.
pub const envName = vocab.envName;
/// Contribution kinds.
pub const Kind = vocab.Kind;
/// Log levels.
pub const Level = vocab.Level;
/// Edit transaction modes.
pub const EditMode = vocab.EditMode;
/// Column element types.
pub const ColType = schema.ColType;
/// One column of a table schema.
pub const ColumnDef = schema.ColumnDef;
/// Snapshot table ids.
pub const Table = schema.Table;
/// The schema of one table.
pub const columns = schema.columns;
/// A table id from its raw number.
pub const tableFromRaw = schema.tableFromRaw;
/// Column ids per table.
pub const col = schema.col;
/// The column type of a Zig scalar.
pub const colTypeOf = schema.colTypeOf;
/// Events.
pub const Event = event.Event;
/// Output records.
pub const Output = output.Output;
/// Output record builder.
pub const Out = output.Out;
/// The snapshot tables in wire form.
pub const Snapshots = snapshot.Snapshots;
/// Rows per snapshot table.
pub const rows_max = snapshot.rows_max;

test "pack puts ptr high and len low" {
    try std.testing.expectEqual((@as(u64, 7) << 32) | 9, pack(7, 9));
    try std.testing.expectEqual(Unpacked{ .ptr = std.math.maxInt(u32), .len = 3 }, unpack(pack(
        std.math.maxInt(u32),
        3,
    )));
    try std.testing.expectEqual(Unpacked{ .ptr = 0, .len = 0 }, unpack(0));
}

test {
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(vocab);
    std.testing.refAllDecls(schema);
    std.testing.refAllDecls(text);
    std.testing.refAllDecls(event);
    std.testing.refAllDecls(output);
    std.testing.refAllDecls(snapshot);
    _ = @import("test_sdk.zig");
}
