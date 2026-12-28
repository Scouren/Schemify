//! The operating-region check as a spec, `op.region`: every MOS device of a run that is not a
//! declared exception is out of triode at every corner the run has. Over the devices `waves.op`
//! reads (`run_mod.op_point.Job`), one job per config and corner. A corner without data, a device
//! without one, or a run that saved no parameters leaves it unmeasured, never passed. A bench
//! declares what may be in triode (a switch, a degeneration device) in its own text, so the
//! exception is frozen and reviewed with it: a code line `*@ triode X1/M5 X1/M7`.
// tidy: allow-file(allocation-in-loop, missing-reserve) cold, per call, in the call's arena

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const run_entity = @import("../../../entity/run/run.zig");
const run_mod = @import("../../run/run.zig");
const reply = @import("reply.zig");
const spec_rows = @import("spec_rows.zig");
const runs = @import("recompute/runs.zig");
const recompute = @import("recompute/recompute.zig");
const Out = std.ArrayList(u8);
const Row = run_entity.spec_table.Row;

/// The spec's name.
pub const NAME = "op.region";
/// Jobs one check reads: one per config and corner.
pub const JOBS_MAX = 64;
/// Triode devices a failing row names.
const NAMED = 4;

/// The check's row, and the exceptions: those that are devices, and those that are none.
pub const Region = struct {
    row: Row,
    exempt: []const []const u8,
    no_device: []const []const u8,
};

/// Whether bench text `text` asks for an operating point.
pub fn asked(text: []const u8) bool {
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const l = code(raw) orelse continue;
        if (!std.ascii.startsWithIgnoreCase(l, ".op")) continue;
        if (l.len == 3 or std.ascii.isWhitespace(l[3])) return true;
    }
    return false;
}

/// A code line's text (`  | .op`), null for another line.
fn code(raw: []const u8) ?[]const u8 {
    const l = std.mem.trim(u8, raw, &std.ascii.whitespace);
    if (l.len == 0 or l[0] != '|') return null;
    return std.mem.trim(u8, l[1..], &std.ascii.whitespace);
}

/// The devices bench text `text` declares free to be in triode.
pub fn exceptions(a: Allocator, text: []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const l = code(raw) orelse continue;
        if (!std.mem.startsWith(u8, l, "*@")) continue;
        var words = std.mem.tokenizeAny(u8, l[2..], " \t,");
        if (!std.ascii.eqlIgnoreCase(words.next() orelse continue, "triode")) continue;
        while (words.next()) |w| try out.append(a, w);
    }
    return out.items;
}

/// One job of each config and corner of a run, in job order: the first, so no later sample or
/// sweep point of it.
pub fn jobsOf(a: Allocator, jobs: *const run_entity.Jobs) Allocator.Error![]const u32 {
    var out: std.ArrayList(u32) = .empty;
    for (0..jobs.len()) |k| {
        const j: u32 = @intCast(k);
        if (out.items.len == JOBS_MAX) break;
        for (out.items) |i| {
            if (runs.sameText(jobs.configOf(i), jobs.configOf(j)) and
                runs.sameText(jobs.cornerOf(i), jobs.cornerOf(j))) break;
        } else try out.append(a, j);
    }
    assert(out.items.len <= JOBS_MAX);
    return out.items;
}

/// Where a run's operating points are: its bench, tables and directory, and the design it
/// simulated (null: the bench's files as they are now).
pub const From = struct {
    rel: []const u8,
    jobs: *const run_entity.Jobs,
    dir: []const u8,
    design: ?run_mod.prepare.Design = null,
};

/// The operating points of jobs `which` of a run, each raw file freed before the next one's. The
/// devices' names are netlisted once a config: a corner changes values, not names.
pub fn collect(
    rc: *const recompute.Rc,
    from: From,
    which: []const u32,
) ![]const run_mod.op_point.Job {
    assert(which.len <= JOBS_MAX);
    const a = rc.a;
    const out = try a.alloc(run_mod.op_point.Job, which.len);
    var scratch: std.heap.ArenaAllocator = .init(rc.h.gpa);
    defer scratch.deinit();
    var one = rc.*;
    one.a = scratch.allocator();
    var named: ??[]const u8 = null;
    var devices: ?run_mod.op_save.Devices = null;
    for (which, out) |j, *o| {
        _ = scratch.reset(.retain_capacity);
        const corner = from.jobs.cornerOf(j);
        const state = from.jobs.state.items[j];
        o.* = .{ .job = j, .corner = corner, .why = state.asStr() };
        if (state != .done) continue;
        const plots = try runs.rawOf(&one, from.dir, j) orelse {
            o.why = "its raw file is gone";
            continue;
        };
        const log = try std.fmt.allocPrint(one.a, "{s}/{d}/{s}", .{
            from.dir, j, run_entity.limits.STDERR,
        });
        const text: ?[]const u8 = switch (try one.read(log)) {
            .ok => |x| x,
            .err => null,
        };
        const config = from.jobs.configOf(j);
        if (named == null or !runs.sameText(named.?, config)) {
            devices = try devicesOf(rc, from, j);
            named = config;
        }
        o.* = try run_mod.op_point.collect(a, o.*, plots, if (devices) |*d| d else null, text);
    }
    return out;
}

