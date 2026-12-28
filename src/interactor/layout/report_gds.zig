//! The exported GDS's labels: stream bytes in, the TEXT elements of the top structures (string,
//! layer, text type, position, owning structure) out, in file order. A top structure is one no SREF
//! or AREF names. O(S + R + E): the placed names are a hash set. Refusals: a stream `gds` does not
//! read (`GDS: {e}`), more than `STRUCTURES_MAX` structures or `LABELS_MAX` TEXT elements in the
//! file.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const gds = @import("../gds/gds.zig");

/// Structures one file may hold.
const STRUCTURES_MAX: usize = 1 << 16;
/// TEXT elements one file may hold (a port list, not a full chip).
const LABELS_MAX: usize = 1 << 16;

/// One TEXT element of a top structure.
pub const Label = struct {
    /// Index of its structure in the file.
    cell: u32,
    text: []const u8,
    layer: i16,
    texttype: i16,
    x: i32,
    y: i32,
};

/// Reads `bytes` into the empty `lib` (rows in `a`): null, or the `GDS: {e}` text.
pub fn parse(a: Allocator, bytes: []const u8, lib: *gds.Library) Allocator.Error!?[]const u8 {
    assert(lib.structs.len == 0);
    var diag: gds.Diag = .none;
    gds.read(a, bytes, lib, &diag) catch |e| {
        if (e == error.OutOfMemory) return error.OutOfMemory;
        var msg: std.Io.Writer.Allocating = .init(a);
        msg.writer.writeAll("GDS: ") catch return error.OutOfMemory;
        gds.formatError(&diag, &msg.writer) catch return error.OutOfMemory;
        assert(msg.written().len > 5);
        return msg.written();
    };
    return null;
}

/// The labels of `bytes`' top structures into `out`: null, or the refusal text.
pub fn read(
    a: Allocator,
    bytes: []const u8,
    out: *std.ArrayList(Label),
) Allocator.Error!?[]const u8 {
    var lib: gds.Library = .{};
    if (try parse(a, bytes, &lib)) |why| return why;
    if (lib.structs.len > STRUCTURES_MAX) return "GDS: too many structures";
    var all: usize = 0;
    for (lib.elems.items(.kind)) |k| all += @intFromBool(k == .text);
    if (all > LABELS_MAX) return "GDS: too many labels";
    assert(lib.structs.len <= STRUCTURES_MAX);
    const top = try tops(a, &lib);
    try out.ensureUnusedCapacity(a, all);
    const before = out.items.len;
    const s = lib.structs.slice();
    for (top) |cell| {
        const start = s.items(.elem_start)[cell];
        for (start..start + s.items(.elem_len)[cell]) |i| {
            const e = lib.elems.get(i);
            if (e.kind != .text) continue;
            const p = lib.xy(e)[0];
            out.appendAssumeCapacity(.{
                .cell = cell,
                .text = lib.str(e.name),
                .layer = e.layer,
                .texttype = e.dtype,
                .x = p.x,
                .y = p.y,
            });
        }
    }
    assert(out.items.len - before <= all);
    return null;
}

/// The indices of `lib`'s top structures, ascending: those no SREF or AREF names.
pub fn tops(a: Allocator, lib: *const gds.Library) Allocator.Error![]u32 {
    assert(lib.structs.len <= std.math.maxInt(u32));
    var placed: std.StringHashMapUnmanaged(void) = .empty;
    const e = lib.elems.slice();
    for (e.items(.kind), e.items(.name)) |k, name| {
        if (k == .sref or k == .aref) try placed.put(a, lib.str(name), {});
    }
    var out: std.ArrayList(u32) = .empty;
    try out.ensureTotalCapacity(a, lib.structs.len);
    for (lib.structs.items(.name), 0..) |name, i| {
        if (!placed.contains(lib.str(name))) out.appendAssumeCapacity(@intCast(i));
    }
    assert(out.items.len <= lib.structs.len);
    return out.items;
}

