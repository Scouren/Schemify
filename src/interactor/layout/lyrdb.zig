//! KLayout marker databases: boxes per category in, the XML KLayout's marker browser loads
//! (`klayout -m <file>`) out. The bridge writes one for LVS mismatches and one for a probed net;
//! the names in it are design names only. Numbers are µm in Rust's f64 Display (`1`, `1.5`,
//! `-0.25`); `&`, `<`, `>` are escaped.
// tidy: allow-file(allocation-in-loop, missing-reserve) cold, per run or report, in an arena

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const text = @import("../../entity/text/text.zig");

/// One marked box under a category (a net or a mismatch): `{x0, y0, x1, y1}` nm,
/// `x0 ≤ x1`, `y0 ≤ y1`.
pub const Marker = struct { category: []const u8, area_nm: [4]i32 };

/// The database of `markers` on top cell `cell`, categories in first-seen order, appended to
/// `out`. Asserts every box is not inverted.
pub fn write(
    a: Allocator,
    cell: []const u8,
    markers: []const Marker,
    out: *std.ArrayList(u8),
) Allocator.Error!void {
    const before = out.items.len;
    try out.appendSlice(a, "<?xml version=\"1.0\" encoding=\"utf-8\"?>\n<report-database>\n");
    try out.appendSlice(a, " <description>Schemify markers</description>\n");
    try out.appendSlice(a, " <generator>schemify</generator>\n <top-cell>");
    try esc(a, out, cell);
    try out.appendSlice(a, "</top-cell>\n <categories>\n");
    // O(M·C) for M markers and C categories (a category is a net, C ≤ 64 there).
    var cats: std.ArrayList([]const u8) = .empty;
    for (markers) |m| {
        assert(m.area_nm[0] <= m.area_nm[2]);
        assert(m.area_nm[1] <= m.area_nm[3]);
        if (seen(cats.items, m.category)) continue;
        try cats.append(a, m.category);
        try out.appendSlice(a, "  <category><name>");
        try esc(a, out, m.category);
        try out.appendSlice(a, "</name><description>");
        try esc(a, out, m.category);
        try out.appendSlice(a, "</description></category>\n");
    }
    try out.appendSlice(a, " </categories>\n <cells>\n  <cell><name>");
    try esc(a, out, cell);
    try out.appendSlice(a, "</name></cell>\n </cells>\n <items>\n");
    for (markers) |m| {
        try out.appendSlice(a, "  <item><category>");
        try esc(a, out, m.category);
        try out.appendSlice(a, "</category><cell>");
        try esc(a, out, cell);
        try out.appendSlice(a, "</cell><values><value>box: (");
        for (m.area_nm, 0..) |v, k| {
            var buf: [text.float.display_max]u8 = undefined;
            try out.appendSlice(
                a,
                text.float.formatDisplay(&buf, @as(f64, @floatFromInt(v)) / 1000.0),
            );
            if (k < 3) try out.append(a, if (k == 1) ';' else ',');
        }
        try out.appendSlice(a, ")</value></values></item>\n");
    }
    try out.appendSlice(a, " </items>\n</report-database>\n");
    assert(out.items.len > before);
}

// ---- private ----

fn seen(cats: []const []const u8, cat: []const u8) bool {
    assert(cats.len < std.math.maxInt(u32));
    for (cats) |c| if (std.mem.eql(u8, c, cat)) return true;
    return false;
}

fn esc(a: Allocator, out: *std.ArrayList(u8), s: []const u8) Allocator.Error!void {
    assert(s.len <= std.math.maxInt(u32));
    const before = out.items.len;
    defer assert(out.items.len >= before + s.len);
    try out.ensureUnusedCapacity(a, s.len);
    for (s) |c| switch (c) {
        '&' => try out.appendSlice(a, "&amp;"),
        '<' => try out.appendSlice(a, "&lt;"),
        '>' => try out.appendSlice(a, "&gt;"),
        else => try out.append(a, c),
    };
}

test "one item per marker under its category" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ms = [_]Marker{
        .{ .category = "net da", .area_nm = .{ 0, 0, 500, 250 } },
        .{ .category = "net da", .area_nm = .{ 1000, 0, 1500, 250 } },
        .{ .category = "net <x>", .area_nm = .{ 0, 0, 500, 250 } },
    };
    var db: std.ArrayList(u8) = .empty;
    try write(a, "dp", &ms, &db);
    try std.testing.expectEqual(3, std.mem.count(u8, db.items, "<item>"));
    try std.testing.expectEqual(2, std.mem.count(u8, db.items, "<category><name>"));
    try std.testing.expect(std.mem.indexOf(u8, db.items, "box: (1,0;1.5,0.25)") != null);
    try std.testing.expect(std.mem.indexOf(u8, db.items, "net &lt;x&gt;") != null);
    var empty: std.ArrayList(u8) = .empty;
    try write(a, "dp", &.{}, &empty);
    try std.testing.expect(std.mem.indexOf(u8, empty.items, "<items>\n </items>") != null);
}
