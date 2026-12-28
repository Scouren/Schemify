//! `waves.op`: the operating point of a run's jobs, per MOS device under its schematic path
//! (`X1/M2`) and corner, smallest saturation margin over all of them first, with the sizing
//! intent the design declares beside the value, the region check (`op_region.zig`) and one
//! job's node voltages. The vectors are the raw file's (`@name[param]`, saved by `run.op_save`);
//! the names come from netlisting the job again (`run.op_save.Devices`).
//!
//! What a value is and when it is missing is `run.op_point`'s.
// tidy: allow-file(allocation-in-loop, missing-reserve) cold, per call, in the call's arena

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const json = @import("../../../entity/json/json.zig");
const wave = @import("../../../entity/wave/wave.zig");
const run_mod = @import("../../run/run.zig");
const call_mod = @import("call.zig");
const reads = @import("reads.zig");
const waves = @import("waves.zig");
const nearest = @import("nearest.zig");
const intents_mod = @import("intents.zig");
const op_region = @import("op_region.zig");
const spec_rows = @import("spec_rows.zig");
const op_save = run_mod.op_save;
const op_point = run_mod.op_point;
const Job = op_point.Job;
const Raw = op_point.Raw;
const Row = op_point.Row;
const P = op_point.P;
const collect = op_point.collect;
const wantsDevice = op_point.wantsDevice;
const Reply = call_mod.Reply;
const Out = std.ArrayList(u8);

/// Device rows one reply lists when the call names no limit.
pub const LIMIT = 50;
/// Names listed of the devices without data, and of the other vectors' devices.
const LISTED = 20;

/// What a call asks, and what it knows besides the raw files.
pub const Ask = struct {
    /// Device names wanted: a path (`X1/M2`, `X1.M2`), its last part, or the simulator's name;
    /// every device when empty.
    wanted: []const []const u8 = &.{},
    offset: usize = 0,
    limit: usize = LIMIT,
    /// The intents the design declares; null: not asked.
    intents: ?*const intents_mod.Intents = null,
    /// The region check over the jobs; null: nothing to check.
    region: ?*const op_region.Region = null,
    /// The simulator set up now ("" none), and whether its runs save device parameters.
    sim: []const u8 = "",
    saves: bool = false,
};

/// `waves.op`'s answer over `jobs`: the device rows and one job's node voltages; an error when
/// no job has an operating point (a transient's first point is none) or nothing wanted is there.
pub fn reply(a: Allocator, jobs: []const Job, ask: Ask) Allocator.Error!Reply {
    assert(jobs.len > 0);
    assert(ask.limit > 0);
    for (jobs) |j| {
        if (j.why.len == 0) break;
    } else return .{ .err = try std.fmt.allocPrint(a, "waves.op: job {d} has no operating " ++
        "point ({s}): sim.log says why a job failed (waves.read reads the other analyses)", .{
        jobs[0].job, jobs[0].why,
    }) };
    var all: Shown = .{ .jobs = jobs };
    for (jobs) |*j| {
        for (j.rows) |*r| {
            if (wantsDevice(ask.wanted, r.inst(), r.raw.name)) try all.rows.append(a, r);
        }
        for (j.other) |*r| {
            if (wantsDevice(ask.wanted, r.name, r.name)) try all.other.append(a, r);
        }
        for (j.missing) |m| if (wantsDevice(ask.wanted, m, m)) {
            for (all.missing.items) |x| {
                if (eql(x, m)) break;
            } else try all.missing.append(a, m);
        };
        all.cut = all.cut or j.cut;
        all.named = all.named and (j.named or j.why.len > 0);
    }
    if (ask.wanted.len > 0 and
        all.rows.items.len + all.other.items.len + all.missing.items.len == 0)
    {
        return notFound(a, jobs, ask);
    }
    std.mem.sort(*const Row, all.rows.items, {}, Row.less);
    return .{ .done = try write(a, &all, ask) };
}

/// What one answer shows, of every job: its wanted devices, and what they are short of.
const Shown = struct {
    jobs: []const Job,
    rows: std.ArrayList(*const Row) = .empty,
    other: std.ArrayList(*const Raw) = .empty,
    missing: std.ArrayList([]const u8) = .empty,
    cut: bool = false,
    named: bool = true,
};

/// No device is called as asked: the nearest names.
fn notFound(a: Allocator, jobs: []const Job, ask: Ask) Allocator.Error!Reply {
    assert(ask.wanted.len > 0);
    var names: std.ArrayList([]const u8) = .empty;
    const first = for (jobs) |*j| {
        if (j.why.len == 0) break j;
    } else unreachable; // `reply` looked
    for (first.rows) |*r| try names.append(a, r.inst());
    for (first.other) |r| try names.append(a, r.name);
    var out: Out = .empty;
    try out.print(a, "waves.op: no device `{s}` in the operating point", .{ask.wanted[0]});
    try nearest.append(a, &out, ask.wanted[0], names.items);
    if (names.items.len == 0) try out.appendSlice(a, ": the run saved no device parameters " ++
        "(sim.run it again with `.op` in the bench, on ngspice)");
    return .{ .err = out.items };
}

