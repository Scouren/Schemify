//! And each pass's delta turns the previous rows into the current ones. The proptest regression
//! seeds are replayed as fixed seeds.
// tidy: allow-file(missing-assertion) test generators and dumps: expect* are the checks
// tidy: allow-file(function-too-long) generators mirror the test helpers draw for draw
// tidy: allow-file(print-in-loop) a failing case prints its inputs once, then fails
// tidy: allow-file(large-generic-function) test-only helpers, one instantiation each

// tidy: allow-file(allocation-in-loop, missing-reserve) test fixtures and oracles: built once
// per test, their sizes depend on the fixture

const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const doc = @import("../../doc/doc.zig");
const common = @import("common.zig");
const state = @import("../state.zig");
const values = @import("../values.zig");
const names_mod = @import("../names.zig");
const violations = @import("../violations.zig");
const gpa = common.gpa;
const Mix = common.Mix;
const CellState = state.CellState;
const Op = doc.Op;
const Project = doc.project.Project;
const DocHandle = doc.open.DocHandle;

pub const DEV = "schemify 1 shprim\n\npin A inout 0 0\npin B inout 20 0\n\nparam w 1\n" ++
    "  min 0.5\n  max 8\nparam l w*2\n  grid 0.5\nparam ad 0\n  computed w*l\n\nimpl spice spice\n";

/// A cell with vars, an own param, and `n` instances with overrides that read them.
pub fn cell(ar: Allocator, n: usize) ![]const u8 {
    var s: std.ArrayList(u8) = .empty;
    try s.appendSlice(
        ar,
        "schemify 1 shcomp\n\npin P inout 0 0\n\nparam p 3\n\nimpl sch schematic\n\n",
    );
    for (0..n) |i| {
        const ovr = switch (i % 4) {
            0 => "  w a+k2\n",
            1 => "  w b*2\n  l c\n",
            2 => "  l p+a\n",
            else => "  w 2\n",
        };
        try s.print(
            ar,
            "inst {s} ./dev\n  at {s} 0 R0\n  name M{d}\n{s}",
            .{ &common.id(i + 1), try common.c(ar, @as(i64, @intCast(i)) * 40_000), i, ovr },
        );
    }
    try s.print(
        ar,
        "\nwire {s} 0 0 20 0\n\nport {s} 0 0 R0 P\n\nvar a 1\nvar b a+1\nvar c b*a+k1\n" ++
            "var k1 5\nvar k2 7\n",
        .{ &common.id(9_001), &common.id(9_002) },
    );
    return s.items;
}

/// One test session: a project, the edited document, a pass counter and an arena for ops.
pub const Session = struct {
    pr: common.Proj,
    h: DocHandle,
    passes: state.Passes = .{},
    arena: std.heap.ArenaAllocator,
    funcs: values.Funcs = values.no_funcs,

    pub fn init(files: []const common.File) !Session {
        const pr = try common.Proj.init(files);
        return .{ .pr = pr, .h = pr.last(), .arena = .init(gpa) };
    }

    pub fn deinit(s: *Session) void {
        s.pr.deinit();
        s.arena.deinit();
    }

    pub fn ar(s: *Session) Allocator {
        return s.arena.allocator();
    }

    pub fn src(s: *Session) state.Src {
        return .{ .project = &s.pr.p, .h = s.h, .funcs = s.funcs, .passes = &s.passes };
    }

    pub fn build(s: *Session) !CellState {
        return (try CellState.build(gpa, s.src())).?;
    }

    pub fn d(s: *const Session) *const doc.Document {
        return s.pr.p.doc(s.h).?;
    }

    /// Applies one request; returns its outcome and the ops it applied.
    pub fn edit(s: *Session, e: doc.requests.Edit) !struct { doc.requests.Outcome, []const Op } {
        var out: std.ArrayList(doc.requests.Outcome) = .empty;
        defer out.deinit(gpa);
        try s.pr.p.applyEdits(gpa, s.ar(), &.{.{ .doc = s.h, .edit = e, .unix_ms = 1 }}, &out);
        const o = out.items[0];
        return .{ o, s.pr.p.applied(s.h, o) orelse &.{} };
    }

    /// Commits `ops`; the applied ops, or null when the transaction was not committed.
    pub fn commit(s: *Session, ops: []const Op) !?[]const Op {
        const r = try s.edit(
            .{ .tx = .{ .label = "t", .ops = try doc.ops.cloneOps(s.ar(), ops) } },
        );
        return if (r[0] == .committed) r[1] else null;
    }

    /// A random undo or redo; null when there was nothing to revert.
    pub fn revert(s: *Session, rng: *Mix) !?[]const Op {
        const r = try s.edit(if (rng.chance(50)) .undo else .redo);
        return if (r[0] == .undone or r[0] == .redone) r[1] else null;
    }
};

