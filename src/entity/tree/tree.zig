//! `tree`: the hierarchy rows of `schemify tree` and the agent's `doc_tree`: pre-order SoA rows,
//! `countVa`, `isVeriloga`, the box-drawn `text` and the nested `json`. Pure; strings are borrowed
//! from the caller's arena.
//!
//! Invariants: row `i` holds its subtree `i..end`, `end ≤ len`; a child has its parent's depth + 1;
//! at most `NODES_MAX` rows. Text and JSON are built without recursion (JSON bottom-up, children
//! before parents). The walk over an elaboration (`Walk`) waits for the load spine. Goldens: the
//! `tests/fixtures/tree/golden/ladder.{txt,json}`.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const json = @import("../json/json.zig");

/// Rows at most.
pub const NODES_MAX: u32 = 1 << 16;
/// Hierarchy depth at most (the walk refuses deeper).
pub const DEPTH_MAX: u16 = 1024;

/// One row.
pub const Node = struct {
    /// `/`-joined local instance names; `""` for a root.
    path: []const u8,
    /// Display name `lib:cell`.
    cell: []const u8,
    /// The selected impl; `""` when none.
    imp: []const u8,
    lang: []const u8,
    devices: u32,
    /// Verilog-A rows in the subtree, itself included.
    va: u32,
    /// One past the subtree's last row.
    end: u32,
    depth: u16,
    flags: Flags,
};

/// A row's three bits.
pub const Flags = bitpack struct(u8) {
    veriloga: bool = false,
    /// The cell header says `category fundamental`.
    fundamental: bool = false,
    /// Reached by the elaboration itself (else elaborated alone).
    elaborated: bool = false,
    _pad: u5 = 0,
};

pub const Nodes = std.MultiArrayList(Node);

/// The Verilog-A total: the roots' `va`.
pub fn countVa(nodes: Nodes.Slice) u32 {
    assert(nodes.len <= NODES_MAX);
    var n: u32 = 0;
    for (nodes.items(.depth), nodes.items(.va)) |d, v| {
        if (d == 0) n += v;
    }
    assert(n <= nodes.len);
    return n;
}

/// Whether an impl is Verilog-A: its lang, or a `spice` body with a line loading `.hdl`
/// (left-trimmed, any case; a prefix test, so `.hdlx` counts).
pub fn isVeriloga(lang: []const u8, body: []const u8) bool {
    assert(lang.len > 0 or body.len == 0);
    assert(lang.len < 1 << 16);
    assert(body.len < 1 << 30);
    if (std.mem.eql(u8, lang, "veriloga")) return true;
    if (!std.mem.eql(u8, lang, "spice")) return false;
    var it = std.mem.splitScalar(u8, body, '\n');
    while (it.next()) |l| {
        const t = std.mem.trimStart(u8, l, &std.ascii.whitespace);
        if (t.len >= 4 and std.ascii.eqlIgnoreCase(t[0..4], ".hdl")) return true;
    }
    return false;
}

fn later(nodes: Nodes.Slice, i: usize) bool {
    const end = nodes.items(.end)[i];
    assert(end > i);
    assert(end <= nodes.len);
    return end < nodes.len and nodes.items(.depth)[end] == nodes.items(.depth)[i];
}

fn width(s: []const u8) usize {
    assert(s.len < std.math.maxInt(u32));
    assert(s.len < 1 << 24);
    return std.unicode.utf8CountCodepoints(s) catch s.len;
}

