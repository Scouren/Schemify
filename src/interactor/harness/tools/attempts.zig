//! The designs that saved and staged runs of one bench tried (`gate.infeasible`): per design its
//! sizes as its netlist has them, what the bench asked of it, and how far it was from one spec.
//! A size is a number of a device's card (`w=`, `l=`, `m=`; the value of an R, C or L) inside a
//! subcircuit, or of a device placed on the bench; every other line of the bench is the question,
//! a `.param` only when such a line reads it.
//! The netlist was written by the run itself, so a design is known after its files changed.
//!
//! Contents: RUNS_MAX, Sizes, sizesOf, Attempt, add, Moved, moved, sameQuestion.
// tidy: allow-file(allocation-in-loop, missing-reserve) cold, per call, in the call's arena

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const expr = @import("../../../entity/expr/expr.zig");
const run_entity = @import("../../../entity/run/run.zig");
const recompute = @import("recompute/recompute.zig");
const runs = @import("recompute/runs.zig");
const limits = run_entity.limits;

/// Runs one answer rests on at most, and jobs whose netlist is read of one run.
pub const RUNS_MAX = 16;
const JOBS_MAX = 1024;
/// A size moved when it differs by more than this part: less is no attempt.
const MOVED = 0.02;
/// Two sizes that moved in step (a matched pair, a mirror's ratio) are one knob: the part of a
/// column's change that must be its own.
const OWN = 0.05;
/// Two values of a spec that are one value: what differs between their designs does not move it.
const SAME = 1e-9;

/// The sizes of one netlist, and the lines that are no size: what the bench asks.
pub const Sizes = struct {
    names: []const []const u8,
    values: []const f64,
    question: []const []const u8,
};

/// Reads `netlist` (its first line is the title). Values that are no number are left out.
pub fn sizesOf(a: Allocator, netlist: []const u8) Allocator.Error!Sizes {
    var names: std.ArrayList([]const u8) = .empty;
    var values: std.ArrayList(f64) = .empty;
    var asks: std.ArrayList([]const u8) = .empty;
    var params: std.ArrayList([]const u8) = .empty;
    var by_name = false; // a device's value is a name or an expression
    var sub: []const u8 = "";
    const body = netlist[std.mem.indexOfScalar(u8, netlist, '\n') orelse netlist.len ..];
    var lines = std.mem.splitSequence(u8, try joined(a, body), "\n");
    while (lines.next()) |line| {
        var it = std.mem.tokenizeAny(u8, line, " \t\r()");
        const first = it.next() orelse continue;
        const word = std.mem.trimStart(u8, first, ".");
        if (first[0] == '*') continue;
        if (is(word, "subckt")) {
            sub = it.next() orelse "";
            continue;
        }
        if (is(word, "ends")) {
            sub = "";
            continue;
        }
        if (is(word, "save") or is(word, "end") or is(word, "op")) continue;
        if (sub.len == 0 and is(word, "param")) {
            while (it.next()) |w| try params.append(a, w);
            continue;
        }
        const letter = std.ascii.toLower(first[0]);
        const device = std.mem.indexOfScalar(u8, "mxqjndz", letter) != null;
        const passive = sub.len > 0 and std.mem.indexOfScalar(u8, "rcl", letter) != null;
        if (!device and !passive) {
            if (sub.len == 0) try asks.append(a, std.mem.trim(u8, line, " \t\r"));
            continue;
        }
        const gap = if (sub.len > 0) "/" else "";
        var left: std.ArrayList(u8) = .empty;
        try left.appendSlice(a, first);
        var k: usize = 0;
        while (it.next()) |w| : (k += 1) {
            const key, const value = valueOf(w, k, passive) orelse {
                try left.print(a, " {s}", .{w});
                continue;
            };
            switch (expr.num_text.parseNum(value)) {
                .ok => |x| {
                    try names.append(a, try std.mem.concat(a, u8, &.{ sub, gap, first, " ", key }));
                    try values.append(a, x);
                },
                .err => by_name = true,
            }
        }
        if (sub.len == 0) try asks.append(a, left.items);
    }
    try readParams(a, &params, &asks);
    if (by_name) for (params.items) |p| {
        const eq = std.mem.indexOfScalar(u8, p, '=') orelse continue;
        switch (expr.num_text.parseNum(p[eq + 1 ..])) {
            .ok => |x| {
                try names.append(a, p[0..eq]);
                try values.append(a, x);
            },
            .err => {},
        }
    };
    assert(names.items.len == values.items.len);
    return .{ .names = names.items, .values = values.items, .question = asks.items };
}