fn rec(a: Allocator, out: *std.ArrayList(u8), kind: u8, dtype: u8, data: []const u8) !void {
    assert(data.len <= 65531);
    const n = data.len + data.len % 2;
    assert(n % 2 == 0);
    try out.appendSlice(a, &std.mem.toBytes(std.mem.nativeToBig(u16, @intCast(n + 4))));
    try out.appendSlice(a, &.{ kind, dtype });
    try out.appendSlice(a, data);
    if (data.len % 2 == 1) try out.append(a, 0);
}

fn be(a: Allocator, comptime T: type, vs: []const T) ![]u8 {
    const out = try a.alloc(u8, vs.len * @sizeOf(T));
    for (vs, 0..) |v, i| std.mem.writeInt(T, out[i * @sizeOf(T) ..][0..@sizeOf(T)], v, .big);
    return out;
}

test "labels and the top structure" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var b: std.ArrayList(u8) = .empty;
    try rec(a, &b, 0x00, 0x02, try be(a, i16, &.{600}));
    const date = try be(a, i16, &.{ 2000, 1, 1, 0, 0, 0, 2000, 1, 1, 0, 0, 0 });
    try rec(a, &b, 0x01, 0x02, date);
    try rec(a, &b, 0x02, 0x06, "lib");
    try rec(a, &b, 0x03, 0x05, &.{
        0x3e, 0x41, 0x89, 0x37, 0x4b, 0xc6, 0xa7, 0xf0,
        0x39, 0x44, 0xb8, 0x2f, 0xa0, 0x9b, 0x5a, 0x54,
    });
    for ([_][2][]const u8{ .{ "leaf", "" }, .{ "top", "leaf" } }) |nc| {
        try rec(a, &b, 0x05, 0x02, date);
        try rec(a, &b, 0x06, 0x06, nc[0]);
        if (nc[1].len > 0) {
            try rec(a, &b, 0x0a, 0x00, "");
            try rec(a, &b, 0x12, 0x06, nc[1]);
            try rec(a, &b, 0x10, 0x03, &@as([8]u8, @splat(0)));
            try rec(a, &b, 0x11, 0x00, "");
        }
        try rec(a, &b, 0x0c, 0x00, "");
        try rec(a, &b, 0x0d, 0x02, try be(a, i16, &.{68}));
        try rec(a, &b, 0x16, 0x02, try be(a, i16, &.{5}));
        try rec(a, &b, 0x10, 0x03, try be(a, i32, &.{ 1000, -20 }));
        try rec(a, &b, 0x19, 0x06, try std.fmt.allocPrint(a, "{s}_out", .{nc[0]}));
        try rec(a, &b, 0x11, 0x00, "");
        try rec(a, &b, 0x07, 0x00, "");
    }
    try rec(a, &b, 0x04, 0x00, "");
    var g: std.ArrayList(Label) = .empty;
    try std.testing.expectEqual(null, try read(a, b.items, &g));
    // The leaf's label is not a top label.
    try std.testing.expectEqual(1, g.items.len);
    const l = g.items[0];
    try std.testing.expectEqual(1, l.cell);
    try std.testing.expectEqualStrings("top_out", l.text);
    try std.testing.expectEqual(
        [4]i32{ 68, 5, 1000, -20 },
        [4]i32{ l.layer, l.texttype, l.x, l.y },
    );
    // Dates of all zeros: read, same labels.
    const zero = try a.dupe(u8, b.items);
    @memset(zero[10..34], 0);
    var z: std.ArrayList(Label) = .empty;
    try std.testing.expectEqual(null, try read(a, zero, &z));
    try std.testing.expectEqualStrings("top_out", z.items[0].text);
    // Cut short: refused, never read as "no labels".
    var c: std.ArrayList(Label) = .empty;
    try std.testing.expect(try read(a, b.items[0 .. b.items.len - 4], &c) != null);
    try std.testing.expect(try read(a, "not a gds", &c) != null);
}