fn valText(w: *std.ArrayList(u8), st: *const CellState, v: values.Val) !void {
    switch (v) {
        .int => |i| try w.print(gpa, "Int({d})", .{i}),
        .num => |x| try w.print(gpa, "Num({e})", .{x}),
        .bool => |b| try w.print(gpa, "Bool({})", .{b}),
        .cnum => |c| try w.print(gpa, "Cnum({e},{e})", .{ c.re, c.im }),
        .str => |s| try w.print(gpa, "Str({s})", .{st.names.get(s)}),
        .err => |e| try w.print(
            gpa,
            "Err({s} {d}..{d} {s})",
            .{ e.code.asStr(), e.span.start, e.span.end, st.names.get(e.msg) },
        ),
        .upstream => try w.appendSlice(gpa, "Upstream"),
    }
}

fn name(st: *const CellState, n: names_mod.Name) []const u8 {
    return if (n == names_mod.NONE) "" else st.names.get(n);
}

/// Everything comparable between two states, as one text.
pub fn snapshot(st: *const CellState) ![]u8 {
    var w: std.ArrayList(u8) = .empty;
    errdefer w.deinit(gpa);
    for (st.graph.vals.items, st.graph.unverified.items) |v, u| {
        try valText(&w, st, v);
        try w.print(gpa, " {}\n", .{u});
    }
    for (st.nets.conns.items) |b| try w.print(
        gpa,
        "conn {s}\n",
        .{if (b == std.math.maxInt(u32)) "-" else name(st, st.nets.bit_name.items[b])},
    );
    for (0..st.inst_iface.items.len) |i| {
        try w.print(gpa, "elems {d}", .{i});
        for (st.nets.elems(i)) |e| try w.print(gpa, " {s}", .{name(st, e)});
        try w.append(gpa, '\n');
    }
    for (st.violations.rows.items) |v| try violationLine(&w, st, v);
    return w.toOwnedSlice(gpa);
}

fn violationLine(w: *std.ArrayList(u8), st: *const CellState, v: violations.Violation) !void {
    try w.print(
        gpa,
        "{s} {s} {d} {s} {s} {s}\n",
        .{
            v.code.asStr(),
            name(st, v.cell),
            @backingInt(v.object),
            name(st, v.path),
            name(st, v.param),
            name(st, v.detail),
        },
    );
}

/// Every node's value and flag, one line each.
fn nodeVals(st: *const CellState) ![][]u8 {
    const out = try gpa.alloc([]u8, st.graph.len());
    for (out, st.graph.vals.items, st.graph.unverified.items) |*o, v, u| {
        var w: std.ArrayList(u8) = .empty;
        try valText(&w, st, v);
        try w.print(gpa, " {}", .{u});
        o.* = try w.toOwnedSlice(gpa);
    }
    return out;
}

fn freeLines(lines: [][]u8) void {
    for (lines) |l| gpa.free(l);
    gpa.free(lines);
}