/// Moves the parameters (`name=value`) that a line of the question reads to the question.
fn readParams(
    a: Allocator,
    params: *std.ArrayList([]const u8),
    asks: *std.ArrayList([]const u8),
) Allocator.Error!void {
    const n = params.items.len + asks.items.len;
    var k: usize = 0;
    // Bounded: each pass moves a parameter or steps past one.
    while (k < params.items.len) {
        const p = params.items[k];
        const eq = std.mem.indexOfScalar(u8, p, '=') orelse p.len;
        for (asks.items) |l| {
            if (mentions(l, p[0..eq])) break;
        } else {
            k += 1;
            continue;
        }
        try asks.append(a, params.orderedRemove(k));
        k = 0;
    }
    assert(params.items.len + asks.items.len == n);
}

/// The name and text of a card's word `w`, the `k`th after its name, when it is a value.
fn valueOf(w: []const u8, k: usize, passive: bool) ?[2][]const u8 {
    assert(w.len > 0);
    if (std.mem.indexOfScalar(u8, w, '=')) |i| return .{ w[0..i], w[i + 1 ..] };
    return if (passive and k == 2) .{ "value", w } else null;
}

/// `text` with every `+` line on the line it continues.
fn joined(a: Allocator, text: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |l| {
        const more = l.len > 0 and l[0] == '+';
        try out.appendSlice(a, if (more) " " else "\n");
        try out.appendSlice(a, if (more) l[1..] else l);
    }
    return out.items;
}

/// Whether `line` holds `name` as a word.
fn mentions(line: []const u8, name: []const u8) bool {
    var from: usize = 0;
    while (std.ascii.findIgnoreCasePos(line, from, name)) |i| {
        from = i + 1;
        const end = i + name.len;
        const before = i == 0 or !wordChar(line[i - 1]);
        if (before and (end == line.len or !wordChar(line[end]))) return true;
    }
    return false;
}

fn wordChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_';
}

fn is(x: []const u8, y: []const u8) bool {
    return std.ascii.eqlIgnoreCase(x, y);
}

/// What a bench asked at one corner.
const Asked = struct { corner: ?[]const u8, lines: []const []const u8 };

/// One design and what it measured of the spec.
pub const Attempt = struct {
    run: []const u8,
    /// Its first job in that run.
    job: u32,
    sizes: Sizes,
    asked: std.ArrayList(Asked) = .empty,
    /// The worst of its jobs; `norm` as `spec_table.Row`, at least 0 when the spec is met.
    worst: f64 = 0,
    norm: f64 = std.math.inf(f64),
    corner: ?[]const u8 = null,
    bounds: [2]?f64 = .{ null, null },
    /// Jobs of it that did not measure the spec.
    unmeasured: u32 = 0,
    measured: u32 = 0,
    /// The values of the bench's vars at its first job.
    vars: []const ?f64 = &.{},

    /// Its size `name`; null when it has none of that name.
    pub fn value(x: *const Attempt, name: []const u8) ?f64 {
        for (x.sizes.names, x.sizes.values) |n, v| if (std.mem.eql(u8, n, name)) return v;
        return null;
    }
};

