//! The record-level diff: the drawn records a redraw gives against the document's, as the smallest
//! op list. A record whose geometry did not change keeps its id and gets no op: a kept instance
//! that did not move, a wire drawn again on the same points, a name drawn again at the same place.
//! A moved instance is one `set_attr … at`; an added one an `insert`; a dropped one a `delete`.
//! Wires and names are compared as sets: O(old × new), a few hundred records a cell.
// tidy: allow-file(allocation-in-loop) op text appended to one arena-backed list

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const orient = @import("orient.zig");
const sheet_mod = @import("sheet.zig");
const placement = @import("placement.zig");
const lines = @import("lines.zig");
const P = orient.P;
const Out = std.ArrayList(u8);

/// An instance the request adds.
const New = struct {
    cellref: []const u8,
    name: []const u8,
    /// `key value` pairs.
    params: []const [2][]const u8,
};

/// Whose each drawn device is: an instance of the sheet (its index), or a new one.
pub const Owner = union(enum) { kept: u32, added: New };

/// Counts of what the ops change, for the card.
pub const Summary = struct {
    moved: u32 = 0,
    added: u32 = 0,
    removed: u32 = 0,
    wires_in: u32 = 0,
    wires_out: u32 = 0,
    names_in: u32 = 0,
    names_out: u32 = 0,
};

/// Appends the ops turning `old`'s drawn records into `drawn`'s to `out`. `owners` is
/// parallel to `drawn.devs`; a sheet instance no device owns is removed.
pub fn ops(
    a: Allocator,
    old: *const sheet_mod.Sheet,
    drawn: *const placement.Drawn,
    owners: []const Owner,
    out: *Out,
) Allocator.Error!Summary {
    assert(owners.len == drawn.devs.len);
    var sum = try devices(a, old, drawn, owners, out);
    sum.wires_in, sum.wires_out = try wireOps(a, old, drawn, out);
    sum.names_in, sum.names_out = try markOps(a, old, drawn, out);
    assert(sum.added + sum.moved <= drawn.devs.len);
    return sum;
}

fn devices(
    a: Allocator,
    old: *const sheet_mod.Sheet,
    drawn: *const placement.Drawn,
    owners: []const Owner,
    out: *Out,
) Allocator.Error!Summary {
    var sum: Summary = .{};
    const owned = try a.alloc(bool, old.insts.len);
    @memset(owned, false);
    for (drawn.devs, owners) |d, own| switch (own) {
        .kept => |k| {
            assert(!owned[k]); // one device per instance
            owned[k] = true;
            const i = old.insts[k];
            if (std.mem.eql(i32, &i.at, &d.at) and i.o == d.o) continue;
            const w = orient.word(d.o);
            try out.print(a, "set_attr inst {s} at {d} {d} {s}\n", .{ i.id, d.at[0], d.at[1], w });
            sum.moved += 1;
        },
        .added => |n| {
            try insert(a, out, &n, d);
            sum.added += 1;
        },
    };
    for (old.insts, owned) |i, o| if (!o) {
        try out.print(a, "delete inst {s}\n", .{i.id});
        sum.removed += 1;
    };
    assert(sum.removed <= old.insts.len);
    return sum;
}

fn insert(a: Allocator, out: *Out, n: *const New, d: placement.Dev) Allocator.Error!void {
    assert(n.name.len > 0);
    assert(n.cellref.len > 0);
    try out.appendSlice(a, "insert inst - ");
    try field(a, out, n.cellref);
    try out.print(a, "\n  at {d} {d} {s}\n  name ", .{ d.at[0], d.at[1], orient.word(d.o) });
    try field(a, out, n.name);
    for (n.params) |kv| {
        try out.print(a, "\n  {s} ", .{kv[0]});
        try field(a, out, kv[1]);
    }
    try out.append(a, '\n');
}

