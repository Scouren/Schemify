//! The `layout.records` codec: config syntax, `set dock.<side> <pane>`,
//! `set dock.<side>.shown 1|0`, `set dock.<side>.size <px>`, `set pane.<id> <side>`,
//! `set split.<id> <px to 1e-3>`. Parsing skips what it cannot read; a file that does not parse is
//! the default layout.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const format = @import("../format/format.zig");
const docks_mod = @import("docks.zig");
const Docks = docks_mod.Docks;
const Dock = docks_mod.Dock;
const Split = docks_mod.Split;

/// Dock sizes in px, `null` for a dock never resized.
pub const Sizes = [Dock.COUNT]?f32;

/// The layout as file text (caller frees): the docks, their `sizes`, the moved panes and
/// the first `SPLITS_MAX` dividers.
pub fn text(
    gpa: Allocator,
    d: *const Docks,
    sizes: Sizes,
    splits_in: []const Split,
) Allocator.Error![]u8 {
    assert(d.moved.items.len <= docks_mod.MOVED_MAX);
    var doc = try format.Document.init(gpa, .config);
    defer doc.deinit(gpa);
    var k: [96]u8 = undefined;
    var v: [64]u8 = undefined;
    for (std.enums.values(Dock)) |dock| {
        const i = @backingInt(dock);
        const side = @tagName(dock);
        if (d.pane[i]) |p| {
            try set(&doc, gpa, try fmt(&k, "dock.{s}", .{side}), p);
            const on: []const u8 = if (d.is_shown[i]) "1" else "0";
            try set(&doc, gpa, try fmt(&k, "dock.{s}.shown", .{side}), on);
        }
        if (sizes[i]) |px| {
            const n = std.math.lossyCast(u32, @round(px));
            try set(&doc, gpa, try fmt(&k, "dock.{s}.size", .{side}), try fmt(&v, "{d}", .{n}));
        }
    }
    for (d.moved.items) |m| {
        try set(&doc, gpa, try fmt(&k, "pane.{s}", .{m.id}), @tagName(m.dock));
    }
    for (splits_in[0..@min(splits_in.len, docks_mod.SPLITS_MAX)]) |s| {
        const px = @round(s.px * 1000) / 1000;
        try set(&doc, gpa, try fmt(&k, "split.{s}", .{s.id}), try fmt(&v, "{d}", .{px}));
    }
    const out = try format.write(gpa, &doc);
    assert(std.mem.startsWith(u8, out, "schemify 1 config\n"));
    return out;
}

/// Reads a layout file into `d` (which must be default) and returns the dock sizes.
pub fn parse(
    gpa: Allocator,
    scratch: Allocator,
    bytes: []const u8,
    d: *Docks,
) Allocator.Error!Sizes {
    assert(d.moved.items.len == 0);
    var sizes: Sizes = @splat(null);
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    var doc = format.parse(scratch, bytes, &diags) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Invalid => return sizes,
    };
    defer doc.deinit(scratch);
    for (1..doc.recordCount()) |row| {
        const r: u32 = @intCast(row);
        if (doc.recordKind(r) != .set) continue;
        const k = doc.field(r, 0) orelse continue;
        const v = doc.field(r, 1) orelse continue;
        if (std.mem.startsWith(u8, k, "pane.")) {
            const p = k["pane.".len..];
            const dock = std.meta.stringToEnum(Dock, v) orelse continue;
            if (d.moved.items.len >= docks_mod.MOVED_MAX) continue;
            if (std.mem.indexOfScalar(u8, p, '.') != null) continue;
            try d.moved.ensureUnusedCapacity(gpa, 1);
            const own = try gpa.dupe(u8, p);
            for (d.moved.items, 0..) |m, i| {
                if (!std.mem.eql(u8, m.id, p)) continue;
                gpa.free(d.moved.orderedRemove(i).id);
                break;
            }
            d.moved.appendAssumeCapacity(.{ .id = own, .dock = dock });
            continue;
        }
        if (!std.mem.startsWith(u8, k, "dock.")) continue;
        const rest = k["dock.".len..];
        const dot = std.mem.indexOfScalar(u8, rest, '.');
        const side = if (dot) |x| rest[0..x] else rest;
        const field = if (dot) |x| rest[x + 1 ..] else "";
        const dock = std.meta.stringToEnum(Dock, side) orelse continue;
        const i = @backingInt(dock);
        if (field.len == 0) {
            if (v.len == 0 or std.mem.indexOfScalar(u8, v, '.') != null) continue;
            const own = try gpa.dupe(u8, v);
            if (d.pane[i]) |old| gpa.free(old);
            d.pane[i] = own;
        } else if (std.mem.eql(u8, field, "shown")) {
            d.is_shown[i] = std.mem.eql(u8, v, "1");
        } else if (std.mem.eql(u8, field, "size")) {
            sizes[i] = if (parseU16(v)) |n| @floatFromInt(n) else null;
        }
    }
    for (&d.is_shown, d.pane) |*s, p| s.* = s.* and p != null;
    assert(d.moved.items.len <= docks_mod.MOVED_MAX);
    return sizes;
}

