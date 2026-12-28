//! The Search pane's hits across the project: the query, ≤ `HITS_MAX` hits and whether more were
//! cut.
//!
//! `run` takes the project library's cells in row order, each with its project-relative path and
//! its file text when one was read (that is the interactor's). A hit is a cell whose path matches,
//! or an instance (`i`, name and cell name), a label or port (`n`), or a text (`t`) whose name or
//! detail matches, case-insensitively. Strings are owned by the arena given to `run`; a text that
//! does not parse yields only its path hit. Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const format = @import("../format/format.zig");

/// Hits kept per query.
pub const HITS_MAX = 200;

/// What a hit is: a cell, an instance, a net name (label or port) or a text.
const HitKind = enum(u8) { cell = 'c', inst = 'i', net = 'n', text = 't' };

/// One hit: the cell row it is in, its kind, its name and (instances) the cell it places.
pub const Hit = struct { row: u32, kind: HitKind, name: []const u8, detail: []const u8 = "" };

/// One cell of the project library, as `run` reads it.
pub const Cell = struct { row: u32, rel: []const u8, text: ?[]const u8 = null };

/// The Search pane's state.
pub const Find = struct {
    query: []const u8 = "",
    hits: std.ArrayList(Hit) = .empty,
    /// The hits were cut at `HITS_MAX`.
    more: bool = false,

    /// Searches `cells` for `query` (trimmed); `arena` holds the query and the hits and is
    /// the caller's to reset before the next run.
    pub fn run(
        f: *Find,
        arena: Allocator,
        query: []const u8,
        cells: []const Cell,
    ) Allocator.Error!void {
        assert(cells.len < 1 << 22);
        f.query = try arena.dupe(u8, std.mem.trim(u8, query, " \t\r\n"));
        f.hits = .empty;
        f.more = false;
        if (f.query.len == 0) return;
        // ponytail: ASCII case folding. Fold with a table when non-ASCII names need
        // case-insensitive search.
        const q = try std.ascii.allocLowerString(arena, f.query);
        var found: std.ArrayList(Hit) = .empty;
        for (cells) |c| {
            found.clearRetainingCapacity();
            if (std.ascii.findIgnoreCase(c.rel, q) != null) {
                try found.append(arena, .{ .row = c.row, .kind = .cell, .name = c.rel });
            }
            if (c.text) |bytes| try scan(arena, c.row, bytes, q, &found);
            for (found.items, 0..) |h, i| {
                if (i > 0 and same(found.items[i - 1], h)) continue; // The `dedup`
                if (f.hits.items.len == HITS_MAX) {
                    f.more = true;
                    return;
                }
                try f.hits.append(arena, h);
            }
        }
        assert(f.hits.items.len <= HITS_MAX);
    }
};

/// The cell name of a cellref: its last `:`/`/` segment up to the first `.` (`dev:nfet` →
/// `nfet`, `lib/sub/ota.shcomp` → `ota`).
pub fn cellName(cellref: []const u8) []const u8 {
    assert(cellref.len < 1 << 20);
    const cut = std.mem.lastIndexOfAny(u8, cellref, ":/");
    const tail = if (cut) |i| cellref[i + 1 ..] else cellref;
    const stem = tail[0 .. std.mem.indexOfScalar(u8, tail, '.') orelse tail.len];
    assert(std.mem.indexOfAny(u8, stem, ":/.") == null);
    assert(stem.len <= cellref.len);
    return stem;
}

fn scan(
    arena: Allocator,
    row: u32,
    bytes: []const u8,
    q: []const u8,
    found: *std.ArrayList(Hit),
) !void {
    assert(q.len > 0);
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    var d = format.parse(arena, bytes, &diags) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Invalid => return,
    };
    for (0..d.recordCount()) |i| {
        const r: u32 = @intCast(i);
        var h: Hit = .{ .row = row, .kind = .inst, .name = "" };
        switch (d.recordKind(r)) {
            .inst => {
                const a = d.findAttr(r, "name");
                h.name = if (a) |x| d.attrValue(x, 0) orelse "" else "";
                h.detail = cellName(d.field(r, 1) orelse "");
            },
            .label, .port => h = .{ .row = row, .kind = .net, .name = d.field(r, 4) orelse "" },
            .text => h = .{ .row = row, .kind = .text, .name = d.field(r, 4) orelse "" },
            else => continue,
        }
        if (h.name.len == 0 or !(std.ascii.findIgnoreCase(h.name, q) != null or
            std.ascii.findIgnoreCase(h.detail, q) != null)) continue;
        h.name = try arena.dupe(u8, h.name);
        h.detail = try arena.dupe(u8, h.detail);
        try found.append(arena, h);
    }
    assert(found.items.len <= d.recordCount() + 1);
}

fn same(a: Hit, b: Hit) bool {
    assert(a.name.len < 1 << 30);
    assert(b.name.len < 1 << 30);
    if (a.kind != b.kind) return false;
    return std.mem.eql(u8, a.name, b.name) and std.mem.eql(u8, a.detail, b.detail);
}

test "cell names drop library and directory" {
    try std.testing.expectEqualStrings("nfet_01v8", cellName("dev:nfet_01v8"));
    try std.testing.expectEqualStrings("inv", cellName("./inv"));
    try std.testing.expectEqualStrings("ota", cellName("lib/sub/ota.shcomp"));
    try std.testing.expectEqualStrings("plain", cellName("plain"));
}

test "hits across cells, capped" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const text =
        \\schemify 1 shcomp
        \\impl me schematic
        \\inst 0abcde core:res
        \\  at 0 0 R0
        \\  name R1
        \\label 1abcde 0 0 R0 OUT
        \\
    ;
    var f: Find = .{};
    const cells = [_]Cell{
        .{ .row = 0, .rel = "amp.shcomp", .text = text },
        .{ .row = 2, .rel = "rc.shcomp" },
    };
    try f.run(arena.allocator(), "  r ", &cells);
    try std.testing.expectEqualStrings("r", f.query);
    try std.testing.expectEqual(@as(usize, 2), f.hits.items.len);
    try std.testing.expectEqual(HitKind.inst, f.hits.items[0].kind);
    try std.testing.expectEqualStrings("res", f.hits.items[0].detail);
    try std.testing.expectEqual(@as(u32, 2), f.hits.items[1].row);
    try f.run(arena.allocator(), "out", &.{.{ .row = 0, .rel = "amp.shcomp", .text = text }});
    try std.testing.expectEqual(HitKind.net, f.hits.items[0].kind);
    try f.run(arena.allocator(), " ", &.{.{ .row = 0, .rel = "amp.shcomp", .text = text }});
    try std.testing.expectEqual(@as(usize, 0), f.hits.items.len);
}