/// The instance rows owning a node whose text differs from `before` (same graph).
fn revaluedOracle(
    st: *const CellState,
    before: []const []const u8,
    out: *std.ArrayList(u32),
) !void {
    const now = try nodeVals(st);
    defer freeLines(now);
    try testing.expectEqual(before.len, now.len);
    for (now, before, 0..) |a, b, n| {
        const o = st.graph.owner.items[n];
        if (!std.mem.eql(u8, a, b) and o != std.math.maxInt(u32)) try out.append(gpa, o);
    }
    std.mem.sortUnstable(u32, out.items, {}, std.sort.asc(u32));
    var k: usize = 0;
    for (out.items) |x| {
        if (k > 0 and out.items[k - 1] == x) continue;
        out.items[k] = x;
        k += 1;
    }
    out.shrinkRetainingCapacity(k);
}

/// Asserts `st` equals a fresh build and that its delta chains from `before` at `pass`.
pub fn expectFresh(
    s: *Session,
    st: *const CellState,
    before_rows: ?[]const violations.Violation,
    pass: u64,
) !void {
    var fresh = try s.build();
    defer fresh.deinit(gpa);
    const a = try snapshot(st);
    defer gpa.free(a);
    const b = try snapshot(&fresh);
    defer gpa.free(b);
    try testing.expectEqualStrings(b, a);
    const before = before_rows orelse return;
    if (st.prev_pass == 0) return;
    try testing.expectEqual(pass, st.prev_pass);
    var rows: std.ArrayList(violations.Violation) = .empty;
    defer rows.deinit(gpa);
    try rows.appendSlice(gpa, before);
    for (st.changes.gone.items) |g| {
        const at = for (rows.items, 0..) |r, k| {
            if (r.eql(g)) break k;
        } else return error.RemovedRowMissing;
        _ = rows.orderedRemove(at);
    }
    try rows.appendSlice(gpa, st.changes.added.items);
    std.mem.sort(violations.Violation, rows.items, &st.names, violations.lessKey);
    try testing.expectEqual(st.violations.rows.items.len, rows.items.len);
    for (rows.items, st.violations.rows.items) |x, y| try testing.expect(x.eql(y));
}

fn tgt(kind: @import("../../format/format.zig").RecordKind, key: []const u8) doc.Target {
    return .{ .kind = kind, .key = key };
}