/// The dividers a layout file holds (ids `arena`-owned): `split.<id>` with a non-empty id
/// and a value in `0..=SPLIT_VALUE_MAX`, the first `SPLITS_MAX`.
pub fn splits(arena: Allocator, bytes: []const u8) Allocator.Error![]Split {
    assert(bytes.len < 1 << 30);
    var out: std.ArrayList(Split) = .empty;
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    var doc = format.parse(arena, bytes, &diags) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Invalid => return out.items,
    };
    defer doc.deinit(arena);
    for (1..doc.recordCount()) |row| {
        const r: u32 = @intCast(row);
        if (doc.recordKind(r) != .set) continue;
        const k = doc.field(r, 0) orelse continue;
        const v = doc.field(r, 1) orelse continue;
        if (!std.mem.startsWith(u8, k, "split.") or k.len == "split.".len) continue;
        const px = parseF32(v) orelse continue;
        if (!(px >= 0 and px <= docks_mod.SPLIT_VALUE_MAX)) continue;
        if (out.items.len >= docks_mod.SPLITS_MAX) continue;
        try out.append(arena, .{ .id = try arena.dupe(u8, k["split.".len..]), .px = px });
    }
    assert(out.items.len <= docks_mod.SPLITS_MAX);
    return out.items;
}

/// Layout file `bytes` with divider `id` at `px` (caller frees), or without it when `px` is 0
/// (the pane's own size); the docks, their sizes, the moved panes and the other dividers as
/// they were.
pub fn withSplit(
    gpa: Allocator,
    scratch: Allocator,
    bytes: []const u8,
    id: []const u8,
    px: f32,
) Allocator.Error![]u8 {
    assert(id.len > 0);
    assert(px >= 0);
    var d: Docks = .{};
    defer d.deinit(gpa);
    const sizes = try parse(gpa, scratch, bytes, &d);
    var out: std.ArrayList(Split) = .empty;
    if (px > 0) try out.append(scratch, .{ .id = id, .px = @min(px, docks_mod.SPLIT_VALUE_MAX) });
    for (try splits(scratch, bytes)) |s| {
        if (!std.mem.eql(u8, s.id, id)) try out.append(scratch, s);
    }
    return text(gpa, &d, sizes, out.items);
}

/// Layout file `bytes` with the docks `d`; the sizes and the dividers as they were.
pub fn withDocks(a: Allocator, bytes: []const u8, d: *const Docks) Allocator.Error![]u8 {
    var was: Docks = .{};
    const sizes = try parse(a, a, bytes, &was);
    return text(a, d, sizes, try splits(a, bytes));
}

fn set(doc: *format.Document, gpa: Allocator, k: []const u8, v: []const u8) Allocator.Error!void {
    assert(v.len < 1 << 20);
    assert(k.len > 0);
    _ = try doc.beginRecord(gpa, .set);
    try doc.pushField(gpa, k);
    try doc.pushField(gpa, v);
}

fn fmt(buf: []u8, comptime f: []const u8, args: anytype) Allocator.Error![]const u8 {
    assert(buf.len > 0);
    assert(f.len > 0);
    // A pane id longer than the key buffer cannot come from a declared pane.
    return std.fmt.bufPrint(buf, f, args) catch error.OutOfMemory;
}

/// Rust's `u16::from_str`: an optional `+`, then decimal digits that fit.
fn parseU16(s: []const u8) ?u16 {
    assert(s.len < 1 << 20);
    assert(@bitSizeOf(u16) == 16);
    const digits = if (s.len > 0 and s[0] == '+') s[1..] else s;
    if (digits.len == 0) return null;
    for (digits) |c| if (!std.ascii.isDigit(c)) return null;
    return std.fmt.parseInt(u16, digits, 10) catch null;
}

/// Rust's `f32::from_str` over decimal text (sign, digits with an optional point, optional
/// exponent, or `inf`/`nan` words, which no range check passes).
fn parseF32(s: []const u8) ?f32 {
    assert(s.len < 1 << 20);
    assert(docks_mod.SPLIT_VALUE_MAX > 0);
    var i: usize = @intFromBool(s.len > 0 and (s[0] == '+' or s[0] == '-'));
    var digits: usize = 0;
    while (i < s.len and (std.ascii.isDigit(s[i]) or s[i] == '.')) : (i += 1) {
        digits += @intFromBool(s[i] != '.');
    }
    if (digits == 0) return null;
    if (i < s.len and (s[i] == 'e' or s[i] == 'E')) {
        i += 1;
        i += @intFromBool(i < s.len and (s[i] == '+' or s[i] == '-'));
        const start = i;
        while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
        if (i == start) return null;
    }
    if (i != s.len) return null;
    return std.fmt.parseFloat(f32, s) catch null;
}