/// Adds the designs of run `r` (called `id`), judged by spec `s`, to `out`; why it has none, or
/// null. The jobs of one design are its corners, its sweep points that change no size, and its
/// Monte Carlo samples.
// ponytail: the samples of a run are one design, a sweep's sizes among them too.
pub fn add(
    rc: *const recompute.Rc,
    r: *const runs.Run,
    id: []const u8,
    s: u16,
    out: *std.ArrayList(Attempt),
) !?[]const u8 {
    assert(s < r.plan.specs.len);
    const a = rc.a;
    const from = out.items.len;
    var samples: ?usize = null;
    if (r.jobs.len() > JOBS_MAX) return try std.fmt.allocPrint(a, "{s} has {d} jobs, at most " ++
        "{d}", .{ id, r.jobs.len(), JOBS_MAX });
    for (0..r.jobs.len()) |k| {
        const j: u32 = @intCast(k);
        const sample = r.sample(j) != limits.NO_SAMPLE;
        const at = if (sample and samples != null) samples.? else blk: {
            const path = try std.fmt.allocPrint(a, "{s}/{d}/{s}", .{ r.dir, j, limits.NETLIST });
            const text = try rc.text(path);
            if (text.len == 0) return try std.fmt.allocPrint(a, "{s}: job {d} kept no netlist, " ++
                "so what it simulated is not known: run it again", .{ id, j });
            const sizes = try sizesOf(a, text);
            const i = try designOf(a, out, from, id, j, sizes, sample, samples);
            try ask(a, &out.items[i], r.jobs.cornerOf(j), sizes.question);
            break :blk i;
        };
        if (sample) samples = at;
        const t = &out.items[at];
        if (t.vars.len == 0) t.vars = try varsOf(a, r, j);
        try judge(a, r, j, s, t);
    }
    return null;
}

/// The attempt from `from` on with sizes `z`, else a new one. A sample is not told apart by its
/// sizes: they vary by chance.
// tidy: allow(too-many-parameters) a job's design and where it goes
fn designOf(
    a: Allocator,
    out: *std.ArrayList(Attempt),
    from: usize,
    id: []const u8,
    j: u32,
    z: Sizes,
    sample: bool,
    samples: ?usize,
) Allocator.Error!usize {
    if (!sample) for (out.items[from..], from..) |*x, i| {
        if (samples == i or !sameNames(x.sizes.names, z.names)) continue;
        if (std.mem.eql(f64, x.sizes.values, z.values)) return i;
    };
    try out.append(a, .{ .run = id, .job = j, .sizes = z });
    return out.items.len - 1;
}

fn sameNames(x: []const []const u8, y: []const []const u8) bool {
    if (x.len != y.len) return false;
    for (x, y) |p, q| if (!std.mem.eql(u8, p, q)) return false;
    return true;
}

fn ask(
    a: Allocator,
    t: *Attempt,
    corner: ?[]const u8,
    lines: []const []const u8,
) Allocator.Error!void {
    for (t.asked.items) |x| if (runs.sameText(x.corner, corner)) return;
    try t.asked.append(a, .{ .corner = corner, .lines = lines });
}

fn varsOf(a: Allocator, r: *const runs.Run, j: u32) Allocator.Error![]const ?f64 {
    const out = try a.alloc(?f64, r.now.vars.len);
    for (out, 0..) |*v, k| v.* = r.now.varValue(j, @intCast(k));
    return out;
}

fn judge(a: Allocator, r: *const runs.Run, j: u32, s: u16, t: *Attempt) !void {
    const centering = run_entity.centering;
    const x: ?f64 = if (r.ok(j)) r.now.valueOf(j, r.plan.specs[s].output) else null;
    const b = try centering.bounds(a, &r.plan, &r.now, j, s);
    const m = if (x != null and b != null) centering.margin(x.?, b.?) else null;
    if (m == null) {
        t.unmeasured += 1;
        return;
    }
    t.measured += 1;
    if (m.?.norm >= t.norm) return;
    t.worst, t.norm, t.bounds = .{ x.?, m.?.norm, b.? };
    t.corner = r.jobs.cornerOf(j);
}

/// The first line that `x` and `y` were asked differently, at a corner both ran; null when they
/// were asked the same. No shared corner is a difference.
pub fn sameQuestion(x: *const Attempt, y: *const Attempt) ?[]const u8 {
    var shared = false;
    for (x.asked.items) |p| for (y.asked.items) |q| {
        if (!runs.sameText(p.corner, q.corner)) continue;
        shared = true;
        for (p.lines, 0..) |l, i| {
            if (i >= q.lines.len or !std.mem.eql(u8, l, q.lines[i])) return l;
        }
        if (q.lines.len > p.lines.len) return q.lines[p.lines.len];
    };
    return if (shared) null else "no corner in common";
}

/// What the attempts moved: the designs among them, the sizes that moved (several names are one
/// knob), how many knobs are independent, and the sizes that never moved.
pub const Moved = struct {
    designs: usize,
    independent: usize,
    sizes: []const []const u8,
    never: []const []const u8,
};

