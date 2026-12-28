//! `gate.infeasible` (harness plan T13): the agent's answer that a spec was not met, with the runs
//! that tried. The app decides what they show (`attempts.zig`): at least `DESIGNS_MIN` designs of
//! one question, the bench's as it is now, that differ in two independent sizes the spec depends
//! on, each measured and none meeting it, and no known slope left unfollowed (`slopes.zig`). Less
//! is refused, and the refusal says what is missing. What it answers is what was seen, "not met by
//! what was tried": never that it cannot be met, unless the app's own search stopped at every
//! bound. A run is evidence by what it simulated: an older one counts while its record is kept.
//!
//! It answers the attempts, the closest first, the bound it would meet and by how much the spec is
//! relaxed then, for the person, who alone changes a spec: nothing is written but a line of the
//! flow's events log.
// tidy: allow-file(allocation-in-loop, missing-reserve) cold, per call, in the call's arena

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const json = @import("../../../entity/json/json.zig");
const expr = @import("../../../entity/expr/expr.zig");
const entity = @import("../../../entity/harness/harness.zig");
const platform = @import("../../platform/platform.zig");
const run_entity = @import("../../../entity/run/run.zig");
const toolcenter = @import("../../../entity/toolcenter/toolcenter.zig");
const attempts = @import("attempts.zig");
const call_mod = @import("call.zig");
const reach = @import("recompute/reach.zig");
const recompute = @import("recompute/recompute.zig");
const reads = @import("reads.zig");
const reply = @import("reply.zig");
const run_record = @import("run_record.zig");
const runs = @import("recompute/runs.zig");
const slopes = @import("slopes.zig");
const spec_rows = @import("spec_rows.zig");
const waves = @import("waves.zig");
const limits = run_entity.limits;
const Attempt = attempts.Attempt;
const Harness = call_mod.Harness;
const Reply = call_mod.Reply;
const Out = std.ArrayList(u8);

/// Designs an answer rests on at least, and the attempts it lists.
const DESIGNS_MIN = 3;
const SHOWN = 24;
/// Sizes a refusal and a row name at most.
const NAMED = 12;
const TRIED = "not met by what was tried";

/// The runs a call names, as they are weighed.
const Tried = struct {
    all: std.ArrayList(Attempt) = .empty,
    unit: ?[]const u8 = null,
    plan: run_entity.Plan = .{},
    /// An attempt of the bench as it is saved now: the others are compared with what it was asked.
    home: ?usize = null,
    dirs: std.ArrayList([]const u8) = .empty,
};

/// `gate.infeasible`.
pub fn run(h: *Harness, a: Allocator, args: toolcenter.Args) Allocator.Error!Reply {
    assert(h.ports.ctx != null);
    const rel = try reads.tidy(a, args.str("bench"));
    const spec = args.str("spec");
    const named = args.list("runs");
    const max = attempts.RUNS_MAX;
    if (named.len == 0 or named.len > max) return err(a, "name 1 to {d} `runs`", .{max});
    const rc = recompute.ofBench(h, a, rel);
    var x: Tried = .{};
    for (named) |n| if (try take(&rc, rel, spec, args.tree.asStr(n).?, &x)) |why| {
        return err(a, "{s}", .{why});
    };
    const all = x.all.items;
    assert(all.len > 0);
    const proof = try slopes.proven(h, a, spec, all);
    if (try short(&rc, spec, &x, proof != null)) |why| return err(a, "{s}", .{why});
    std.mem.sort(Attempt, all, {}, struct {
        fn closer(_: void, p: Attempt, q: Attempt) bool {
            return p.norm > q.norm;
        }
    }.closer);
    const best = &all[0];
    const low = if (best.bounds[0]) |m| best.worst < m else false;
    const bound = if (low) best.bounds[0].? else best.bounds[1] orelse
        return err(a, "`{s}` has no bound to relax", .{spec});
    const vars = x.plan.vars;
    const aim: slopes.Aim = .{ .bench = rel, .spec = spec, .up = low, .vars = vars };
    if (proof == null) if (try slopes.unfollowed(h, &rc, aim, all)) |why| {
        return err(a, "{s}", .{why});
    };
    const said = args.optStr("smallest_relaxation");
    const asked: ?f64 = if (said) |s| numberOf(s, x.unit) else null;
    if (asked) |v| if (if (low) best.worst < v else best.worst > v) return err(
        a,
        "no run named meets {d} either: the closest, {s}, has {d}",
        .{ v, best.run, best.worst },
    );
    try logged(h, a, rel, spec, best.run);
    var out: Out = .empty;
    try out.appendSlice(a, "{\"verdict\":");
    try json.writeStr(proof orelse TRIED, a, &out);
    try reply.field(a, &out, "bench", rel);
    try reply.field(a, &out, "spec", spec);
    try reply.field(a, &out, "side", if (low) "min" else "max");
    if (x.unit) |u| try reply.field(a, &out, "unit", u);
    const relaxed = asked orelse best.worst;
    const scale = if (bound == 0) 1 else @abs(bound);
    try spec_rows.number(a, &out, "bound", bound);
    try spec_rows.number(a, &out, "closest", best.worst);
    try reply.field(a, &out, "run", best.run);
    try spec_rows.number(a, &out, "smallest_relaxation", relaxed);
    try spec_rows.number(a, &out, "relax_pct", 100 * @abs(relaxed - bound) / scale);
    if (said != null and asked == null) {
        const f = "`smallest_relaxation` is no number in {s}: the closest run's value stands";
        const text = try std.fmt.allocPrint(a, f, .{x.unit orelse "the spec's unit"});
        try reply.field(a, &out, "note", text);
    }
    if (args.optStr("why")) |w| try reply.field(a, &out, "why", w);
    try table(a, all, &out);
    const whose = "the person's: the spec and the bench are unchanged";
    try reply.field(a, &out, "decision", whose);
    try out.append(a, '}');
    return .{ .done = out.items };
}