/// What the columns of a device row are in, said once a reply.
const UNITS = ",\"units\":{\"id\":\"A\",\"gm\":\"S\",\"gds\":\"S\",\"gm_id\":\"1/V\"," ++
    "\"cgg\":\"F\",\"others\":\"V\"}";

/// The answer's text.
fn write(a: Allocator, s: *const Shown, ask: Ask) Allocator.Error![]const u8 {
    const rows = s.rows.items;
    const from = @min(ask.offset, rows.len);
    const page = rows[from..][0..@min(ask.limit, rows.len - from)];
    // The nodes of the job the worst device is in.
    var shown = for (s.jobs) |*j| {
        if (j.why.len == 0) break j;
    } else unreachable; // `reply` looked
    if (rows.len > 0) for (s.jobs) |*j| {
        if (j.job == rows[0].job) shown = j;
    };
    var out: Out = .empty;
    try out.appendSlice(a, "{\"plot\":");
    try json.writeStr(shown.plot, a, &out);
    if (ask.offset == 0) {
        try head(a, s, shown, &out);
        if (ask.region) |r| {
            try out.appendSlice(a, ",\"specs\":[");
            try spec_rows.open(a, &r.row, &out);
            try out.appendSlice(a, "}]");
            try op_region.declared(a, r, &out);
        }
        if (rows.len > 0) try out.appendSlice(a, UNITS);
    }
    try out.print(a, ",\"total\":{d},\"devices\":[", .{rows.len});
    for (page, 0..) |r, i| {
        if (i > 0) try out.append(a, ',');
        try row(a, r, ask.intents, &out);
    }
    try out.append(a, ']');
    try others(a, s.other.items, &out);
    const missing = s.missing.items;
    if (missing.len > 0) {
        try out.appendSlice(a, ",\"missing\":[");
        for (missing[0..@min(missing.len, LISTED)], 0..) |m, i| {
            if (i > 0) try out.append(a, ',');
            try json.writeStr(m, a, &out);
        }
        try out.append(a, ']');
    }
    if (s.cut) try out.print(a, ",\"cut\":\"a run saves at most {d} " ++
        "devices ({d} with a .tran in the bench): put .op in a bench without one\"", .{
        op_save.DEVICES_MAX, op_save.DEVICES_TRAN_MAX,
    });
    if (rows.len == 0 or missing.len > 0) try next(a, &out, missing.len > 0, s.named, ask);
    try reads.more(a, &out, rows.len, from + page.len, "devices");
    try out.append(a, '}');
    return out.items;
}

/// The nodes of job `shown` (named by its corner when there are several jobs), and the jobs
/// with no operating point.
fn head(a: Allocator, s: *const Shown, shown: *const Job, out: *Out) Allocator.Error!void {
    if (s.jobs.len > 1) {
        try out.print(a, ",\"nodes_job\":{d}", .{shown.job});
        if (shown.corner) |c| {
            try out.appendSlice(a, ",\"nodes_corner\":");
            try json.writeStr(c, a, out);
        }
    }
    try out.appendSlice(a, ",\"nodes\":{");
    for (shown.nodes, 0..) |n, i| {
        if (i > 0) try out.append(a, ',');
        try json.writeStr(n.name, a, out);
        try out.append(a, ':');
        try waves.num(a, out, waves.short(n.v, 6));
    }
    try out.append(a, '}');
    var n: usize = 0;
    for (s.jobs) |*j| {
        if (j.why.len == 0) continue;
        try out.print(a, "{s}{{\"job\":{d},\"corner\":", .{
            if (n == 0) ",\"no_data\":[" else ",", j.job,
        });
        if (j.corner) |c| try json.writeStr(c, a, out) else try out.appendSlice(a, "null");
        try out.appendSlice(a, ",\"why\":");
        try json.writeStr(j.why, a, out);
        try out.append(a, '}');
        n += 1;
    }
    if (n > 0) try out.append(a, ']');
}

fn others(a: Allocator, other: []const *const Raw, out: *Out) Allocator.Error!void {
    if (other.len == 0) return;
    try out.appendSlice(a, ",\"other\":[");
    for (other[0..@min(other.len, LISTED)], 0..) |r, i| {
        if (i > 0) try out.append(a, ',');
        try out.appendSlice(a, "{\"name\":");
        try json.writeStr(r.name, a, out);
        for (r.v, op_save.PARAMS) |x, k| if (x) |y| try field(a, out, k, y);
        for (r.extra.items) |e| try field(a, out, e[0], e[1]);
        try out.append(a, '}');
    }
    try out.append(a, ']');
}