fn wireOps(
    a: Allocator,
    old: *const sheet_mod.Sheet,
    drawn: *const placement.Drawn,
    out: *Out,
) Allocator.Error!struct { u32, u32 } {
    var n_in: u32 = 0;
    var n_out: u32 = 0;
    const kept = try a.alloc(bool, drawn.wires.len);
    assert(kept.len == drawn.wires.len);
    @memset(kept, false);
    for (old.wires) |w| {
        const s = placement.ordered(w.a, w.b);
        const at = for (drawn.wires, 0..) |n, k| {
            if (!kept[k] and same(n, s)) break k;
        } else null;
        if (at) |k| kept[k] = true else {
            try out.print(a, "delete wire {s}\n", .{w.id});
            n_out += 1;
        }
    }
    for (drawn.wires, kept) |w, k| if (!k) {
        const c = .{ w[0][0], w[0][1], w[1][0], w[1][1] };
        try out.print(a, "insert wire - {d} {d} {d} {d}\n", c);
        n_in += 1;
    };
    assert(n_out <= old.wires.len);
    return .{ n_in, n_out };
}

/// A label or port record is kept when the redraw names the same net at the same place.
fn markOps(
    a: Allocator,
    old: *const sheet_mod.Sheet,
    drawn: *const placement.Drawn,
    out: *Out,
) Allocator.Error!struct { u32, u32 } {
    var n_in: u32 = 0;
    var n_out: u32 = 0;
    const kept = try a.alloc(bool, drawn.marks.len);
    assert(kept.len == drawn.marks.len);
    @memset(kept, false);
    for (old.marks) |m| {
        const at = for (drawn.marks, 0..) |n, k| {
            if (kept[k] or n.port != m.port) continue;
            if (std.mem.eql(i32, &n.at, &m.at) and std.mem.eql(u8, n.net, m.text)) break k;
        } else null;
        if (at) |k| kept[k] = true else {
            try out.print(a, "delete {s} {s}\n", .{ word(m.port), m.id });
            n_out += 1;
        }
    }
    for (drawn.marks, kept) |m, k| if (!k) {
        const c = .{ word(m.port), m.at[0], m.at[1], orient.word(m.o) };
        try out.print(a, "insert {s} - {d} {d} {s} ", c);
        try field(a, out, m.net);
        try out.append(a, '\n');
        n_in += 1;
    };
    assert(n_out <= old.marks.len);
    return .{ n_in, n_out };
}

/// Appends the ops of a patch that changes no topology: parameter overrides set or removed on each
/// kept instance, instance names, and the `label` and `port` records of a renamed net (`marks`; a
/// redraw draws those itself). No layout runs. Returns the refusal, or null.
pub fn quickOps(
    a: Allocator,
    old: *const sheet_mod.Sheet,
    before: *const lines.Cell,
    p: *const lines.Patched,
    out: *Out,
    marks: bool,
) Allocator.Error!?[]const u8 {
    assert(p.from.len == p.cell.lines.len);
    assert(before.lines.len <= lines.LINES_MAX);
    for (p.cell.lines, p.from) |*l, f| {
        const was = &before.lines[f orelse continue];
        const k = old.find(was.name) orelse
            return try std.fmt.allocPrint(a, "{s}: not drawn in the cell", .{was.name});
        try instOps(a, old.insts[k].id, was, l, out);
    }
    if (!marks) return null;
    for (p.net_renames) |r| {
        var hit = false;
        for (old.marks) |m| if (std.mem.eql(u8, m.text, r[0])) {
            try out.print(a, "set_field {s} {s} 4 ", .{ word(m.port), m.id });
            try field(a, out, r[1]);
            try out.append(a, '\n');
            hit = true;
        };
        const why = "rename {s}: the net has no drawn name to change; give it a label first " ++
            "(layout redraw)";
        if (!hit) return try std.fmt.allocPrint(a, why, .{r[0]});
    }
    return null;
}