/// `,"attempts"`, `,"rows"` (what each design was and measured) and `,"never_moved"`.
fn table(a: Allocator, all: []const Attempt, out: *Out) Allocator.Error!void {
    assert(all.len > 0);
    const m = try attempts.moved(a, all);
    try out.print(a, ",\"attempts\":{d},\"rows\":[", .{m.designs});
    for (all[0..@min(all.len, SHOWN)], 0..) |*x, i| {
        try out.appendSlice(a, if (i > 0) ",{\"run\":" else "{\"run\":");
        try json.writeStr(x.run, a, out);
        try spec_rows.number(a, out, "worst", x.worst);
        try out.appendSlice(a, ",\"corner\":");
        if (x.corner) |c| try json.writeStr(c, a, out) else try out.appendSlice(a, "null");
        try spec_rows.number(a, out, "norm_margin", x.norm);
        var sizes: Out = .empty;
        for (m.sizes[0..@min(m.sizes.len, NAMED)], 0..) |name, k| {
            var buf: [json.number_max]u8 = undefined;
            const v = json.number(&buf, waves.short(x.value(name).?, 4));
            try sizes.print(a, "{s}{s}={s}", .{ if (k > 0) ", " else "", name, v });
        }
        try reply.field(a, out, "sizes", sizes.items);
        try out.append(a, '}');
    }
    try out.append(a, ']');
    if (m.never.len > 0) try reply.field(a, out, "never_moved", try listed(a, m.never));
}

/// Weighs run `id` of bench `rel` into `x`; why it is no evidence, or null.
fn take(
    rc: *const recompute.Rc,
    rel: []const u8,
    spec: []const u8,
    id: []const u8,
    x: *Tried,
) !?[]const u8 {
    assert(spec.len > 0);
    const a = rc.a;
    const r = switch (try runs.remeasured(rc, rel, id)) {
        .ok => |r| r,
        .none => return try runs.noSavedRun(a, rel),
        .err => |e| return e,
    };
    for (x.dirs.items) |d| if (std.mem.eql(u8, d, r.dir)) return null; // named twice
    try x.dirs.append(a, r.dir);
    const name = try runs.idOf(rc, r.dir);
    const abs = try std.fs.path.join(a, &.{ rc.h.ports.root, r.dir });
    // What it simulated is known: its netlist is beside a record that says which design it was.
    const kept = try run_record.read(rc.io, a, abs) != null;
    if (r.stale and !kept) return try std.fmt.allocPrint(a, "{s} is older than the bench or a " ++
        "cell it reaches, and keeps no record of what it simulated: run it again", .{name});
    const s: u16 = for (r.plan.specs, 0..) |p, i| {
        if (std.mem.eql(u8, r.plan.outputs[p.output].name, spec)) break @intCast(i);
    } else return try std.fmt.allocPrint(a, "the bench has no spec `{s}`", .{spec});
    const from = x.all.items.len;
    if (try attempts.add(rc, &r, name, s, &x.all)) |why| return why;
    // A candidate of a search that did not simulate is no attempt; a run of one design must be.
    var k = from;
    while (k < x.all.items.len) {
        const t = &x.all.items[k];
        if (t.unmeasured == 0 and t.measured > 0) k += 1 else _ = x.all.orderedRemove(k);
    }
    if (x.all.items.len == from) return try std.fmt.allocPrint(a, "{s} did not measure `{s}` at " ++
        "every job: not measured is not missed", .{ name, spec });
    for (x.all.items[from..]) |*t| if (t.norm >= 0) return try std.fmt.allocPrint(a, "{s} meets " ++
        "`{s}`: it is feasible (job {d})", .{ name, spec, t.job });
    x.plan = r.plan;
    const in: run_entity.spec_table.In = .{ .plan = &r.plan, .jobs = &r.jobs, .results = &r.now };
    x.unit = try run_entity.spec_table.unitOf(a, in, r.plan.specs[s].output);
    if (try isHome(rc, rel, &r, abs)) x.home = from;
    return null;
}

