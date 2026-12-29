//! The operating point of a run's job, per MOS device under its schematic path (`X1/M2`): the op
//! plot of its raw file in, each device's values with what follows from them (margin, overdrive,
//! region) out. The agent's `waves.op` and the properties form both show this. The vectors are the
//! raw file's (`@name[param]`, saved by `op_save`); the names come from netlisting the job again
//! (`op_save.Devices`).
//!
//! Missing is null, never a number: ngspice writes a parameter it does not know as 0 and says
//! `unrecognized variable` in its error log, so a 0 counts only when the log does not name it,
//! a threshold of exactly 0 never does, and a device all of whose values are gone is not
//! listed (`missing` names it).
//! Signs: values are as of an NMOS, so a conducting PMOS reads positive. ngspice gives a
//! PMOS's vgs, vds and id so already, and the old models (levels 1 to 6) its vdsat and von
//! negative: a negative vdsat turns vdsat and vth over, and with a negative vgs the id, vgs,
//! vds and vbs too. A PSP model's names are read as BSIM's (`op_save.PSP`).
// tidy: allow-file(allocation-in-loop, missing-reserve) cold, per job, in the caller's arena

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const wave = @import("../../entity/wave/wave.zig");
const op_save = @import("op_save.zig");

/// A current below this is none, and a gate this far below its threshold is off.
const OFF_A = 1e-12;
const OFF_V = 0.3;

/// Why a job that simulated has no point: its bench asked for none.
pub const NONE = "no operating point";

/// The values of one device, in `op_save.PARAMS` order.
pub const Values = [op_save.PARAMS.len]?f64;

/// A value's place in `Values`.
pub const P = enum(u8) { id, gm, gds, vgs, vds, vbs, vth, vdsat, cgg };

comptime {
    for (op_save.PARAMS, @typeInfo(P).@"enum".field_names) |p, f| assert(eql(p, f));
}

/// What a device does at the operating point (`region` has the rule).
pub const Region = enum { sat, triode, weak, cutoff };

/// A device's point: its values (signs as of an NMOS) and what follows from them.
pub const Point = struct {
    v: Values,

    /// Value `k`; null when the simulator has none.
    pub fn get(p: *const Point, k: P) ?f64 {
        return p.v[@backingInt(k)];
    }

    /// `values` with the signs turned (module header).
    pub fn of(values: Values) Point {
        var p: Point = .{ .v = values };
        // BSIM-CMG gives the terminals' own signs, a saturation voltage without one and no `vds`.
        const down = (p.get(.id) orelse 0) < 0 and (p.get(.vth) orelse 0) < 0;
        if (down and p.get(.vds) == null) for ([_]P{ .id, .vth }) |k| {
            p.v[@backingInt(k)] = -p.get(k).?;
        };
        const vdsat = p.get(.vdsat) orelse return p;
        if (vdsat >= 0) return p;
        const all = (p.get(.vgs) orelse 0) < 0;
        for (&p.v, 0..) |*x, i| {
            const k: P = @fromBackingInt(@as(u8, @intCast(i)));
            const turn = switch (k) {
                .vdsat, .vth => true,
                .id, .vgs, .vds, .vbs => all,
                .gm, .gds, .cgg => false,
            };
            if (turn) if (x.*) |y| {
                x.* = -y;
            };
        }
        assert(p.get(.vdsat).? > 0);
        return p;
    }

    /// `|vds| - |vdsat|`: how far from triode.
    pub fn margin(p: *const Point) ?f64 {
        const vds = p.get(.vds) orelse return null;
        return @abs(vds) - @abs(p.get(.vdsat) orelse return null);
    }

    /// `vgs - vth`.
    pub fn vov(p: *const Point) ?f64 {
        return (p.get(.vgs) orelse return null) - (p.get(.vth) orelse return null);
    }

    /// gm / |id|.
    pub fn gmId(p: *const Point) ?f64 {
        return ratio(p.get(.gm), p.get(.id));
    }

    /// cutoff: |id| < 1 pA or vgs < vth - 0.3 V; else triode: |vds| < |vdsat|; else weak:
    /// vgs < vth; else sat. Null without vds and vdsat.
    pub fn region(p: *const Point) ?Region {
        const m = p.margin() orelse return null;
        if (p.get(.id)) |id| if (@abs(id) < OFF_A) return .cutoff;
        const ov = p.vov();
        if (ov) |x| if (x < -OFF_V) return .cutoff;
        if (m < 0) return .triode;
        if (ov) |x| if (x < 0) return .weak;
        return .sat;
    }
};