fn randomOp(ar: Allocator, rng: *Mix, n: usize) !Op {
    const exprs = [_][]const u8{
        "1", "2", "a", "b*2", "c+p", "0.25", "a+b", "p/2", "9", "b", "nope", "c",
    };
    const one = try ar.alloc([]const u8, 1);
    if (rng.chance(50)) {
        const value = try std.fmt.allocPrint(ar, "{d}", .{rng.range(1, 9)});
        if (rng.chance(50)) {
            const v = [_][]const u8{ "k1", "k2" };
            return .{
                .set_field = .{
                    .target = tgt(.@"var", v[@intCast(rng.below(2))]),
                    .index = 1,
                    .value = value,
                },
            };
        }
        const i = rng.below(n / 4) * 4 + 3;
        one[0] = value;
        return .{
            .set_attr = .{
                .target = tgt(.inst, try ar.dupe(u8, &common.id(i + 1))),
                .key = "w",
                .values = one,
            },
        };
    }
    if (rng.chance(15)) {
        const i = rng.below(n);
        one[0] = switch (rng.below(4)) {
            0 => try std.fmt.allocPrint(ar, "MX{d}", .{rng.below(3)}),
            1 => "M3",
            2 => "MB[1:0]",
            else => try std.fmt.allocPrint(ar, "M{d}", .{i}),
        };
        return .{
            .set_attr = .{
                .target = tgt(.inst, try ar.dupe(u8, &common.id(i + 1))),
                .key = "name",
                .values = one,
            },
        };
    }
    const wl = [_][]const u8{ "w", "l" };
    switch (rng.below(10)) {
        0...2 => {
            const v = [_][]const u8{ "a", "b", "c" };
            const which = v[@intCast(rng.below(3))];
            return .{
                .set_field = .{
                    .target = tgt(.@"var", which),
                    .index = 1,
                    .value = exprs[@intCast(rng.below(exprs.len))],
                },
            };
        },
        3...5 => {
            const t = tgt(.inst, try ar.dupe(u8, &common.id(rng.below(n) + 1)));
            const key = wl[@intCast(rng.below(2))];
            one[0] = exprs[@intCast(rng.below(exprs.len))];
            return .{ .set_attr = .{ .target = t, .key = key, .values = one } };
        },
        6 => {
            const t = tgt(.inst, try ar.dupe(u8, &common.id(rng.below(n) + 1)));
            return .{ .remove_attr = .{ .target = t, .key = wl[@intCast(rng.below(2))] } };
        },
        7 => {
            const t = tgt(.inst, try ar.dupe(u8, &common.id(rng.below(n) + 1)));
            const three = try ar.alloc([]const u8, 3);
            three[0] = try common.c(ar, rng.range(-3, 3) * 20_000);
            three[1] = "0";
            three[2] = "R0";
            return .{ .set_attr = .{ .target = t, .key = "at", .values = three } };
        },
        8 => {
            var r = doc.RecordBuf.init(.wire);
            r = try r.field(ar, "-");
            r = try r.field(ar, try common.c(ar, rng.range(-3, 3) * 20_000));
            r = try r.field(ar, "0");
            r = try r.field(ar, try common.c(ar, rng.range(4, 8) * 20_000));
            r = try r.field(ar, "0");
            return .{ .insert = .{ .rec = r } };
        },
        else => return .{
            .set_field = .{
                .target = tgt(.param, "p"),
                .index = 1,
                .value = exprs[@intCast(rng.below(exprs.len))],
            },
        },
    }
}

test "incremental recompute equals full rebuild after random edits" {
    var incremental: usize = 0;
    var reverted: usize = 0;
    const seeds = if (builtin.mode == .debug) 3 else 12;
    for (0..seeds) |seed| {
        const n = 24;
        var cell_arena: std.heap.ArenaAllocator = .init(gpa);
        defer cell_arena.deinit();
        var s = try Session.init(
            &.{ .{ "dev.shprim", DEV }, .{ "cell.shcomp", try cell(cell_arena.allocator(), n) } },
        );
        defer s.deinit();
        var st = try s.build();
        defer st.deinit(gpa);
        var rng: Mix = .{ .s = seed };
        for (0..60) |_| {
            _ = s.arena.reset(.retain_capacity);
            var applied: []const Op = undefined;
            if (rng.chance(25)) {
                applied = try s.revert(&rng) orelse continue;
                reverted += 1;
            } else {
                const ops = try s.ar().alloc(Op, @intCast(1 + rng.below(3)));
                for (ops) |*op| op.* = try randomOp(s.ar(), &rng, n);
                applied = try s.commit(ops) orelse continue;
            }
            const before = try gpa.dupe(violations.Violation, st.violations.rows.items);
            defer gpa.free(before);
            const pass = st.pass;
            const vals0 = try nodeVals(&st);
            defer freeLines(vals0);
            const done = try st.recompute(gpa, s.src(), applied);
            if (done.evaluated > 0) incremental += 1;
            if (!done.graph) {
                var want: std.ArrayList(u32) = .empty;
                defer want.deinit(gpa);
                try revaluedOracle(&st, vals0, &want);
                try testing.expectEqualSlices(u32, want.items, st.revalued.items);
            } else try testing.expectEqual(@as(usize, 0), st.revalued.items.len);
            try expectFresh(&s, &st, before, pass);
        }
    }
    try testing.expect(incremental > 4 * seeds);
    try testing.expect(reverted > 3 * seeds);
}