/// Whether run `r` was asked what bench `rel` asks as it is saved now: it began after the bench
/// was last written, and the bench was no staged edit.
fn isHome(rc: *const recompute.Rc, rel: []const u8, r: *const runs.Run, abs: []const u8) !bool {
    const a = rc.a;
    const root = std.Io.Dir.cwd().realPathFileAlloc(rc.io, rc.h.ports.root, a) catch
        rc.h.ports.root;
    const bench = try platform.paths.absolute(a, root, rel);
    for (try run_record.cells(rc.io, a, root, abs)) |c| {
        if (platform.paths.order(c.path, bench) == .eq) return false;
    }
    const deck = try std.fmt.allocPrint(a, "{s}/0/{s}", .{ r.dir, limits.DECK });
    const began = try rc.mtime(deck) orelse return false;
    return (try rc.mtime(rel) orelse return false) <= began;
}

/// What is missing of `x` for an answer, or null. `proven`: a search's own bounds are the evidence.
fn short(rc: *const recompute.Rc, spec: []const u8, x: *const Tried, proven: bool) !?[]const u8 {
    const a = rc.a;
    const all = x.all.items;
    assert(all.len > 0);
    const home = x.home orelse return try std.fmt.allocPrint(a, "no run named asked what the " ++
        "bench asks now: run it as the bench is now and saved (sim.run), and name that run " ++
        "beside the others", .{});
    for (all) |*t| if (attempts.sameQuestion(t, &all[home])) |line| {
        const f = "{s} was asked something else than {s}, the bench as it is now (`{s}`): it " ++
            "asked something else, so it is no attempt; leave it out or run it again";
        return try std.fmt.allocPrint(a, f, .{ t.run, all[home].run, line[0..@min(line.len, 80)] });
    };
    for (all) |*t| for (t.bounds, all[home].bounds) |p, q| if (p != q) {
        const f = "{s} was judged by another bound of `{s}` than {s}: it asked something else";
        return try std.fmt.allocPrint(a, f, .{ t.run, spec, all[home].run });
    };
    if (proven) return null;
    const m = try attempts.moved(a, all);
    if (m.designs >= DESIGNS_MIN and m.independent >= 2) return null;
    var out: Out = .empty;
    try out.print(a, "not enough was tried for `{s}`: {d} of {d} designs, and ", .{
        spec, m.designs, DESIGNS_MIN,
    });
    switch (m.independent) {
        0 => try out.appendSlice(a, "no size that moves it differs among them"),
        1 => {
            const more = if (m.sizes.len > 1) ": sizes that move in step are one" else "";
            try out.print(a, "one knob moved ({s}){s}", .{ try listed(a, m.sizes), more });
        },
        else => try out.appendSlice(a, "two sizes moved"),
    }
    try out.print(a, "; it takes {d} designs that differ in two independent sizes", .{DESIGNS_MIN});
    if (m.never.len > 0) try out.print(a, ". Never moved: {s}", .{try listed(a, m.never)});
    try out.appendSlice(a, ". Stage other sizes, run the bench, and name those runs too");
    return out.items;
}

fn listed(a: Allocator, names: []const []const u8) Allocator.Error![]const u8 {
    const text = try std.mem.join(a, ", ", names[0..@min(names.len, NAMED)]);
    if (names.len <= NAMED) return text;
    return std.fmt.allocPrint(a, "{s} and {d} more", .{ text, names.len - NAMED });
}

