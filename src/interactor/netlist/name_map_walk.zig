//! The name map's walking lookups: nets resolved upward through ports, reverse lookups that retry
//! at each `.` of a dotted name, and the leaf list. Recursion depth is the map's hierarchy depth (≤
//! `DEPTH_MAX`, asserted), never the input text's; a `(definition, rest length)` failure memo makes
//! a reverse lookup O(D·k²) finds for k dots over D definitions.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const dialect = @import("dialect.zig");
const layout = @import("layout.zig");
const NameMap = @import("name_map.zig").NameMap;
const NONE = dialect.NONE;
const DEPTH_MAX = dialect.DEPTH_MAX;
const List = dialect.List;

/// Failed `(definition, remaining name length)` states of one reverse lookup.
const Memo = std.AutoHashMapUnmanaged(u64, void);

/// What a reverse-lookup walk carries down: the map, its allocator, the failure memo.
const Walk = struct { m: *const NameMap, gpa: Allocator, memo: *Memo };

fn key(def: u32, len: usize) u64 {
    assert(def != NONE);
    assert(len <= std.math.maxInt(u32));
    return (@as(u64, def) << 32) | len;
}

/// The emitted hierarchical name of the net at `path` (`/X1/n1` → `X1.n1`) into `out`: a
/// port resolves to the net it connects to in the parent, a global to its bare name. False
/// when the path names no emitted instance or no net of its definition. Needs the index.
pub fn netName(m: *const NameMap, gpa: Allocator, path: []const u8, out: *List) !bool {
    assert(m.net_name.items.len == m.net_global.items.len);
    if (path.len < 2 or path[0] != '/') return false;
    const rest = path[1..];
    const slash = std.mem.lastIndexOfScalar(u8, rest, '/');
    const net = if (slash) |i| rest[i + 1 ..] else rest;
    var chain: std.ArrayList([2]u32) = .empty; // (parent definition, row)
    defer chain.deinit(gpa);
    var def: u32 = 0;
    if (slash) |i| {
        var it = std.mem.splitScalar(u8, rest[0..i], '/');
        while (it.next()) |seg| {
            const row = m.findLocal(def, seg) orelse return false;
            try chain.append(gpa, .{ def, @intCast(row) });
            def = m.row_child.items[row];
        }
    }
    assert(chain.items.len <= DEPTH_MAX);
    var id = m.findNet(def, net) orelse return false;
    while (!m.net_global.items[id]) {
        const j = std.mem.indexOfScalar(u32, m.portsOf(def), id) orelse break;
        const link = chain.pop() orelse break; // a port of the top is a top-level net
        const at = @as(usize, m.row_conn.items[link[1]]) + j;
        if (at >= m.conn.items.len) return false;
        id = m.conn.items[at];
        if (id == NONE) return false;
        def = link[0];
    }
    assert(id < m.net_name.items.len);
    const d = m.dialect orelse return false;
    if (!m.net_global.items[id]) for (chain.items) |link| {
        try out.appendSlice(gpa, m.spanText(m.row_emitted.items[link[1]]));
        try out.append(gpa, '.');
    };
    try dialect.pushIdent(gpa, out, m.spanText(m.net_name.items[id]), d);
    return true;
}

/// The path of the instance emitted as `name` (`x1.xm1` → `/X1/M1`) into `out`. Needs the
/// index.
pub fn instPath(m: *const NameMap, gpa: Allocator, name: []const u8, out: *List) !bool {
    assert(m.index != null); // buildIndex first
    var memo: Memo = .empty;
    defer memo.deinit(gpa);
    const start = out.items.len;
    const found = try walkInst(.{ .m = m, .gpa = gpa, .memo = &memo }, 0, name, out, 0);
    assert(!found or out.items[start] == '/');
    assert(found or out.items.len == start);
    return found;
}

/// The path of the net emitted as `name` (`x1.n1` → `/X1/n1`; a global's bare name →
/// `/<name>`) into `out`; takes the escaped or plain spelling. Needs the index.
pub fn netPath(m: *const NameMap, gpa: Allocator, name: []const u8, out: *List) !bool {
    assert(m.index != null); // buildIndex first
    assert(m.dialect != null);
    var scratch: List = .empty;
    defer scratch.deinit(gpa);
    const plain = try m.unescape(gpa, name, &scratch);
    if (m.findSpelled(m.index.?.globals, m.net_name.items, plain)) |id| {
        try out.append(gpa, '/');
        try out.appendSlice(gpa, m.spanText(m.net_name.items[id]));
        return true;
    }
    var memo: Memo = .empty;
    defer memo.deinit(gpa);
    const start = out.items.len;
    const found = try walkNet(.{ .m = m, .gpa = gpa, .memo = &memo }, 0, name, out, 0);
    assert(found or out.items.len == start);
    return found;
}

