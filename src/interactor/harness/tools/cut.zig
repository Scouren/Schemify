//! A result past one reply's bytes, cut so that it still reads: a JSON
//! result keeps its shape (its first rows, and every member that is not a long list), any other
//! text its first lines. With it go the row count, the id of the whole result and the tool that
//! reads it (`artifact.read`). The answer is JSON of at most `CONTENT_MAX` bytes whatever the
//! result was. Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const json = @import("../../../entity/json/json.zig");
const ports_mod = @import("ports.zig");
const Out = std.ArrayList(u8);

const MAX = ports_mod.CONTENT_MAX;
/// Levels of a result written; what lies deeper is left out.
const DEPTH_MAX = 16;
/// List items and string bytes the first try keeps; each next one keeps half.
const ITEMS: usize = 2048;
const BYTES: usize = 12 << 10;
/// Tries: after this many halvings one item and a few bytes of each are left.
const TRIES = 16;

const NARROW = "the result is longer than one reply, and head is its start: ask for less " ++
    "(response_format concise, a smaller limit or a later offset, fewer corners, or a narrower " ++
    "query)";
const READ = ", or read the whole with tools.call {\"name\":\"artifact.read\",\"args\":{\"id\":" ++
    "<artifact>,\"offset\":0}}";

/// `d`, or past `CONTENT_MAX` the truncated object; `artifact` is the id the whole is kept as
/// ("": it is not).
pub fn cap(a: Allocator, d: []const u8, artifact: []const u8) Allocator.Error![]const u8 {
    if (d.len <= MAX) return d;
    var tree: json.Tree = .empty;
    defer tree.deinit(a);
    const starts = d[0] == '{' or d[0] == '[';
    const doc: ?json.Node = if (starts) switch (try json.parse(&tree, a, d)) {
        .ok => |n| n,
        .err => null,
    } else null;
    var out: Out = .empty;
    const rows = if (doc) |n| longest(&tree, n) else std.mem.count(u8, d, "\n") + 1;
    try out.print(a, "{{\"truncated\":true,\"bytes\":{d},", .{d.len});
    if (rows > 1) try out.print(a, "\"rows\":{d},", .{rows});
    if (artifact.len > 0) try out.print(a, "\"artifact\":\"{s}\",", .{artifact});
    try out.appendSlice(a, "\"narrow\":");
    try json.writeStr(if (artifact.len > 0) NARROW ++ READ else NARROW, a, &out);
    try out.appendSlice(a, ",\"head\":");
    const start = out.items.len;
    var c: Cut = .{ .a = a, .out = &out, .tree = &tree };
    for (0..TRIES) |_| {
        out.shrinkRetainingCapacity(start);
        if (doc) |n| try c.node(n, 0) else try c.lines(d);
        if (out.items.len < MAX) break;
        c.items = @max(c.items / 2, 1);
        c.bytes = @max(c.bytes / 2, 16);
    } else {
        // Thousands of lists inside lists: the head says only that.
        out.shrinkRetainingCapacity(start);
        try out.appendSlice(a, "null");
    }
    try out.append(a, '}');
    assert(out.items.len <= MAX);
    return out.items;
}

/// The items of the longest list of `n` or of its members: the rows of the result.
fn longest(tree: *const json.Tree, n: json.Node) usize {
    if (tree.tagOf(n) == .arr) return tree.items(n).len;
    if (tree.tagOf(n) != .obj) return 0;
    const p = tree.pairs(n);
    var most: usize = 0;
    for (0..p.len / 2) |i| if (tree.tagOf(p[2 * i + 1]) == .arr) {
        most = @max(most, tree.items(p[2 * i + 1]).len);
    };
    return most;
}