fn ratio(x: ?f64, y: ?f64) ?f64 {
    const d = @abs(y orelse return null);
    if (d == 0) return null;
    return (x orelse return null) / d;
}

/// A node of an operating point and its voltage, or a source and its current (`i(vdd)`).
pub const Node = struct { name: []const u8, v: f64 };

/// One job's operating point, its texts apart from the raw file it was read from.
pub const Job = struct {
    job: u32,
    corner: ?[]const u8 = null,
    /// The plot's name; "" when the job has no operating point.
    plot: []const u8 = "",
    nodes: []const Node = &.{},
    rows: []const Row = &.{},
    /// Devices that are no MOS.
    other: []const Raw = &.{},
    /// Paths of the MOS devices the raw file has nothing of.
    missing: []const []const u8 = &.{},
    /// The run saved only its first devices; whether the design named them.
    cut: bool = false,
    named: bool = false,
    /// Why the job has no operating point; "" when it has one.
    why: []const u8 = "",
};

/// The operating point in `plots` for job `of`: `devices` are the job's by path (null when the
/// design does not netlist now), `log` the simulator's error log (the parameters it did not
/// know; null when it is not there, and then no 0 is trusted). Everything kept is in `a`.
pub fn collect(
    a: Allocator,
    of: Job,
    plots: []const wave.RawPlot,
    devices: ?*const op_save.Devices,
    log: ?[]const u8,
) Allocator.Error!Job {
    var j = of;
    const p = wave.calc.opDataset(plots) orelse {
        j.why = NONE;
        return j;
    };
    const raws = try rawDevices(a, p, log);
    var missing: std.ArrayList([]const u8) = .empty;
    if (devices) |d| try name(a, raws, d, &missing);
    var rows: std.ArrayList(Row) = .empty;
    var other: std.ArrayList(Raw) = .empty;
    for (raws) |r| {
        if (!r.live() and r.extra.items.len == 0) continue; // a name the simulator has not
        if (r.path.len > 0 or r.v[@backingInt(P.gm)] != null) {
            var v = r.v;
            const vth = &v[@backingInt(P.vth)];
            if (vth.* == null) vth.* = r.von;
            try rows.append(a, .{ .raw = r, .p = .of(v), .corner = j.corner, .job = j.job });
        } else try other.append(a, r);
    }
    j.why = "";
    j.plot = try a.dupe(u8, p.name);
    j.nodes = try nodesOf(a, p);
    j.rows, j.other, j.missing = .{ rows.items, other.items, missing.items };
    j.named = devices != null;
    j.cut = if (devices) |d| d.cut else false;
    return j;
}

fn nodesOf(a: Allocator, p: *const wave.RawPlot) Allocator.Error![]const Node {
    var out: std.ArrayList(Node) = .empty;
    for (p.vars, 0..) |v, k| {
        if (v.kind != .voltage and v.kind != .current) continue;
        if (deviceParam(v.name) != null) continue;
        if (std.mem.indexOfScalar(u8, v.name, '#') != null) continue; // a device's inner node
        try out.append(a, .{ .name = try a.dupe(u8, v.name), .v = p.col(k)[0] });
    }
    return out.items;
}

/// One raw device: its name in the raw file and its values.
pub const Raw = struct {
    name: []const u8,
    v: Values = @splat(null),
    von: ?f64 = null,
    /// Parameters that are none of the table's: `(name, value)`.
    extra: std.ArrayList(struct { []const u8, f64 }) = .empty,
    /// Its schematic path; "" when the design has none for it.
    path: []const u8 = "",

    /// Whether the simulator reported anything.
    fn live(r: *const Raw) bool {
        for (r.v) |x| if (x) |y| if (y != 0) return true;
        return if (r.von) |y| y != 0 else false;
    }
};