fn devicesOf(rc: *const recompute.Rc, from: From, j: u32) !?run_mod.op_save.Devices {
    const sim = rc.h.ports.sim orelse return null;
    const d = from.design orelse return runs.opDevices(rc, from.rel, from.dir, from.jobs, j);
    var scratch: std.heap.ArenaAllocator = .init(rc.a); // its texts are the answer's
    return run_mod.prepare.opDevices(rc.a, &scratch, d, from.jobs, j, sim.desc);
}

/// The check over `jobs`, `home` the nominal one; null when no job has a MOS device and none is
/// missing: there is nothing to check.
pub fn of(
    a: Allocator,
    jobs: []const run_mod.op_point.Job,
    home: ?u32,
    excepted: []const []const u8,
) Allocator.Error!?Region {
    var row: Row = .{ .name = NAME, .unit = "V", .min = 0, .verdict = .pass };
    var why: Out = .empty;
    var triode: usize = 0;
    var devices: usize = 0;
    for (jobs) |*j| {
        var gap: []const u8 = j.why;
        for (j.missing) |m| {
            if (listed(excepted, m, m)) continue;
            gap = try std.fmt.allocPrint(a, "no data of {s}", .{m});
            break;
        }
        if (j.cut) gap = "the run saved only its first devices";
        if (j.why.len == 0 and !j.named and j.rows.len == 0) gap = "the run saved no device data";
        devices += j.rows.len + j.missing.len + @intFromBool(gap.len > 0);
        for (j.rows) |*d| {
            if (listed(excepted, d.inst(), d.raw.name)) continue;
            const region = d.p.region() orelse {
                gap = try std.fmt.allocPrint(a, "{s}: no vds or vdsat", .{d.inst()});
                continue;
            };
            if (region == .triode) {
                triode += 1;
                if (triode <= NAMED) try why.print(a, "{s}{s}", .{
                    if (triode > 1) ", " else "triode: ", d.inst(),
                });
                if (triode <= NAMED) if (j.corner) |c| try why.print(a, " at {s}", .{c});
            }
            if (region == .cutoff) continue;
            const m = d.p.margin().?;
            if (home == j.job) row.nominal = @min(row.nominal orelse m, m);
            if (row.worst) |w| if (w <= m) continue;
            row.worst, row.corner, row.job = .{ m, j.corner, j.job };
        }
        if (gap.len == 0) {
            row.measured += 1;
            continue;
        }
        row.unmeasured += 1;
        if (row.why.len == 0) row.why = gap;
        if (row.verdict != .pass) continue;
        row.verdict = .unmeasured;
        row.corner = j.corner;
    }
    if (devices == 0) return null;
    row.margin, row.norm_margin = .{ row.worst, row.worst }; // a bound of 0 scales by 1
    if (triode > NAMED) try why.print(a, " and {d} more", .{triode - NAMED});
    if (triode > 0) {
        row.verdict = .fail;
        row.why = why.items;
        if (row.job) |k| row.corner = cornerAt(jobs, k);
    }
    const known, const unknown = try split(a, jobs, excepted);
    return .{ .row = row, .exempt = known, .no_device = unknown };
}

fn cornerAt(jobs: []const run_mod.op_point.Job, job: u32) ?[]const u8 {
    for (jobs) |j| if (j.job == job) return j.corner;
    return null;
}

fn listed(names: []const []const u8, path: []const u8, sim: []const u8) bool {
    return names.len > 0 and run_mod.op_point.wantsDevice(names, path, sim);
}

/// The exceptions that name a device of `jobs`, and those that name none.
fn split(
    a: Allocator,
    jobs: []const run_mod.op_point.Job,
    names: []const []const u8,
) Allocator.Error![2][]const []const u8 {
    var out: [2]std.ArrayList([]const u8) = .{ .empty, .empty };
    for (names) |n| {
        const one = [_][]const u8{n};
        const there = there: for (jobs) |*j| {
            for (j.rows) |*d| if (listed(&one, d.inst(), d.raw.name)) break :there true;
            for (j.missing) |m| if (listed(&one, m, m)) break :there true;
        } else false;
        try out[@intFromBool(!there)].append(a, n);
    }
    return .{ out[0].items, out[1].items };
}