/// One try: what it may keep of each list and string. It stops writing once the reply is full.
const Cut = struct {
    a: Allocator,
    out: *Out,
    tree: *const json.Tree,
    items: usize = ITEMS,
    bytes: usize = BYTES,

    fn full(c: *const Cut) bool {
        return c.out.items.len >= MAX;
    }

    /// Writes `n` cut. Depth is bounded by `DEPTH_MAX`.
    fn node(c: *Cut, n: json.Node, depth: u32) Allocator.Error!void {
        assert(depth <= DEPTH_MAX);
        if (c.full()) return;
        switch (c.tree.tagOf(n)) {
            .str => try c.str(c.tree.asStr(n).?),
            .arr, .obj => if (depth == DEPTH_MAX) {
                try c.out.appendSlice(c.a, "\"…\"");
            } else try c.list(n, depth),
            else => try json.write(c.tree, n, c.a, c.out),
        }
    }

    /// Writes a list or an object: its first `items`, then how many were left out.
    fn list(c: *Cut, n: json.Node, depth: u32) Allocator.Error!void {
        const arr = c.tree.tagOf(n) == .arr;
        const all = if (arr) c.tree.items(n) else c.tree.pairs(n);
        const step: usize = if (arr) 1 else 2;
        const count = all.len / step;
        const kept = @min(count, c.items);
        assert(all.len == count * step);
        try c.out.append(c.a, if (arr) '[' else '{');
        for (0..kept) |i| {
            if (c.full()) return;
            if (i > 0) try c.out.append(c.a, ',');
            if (!arr) {
                try json.write(c.tree, all[2 * i], c.a, c.out);
                try c.out.append(c.a, ':');
            }
            try c.node(all[step * i + step - 1], depth + 1);
        }
        if (kept < count) {
            try c.out.print(c.a, ",{s}\"{d} more of {d}\"", .{
                if (arr) "" else "\"…\":",
                count - kept,
                count,
            });
        }
        try c.out.append(c.a, if (arr) ']' else '}');
    }

    /// Writes string `s`, cut at a character.
    fn str(c: *Cut, s: []const u8) Allocator.Error!void {
        if (s.len <= c.bytes) return json.writeStr(s, c.a, c.out);
        const n = whole(s, c.bytes);
        const text = try std.fmt.allocPrint(c.a, "{s}… {d} more bytes", .{ s[0..n], s.len - n });
        try json.writeStr(text, c.a, c.out);
    }

    /// Writes plain text `d`: its first `bytes`, at a line's end when one is near.
    fn lines(c: *Cut, d: []const u8) Allocator.Error!void {
        const n = whole(d, c.bytes);
        const nl = std.mem.lastIndexOfScalar(u8, d[0..n], '\n') orelse 0;
        try json.writeStr(d[0..if (nl > n / 2) nl else n], c.a, c.out);
    }
};

/// At most `max` bytes of `s`, as whole characters.
fn whole(s: []const u8, max: usize) usize {
    var n = @min(s.len, max);
    while (n > 0 and n < s.len and s[n] & 0xC0 == 0x80) n -= 1;
    return n;
}

test "whatever the result, its head is JSON within one reply" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var rnd: std.Random.DefaultPrng = .init(7);
    for (0..64) |k| {
        var d: Out = .empty;
        const r = rnd.random();
        try d.append(a, if (k % 2 == 0) '[' else '{');
        var i: usize = 0;
        // Bounded: each pass adds a few bytes to a text of 20 to 60 KiB.
        while (d.items.len < (20 << 10) + r.uintLessThan(usize, 40 << 10)) : (i += 1) {
            if (i > 0) try d.append(a, ',');
            if (k % 2 == 1) try d.print(a, "\"k{d}\":", .{i});
            switch (r.uintLessThan(u32, 4)) {
                0 => try d.print(a, "[{d},[[\"\\\"é\\n\"]],{{\"z\":null}}]", .{i}),
                1 => {
                    try d.append(a, '"');
                    try d.appendNTimes(a, 'q', r.uintLessThan(usize, 9000));
                    try d.append(a, '"');
                },
                2 => {
                    const deep = r.uintLessThan(usize, 60);
                    try d.appendNTimes(a, '[', deep + 1);
                    try d.appendNTimes(a, ']', deep + 1);
                },
                else => try d.print(a, "{d}.5", .{i}),
            }
        }
        try d.append(a, if (k % 2 == 0) ']' else '}');
        const got = try cap(a, d.items, "0123456789abcdef");
        try t.expect(got.len <= MAX);
        const v = try std.json.parseFromSliceLeaky(std.json.Value, a, got, .{});
        try t.expect(v.object.get("head").? != .null);
        // A text that is no JSON, though it starts like it.
        const bad = try cap(a, d.items[0 .. d.items.len - 1], "");
        try t.expect(try std.json.validate(a, bad));
        try t.expect(bad.len <= MAX);
    }
    // More lists than any cut leaves room for.
    var wide: Out = .empty;
    for (0..12) |_| try wide.appendSlice(a, "{\"k\":[");
    try wide.appendNTimes(a, ' ', MAX);
    for (0..12) |_| try wide.appendSlice(a, "]}");
    try t.expect((try cap(a, wide.items, "")).len <= MAX);
}
