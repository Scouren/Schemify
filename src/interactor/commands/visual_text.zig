//! The words of the visual diff: one line per change for the changes list, the tooltip with every
//! changed value old -> new, and the short label drawn beside a modified object. ASCII only: `->`,
//! `-` for an absent value and `..` for a cut one. Pure: a `DocDiff` in, text in the caller's
//! allocator out. Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../../entity/doc/doc.zig");
const DocDiff = doc.docdiff.DocDiff;
const ObjChange = doc.docdiff.ObjChange;

/// Changed values a canvas label or a list line shows before counting the rest.
const LABEL_PROPS = 2;
/// Longest value shown whole, bytes (the rest is cut).
const SHOWN_MAX = 24;

/// The change's sign: `+` added, `-` removed, `~` modified, `>` moved.
fn sign(c: ObjChange) u8 {
    return switch (c) {
        .added => '+',
        .removed => '-',
        .modified => '~',
        .moved => '>',
    };
}

/// One line of the changes list: sign, record word, name (an instance's `name`, else its key)
/// and, for a modified object, its first changed values (`~ inst M2  W 1u -> 9u`).
pub fn summary(a: Allocator, d: *const DocDiff, i: usize) Allocator.Error![]u8 {
    assert(i < d.len());
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "{c} {s} {s}", .{ sign(d.change[i]), @tagName(d.kind[i]), name(d, i) });
    if (d.change[i] == .modified) {
        const p = d.props(i);
        if ((d.kind[i] == .body or d.kind[i] == .code) and p.len == 1 and
            std.mem.eql(u8, p[0].name, "text")) return out.items;
        try out.appendSlice(a, "  ");
        try values(a, &out, d, i, LABEL_PROPS);
    }
    return out.items;
}

/// The hover tooltip of row `i`: what happened, then every changed value old -> new.
pub fn tooltip(a: Allocator, d: *const DocDiff, i: usize) Allocator.Error![]u8 {
    assert(i < d.len());
    const what = switch (d.change[i]) {
        .added => "added",
        .removed => "removed",
        .modified => "modified",
        .moved => "moved",
    };
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "{s} {s} {s}", .{ @tagName(d.kind[i]), name(d, i), what });
    for (d.props(i)) |p| {
        const change = .{ p.name, try shown(a, p.old), try shown(a, p.new) };
        try out.print(a, "\n{s}: {s} -> {s}", change);
    }
    return out.items;
}

/// The label drawn beside a modified object: its first changed values.
pub fn label(a: Allocator, d: *const DocDiff, i: usize) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    try values(a, &out, d, i, LABEL_PROPS);
    return out.items;
}

/// Whether a change of a `k` changes the circuit, and not only its drawing.
pub fn electrical(k: @FieldType(doc.Target, "kind")) bool {
    return switch (k) {
        .wire, .line, .rect, .arc, .circle, .poly, .stext, .text, .shape, .header => false,
        else => true,
    };
}

/// How many objects of the circuit `d` adds, removes and changes; of a redraw alone, how many it
/// changes. A net's name that goes in one place and comes in another is drawn anew, no more.
pub fn tally(d: *const DocDiff) [3]u32 {
    var n: [3]u32 = @splat(0);
    for (d.change, d.kind, 0..) |c, k, i| {
        if (!electrical(k) or c == .moved or redrawn(d, i)) continue;
        n[@min(@backingInt(c), 2)] += 1;
    }
    if (std.mem.eql(u32, &n, &.{ 0, 0, 0 })) n[2] = @intCast(d.len());
    return n;
}

// ponytail: each name row against every other; a set of the names when a diff has thousands.
fn redrawn(d: *const DocDiff, i: usize) bool {
    if (d.kind[i] != .label and d.kind[i] != .port) return false;
    const other: ObjChange = switch (d.change[i]) {
        .added => .removed,
        .removed => .added,
        else => return false,
    };
    for (d.change, d.kind, 0..) |c, k, j| {
        if (c != other or (k != .label and k != .port)) continue;
        if (std.mem.eql(u8, name(d, i), name(d, j))) return true;
    }
    return false;
}

/// `+1 -2 ~3`, without what there is none of; "" for no change.
pub fn counted(a: Allocator, n: [3]u32) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (n, "+-~") |x, c| {
        if (x > 0) try out.print(a, "{s}{c}{d}", .{ if (out.items.len > 0) " " else "", c, x });
    }
    return out.items;
}

/// What a person calls row `i`: an instance's `name`, a label's or a port's net, else its key.
pub fn name(d: *const DocDiff, i: usize) []const u8 {
    const rec = d.new[i] orelse d.old[i] orelse return d.key[i];
    if (d.kind[i] == .label or d.kind[i] == .port) return rec.fields[rec.fields.len - 1];
    const attr = rec.findAttr("name") orelse return d.key[i];
    return if (attr.values.len > 0) attr.values[0] else d.key[i];
}

/// Appends the first `max` changed values of row `i` as `k old -> new`, then `+n` for the rest.
fn values(a: Allocator, out: *std.ArrayList(u8), d: *const DocDiff, i: usize, max: usize) !void {
    const props = d.props(i);
    for (props[0..@min(props.len, max)], 0..) |p, k| {
        if (k > 0) try out.appendSlice(a, ", ");
        try out.print(a, "{s} {s} -> {s}", .{ p.name, try shown(a, p.old), try shown(a, p.new) });
    }
    if (props.len > max) try out.print(a, ", +{d}", .{props.len - max});
}

/// A value as a label shows it: `-` when absent, else its first line, at most `SHOWN_MAX`
/// bytes (the cut ends in `..`), every byte past ASCII a `?`.
fn shown(a: Allocator, v: []const u8) Allocator.Error![]const u8 {
    const nl = std.mem.indexOfScalar(u8, v, '\n') orelse v.len;
    const first = v[0..nl];
    if (first.len == 0) return "-";
    const cut = first.len > SHOWN_MAX;
    const out = try a.dupe(u8, if (cut) first[0 .. SHOWN_MAX - 2] else first);
    for (out) |*c| if (c.* < 0x20 or c.* > 0x7e) {
        c.* = '?';
    };
    return if (cut) try std.fmt.allocPrint(a, "{s}..", .{out}) else out;
}

test "a value shows its first line, cut and ASCII" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("-", try shown(a, ""));
    try std.testing.expectEqualStrings("1u", try shown(a, "1u\nsecond"));
    try std.testing.expectEqualStrings("a?b", try shown(a, "a\xc3b"));
    const long = "abcdefghijklmnopqrstuvwxyz0123";
    try std.testing.expectEqualStrings("abcdefghijklmnopqrstuv..", try shown(a, long));
}
