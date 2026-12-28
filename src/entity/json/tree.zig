//! The JSON value as an SoA tree: one row per node (`tag`, `a`, `b`), numbers in `nums`, string
//! bytes in `bytes`, container children in `kids`. A node is a `u32` handle; a container's children
//! are one contiguous run of `kids`, so reading an array is a slice.
//!
//! Row meaning by tag: `boolean` a = 0 or 1; `num` a = index into `nums`; `str` a, b = offset
//! and length in `bytes`; `arr` a, b = offset and count in `kids`; `obj` a, b = offset and
//! member count in `kids`, which holds 2 handles per member (key `str` node, value node).
//! Objects keep member order and duplicates; `get` returns the first match.
//!
//! Invariants: every handle in `kids` is below the node that owns it (children are built
//! first), so the tree has no cycles. Failure: only allocation; the caller owns the memory.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

/// A node handle: an index into the tree's rows.
pub const Node = u32;

/// The kind of a node (6 values).
pub const Tag = enum(u8) { null, boolean, num, str, arr, obj };

/// One member of an object for `Tree.obj`.
pub const Member = struct { key: []const u8, value: Node };

const Row = struct { tag: Tag, a: u32, b: u32 };

comptime {
    assert(@sizeOf(Tag) == 1);
    assert(@sizeOf(Node) == 4);
}