/// Over `all`, at least one. A size counts only when the spec depends on it: between two designs
/// that measure the same and differ in one knob, that knob does not move the spec.
pub fn moved(a: Allocator, all: []const Attempt) Allocator.Error!Moved {
    assert(all.len > 0);
    var columns: std.ArrayList([]const f64) = .empty;
    var sizes: std.ArrayList([]const u8) = .empty;
    var never: std.ArrayList([]const u8) = .empty;
    each: for (all[0].sizes.names) |name| {
        const logs = try a.alloc(f64, all.len);
        for (logs, all) |*l, *t| {
            const x = t.value(name) orelse continue :each;
            l.* = if (x > 0) @log(x) else continue :each;
        }
        const low, const high = std.mem.minMax(f64, logs);
        if (high - low <= MOVED) {
            try never.append(a, name);
            continue;
        }
        try sizes.append(a, name);
        try columns.append(a, logs);
    }
    const dead = try idle(a, all, columns.items);
    var n: usize = 0;
    for (dead, 0..) |d, k| if (!d) {
        columns.items[n], sizes.items[n] = .{ columns.items[k], sizes.items[k] };
        n += 1;
    };
    return .{
        .designs = designs(all),
        .independent = try independent(a, columns.items[0..n]),
        .sizes = sizes.items[0..n],
        .never = never.items,
    };
}

/// Which of `columns` the spec does not depend on: two designs measured the same and differ in
/// them alone, one knob.
fn idle(
    a: Allocator,
    all: []const Attempt,
    columns: []const []const f64,
) Allocator.Error![]const bool {
    const out = try a.alloc(bool, columns.len);
    @memset(out, false);
    const differ = try a.alloc([]const f64, columns.len);
    for (all, 0..) |*x, i| for (all[i + 1 ..], i + 1..) |*y, k| {
        if (@abs(x.worst - y.worst) > SAME * @max(@abs(x.worst), @abs(y.worst))) continue;
        var n: usize = 0;
        for (columns) |c| if (@abs(c[i] - c[k]) > MOVED) {
            differ[n] = c;
            n += 1;
        };
        if (try independent(a, differ[0..n]) != 1) continue;
        for (columns, out) |c, *o| o.* = o.* or @abs(c[i] - c[k]) > MOVED;
    };
    return out;
}

/// How many of `all` are designs of their own.
fn designs(all: []const Attempt) usize {
    var n: usize = 0;
    for (all, 0..) |*x, i| {
        for (all[0..i]) |*y| {
            if (!sameNames(x.sizes.names, y.sizes.names)) continue;
            for (x.sizes.values, y.sizes.values) |p, q| {
                if (@abs(p - q) > MOVED * @max(@abs(p), @abs(q))) break;
            } else break;
        } else n += 1;
    }
    assert(n >= 1);
    return n;
}

/// How many directions the columns span, counted to two: one when every column is a multiple of
/// one of them (in logarithms: a ratio, or a power of it).
fn independent(a: Allocator, columns: []const []const f64) Allocator.Error!usize {
    if (columns.len == 0) return 0;
    const moves = try a.alloc([]f64, columns.len);
    var top: usize = 0;
    var most: f64 = 0;
    for (columns, moves, 0..) |c, *m, k| {
        m.* = try a.alloc(f64, c.len);
        var norm: f64 = 0;
        for (m.*, c) |*x, v| {
            x.* = v - c[0];
            norm += x.* * x.*;
        }
        if (norm > most) most, top = .{ norm, k };
    }
    assert(most > 0);
    for (moves) |m| {
        var along: f64 = 0;
        for (m, moves[top]) |x, u| along += x * u / most;
        var rest: f64 = 0;
        var whole: f64 = 0;
        for (m, moves[top]) |x, u| {
            rest += (x - along * u) * (x - along * u);
            whole += x * x;
        }
        if (rest > OWN * OWN * whole) return 2;
    }
    return 1;
}