/// The number `text` states in unit `unit`: `9e-9`, `9n`, `9 nV`, `vni max 9 nV (why)`. Null for
/// words, and for a number of another unit.
pub fn numberOf(text: []const u8, unit: ?[]const u8) ?f64 {
    const s = std.mem.trim(u8, text, " \t<>=");
    switch (expr.num_text.parseNum(s)) {
        // A capital M alone is milli in SPICE and mega elsewhere: no number anybody can rely on.
        .ok => |x| return if (std.mem.endsWith(u8, s, "M")) null else x,
        .err => {},
    }
    // After the words of a bound: `vni max 9 nV`.
    var at: usize = 0;
    for ([_][]const u8{ " max ", " min ", "max ", "min ", "<=", ">=" }) |w| {
        const i = std.mem.indexOf(u8, s, w) orelse continue;
        at = i + w.len;
        break;
    }
    const body = std.mem.trimStart(u8, s[at..], " \t<>=");
    var n: usize = 0;
    while (n < body.len and (std.ascii.isDigit(body[n]) or
        std.mem.indexOfScalar(u8, "+-.eE", body[n]) != null)) n += 1;
    while (n > 0 and !std.ascii.isDigit(body[n - 1]) and body[n - 1] != '.') n -= 1;
    assert(n <= body.len);
    const x = std.fmt.parseFloat(f64, body[0..n]) catch return null;
    if (!std.math.isFinite(x)) return null;
    const rest = std.mem.trimStart(u8, body[n..], " ");
    const tail = rest[0 .. std.mem.indexOfAny(u8, rest, " ,;(/") orelse rest.len];
    if (tail.len == 0) return x;
    if (unit) |u| if (std.mem.endsWith(u8, tail, u)) {
        if (scaleOf(tail[0 .. tail.len - u.len])) |scale| return x * scale;
    };
    // A SPICE suffix stands at its number: `9n`, `64meg`.
    if (rest.ptr != body.ptr + n or std.mem.endsWith(u8, tail, "M")) return null;
    return switch (expr.num_text.parseNum(body[0 .. n + tail.len])) {
        .ok => |v| v,
        .err => null,
    };
}

fn scaleOf(prefix: []const u8) ?f64 {
    const Si = struct { []const u8, f64 };
    for ([_]Si{
        .{ "", 1 },      .{ "f", 1e-15 }, .{ "p", 1e-12 }, .{ "n", 1e-9 }, .{ "u", 1e-6 },
        .{ "µ", 1e-6 },
        .{ "μ", 1e-6 },
        .{ "m", 1e-3 },  .{ "k", 1e3 },   .{ "K", 1e3 },   .{ "M", 1e6 },  .{ "meg", 1e6 },
        .{ "Meg", 1e6 }, .{ "G", 1e9 },
    }) |x| if (std.mem.eql(u8, x[0], prefix)) return x[1];
    return null;
}

/// One line of the flow's events: what was said, when.
// ponytail: an events log that cannot be written is skipped, as `gate.done` does.
fn logged(h: *Harness, a: Allocator, rel: []const u8, spec: []const u8, id: []const u8) !void {
    const io = h.ports.ctx.?.io;
    const path = try std.fs.path.join(a, &.{ h.ports.root, entity.flow.EVENTS_FILE });
    const now = platform.env.unixMs(io);
    const line = try std.fmt.allocPrint(a, "{d} unmet {s} {s} {s}\n", .{ now, rel, spec, id });
    if (std.mem.count(u8, line, "\n") != 1) return;
    _ = try platform.fs.append(io, a, path, line);
}

fn err(a: Allocator, comptime f: []const u8, args: anytype) Allocator.Error!Reply {
    return .{ .err = try std.fmt.allocPrint(a, "gate.infeasible: " ++ f, args) };
}

test "a relaxation is read in the spec's unit, however it is written" {
    const t = std.testing;
    for ([_]struct { []const u8, []const u8, ?f64 }{
        .{ "9e-9", "V", 9e-9 },                          .{ "9n", "V", 9e-9 },
        .{ "9 nV", "V", 9e-9 },                          .{ "vni max 9 nV (32 uA)", "V", 9e-9 },
        .{ "vni max 9n", "V", 9e-9 },                    .{ "64 MHz", "Hz", 64e6 },
        .{ "ugb min 64meg at 32 uA", "Hz", 64e6 },       .{ "64meg", "Hz", 64e6 },
        .{ "45 dB", "dB", 45 },                          .{ ">= 60 deg", "deg", 60 },
        .{ "9 nV/rtHz", "V", 9e-9 },                     .{ "-0.5", "V", -0.5 },
        .{ "64M", "Hz", null },                          .{ "60 uA", "Hz", null },
        .{ "Allow about 60 uA, or 1.2 pF", "Hz", null }, .{ "", "V", null },
        .{ "max 64M", "Hz", null },                      .{ "9 nV", "", null },
    }) |x| {
        const unit: ?[]const u8 = if (x[1].len > 0) x[1] else null;
        const got = numberOf(x[0], unit);
        if (x[2]) |want| {
            try t.expectApproxEqRel(want, got orelse return error.TestUnexpectedResult, 1e-12);
        } else try t.expectEqual(@as(?f64, null), got);
    }
}