/// Appends the rows as text, then `count_va = N`.
pub fn text(a: Allocator, nodes: Nodes.Slice, out: *std.ArrayList(u8)) Allocator.Error!void {
    assert(nodes.len <= NODES_MAX);
    const lefts = try a.alloc([]const u8, nodes.len);
    const imps = try a.alloc([]const u8, nodes.len);
    var bars: std.ArrayList(bool) = .empty;
    var w0: usize = 0;
    var w1: usize = 0;
    for (0..nodes.len) |i| {
        const n = nodes.get(i);
        assert(bars.items.len >= n.depth); // pre-order: a node follows its parent
        bars.items.len = n.depth;
        var left: std.ArrayList(u8) = .empty;
        if (bars.items.len > 1) for (bars.items[1..]) |b| try left.appendSlice(
            a,
            if (b) "│  " else "   ",
        );
        if (n.depth > 0) try left.appendSlice(a, if (later(nodes, i)) "├─ " else "└─ ");
        try bars.append(a, later(nodes, i));
        if (n.path.len > 0) {
            const at = if (std.mem.lastIndexOfScalar(u8, n.path, '/')) |k| k + 1 else 0;
            try left.print(a, "{s} ", .{n.path[at..]});
        }
        try left.appendSlice(a, n.cell);
        if (n.flags.fundamental) try left.appendSlice(a, " *");
        lefts[i] = left.items;
        imps[i] = if (n.imp.len == 0)
            "-"
        else if (std.mem.eql(u8, n.imp, n.lang))
            n.imp
        else if (std.mem.eql(u8, n.lang, "spice") and n.flags.veriloga)
            try std.fmt.allocPrint(a, "{s} (spice .hdl)", .{n.imp})
        else
            try std.fmt.allocPrint(a, "{s} ({s})", .{ n.imp, n.lang });
        w0 = @max(w0, width(lefts[i]));
        w1 = @max(w1, width(imps[i]));
    }
    for (0..nodes.len) |i| {
        const n = nodes.get(i);
        try out.appendSlice(a, lefts[i]);
        try out.appendNTimes(a, ' ', w0 - width(lefts[i]) + 2);
        try out.appendSlice(a, imps[i]);
        try out.appendNTimes(a, ' ', w1 - width(imps[i]) + 2);
        try out.print(a, "va={d}", .{n.va});
        if (n.devices > 0) try out.print(a, "  devices={d}", .{n.devices});
        if (!n.flags.elaborated) try out.appendSlice(a, "  -");
        try out.append(a, '\n');
    }
    try out.print(a, "count_va = {d}\n", .{countVa(nodes)});
    assert(lefts.len == imps.len);
}

/// `{"config","roots","count_va"}` in `t`; each node `{path, cell, impl, lang, veriloga,
/// fundamental, elaborated, va, devices, children}`.
pub fn toJson(
    t: *json.Tree,
    gpa: Allocator,
    config: ?[]const u8,
    nodes: Nodes.Slice,
) Allocator.Error!json.Node {
    assert(nodes.len <= NODES_MAX);
    const built = try gpa.alloc(json.Node, nodes.len);
    defer gpa.free(built);
    var kids: std.ArrayList(json.Node) = .empty;
    defer kids.deinit(gpa);
    var i = nodes.len;
    // Bottom-up: a node's children lie after it, so they are built first.
    while (i > 0) {
        i -= 1;
        const n = nodes.get(i);
        assert(n.end > i);
        assert(n.end <= nodes.len);
        kids.clearRetainingCapacity();
        var j = i + 1;
        while (j < n.end) : (j = nodes.items(.end)[j]) {
            assert(nodes.items(.depth)[j] == n.depth + 1);
            try kids.append(gpa, built[j]);
        }
        built[i] = try t.obj(gpa, &.{
            .{ .key = "path", .value = try t.str(gpa, n.path) },
            .{ .key = "cell", .value = try t.str(gpa, n.cell) },
            .{ .key = "impl", .value = try t.str(gpa, n.imp) },
            .{ .key = "lang", .value = try t.str(gpa, n.lang) },
            .{ .key = "veriloga", .value = try t.boolean(gpa, n.flags.veriloga) },
            .{ .key = "fundamental", .value = try t.boolean(gpa, n.flags.fundamental) },
            .{ .key = "elaborated", .value = try t.boolean(gpa, n.flags.elaborated) },
            .{ .key = "va", .value = try t.num(gpa, @floatFromInt(n.va)) },
            .{ .key = "devices", .value = try t.num(gpa, @floatFromInt(n.devices)) },
            .{ .key = "children", .value = try t.arr(gpa, kids.items) },
        });
    }
    kids.clearRetainingCapacity();
    var r: usize = 0;
    while (r < nodes.len) : (r = nodes.items(.end)[r]) {
        assert(nodes.items(.depth)[r] == 0);
        try kids.append(gpa, built[r]);
    }
    const cfg = if (config) |c| try t.str(gpa, c) else try t.nullValue(gpa);
    return t.obj(gpa, &.{
        .{ .key = "config", .value = cfg },
        .{ .key = "roots", .value = try t.arr(gpa, kids.items) },
        .{ .key = "count_va", .value = try t.num(gpa, @floatFromInt(countVa(nodes))) },
    });
}