test "adding or removing an override keeps the graph" {
    var ca: std.heap.ArenaAllocator = .init(gpa);
    defer ca.deinit();
    var s = try Session.init(
        &.{ .{ "dev.shprim", DEV }, .{ "cell.shcomp", try cell(ca.allocator(), 40) } },
    );
    defer s.deinit();
    var st = try s.build();
    defer st.deinit(gpa);
    const m3 = tgt(.inst, &common.id(4));
    const edits = [_]Op{
        .{
            .set_attr = .{ .target = m3, .key = "l", .values = @constCast(&[_][]const u8{"a+k1"}) },
        },
        .{ .remove_attr = .{ .target = m3, .key = "w" } },
        .{ .set_attr = .{ .target = m3, .key = "w", .values = @constCast(&[_][]const u8{"b"}) } },
    };
    for (edits) |op| {
        const applied = (try s.commit(&.{op})).?;
        const pass = st.pass;
        const before = try gpa.dupe(violations.Violation, st.violations.rows.items);
        defer gpa.free(before);
        const done = try st.recompute(gpa, s.src(), applied);
        try testing.expect(!done.graph);
        try testing.expect(done.evaluated > 0 and done.evaluated < 8);
        try testing.expectEqualSlices(u32, &.{3}, st.revalued.items);
        try expectFresh(&s, &st, before, pass);
    }
    const op: Op = .{ .set_field = .{ .target = tgt(.@"var", "a"), .index = 1, .value = "c" } };
    const applied = (try s.commit(&.{op})).?;
    const done = try st.recompute(gpa, s.src(), applied);
    try testing.expect(done.graph);
    try expectFresh(&s, &st, null, 0);
}

test "a rename patches element names and duplicates" {
    var ca: std.heap.ArenaAllocator = .init(gpa);
    defer ca.deinit();
    var s = try Session.init(
        &.{ .{ "dev.shprim", DEV }, .{ "cell.shcomp", try cell(ca.allocator(), 12) } },
    );
    defer s.deinit();
    var st = try s.build();
    defer st.deinit(gpa);
    const cases = [_]struct { []const u8, state.NetChange, usize }{ .{
        "M3",
        .patched,
        1,
    }, .{ "MX", .patched, 0 }, .{ "MB[1:0]", .rebuilt, 0 } };
    for (cases) |cs| {
        const one = try s.ar().alloc([]const u8, 1);
        one[0] = cs[0];
        const op: Op = .{
            .set_attr = .{ .target = tgt(.inst, &common.id(6)), .key = "name", .values = one },
        };
        const nets_before = try gpa.dupe(names_mod.Name, st.nets.net_name.items);
        defer gpa.free(nets_before);
        const applied = (try s.commit(&.{op})).?;
        const done = try st.recompute(gpa, s.src(), applied);
        try testing.expectEqual(cs[1], done.nets);
        try testing.expect(cs[1] == .rebuilt or !done.graph);
        if (cs[1] == .patched) try testing.expectEqualSlices(
            names_mod.Name,
            nets_before,
            st.nets.net_name.items,
        );
        try testing.expectEqual(cs[2], st.violations.count(.E009));
        try expectFresh(&s, &st, null, 0);
    }
}

test "a value edit re-evaluates only its dependents" {
    var ca: std.heap.ArenaAllocator = .init(gpa);
    defer ca.deinit();
    var s = try Session.init(
        &.{ .{ "dev.shprim", DEV }, .{ "cell.shcomp", try cell(ca.allocator(), 40) } },
    );
    defer s.deinit();
    var st = try s.build();
    defer st.deinit(gpa);
    const op: Op = .{
        .set_field = .{ .target = tgt(.@"var", "c"), .index = 1, .value = "b*a+k1*3" },
    };
    const applied = (try s.commit(&.{op})).?;
    const done = try st.recompute(gpa, s.src(), applied);
    try testing.expect(!done.graph);
    try testing.expectEqual(state.NetChange.unchanged, done.nets);
    try testing.expectEqual(@as(usize, 1 + 10 + 10), done.evaluated);
}
