//! The recomputes over the design files (G0, hierarchy, topology, G1, G5, G7), each from the saved
//! files, never from the agent's account of them.
//!
//! - `freeze`: every frozen file of the block still has its G0 hash or a logged change.
//! - `burndown`: `count_va` of the cell's tree; at `hierarchy` it equals the leaves, at G7 0.
//! - `widths`: every `W`/`w` of the cell's instances is one `gmid.w(…)` (or `gmid.jd(…)`)
//!   call, directly or through one `param`/`var` row: never a typed number.
//! - `lookups`: every `gmid.<f>(…) = <number>` of `research/<block>-topology.md` called again
//!   through the loaded plugin functions (`Ports.funcs`), within 1 %. No function loaded, or
//!   one that gives no number: open, never a pass.
// tidy: allow-file(allocation-in-loop, missing-reserve) cold, per call, in an arena

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const expr = @import("../../../../entity/expr/expr.zig");
const elab = @import("../../../../entity/elab/elab.zig");
const platform = @import("../../../platform/platform.zig");
const spines = @import("../../../spines/spines.zig");
const tree = @import("../../../../entity/tree/tree.zig");
const gate_state = @import("../gate_state.zig");
const recompute = @import("recompute.zig");
const reply = @import("../reply.zig");
const Rc = recompute.Rc;
const Why = recompute.Why;
const Obj = reply.Obj;
const Outcome = recompute.Outcome;
const Arr = reply.Arr;

/// Lookup calls one topology file may hold.
const LOOKUPS_MAX: usize = 256;
/// How far a table's number may be from the lookup's.
const LOOKUP_RTOL: f64 = 0.01;

/// `recompute.freeze`.
pub fn freeze(rc: *const Rc) !Outcome {
    const a = rc.a;
    var why: Why = .{};
    const s = switch (try gate_state.state(rc.h, a)) {
        .ok => |x| x,
        .err => |e| {
            try why.open(a, "{s}", .{e});
            return rc.outcome("recompute.freeze", &why, "{}");
        },
    };
    var frozen: usize = 0;
    for (s.benches) |b| frozen += @intFromBool(std.mem.eql(u8, b[0], rc.name));
    if (frozen == 0) try why.open(
        a,
        "nothing frozen yet: gate.check G0 freezes the golden benches",
        .{},
    );
    const changed = try s.freezeMismatches(a, rc.name, rc.h, gate_state.hashOf);
    // Only a frozen bench can change since its freeze.
    assert(frozen > 0 or changed.len == 0);
    for (changed) |p| try why.fail(
        a,
        "{s} changed since its freeze without a logged change by the person",
        .{p},
    );
    var o = try Obj.begin(a);
    try o.num("frozen", @floatFromInt(frozen));
    try o.num("changed", @floatFromInt(changed.len));
    return rc.outcome("recompute.freeze", &why, try o.end());
}

/// `recompute.burndown`.
pub fn burndown(rc: *const Rc) !Outcome {
    const a = rc.a;
    var why: Why = .{};
    var nodes: tree.Nodes = .empty;
    if (try treeOf(rc, &nodes)) |e| {
        try why.open(a, "{s}: {s}", .{ rc.cell, e });
        return rc.outcome("recompute.burndown", &why, "{}");
    }
    const sl = nodes.slice();
    const count = tree.countVa(sl);
    var leaves: u32 = 0;
    for (sl.items(.flags), sl.items(.end), 0..) |f, end, i| {
        leaves += @intFromBool(f.elaborated and end == i + 1);
    }
    assert(leaves <= nodes.len);
    if (std.mem.eql(u8, rc.gate, "hierarchy") and count != leaves) {
        try why.fail(
            a,
            "count_va = {d}, but the tree has {d} leaves: every leaf is a model at S1",
            .{ count, leaves },
        );
    } else if (std.mem.eql(u8, rc.gate, "G7") and count != 0) {
        try why.fail(a, "count_va = {d}: Verilog-A still stands in for circuits", .{count});
    }
    var o = try Obj.begin(a);
    try o.num("count_va", @floatFromInt(count));
    try o.num("leaves", @floatFromInt(leaves));
    return rc.outcome("recompute.burndown", &why, try o.end());
}

/// The burn-down count of the block's tree; null when it does not build.
pub fn countVa(rc: *const Rc) !?u32 {
    var nodes: tree.Nodes = .empty;
    if (try treeOf(rc, &nodes)) |_| return null;
    return tree.countVa(nodes.slice());
}

