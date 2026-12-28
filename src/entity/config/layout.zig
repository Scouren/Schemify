//! Named dock layouts: the `Layout` rows of `Table.layouts`, the checks `schemify.layout.define`
//! makes, and the layouts file `lua/layouts.lua` under the config directory (written only by the
//! editor's "Save layout as…"). File text in → layouts out, and back; the file holds one
//! `schemify.layout.define` line per saved layout, read here without running Lua. A bad line is
//! skipped alone.
//!
//! Memory: rows, lists and messages come from the `arena` passed in; `write` uses `gpa` for
//! its output and scratch. Failure: refusals are text; only `error.OutOfMemory` is an error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

const text = @import("../text/text.zig");
const settings = @import("settings.zig");
const table = @import("table.zig");

/// The layouts file, relative to the config directory.
pub const FILE = "lua/layouts.lua";
/// Most named layouts one config holds.
pub const LAYOUTS_MAX = 64;
/// The docks a layout names, in `Layout.panes` order (the UI's `Dock::ALL`).
pub const DOCKS = [_][]const u8{ "left", "right", "bottom" };

/// One named layout: which pane each dock shows (null: hidden) and the docks' sizes (null:
/// keep the current size). Zen mode is the layout with every dock hidden.
pub const Layout = struct {
    /// One word of `[A-Za-z0-9_-]`, at most 64 bytes: the `view.layout.<name>` suffix.
    name: []const u8,
    /// The pane id per dock, by `DOCKS` index; a pane id is a word of the same alphabet.
    panes: [3]?[]const u8 = @splat(null),
    /// Size per dock in logical px, in `[1, 4096]`.
    sizes: [3]?u16 = @splat(null),
};

/// The prefix of every file line.
const OPEN = "schemify.layout.define(";
/// Largest dock size, px.
const SIZE_MAX: u16 = 4096;

/// Reads a layouts file: blank lines and `--` comments are skipped; every other line must be
/// one layout as `write` writes it. Returns the layouts, names unique (a later line replaces
/// an earlier), at most `LAYOUTS_MAX`, and appends one `lua/layouts.lua:N: …` per skipped
/// line to `warnings`.
// tidy: allow-fn(allocation-in-loop) error path: one message, then return
pub fn parse(
    arena: Allocator,
    source: []const u8,
    warnings: *std.ArrayList([]const u8),
) !std.ArrayList(Layout) {
    var out: std.ArrayList(Layout) = .empty;
    var it = text.lines.lines(source);
    var n: usize = 0;
    while (it.next()) |raw| : (n += 1) {
        const line = text.unicode.trim(raw);
        if (line.len == 0 or std.mem.startsWith(u8, line, "--")) continue;
        switch (try layoutLine(arena, line)) {
            .err => |e| try warnings.append(arena, try std.fmt.allocPrint(
                arena,
                FILE ++ ":{d}: {s}",
                .{ n + 1, e },
            )),
            .ok => |l| if (try put(arena, &out, l)) |e| {
                try warnings.append(arena, try std.fmt.allocPrint(
                    arena,
                    FILE ++ ":{d}: {s}",
                    .{ n + 1, e },
                ));
            },
        }
    }
    assert(out.items.len <= LAYOUTS_MAX);
    for (out.items) |l| assert(valid(l));
    return out;
}