/// Where `walkLeaves` writes: at most `max` lines after the first `base` of `out`.
const Sink = struct { max: usize, out: *layout.Lines, base: usize };

/// Appends the emitted hierarchical names of the first `max` leaf instances (rows with no
/// child definition), depth first in each definition's row order, one line each.
pub fn leaves(m: *const NameMap, gpa: Allocator, max: usize, out: *layout.Lines) !void {
    const n = out.len();
    if (m.def_rows.items.len >= 2) {
        var prefix: List = .empty;
        defer prefix.deinit(gpa);
        try walkLeaves(m, gpa, 0, &prefix, .{ .max = max, .out = out, .base = n }, 0);
        assert(prefix.items.len == 0);
    }
    assert(out.len() - n <= max);
}

// tidy: allow-fn(recursion) depth is the map's hierarchy depth, asserted <= DEPTH_MAX
fn walkLeaves(
    m: *const NameMap,
    gpa: Allocator,
    def: u32,
    prefix: *List,
    sink: Sink,
    depth: u32,
) !void {
    const max = sink.max;
    const out = sink.out;
    const base = sink.base;
    assert(depth <= DEPTH_MAX);
    const start = prefix.items.len;
    const rows = m.rowsOf(def);
    for (rows[0]..rows[1]) |row| {
        if (out.len() - base >= max) return;
        try prefix.appendSlice(gpa, m.spanText(m.row_emitted.items[row]));
        const child = m.row_child.items[row];
        if (child == NONE) {
            try out.push(gpa, prefix.items);
        } else {
            try prefix.append(gpa, '.');
            try walkLeaves(m, gpa, child, prefix, sink, depth + 1);
        }
        prefix.shrinkRetainingCapacity(start);
    }
    assert(out.len() - base <= max);
}

/// The next `(head, rest)` split of a dotted name: at each `.` left to right, then whole
/// (`rest` null).
const Splits = struct {
    name: []const u8,
    at: usize = 0,
    done: bool = false,

    fn next(s: *Splits) ?struct { []const u8, ?[]const u8 } {
        if (s.done) return null;
        if (std.mem.indexOfScalarPos(u8, s.name, s.at, '.')) |i| {
            s.at = i + 1;
            return .{ s.name[0..i], s.name[i + 1 ..] };
        }
        s.done = true;
        return .{ s.name, null };
    }
};

// tidy: allow-fn(recursion) depth is the map's hierarchy depth, asserted <= DEPTH_MAX
fn walkInst(w: Walk, def: u32, name: []const u8, path: *List, depth: u32) !bool {
    const m = w.m;
    const gpa = w.gpa;
    const memo = w.memo;
    assert(depth <= DEPTH_MAX);
    const start = path.items.len;
    if (memo.contains(key(def, name.len))) return false;
    var it: Splits = .{ .name = name };
    while (it.next()) |sp| {
        const row = m.findEmitted(def, sp[0]) orelse continue;
        try path.append(gpa, '/');
        try path.appendSlice(gpa, m.spanText(m.row_local.items[row]));
        const rest = sp[1] orelse return true;
        const child = m.row_child.items[row];
        if (child != NONE and try walkInst(w, child, rest, path, depth + 1)) return true;
        path.shrinkRetainingCapacity(start);
    }
    assert(path.items.len == start);
    try memo.put(gpa, key(def, name.len), {});
    return false;
}

// tidy: allow-fn(recursion) depth is the map's hierarchy depth, asserted <= DEPTH_MAX
fn walkNet(w: Walk, def: u32, name: []const u8, path: *List, depth: u32) !bool {
    const m = w.m;
    const gpa = w.gpa;
    const memo = w.memo;
    assert(depth <= DEPTH_MAX);
    const start = path.items.len;
    if (memo.contains(key(def, name.len))) return false;
    var scratch: List = .empty;
    defer scratch.deinit(gpa);
    if (m.findNet(def, try m.unescape(gpa, name, &scratch))) |id| {
        try path.append(gpa, '/');
        try path.appendSlice(gpa, m.spanText(m.net_name.items[id]));
        return true;
    }
    var it: Splits = .{ .name = name };
    while (it.next()) |sp| {
        const rest = sp[1] orelse continue;
        const row = m.findEmitted(def, sp[0]) orelse continue;
        const child = m.row_child.items[row];
        if (child == NONE) continue;
        try path.append(gpa, '/');
        try path.appendSlice(gpa, m.spanText(m.row_local.items[row]));
        if (try walkNet(w, child, rest, path, depth + 1)) return true;
        path.shrinkRetainingCapacity(start);
    }
    assert(path.items.len == start);
    try memo.put(gpa, key(def, name.len), {});
    return false;
}