/// The cell's elaborated tree into `out`; null, or why it does not build.
fn treeOf(rc: *const Rc, out: *tree.Nodes) !?[]const u8 {
    assert(out.len == 0);
    assert(rc.cell.len > 0);
    const a = rc.a;
    const ctx = rc.h.ports.ctx.?;
    switch (try @import("../reads.zig").resolve(rc.h, a, rc.cell)) {
        .ok => {},
        .err => |e| return e,
    }
    const scoped: @TypeOf(ctx.*) = .{ .io = ctx.io, .gpa = a, .environ = ctx.environ };
    var o = switch (try spines.open.openFile(&scoped, a, rc.h.ports.root, rc.cell, 7)) {
        .ok => |x| x,
        .io, .design => |e| return e,
    };
    const req = spines.walk.request(null, &.{});
    const funcs = rc.h.ports.funcs orelse elab.no_funcs;
    const e = switch (try spines.elaborateAll(a, &o, o.top, req, funcs)) {
        .ok => |x| x,
        .err => |m| return m,
    };
    var w = spines.Walk.init(a, &.{});
    w.funcs = funcs;
    return if (std.mem.endsWith(u8, rc.cell, ".shbench"))
        w.bench(a, &o, &e, out)
    else
        w.cell(a, &o, o.top, &e, out);
}

/// `recompute.widths`.
pub fn widths(rc: *const Rc) !Outcome {
    assert(rc.cell.len > 0);
    assert(rc.name.len > 0);
    const a = rc.a;
    var why: Why = .{};
    const text = switch (try rc.read(rc.cell)) {
        .ok => |b| b,
        .err => |e| {
            try why.open(a, "{s}", .{e});
            return rc.outcome("recompute.widths", &why, "{}");
        },
    };
    // `param`/`var` rows: name → value text.
    const Def = struct { name: []const u8, value: []const u8 };
    var defs: std.ArrayList(Def) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |l| {
        if (!std.mem.startsWith(u8, l, "param ") and !std.mem.startsWith(u8, l, "var ")) continue;
        var w = std.mem.splitScalar(u8, l, ' ');
        _ = w.next();
        const name = w.next() orelse continue;
        const rest = w.rest();
        if (w.index == null and rest.len == 0) continue;
        try defs.append(
            a,
            .{ .name = name, .value = std.mem.trim(u8, rest, &std.ascii.whitespace) },
        );
    }
    var inst: []const u8 = "";
    var checked: u32 = 0;
    lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "inst ")) {
            inst = line[5..];
            continue;
        }
        if (!std.mem.startsWith(u8, line, " ")) inst = "";
        const t = std.mem.trimStart(u8, line, &std.ascii.whitespace);
        if (std.mem.startsWith(u8, t, "name ") and inst.len > 0) {
            inst = std.mem.trim(u8, t[5..], &std.ascii.whitespace);
            continue;
        }
        const width = std.mem.startsWith(u8, t, "W ") or std.mem.startsWith(u8, t, "w ");
        const v0 = if (width) t[2..] else continue;
        if (inst.len == 0) continue;
        checked += 1;
        const v = std.mem.trim(u8, std.mem.trim(u8, v0, &std.ascii.whitespace), "\"");
        const value = for (defs.items) |d| {
            if (std.mem.eql(u8, d.name, v)) break d.value;
        } else v;
        const calls = std.mem.count(u8, value, "gmid.w(") + std.mem.count(u8, value, "gmid.jd(");
        if (calls != 1) try why.fail(
            a,
            "{s}: W = {s}: a width is exactly one gmid.w(…) call, never typed",
            .{ inst, value },
        );
    }
    if (checked == 0) try why.open(a, "{s}: no instance has a width (W or w): nothing to trace " ++
        "to a gmid.w(…) call", .{rc.cell});
    var o = try Obj.begin(a);
    try o.num("widths", @floatFromInt(checked));
    return rc.outcome("recompute.widths", &why, try o.end());
}

/// `recompute.lookups`.
pub fn lookups(rc: *const Rc) !Outcome {
    const a = rc.a;
    var why: Why = .{};
    const path = try std.fmt.allocPrint(a, "research/{s}-topology.md", .{rc.name});
    const text = switch (try rc.read(path)) {
        .ok => |b| b,
        .err => |e| {
            try why.open(a, "{s}", .{e});
            return rc.outcome("recompute.lookups", &why, "{}");
        },
    };
    const calls = try lookupCalls(a, text);
    assert(calls.len <= LOOKUPS_MAX);
    if (calls.len == 0) {
        try why.fail(
            a,
            "{s}: no `gmid.<f>(…) = <number>` cell: every table number is a lookup on this kit",
            .{path},
        );
    }
    var rows: Arr = .{ .a = a };
    for (calls) |c| {
        const now = switch (try lookUp(rc, c)) {
            .ok => |x| x,
            .err => |e| {
                try why.open(a, "{s}", .{e});
                continue;
            },
        };
        if (!(@abs(now - c.table) <= LOOKUP_RTOL * @max(@abs(now), @abs(c.table)))) try why.fail(
            a,
            "{s}: {s}(…) = {d} in the table, the lookup gives {d}",
            .{ path, c.name, c.table, now },
        );
        var ob = try Obj.begin(a);
        try ob.str("call", c.name);
        try ob.num("table", c.table);
        try ob.num("lookup", now);
        try rows.push(try ob.end());
    }
    var o = try Obj.begin(a);
    try o.raw("lookups", try rows.end());
    return rc.outcome("recompute.lookups", &why, try o.end());
}