test "a netlist's sizes and its question: what the bench asks is no size" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const net = "ota (schemify)\n.lib \"models.lib\" tt\nX1 in out ota\nVS vdd 0 dc 1.8\n" ++
        "CLOAD out 0 1p\nM9 out in 0 0 nch w=2u l=1u\n.subckt ota IN OUT\n" ++
        "M1 x IN t 0 nmos w=1.4e-5\n+ l=1u m=1\nCC OUT x 2p\nR1 a b {RX}\n.ends ota\n" ++
        ".save all\n+ @m.x1.m1[gm]\n.ac dec 20 10 10g\n.op\n.end\n";
    const z = try sizesOf(arena.allocator(), net);
    const names = [_][]const u8{
        "M9 w", "M9 l", "ota/M1 w", "ota/M1 l", "ota/M1 m", "ota/CC value",
    };
    try t.expect(sameNames(&names, z.names));
    try t.expectEqualSlices(f64, &.{ 2e-6, 1e-6, 1.4e-5, 1e-6, 1, 2e-12 }, z.values);
    const asks = [_][]const u8{
        ".lib \"models.lib\" tt", "X1 in out ota",     "VS vdd 0 dc 1.8", "CLOAD out 0 1p",
        "M9 out in 0 0 nch",      ".ac dec 20 10 10g",
    };
    try t.expect(sameNames(&asks, z.question));
    // A parameter is the question's when a line of it reads it, through another one too.
    const by = try sizesOf(arena.allocator(), "t\n.param W=2 CL=1p CT={2*CL}\nCLOAD out 0 {CT}\n" ++
        "M1 out in 0 0 nch w={W*1u} l=1u\n");
    try t.expect(sameNames(&.{ "M1 l", "W" }, by.names));
    const reads = [_][]const u8{ "CLOAD out 0 {CT}", "M1 out in 0 0 nch", "CT={2*CL}", "CL=1p" };
    try t.expect(sameNames(&reads, by.question));
    const num = try sizesOf(arena.allocator(), "t\n.param W=2\nM1 out in 0 0 nch w=2u\n");
    try t.expect(sameNames(&.{"M1 w"}, num.names));
}

test "attempts: a matched pair is one knob, a nudge is none, what does not move the spec is none" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const of = struct {
        fn of(worst: f64, values: []const f64) Attempt {
            const names = &[_][]const u8{ "M1 w", "M2 w", "M3 l" };
            const z: Sizes = .{ .names = names, .values = values, .question = &.{} };
            return .{ .run = "r", .job = 0, .sizes = z, .worst = worst };
        }
    }.of;
    const two = try moved(a, &.{
        of(1, &.{ 2, 2, 1 }),
        of(2, &.{ 4, 4, 1 }),
        of(3, &.{ 4, 4, 2 }),
    });
    try t.expectEqual(@as(usize, 3), two.designs);
    try t.expectEqual(@as(usize, 2), two.independent);
    // A pair alone, a mirror's ratio, a length that follows the width: one knob.
    const pair = try moved(a, &.{
        of(1, &.{ 2, 2, 1 }),
        of(2, &.{ 4, 4, 1 }),
        of(3, &.{ 8, 8, 1 }),
    });
    try t.expectEqual(@as(usize, 1), pair.independent);
    try t.expectEqualStrings("M3 l", pair.never[0]);
    const line = try moved(a, &.{
        of(1, &.{ 2, 4, 4 }),
        of(2, &.{ 4, 8, 2 }),
        of(3, &.{ 8, 16, 1 }),
    });
    try t.expectEqual(@as(usize, 1), line.independent);
    // A nudge of 1 % makes no design and moves nothing.
    const near = try moved(a, &.{
        of(1, &.{ 2, 2, 1 }),
        of(2, &.{ 2.02, 2, 1 }),
        of(3, &.{ 2, 2.02, 1 }),
    });
    try t.expectEqual(@as(usize, 1), near.designs);
    try t.expectEqual(@as(usize, 0), near.independent);
    // `M3 l` changed between two runs of one value: the spec does not depend on it.
    const dead = try moved(a, &.{
        of(1, &.{ 2, 2, 1 }),
        of(1, &.{ 2, 2, 2 }),
        of(3, &.{ 4, 4, 1 }),
    });
    try t.expectEqual(@as(usize, 1), dead.independent);
    // Two knobs that cancel between two runs still both move it.
    const even = try moved(a, &.{
        of(1, &.{ 2, 2, 1 }),
        of(1, &.{ 4, 4, 2 }),
        of(3, &.{ 4, 4, 1 }),
    });
    try t.expectEqual(@as(usize, 2), even.independent);
}