/// Appends the file text to `out`: a header comment, then one line per layout in name order.
/// `parse` reads it back to the same layouts, and Lua runs it to the same
/// `schemify.layout.define` calls. Every layout passes `refusal` (asserted).
// tidy: allow-fn(allocation-in-loop) a writer: length known only as written
pub fn write(gpa: Allocator, layouts: []const Layout, out: *std.ArrayList(u8)) !void {
    const start = out.items.len;
    try out.appendSlice(gpa, "-- Written by Schemify (View -> Save layout as). A layout of the " ++
        "same name defined in\n-- init.lua wins; this file is rewritten whole on every save.\n");
    const order = try gpa.alloc(*const Layout, layouts.len);
    defer gpa.free(order);
    for (layouts, order) |*l, *o| o.* = l;
    std.mem.sort(*const Layout, order, {}, byName);
    for (order) |l| {
        assert(valid(l.*));
        try out.appendSlice(gpa, OPEN);
        try settings.quote(gpa, out, l.name);
        try out.appendSlice(gpa, ", { ");
        var first = true;
        for (DOCKS, l.panes) |d, pane| {
            const p = pane orelse continue;
            if (!first) try out.appendSlice(gpa, ", ");
            first = false;
            try out.print(gpa, "{s} = ", .{d});
            try settings.quote(gpa, out, p);
        }
        var sizes = false;
        for (DOCKS, l.sizes) |d, size| {
            const px = size orelse continue;
            if (!sizes) try out.appendSlice(gpa, if (first) "sizes = { " else ", sizes = { ");
            if (sizes) try out.appendSlice(gpa, ", ");
            sizes = true;
            try out.print(gpa, "{s} = {d}", .{ d, px });
        }
        if (sizes) try out.appendSlice(gpa, " }");
        try out.appendSlice(gpa, " })\n");
    }
    assert(std.mem.count(u8, out.items[start..], "\n") == layouts.len + 2);
}

/// Why `l` is not a layout row, null when it is.
// tidy: allow-fn(allocation-in-loop) error path: one message, then return
pub fn refusal(arena: Allocator, l: Layout) !?[]const u8 {
    if (!word(l.name)) {
        const f = "layout: bad name `{s}` (one word of A-Z a-z 0-9 _ -)";
        return try std.fmt.allocPrint(arena, f, .{l.name});
    }
    for (DOCKS, l.panes) |d, pane| {
        const p = pane orelse continue;
        if (!word(p)) {
            return try std.fmt.allocPrint(arena, "layout: bad pane id `{s}` for `{s}`", .{ p, d });
        }
    }
    for (DOCKS, l.sizes) |d, size| {
        const px = size orelse continue;
        if (px < 1 or px > SIZE_MAX) {
            const f = "layout: sizes.{s} = {d} is outside [1, {d}]";
            return try std.fmt.allocPrint(arena, f, .{ d, px, SIZE_MAX });
        }
    }
    assert(valid(l));
    return null;
}

/// Replaces the row named `l.name` in `rows`, or appends `l`; past `LAYOUTS_MAX` returns
/// "more than 64 layouts" and changes nothing. `l` passes `refusal`.
pub fn put(gpa: Allocator, rows: *std.ArrayList(Layout), l: Layout) !?[]const u8 {
    assert(valid(l));
    for (rows.items) |*r| {
        if (std.mem.eql(u8, r.name, l.name)) {
            r.* = l;
            return null;
        }
    }
    if (rows.items.len >= LAYOUTS_MAX) return std.fmt.comptimePrint(
        "more than {d} layouts",
        .{LAYOUTS_MAX},
    );
    try rows.append(gpa, l);
    assert(rows.items.len <= LAYOUTS_MAX);
    return null;
}

// ---- private ----

/// `refusal(l) == null` without allocating (for asserts).
fn valid(l: Layout) bool {
    if (!word(l.name)) return false;
    for (l.panes) |p| if (p != null and !word(p.?)) return false;
    for (l.sizes) |s| if (s != null and (s.? < 1 or s.? > SIZE_MAX)) return false;
    return true;
}

/// One word of `[A-Za-z0-9_-]`, 1 to 64 bytes.
fn word(s: []const u8) bool {
    if (s.len == 0 or s.len > 64) return false;
    for (s) |b| if (!std.ascii.isAlphanumeric(b) and b != '_' and b != '-') return false;
    assert(s.len <= 64);
    return true;
}

fn byName(_: void, a: *const Layout, b: *const Layout) bool {
    return std.mem.order(u8, a.name, b.name) == .lt;
}