/// Call `c` made again through the loaded plugin functions: its number, or why there is none.
fn lookUp(rc: *const Rc, c: Call) !platform.Res(f64) {
    const a = rc.a;
    if (c.args.len > expr.max_plugin_args) return .{
        .err = try std.fmt.allocPrint(a, "{s}: {d} arguments, at most {d}", .{
            c.name, c.args.len, expr.max_plugin_args,
        }),
    };
    const args = try a.alloc(expr.Value, c.args.len);
    for (args, c.args) |*v, x| v.* = switch (x) {
        .str => |s| .{ .str = s },
        .num => |n| .{ .num = n },
    };
    const funcs = rc.h.ports.funcs orelse elab.no_funcs;
    const r = funcs.call(c.name, args) orelse return .{ .err = try std.fmt.allocPrint(
        a,
        "{s} is not loaded: turn on the gm/Id plugin in the store (packages.enable, or " ++
            "store.install when it is not there), then check again",
        .{c.name},
    ) };
    return switch (r) {
        .value => |v| switch (v) {
            .num => |x| if (std.math.isFinite(x)) .{ .ok = x } else .{
                .err = try std.fmt.allocPrint(a, "{s}(…) gives no finite number", .{c.name}),
            },
            .int => |n| .{ .ok = @floatFromInt(n) },
            else => .{ .err = try std.fmt.allocPrint(a, "{s}(…) gives no number", .{c.name}) },
        },
        .err => |e| .{ .err = try std.fmt.allocPrint(a, "{s}(…): {s}", .{ c.name, e.msg }) },
    };
}

const Arg = union(enum) { str: []const u8, num: f64 };
const Call = struct { name: []const u8, args: []const Arg, table: f64 };

/// Every `gmid.<f>(<args>) = <number>` in `text`: the function, its arguments (quoted
/// strings and numbers) and the number the table states.
fn lookupCalls(a: Allocator, text: []const u8) ![]const Call {
    var out: std.ArrayList(Call) = .empty;
    var rest = text;
    // Each pass moves past one `gmid.`: bounded by the text.
    while (std.mem.indexOf(u8, rest, "gmid.")) |i| {
        rest = rest[i..];
        const got = try oneCall(a, rest);
        if (got) |c| {
            if (out.items.len >= LOOKUPS_MAX) break;
            try out.append(a, c.call);
            rest = rest[c.close..];
        } else rest = rest[5..];
    }
    return out.items;
}

fn oneCall(a: Allocator, s: []const u8) !?struct { call: Call, close: usize } {
    const open = std.mem.indexOfScalar(u8, s, '(') orelse return null;
    const name = s[0..open];
    for (name[5..]) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return null;
    const close = open + (std.mem.indexOfScalar(u8, s[open..], ')') orelse return null);
    var args: std.ArrayList(Arg) = .empty;
    var it = std.mem.splitScalar(u8, s[open + 1 .. close], ',');
    while (it.next()) |raw| {
        const t = std.mem.trim(u8, raw, &std.ascii.whitespace);
        if (t.len >= 2 and t[0] == '"' and t[t.len - 1] == '"') {
            try args.append(a, .{ .str = t[1 .. t.len - 1] });
        } else switch (expr.num_text.parseNum(t)) {
            .ok => |x| try args.append(a, .{ .num = x }),
            .err => return null,
        }
    }
    const after = std.mem.trimStart(u8, s[close + 1 ..], &std.ascii.whitespace);
    if (after.len == 0 or after[0] != '=') return null;
    var words = std.mem.tokenizeAny(u8, after[1..], &std.ascii.whitespace);
    const word = std.mem.trimEnd(u8, words.next() orelse return null, "|,;");
    const n = switch (expr.num_text.parseNum(word)) {
        .ok => |x| x,
        .err => return null,
    };
    return .{ .call = .{ .name = name, .args = args.items, .table = n }, .close = close };
}

test "lookups: table cells are read as calls" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const t = "| gain | gmid.gain(\"nch\", 12, 5e-7) = 41.5 |\n" ++
        "prose gmid.ft(\"pch\", 8, 1u) = 2.1G and gmid.w(\"x\") has no number";
    const c = try lookupCalls(arena.allocator(), t);
    try std.testing.expectEqual(@as(usize, 2), c.len);
    try std.testing.expectEqualStrings("gmid.gain", c[0].name);
    try std.testing.expectEqual(@as(f64, 41.5), c[0].table);
    try std.testing.expectEqualStrings("nch", c[0].args[0].str);
    try std.testing.expectApproxEqAbs(@as(f64, 1e-6), c[1].args[2].num, 1e-18);
    try std.testing.expectApproxEqAbs(@as(f64, 2.1e9), c[1].table, 1);
}