/// What to do about an operating point with no MOS device row, or with some missing.
fn next(a: Allocator, out: *Out, missing: bool, named: bool, ask: Ask) Allocator.Error!void {
    try out.appendSlice(a, ",\"next\":");
    const text = if (ask.sim.len > 0 and !ask.saves)
        try std.fmt.allocPrint(a, "{s} runs save no device parameters: run the bench on " ++
            "ngspice, or put an op(inst,param) output in it", .{ask.sim})
    else if (missing)
        "the run has no data of the missing devices: sim.run again (the run may be older than " ++
            "the design); if they stay missing, the kit's subcircuit names its device in a way " ++
            "that is not known: read its current with a 0 V source"
    else if (!named)
        "the design does not netlist now, so its devices have no names here: check says why; " ++
            "then sim.run again"
    else
        "the run saved no MOS device: sim.run saves every one of a bench with `.op`";
    try json.writeStr(text, a, out);
}

fn row(
    a: Allocator,
    r: *const Row,
    intents: ?*const intents_mod.Intents,
    out: *Out,
) Allocator.Error!void {
    try out.appendSlice(a, "{\"inst\":");
    try json.writeStr(r.inst(), a, out);
    if (r.corner) |c| {
        try out.appendSlice(a, ",\"corner\":");
        try json.writeStr(c, a, out);
    }
    const p = &r.p;
    for ([_]P{ .id, .gm, .gds }) |k| try field(a, out, @tagName(k), p.get(k));
    try field(a, out, "gm_id", p.gmId());
    for ([_]P{ .vgs, .vds, .vdsat }) |k| try field(a, out, @tagName(k), p.get(k));
    try field(a, out, "margin", p.margin());
    try out.appendSlice(a, ",\"region\":");
    if (p.region()) |g| try json.writeStr(@tagName(g), a, out) else try out.appendSlice(a, "null");
    for ([_]P{ .vth, .vbs, .cgg }) |k| try field(a, out, @tagName(k), p.get(k));
    for (r.raw.extra.items) |e| try field(a, out, e[0], e[1]);
    if (intents) |x| if (try x.find(r.raw.path)) |i| {
        try out.appendSlice(a, ",\"intent\":{\"w\":");
        try json.writeStr(i.w, a, out);
        if (i.gm_id) |v| try field(a, out, "gm_id", v);
        if (i.id) |v| try field(a, out, "id", v);
        try out.append(a, '}');
    };
    try out.append(a, '}');
}

/// `,"key":value`, to six digits; null for none.
fn field(a: Allocator, out: *Out, key: []const u8, x: ?f64) Allocator.Error!void {
    try out.append(a, ',');
    try json.writeStr(key, a, out);
    try out.append(a, ':');
    try waves.num(a, out, if (x) |y| waves.short(y, 6) else null);
}

fn eql(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
}

const t = std.testing;

fn has(text: []const u8, part: []const u8) !void {
    try t.expect(std.mem.indexOf(u8, text, part) != null);
}

/// An operating point written by hand: `names` and their values, one point.
fn testPlot(a: Allocator, names: []const []const u8, values: []const f64) !wave.RawPlot {
    assert(names.len == values.len);
    const vars = try a.alloc(wave.Variable, names.len);
    for (vars, names) |*v, n| v.* = .{ .name = n, .kind = .voltage };
    var diag: wave.Diag = .init(a);
    const re = try a.dupe(f64, values);
    return wave.RawPlot.fromColumns(a, "Operating Point", vars, re, try a.alloc(f64, 0), &diag);
}

fn testDevices(a: Allocator, pairs: []const [2][]const u8) !op_save.Devices {
    assert(pairs.len > 0);
    var d: op_save.Devices = .{};
    for (pairs) |x| {
        const at = d.text.items.len;
        try d.text.print(a, "{s}{s}", .{ x[0], x[1] });
        try d.rows.append(a, .{
            .path_at = @intCast(at),
            .path_len = @intCast(x[0].len),
            .name_len = @intCast(x[1].len),
            .kind = .plain,
        });
    }
    return d;
}

/// `reply` over one job's plot.
fn testReply(
    a: Allocator,
    p: wave.RawPlot,
    d: ?*const op_save.Devices,
    log: ?[]const u8,
    ask: Ask,
) !Reply {
    const j = try collect(a, .{ .job = 0 }, &.{p}, d, log);
    return reply(a, &.{j}, ask);
}