/// A kept instance's new name and parameter overrides.
fn instOps(
    a: Allocator,
    id: []const u8,
    was: *const lines.Line,
    l: *const lines.Line,
    out: *Out,
) Allocator.Error!void {
    assert(id.len > 0);
    assert(was.name.len > 0);
    if (!std.mem.eql(u8, was.name, l.name)) {
        try out.print(a, "set_attr inst {s} name ", .{id});
        try field(a, out, l.name);
        try out.append(a, '\n');
    }
    for (l.params) |kv| {
        if (was.param(kv[0])) |v| if (std.mem.eql(u8, v, kv[1])) continue;
        try out.print(a, "set_attr inst {s} {s} ", .{ id, kv[0] });
        try field(a, out, kv[1]);
        try out.append(a, '\n');
    }
    for (was.params) |kv| if (l.param(kv[0]) == null) {
        try out.print(a, "remove_attr inst {s} {s}\n", .{ id, kv[0] });
    };
}

fn word(port: bool) []const u8 {
    return if (port) "port" else "label";
}

fn same(x: [2]P, y: [2]P) bool {
    return std.mem.eql(i32, &x[0], &y[0]) and std.mem.eql(i32, &x[1], &y[1]);
}

/// Appends `s` as one op-text field: bare when it has no space, quote, `#` or brace, else quoted.
pub fn field(a: Allocator, out: *Out, s: []const u8) Allocator.Error!void {
    const start = out.items.len;
    defer assert(out.items.len >= start + s.len); // quoted text only grows
    const bare = s.len > 0 and std.mem.indexOfAny(u8, s, " \t\"#\\{}") == null;
    if (bare) return out.appendSlice(a, s);
    try out.append(a, '"');
    for (s) |c| {
        if (c == '"' or c == '\\') try out.append(a, '\\');
        try out.append(a, c);
    }
    try out.append(a, '"');
}

test "the diff: an unmoved device, an identical wire and an unchanged name get no op" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const res = "core:res";
    const no: []const @import("../../../entity/doc/doc.zig").record.Attr = &.{};
    const old: sheet_mod.Sheet = .{
        .insts = &.{
            .{ .id = "m1", .cellref = res, .name = "R1", .at = .{ 0, 0 }, .o = 0, .params = no },
            .{ .id = "m2", .cellref = res, .name = "R2", .at = .{ 100, 0 }, .o = 0, .params = no },
        },
        .wires = &.{
            .{ .id = "w1", .a = .{ 0, 30 }, .b = .{ 0, 60 } },
            .{ .id = "w2", .a = .{ 9, 9 }, .b = .{ 9, 0 } },
        },
        .marks = &.{.{ .id = "n1", .at = .{ 0, 60 }, .o = 0, .text = "out", .port = false }},
    };
    const drawn: placement.Drawn = .{
        .devs = &.{
            .{ .name = "r1", .at = .{ 0, 0 }, .o = 0 },
            .{ .name = "r3", .at = .{ 200, 0 }, .o = 1 },
        },
        .wires = &.{ .{ .{ 0, 30 }, .{ 0, 60 } }, .{ .{ 0, 60 }, .{ 0, 90 } } },
        .marks = &.{.{ .at = .{ 0, 60 }, .o = 0, .net = "out", .port = false }},
    };
    const r3: New = .{ .cellref = res, .name = "R3", .params = &.{.{ "value", "1 k" }} };
    const owners = [_]Owner{ .{ .kept = 0 }, .{ .added = r3 } };
    var out: Out = .empty;
    const s = try ops(a, &old, &drawn, &owners, &out);
    try t.expectEqualStrings(
        \\insert inst - core:res
        \\  at 200 0 R90
        \\  name R3
        \\  value "1 k"
        \\delete inst m2
        \\delete wire w2
        \\insert wire - 0 60 0 90
        \\
    , out.items);
    try t.expectEqual(Summary{ .added = 1, .removed = 1, .wires_in = 1, .wires_out = 1 }, s);
}