/// The check of a whole run: its row among the spec table's, when the bench asks for an
/// operating point and has a device.
pub fn ofRun(
    rc: *const recompute.Rc,
    from: From,
    bench: []const u8,
    home: ?u32,
) !?Region {
    if (!asked(bench)) return null;
    const jobs = try collect(rc, from, try jobsOf(rc.a, from.jobs));
    return of(rc.a, jobs, home, try exceptions(rc.a, bench));
}

/// The exceptions of `r` as members: those used, and those that name no device.
pub fn declared(a: Allocator, r: *const Region, out: *Out) Allocator.Error!void {
    inline for (.{ .{ "exceptions", r.exempt }, .{ "no_device", r.no_device } }) |x| {
        if (x[1].len > 0) {
            try out.print(a, ",\"{s}\":", .{x[0]});
            try reply.writeStrs(a, out, x[1]);
        }
    }
}

/// `row`'s place in the sorted `table`, inserted.
pub fn insert(a: Allocator, table: *std.ArrayList(Row), row: Row) Allocator.Error!void {
    try table.append(a, row);
    std.mem.sort(Row, table.items, {}, Row.less);
    assert(table.items.len > 0);
}

test "a bench's exceptions and its operating point are read from its code lines" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const tb = "schemify 1 shbench\n\ncode a spice\n  | * triode X9\n  | *@ triode X1/M5, M6\n" ++
        "  |*@ left inp\n  | .option x\n";
    const got = try exceptions(arena.allocator(), tb);
    try t.expectEqual(@as(usize, 2), got.len);
    try t.expectEqualStrings("X1/M5", got[0]);
    try t.expectEqualStrings("M6", got[1]);
    try t.expect(!asked(tb)); // `.option` is no `.op`
    try t.expect(asked(tb ++ "  | .OP\n"));
    try t.expect(!asked("doc \".op\"\n"));
}

test "the region check: triode fails, no data is unmeasured, an exception is exempt" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const dev = struct {
        fn of(path: []const u8, vds: ?f64) run_mod.op_point.Row {
            return .{ .raw = .{ .name = path, .path = path }, .p = .{
                .v = .{ 1e-5, 1e-4, 1e-6, 0.9, vds, 0, 0.5, 0.2, null },
            } };
        }
    }.of;
    const good = [_]run_mod.op_point.Row{ dev("M1", 0.5), dev("M2", 0.3) };
    const bad = [_]run_mod.op_point.Row{ dev("M1", 0.5), dev("M2", 0.1) };
    const job = struct {
        fn of(k: u32, corner: []const u8, rows: []const run_mod.op_point.Row) run_mod.op_point.Job {
            return .{ .job = k, .corner = corner, .rows = rows, .named = true };
        }
    }.of;
    const both = [_]run_mod.op_point.Job{ job(0, "tt", &good), job(1, "ss", &bad) };
    const fail = (try of(a, &both, 0, &.{})).?;
    try t.expectEqual(run_entity.spec_table.Verdict.fail, fail.row.verdict);
    try t.expectEqualStrings("triode: M2 at ss", fail.row.why);
    try t.expectEqualStrings("ss", fail.row.corner.?);
    try t.expectApproxEqAbs(0.1, fail.row.nominal.?, 1e-12);
    try t.expectApproxEqAbs(-0.1, fail.row.worst.?, 1e-12);
    const ok = (try of(a, &both, 0, &.{ "m2", "M9" })).?;
    try t.expectEqual(run_entity.spec_table.Verdict.pass, ok.row.verdict);
    try t.expectApproxEqAbs(0.3, ok.row.worst.?, 1e-12);
    try t.expectEqualStrings("M9", ok.no_device[0]);
    // A failed corner, a missing device, an unknown region: not a pass.
    const failed: run_mod.op_point.Job = .{ .job = 1, .corner = "ss", .why = "failed" };
    var gone = [_]run_mod.op_point.Job{ job(0, "tt", &good), failed };
    const lost = (try of(a, &gone, 0, &.{})).?;
    try t.expectEqual(run_entity.spec_table.Verdict.unmeasured, lost.row.verdict);
    try t.expectEqualStrings("ss", lost.row.corner.?);
    try t.expectEqual(@as(u32, 1), lost.row.unmeasured);
    gone[1] = job(1, "ss", &good);
    gone[1].missing = &.{"M3"};
    const part = (try of(a, &gone, 0, &.{})).?;
    try t.expectEqual(run_entity.spec_table.Verdict.unmeasured, part.row.verdict);
    try t.expectEqualStrings("no data of M3", part.row.why);
    const blind = [_]run_mod.op_point.Row{dev("M1", null)};
    const unknown = (try of(a, &.{job(0, "tt", &blind)}, 0, &.{})).?;
    try t.expectEqual(run_entity.spec_table.Verdict.unmeasured, unknown.row.verdict);
    // A bench of resistors has nothing to check.
    try t.expect(try of(a, &.{job(0, "tt", &.{})}, 0, &.{}) == null);
}