/// A device row, and its order: the smallest margin first, the unknown ones last, then by name.
pub const Row = struct {
    raw: Raw,
    p: Point,
    corner: ?[]const u8 = null,
    job: u32 = 0,

    /// The device's path, else the simulator's name.
    pub fn inst(r: *const Row) []const u8 {
        return if (r.raw.path.len > 0) r.raw.path else r.raw.name;
    }

    /// The order (`Row`).
    pub fn less(_: void, x: *const Row, y: *const Row) bool {
        const mx = x.p.margin() orelse std.math.inf(f64);
        const my = y.p.margin() orelse std.math.inf(f64);
        if (mx != my) return mx < my;
        const o = std.mem.order(u8, x.inst(), y.inst());
        return if (o == .eq) x.job < y.job else o == .lt;
    }
};

/// The devices of op plot `p` in file order, their values with the unknown ones null.
fn rawDevices(a: Allocator, p: *const wave.RawPlot, log: ?[]const u8) Allocator.Error![]Raw {
    assert(p.vars.len > 0);
    const unknown = try unknowns(a, log orelse "");
    var out: std.ArrayList(Raw) = .empty;
    var at: std.StringHashMapUnmanaged(u32) = .empty;
    try at.ensureTotalCapacity(a, @intCast(p.vars.len));
    for (p.vars, 0..) |v, k| {
        const vec = try std.ascii.allocLowerString(a, v.name);
        const d = deviceParam(vec) orelse continue;
        const slot = at.getOrPutAssumeCapacity(d.inst);
        if (!slot.found_existing) {
            slot.value_ptr.* = @intCast(out.items.len);
            try out.append(a, .{ .name = d.inst });
        }
        const r = &out.items[slot.value_ptr.*];
        const x = p.col(k)[0];
        // A threshold is never exactly 0: the simulator has none by that name.
        const threshold = eql(d.param, "vth") or eql(d.param, op_save.VON);
        if (x == 0 and (log == null or threshold or unknown.contains(d.vector))) continue;
        if (eql(d.param, op_save.VON)) {
            r.von = x;
        } else if (slotOf(d.param)) |i| {
            r.v[i] = if (eql(d.param, "vsb")) -x else x;
        } else try r.extra.append(a, .{ d.param, x });
    }
    return out.items;
}

/// Where parameter `param` goes in `Values`, under either naming of `op_save`.
fn slotOf(param: []const u8) ?usize {
    if (eql(param, op_save.VDSSAT)) return @backingInt(P.vdsat);
    for (op_save.PARAMS, op_save.PSP, 0..) |x, y, i| {
        if (eql(param, x) or eql(param, y)) return i;
    }
    return null;
}

/// The vectors (`@dev[param]`, lowercase) the simulator's log says it does not know.
fn unknowns(a: Allocator, log: []const u8) Allocator.Error!std.StringHashMapUnmanaged(void) {
    var out: std.StringHashMapUnmanaged(void) = .empty;
    var lines = std.mem.splitScalar(u8, log, '\n');
    while (lines.next()) |l| {
        const at = std.mem.indexOf(u8, l, op_save.UNKNOWN) orelse continue;
        const vec = std.mem.trim(u8, l[at + op_save.UNKNOWN.len ..], " \t\r");
        try out.put(a, try std.ascii.allocLowerString(a, vec), {});
    }
    return out;
}

/// Gives each raw device its path, and collects the devices the raw file has nothing of
/// (the rows of one path, guesses at one device, stand together).
fn name(
    a: Allocator,
    raws: []Raw,
    d: *const op_save.Devices,
    missing: *std.ArrayList([]const u8),
) Allocator.Error!void {
    var at: std.StringHashMapUnmanaged(u32) = .empty;
    try at.ensureTotalCapacity(a, @intCast(raws.len));
    for (raws, 0..) |*r, i| at.putAssumeCapacity(r.name, @intCast(i));
    const n = d.rows.items.len;
    var i: usize = 0;
    while (i < n) {
        const path = try a.dupe(u8, d.path(i)); // `d` is the caller's for one job only
        var live = false;
        const first = i;
        while (i < n and eql(d.path(i), path)) : (i += 1) {
            const r = &raws[at.get(d.name(i)) orelse continue];
            r.path = path;
            live = live or r.live();
        }
        assert(i > first);
        if (!live) try missing.append(a, path);
    }
}