test "waves.op rows: missing values null, the smallest margin first, paged, by path" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const names = [_][]const u8{
        "v(out)",             "i(@mm1[id])",          "@mm1[gm]",          "@mm1[gds]",
        "v(@mm1[vgs])",       "v(@mm1[vds])",         "v(@mm1[vbs])",      "v(@mm1[vth])",
        "v(@mm1[vdsat])",     "v(@mm1[von])",         "i(@m.xx2.mm2[id])", "@m.xx2.mm2[gm]",
        "v(@m.xx2.mm2[vds])", "v(@m.xx2.mm2[vdsat])", "@rx1[i]",           "@m.xx5.m0[gm]",
        "@m.xx5.m1[gm]",
    };
    const values = [_]f64{
        0.9, 1e-5, 1e-4, 1e-6, 0.9, 1.8, 0, 0, 0.4, 0.5, 2e-5, 1e-4, 0.1, 0.3, 0.25, 0, 0,
    };
    const p = try testPlot(a, &names, &values);
    const d = try testDevices(a, &.{
        .{ "M1", "mm1" },      .{ "X2/M2", "m.xx2.mm2" },
        .{ "X5", "m.xx5.m0" }, .{ "X5", "m.xx5.m1" },
    });
    const log = "Warning: unrecognized variable - @mm1[vbs]\n" ++
        "Warning: unrecognized variable - @m.xx5.m0[gm]\n";
    const all = (try testReply(a, p, &d, log, .{})).done;
    const rows = all[0..std.mem.indexOf(u8, all, ",\"next\":").?];
    try t.expectEqualStrings("{\"plot\":\"Operating Point\",\"nodes\":{\"v(out)\":0.9}," ++
        "\"units\":{\"id\":\"A\",\"gm\":\"S\",\"gds\":\"S\",\"gm_id\":\"1/V\",\"cgg\":\"F\"," ++
        "\"others\":\"V\"},\"total\":2,\"devices\":[{\"inst\":\"X2/M2\"," ++
        "\"id\":2e-5,\"gm\":0.0001,\"gds\":null," ++
        "\"gm_id\":5,\"vgs\":null,\"vds\":0.1,\"vdsat\":0.3,\"margin\":-0.2," ++
        "\"region\":\"triode\",\"vth\":null,\"vbs\":null,\"cgg\":null}," ++
        "{\"inst\":\"M1\",\"id\":1e-5,\"gm\":0.0001,\"gds\":1e-6,\"gm_id\":10," ++
        "\"vgs\":0.9,\"vds\":1.8,\"vdsat\":0.4,\"margin\":1.4,\"region\":\"sat\",\"vth\":0.5," ++
        "\"vbs\":null,\"cgg\":null}],\"other\":[{\"name\":\"rx1\",\"i\":0.25}]," ++
        "\"missing\":[\"X5\"]", rows);
    // A path, its last part, or a dotted path; then a page of one.
    for ([_][]const u8{ "X2/M2", "m2", "/x2.M2" }) |w| {
        const one = (try testReply(a, p, &d, log, .{ .wanted = &.{w} })).done;
        try has(one, "\"total\":1,\"devices\":[{\"inst\":\"X2/M2\"");
    }
    const page = (try testReply(a, p, &d, log, .{ .limit = 1 })).done;
    try has(page, "\"more\":\"1 more devices: offset 1\"");
    const none = (try testReply(a, p, &d, log, .{ .wanted = &.{"M3"} })).err;
    try has(none, "no device `M3`");
    // Without the design the raw names stand in; without a log no 0 is a value.
    const raw = (try testReply(a, p, null, null, .{ .wanted = &.{"mm1"} })).done;
    try has(raw, "{\"inst\":\"mm1\",\"id\":1e-5");
    const near = try testPlot(a, &.{ "@mm1[gm]", "v(@mm1[vbs])" }, &.{ 1e-4, 0 });
    const gone = (try testReply(a, near, &d, null, .{})).done;
    try has(gone, "\"vbs\":null");
    const known = (try testReply(a, near, &d, "", .{})).done;
    try has(known, "\"vbs\":0,");
}

test "a PSP device's names are read as BSIM's, its source-bulk voltage turned" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const n = "n.xm1.nsg13_lv_nmos";
    const p = try testPlot(a, &.{
        "i(@" ++ n ++ "[ids])", "@" ++ n ++ "[gm]",      "v(@" ++ n ++ "[vds])",
        "v(@" ++ n ++ "[vsb])", "v(@" ++ n ++ "[vdss])",
    }, &.{ 2e-5, 2e-4, 1.0, 0.25, 0.2 });
    const d = try testDevices(a, &.{.{ "M1", n }});
    const all = (try testReply(a, p, &d, "", .{})).done;
    try has(all, "{\"inst\":\"M1\",\"id\":2e-5,\"gm\":0.0002,");
    try has(all, "\"vdsat\":0.2,\"margin\":0.8,\"region\":\"sat\"");
    try has(all, "\"vbs\":-0.25");
}