/// A forest of JSON values; any node can be a root.
pub const Tree = struct {
    rows: std.MultiArrayList(Row) = .empty,
    nums: std.ArrayList(f64) = .empty,
    bytes: std.ArrayList(u8) = .empty,
    kids: std.ArrayList(Node) = .empty,

    pub const empty: Tree = .{};

    pub fn deinit(t: *Tree, gpa: Allocator) void {
        assert(t.nums.items.len <= t.rows.len);
        assert(t.rows.len <= std.math.maxInt(u32));
        t.rows.deinit(gpa);
        t.nums.deinit(gpa);
        t.bytes.deinit(gpa);
        t.kids.deinit(gpa);
        t.* = undefined;
    }

    /// Drops every node and keeps the capacity (one tree per request or response).
    pub fn reset(t: *Tree) void {
        assert(t.rows.len <= std.math.maxInt(u32));
        assert(t.nums.items.len <= t.rows.len);
        t.rows.clearRetainingCapacity();
        t.nums.clearRetainingCapacity();
        t.bytes.clearRetainingCapacity();
        t.kids.clearRetainingCapacity();
        assert(t.rows.len == 0);
    }

    /// Nodes in the tree.
    pub fn len(t: *const Tree) u32 {
        assert(t.rows.len <= std.math.maxInt(u32));
        assert(t.nums.items.len <= t.rows.len);
        return @intCast(t.rows.len);
    }

    fn push(t: *Tree, gpa: Allocator, row: Row) Allocator.Error!Node {
        assert(t.rows.len < std.math.maxInt(u32));
        const n: Node = @intCast(t.rows.len);
        try t.rows.append(gpa, row);
        assert(t.rows.len == n + 1);
        return n;
    }

    /// A `null` node.
    pub fn nullValue(t: *Tree, gpa: Allocator) Allocator.Error!Node {
        assert(t.rows.len < std.math.maxInt(u32));
        assert(t.nums.items.len <= t.rows.len);
        return t.push(gpa, .{ .tag = .null, .a = 0, .b = 0 });
    }

    /// A `true` or `false` node.
    pub fn boolean(t: *Tree, gpa: Allocator, v: bool) Allocator.Error!Node {
        assert(t.rows.len < std.math.maxInt(u32));
        assert(t.nums.items.len <= t.rows.len);
        return t.push(gpa, .{ .tag = .boolean, .a = @intFromBool(v), .b = 0 });
    }

    /// A number node. A non-finite `x` (never decoded) is written as `null`.
    pub fn num(t: *Tree, gpa: Allocator, x: f64) Allocator.Error!Node {
        assert(t.rows.len < std.math.maxInt(u32));
        assert(t.nums.items.len <= t.rows.len);
        const at: u32 = @intCast(t.nums.items.len);
        try t.nums.append(gpa, x);
        assert(t.nums.items[at] == x or std.math.isNan(x));
        return t.push(gpa, .{ .tag = .num, .a = at, .b = 0 });
    }

    /// A string node holding a copy of `s` (raw bytes; written escaped).
    pub fn str(t: *Tree, gpa: Allocator, s: []const u8) Allocator.Error!Node {
        assert(s.len <= std.math.maxInt(u32));
        assert(t.rows.len < std.math.maxInt(u32));
        assert(t.bytes.items.len + s.len <= std.math.maxInt(u32));
        const at: u32 = @intCast(t.bytes.items.len);
        try t.bytes.appendSlice(gpa, s);
        return t.strAt(gpa, at);
    }

    /// A string node over `bytes[at..]`, already appended by the caller (the parser).
    pub fn strAt(t: *Tree, gpa: Allocator, at: u32) Allocator.Error!Node {
        assert(t.rows.len < std.math.maxInt(u32));
        assert(at <= t.bytes.items.len);
        const n: u32 = @intCast(t.bytes.items.len - at);
        return t.push(gpa, .{ .tag = .str, .a = at, .b = n });
    }

    /// An array of `items`, in order.
    pub fn arr(t: *Tree, gpa: Allocator, list: []const Node) Allocator.Error!Node {
        assert(list.len < std.math.maxInt(u32));
        const at: u32 = @intCast(t.kids.items.len);
        for (list) |k| assert(k < t.rows.len);
        try t.kids.appendSlice(gpa, list);
        return t.push(gpa, .{ .tag = .arr, .a = at, .b = @intCast(list.len) });
    }

    /// An object of `members`, in order (duplicate keys kept).
    pub fn obj(t: *Tree, gpa: Allocator, members: []const Member) Allocator.Error!Node {
        try t.kids.ensureUnusedCapacity(gpa, 2 * members.len);
        const at: u32 = @intCast(t.kids.items.len);
        for (members) |m| {
            assert(m.value < t.rows.len);
            const k = try t.str(gpa, m.key);
            t.kids.appendAssumeCapacity(k);
            t.kids.appendAssumeCapacity(m.value);
        }
        assert(t.kids.items.len == at + 2 * members.len);
        return t.push(gpa, .{ .tag = .obj, .a = at, .b = @intCast(members.len) });
    }

    /// A container over `kids[at..]` (the parser's closing bracket); `obj` counts pairs.
    pub fn containerAt(t: *Tree, gpa: Allocator, tag: Tag, at: u32) Allocator.Error!Node {
        assert(tag == .arr or tag == .obj);
        assert(at <= t.kids.items.len);
        const n: u32 = @intCast(t.kids.items.len - at);
        assert(tag == .arr or n % 2 == 0);
        const count = if (tag == .obj) n / 2 else n;
        return t.push(gpa, .{ .tag = tag, .a = at, .b = count });
    }

    pub fn tagOf(t: *const Tree, n: Node) Tag {
        assert(t.nums.items.len <= t.rows.len);
        assert(t.rows.len <= std.math.maxInt(u32));
        assert(n < t.rows.len);
        return t.rows.items(.tag)[n];
    }

    /// The text of a string node; null for any other node.
    pub fn asStr(t: *const Tree, n: Node) ?[]const u8 {
        assert(n < t.rows.len);
        if (t.tagOf(n) != .str) return null;
        const a = t.rows.items(.a)[n];
        const b = t.rows.items(.b)[n];
        assert(a + b <= t.bytes.items.len);
        return t.bytes.items[a..][0..b];
    }

    /// The value of a number node; null for any other node.
    pub fn asNum(t: *const Tree, n: Node) ?f64 {
        assert(n < t.rows.len);
        if (t.tagOf(n) != .num) return null;
        const a = t.rows.items(.a)[n];
        assert(a < t.nums.items.len);
        return t.nums.items[a];
    }

    /// The value of a boolean node; null for any other node.
    pub fn asBool(t: *const Tree, n: Node) ?bool {
        assert(n < t.rows.len);
        if (t.tagOf(n) != .boolean) return null;
        const a = t.rows.items(.a)[n];
        assert(a <= 1);
        return a == 1;
    }

    /// An array's items; empty for any other node.
    pub fn items(t: *const Tree, n: Node) []const Node {
        assert(n < t.rows.len);
        if (t.tagOf(n) != .arr) return &.{};
        const a = t.rows.items(.a)[n];
        const b = t.rows.items(.b)[n];
        assert(a + b <= t.kids.items.len);
        return t.kids.items[a..][0..b];
    }

    /// An object's members as `key, value, key, value, …` handles; empty for any other node.
    pub fn pairs(t: *const Tree, n: Node) []const Node {
        assert(n < t.rows.len);
        if (t.tagOf(n) != .obj) return &.{};
        const a = t.rows.items(.a)[n];
        const b = t.rows.items(.b)[n];
        assert(a + 2 * b <= t.kids.items.len);
        return t.kids.items[a..][0 .. 2 * b];
    }

    /// The first member named `key` of an object; null for a non-object or no such member.
    pub fn get(t: *const Tree, n: Node, key: []const u8) ?Node {
        assert(n < t.rows.len);
        const p = t.pairs(n);
        assert(p.len % 2 == 0);
        var i: usize = 0;
        while (i < p.len) : (i += 2) {
            if (std.mem.eql(u8, t.asStr(p[i]).?, key)) return p[i + 1];
        }
        return null;
    }
};

test "builders and accessors" {
    const gpa = std.testing.allocator;
    var t: Tree = .empty;
    defer t.deinit(gpa);
    const one = try t.num(gpa, 1);
    const yes = try t.boolean(gpa, true);
    const a = try t.arr(gpa, &.{ one, yes });
    const e = try t.obj(gpa, &.{});
    const o = try t.obj(gpa, &.{ .{ .key = "a", .value = a }, .{ .key = "a", .value = e } });
    try std.testing.expectEqual(a, t.get(o, "a").?);
    try std.testing.expectEqual(null, t.get(o, "b"));
    try std.testing.expectEqual(null, t.get(a, "a"));
    try std.testing.expectEqualSlices(Node, &.{ one, yes }, t.items(a));
    try std.testing.expectEqual(true, t.asBool(yes).?);
    try std.testing.expectEqual(1.0, t.asNum(one).?);
    try std.testing.expectEqualStrings("a", t.asStr(t.pairs(o)[2]).?);
    t.reset();
    try std.testing.expectEqual(0, t.len());
}