/// A device parameter vector `@m1[gm]` (or `i(@m1[id])`): it, its instance and parameter.
fn deviceParam(
    vec: []const u8,
) ?struct { vector: []const u8, inst: []const u8, param: []const u8 } {
    const at = std.mem.indexOfScalar(u8, vec, '@') orelse return null;
    const rb = std.mem.lastIndexOfScalar(u8, vec, ']') orelse return null;
    // The last bracket is the parameter's: an array element's name (`m1[3]`) has its own.
    const open = std.mem.lastIndexOfScalar(u8, vec[0..rb], '[') orelse return null;
    if (open <= at + 1 or rb <= open + 1) return null;
    return .{
        .vector = vec[at .. rb + 1],
        .inst = vec[at + 1 .. open],
        .param = vec[open + 1 .. rb],
    };
}

/// Whether the device at `path` (simulator name `sim`) is one of `wanted`: the whole path or
/// its last part, any case, `.` as good as `/`, or the simulator's name.
pub fn wantsDevice(wanted: []const []const u8, path: []const u8, sim: []const u8) bool {
    if (wanted.len == 0) return true;
    const last = if (std.mem.lastIndexOfAny(u8, path, "/.")) |i| path[i + 1 ..] else path;
    for (wanted) |raw| {
        const w = std.mem.trimStart(u8, raw, "/");
        if (std.ascii.eqlIgnoreCase(w, last) or std.ascii.eqlIgnoreCase(w, sim)) return true;
        if (w.len != path.len) continue;
        for (w, path) |x, y| {
            const c = if (x == '.') '/' else std.ascii.toLower(x);
            if (c != (if (y == '.') '/' else std.ascii.toLower(y))) break;
        } else return true;
    }
    return false;
}

fn eql(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
}

const t = std.testing;

test "a PMOS reads as an NMOS, whichever signs the simulator gives" {
    const want = [_]?f64{ 1e-5, 1e-4, 1e-6, 0.9, 1.5, -0.1, 0.5, 0.3, 1e-15 };
    const given = [_]Values{
        want, // BSIM in ngspice
        .{ 1e-5, 1e-4, 1e-6, 0.9, 1.5, -0.1, -0.5, -0.3, 1e-15 }, // levels 1 to 6 in ngspice
        .{ -1e-5, 1e-4, 1e-6, -0.9, -1.5, 0.1, -0.5, -0.3, 1e-15 }, // the terminals' own signs
    };
    for (given) |g| {
        const p: Point = .of(g);
        for (want, p.v) |x, y| try t.expectEqual(x, y);
        try t.expectEqual(Region.sat, p.region().?);
        try t.expectApproxEqAbs(1.2, p.margin().?, 1e-12);
    }
    const of = struct {
        fn region(id: ?f64, vgs: ?f64, vds: ?f64, vth: ?f64, vdsat: ?f64) ?Region {
            const p: Point = .of(.{ id, 1e-5, 1e-7, vgs, vds, 0, vth, vdsat, null });
            return p.region();
        }
    }.region;
    try t.expectEqual(Region.triode, of(1e-5, 0.9, 0.1, 0.4, 0.3).?);
    try t.expectEqual(Region.weak, of(1e-8, 0.35, 0.5, 0.4, 0.05).?);
    try t.expectEqual(Region.cutoff, of(1e-13, 0.35, 0.5, 0.4, 0.05).?);
    try t.expectEqual(Region.cutoff, of(1e-11, 0.05, 0.5, 0.4, 0.05).?);
    try t.expectEqual(Region.sat, of(null, null, 0.5, null, 0.2).?);
    try t.expectEqual(null, of(1e-5, 0.9, 0.5, 0.4, null));
}