/// The index of dock `k` in `DOCKS`.
fn dockIndex(k: []const u8) ?usize {
    for (DOCKS, 0..) |d, i| if (std.mem.eql(u8, d, k)) return i;
    return null;
}

const Res = table.Res(Layout);

/// One file line, exactly as `write` writes it.
fn layoutLine(arena: Allocator, line: []const u8) !Res {
    assert(line.len != 0);
    const shape = "not `schemify.layout.define(\"<name>\", { … })`";
    const unicode = text.unicode;
    if (!std.mem.startsWith(u8, line, OPEN)) return .{ .err = shape };
    const body = std.mem.cutSuffix(u8, line[OPEN.len..], ")") orelse return .{ .err = shape };
    const comma = std.mem.indexOf(u8, body, ", {") orelse return .{ .err = shape };
    const name = try settings.unquote(arena, unicode.trim(body[0..comma])) orelse
        return .{ .err = shape };
    const rest = std.mem.cutSuffix(u8, unicode.trim(body[comma + 3 ..]), "}") orelse
        return .{ .err = shape };
    var l: Layout = .{ .name = name };
    var docks = unicode.trim(rest);
    var sizes: []const u8 = "";
    // `sizes = { … }` is the last field when present.
    if (std.mem.indexOf(u8, docks, "sizes = {")) |at| {
        sizes = std.mem.cutSuffix(u8, unicode.trim(docks[at + 9 ..]), "}") orelse
            return .{ .err = shape };
        docks = docks[0..at];
    }
    var fields = std.mem.splitScalar(u8, docks, ',');
    while (fields.next()) |raw| {
        const field = unicode.trim(raw);
        if (field.len == 0) continue;
        const eq = std.mem.indexOf(u8, field, " = ") orelse return .{ .err = shape };
        const d = dockIndex(field[0..eq]) orelse return .{ .err = "unknown dock" };
        l.panes[d] = try settings.unquote(arena, field[eq + 3 ..]) orelse
            return .{ .err = "a pane id is a string" };
    }
    var px = std.mem.splitScalar(u8, sizes, ',');
    while (px.next()) |raw| {
        const field = unicode.trim(raw);
        if (field.len == 0) continue;
        const eq = std.mem.indexOf(u8, field, " = ") orelse return .{ .err = shape };
        const d = dockIndex(field[0..eq]) orelse return .{ .err = "unknown dock" };
        l.sizes[d] = text.int.parse(u16, field[eq + 3 ..], 10) catch
            return .{ .err = "a size is an integer" };
    }
    if (try refusal(arena, l)) |e| return .{ .err = e };
    return .{ .ok = l };
}

test "layouts file round trips" {
    var a = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer a.deinit();
    const ar = a.allocator();
    const review: Layout = .{
        .name = "review",
        .panes = .{ "explorer", "agent", null },
        .sizes = .{ 240, null, 180 },
    };
    const zen: Layout = .{ .name = "zen-2" };
    var out: std.ArrayList(u8) = .empty;
    try write(ar, &.{ zen, review }, &out);
    const want = "schemify.layout.define(\"review\", { left = \"explorer\", right = \"agent\", " ++
        "sizes = { left = 240, bottom = 180 } })";
    try std.testing.expect(std.mem.indexOf(u8, out.items, want) != null);
    var warnings: std.ArrayList([]const u8) = .empty;
    const back = try parse(ar, out.items, &warnings);
    try std.testing.expectEqual(0, warnings.items.len);
    try std.testing.expectEqualDeep(&[_]Layout{ review, zen }, back.items);
    const bad = "os.execute('x')\nschemify.layout.define(\"x.y\", {  })\n" ++
        "schemify.layout.define(\"ok\", { top = \"a\" })\n";
    const none = try parse(ar, bad, &warnings);
    try std.testing.expectEqual(0, none.items.len);
    try std.testing.expectEqual(3, warnings.items.len);
}
