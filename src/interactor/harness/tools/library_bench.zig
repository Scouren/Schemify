//! The bench half of `topology.stage` (harness plan T14): a bench entry of the library on a cell
//! of the project. Which port plays which role is said by the call or by the port's name; a port
//! or a role nobody names is asked for, never guessed. One edit of one new document: variables,
//! outputs, the specs the person asked for, the cell with a label on each pin, and the code.
// tidy: allow-file(allocation-in-loop, missing-reserve) cold, per call, in the call's arena

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const draw = @import("../../netlist/draw/draw.zig");
const platform = @import("../../platform/platform.zig");
const toolcenter = @import("../../../entity/toolcenter/toolcenter.zig");
const call_mod = @import("call.zig");
const cell_mod = @import("cell.zig");
const lib = @import("library.zig");
const nl = @import("netlist.zig");
const reply = @import("reply.zig");
const Harness = call_mod.Harness;
const Reply = call_mod.Reply;
const Args = toolcenter.Args;
const Out = std.ArrayList(u8);
const Pair = draw.lines.Pair;

/// `topology.stage` of a bench entry.
pub fn stage(
    h: *Harness,
    a: Allocator,
    args: Args,
    e: *const lib.Entry,
    cell: []const u8,
    vars: *std.ArrayList(Pair),
) Allocator.Error!Reply {
    assert(e.kind == .bench);
    const set = try nl.strs(a, args, "set");
    if (try lib.assign(a, vars, set)) |why| return lib.fail(a, "{s}", .{why});
    const stem = cell[0 .. cell.len - ".shcomp".len];
    const bench = try std.fmt.allocPrint(a, "{s}_{s}.shbench", .{ stem, e.name });
    const there = "{s} exists: it is never overwritten";
    if (try lib.exists(h, a, bench)) return lib.fail(a, there, .{bench});
    const ports = switch (try portsOf(h, a, cell)) {
        .ok => |p| p,
        .err => |why| return .{ .err = why },
    };
    const pins = switch (try rolePins(a, e, ports, try nl.strs(a, args, "pins"))) {
        .ok => |p| p,
        .err => |why| return lib.fail(a, "{s}", .{why}),
    };
    const ops = switch (try benchOps(a, e, vars.items, try nl.strs(a, args, "specs"), .{
        .stem = std.fs.path.stem(cell),
        .pins = pins,
    })) {
        .ok => |x| x,
        .err => |why| return lib.fail(a, "{s}", .{why}),
    };
    const label = try std.fmt.allocPrint(a, "{s} from the library (agent)", .{e.name});
    const door = h.ports.stage.?;
    if (try door.run(door.ctx, bench, ops, label)) |why| return lib.fail(a, "{s}", .{why});
    var o = try reply.Obj.begin(a);
    try o.raw("staged", try lib.strings(a, &.{bench}));
    try lib.about(a, &o, e, vars.items);
    try o.str("next", "add the kit's models (edit.stage: a corner with its lib lines, or a code " ++
        "line), then sim.run. Outputs without a spec show in gate.check's coverage; the bench " ++
        "and its specs are frozen at G0");
    return .{ .done = try o.end() };
}

const Port = struct { name: []const u8, x: i32, y: i32 };

/// The ports of cell `rel` as staged.
fn portsOf(h: *Harness, a: Allocator, rel: []const u8) Allocator.Error!platform.Res([]const Port) {
    assert(rel.len > 0);
    var l = switch (try cell_mod.load(h, a, rel)) {
        .ok => |l| l,
        .err => |why| return .{ .err = why },
    };
    defer l.deinit(h.gpa);
    const d = l.top();
    var out: std.ArrayList(Port) = .empty;
    for (0..d.tableLen(.pins)) |r| {
        const f = (try d.record(a, .at(.pins, @intCast(r)))).fields;
        if (f.len < 4 or std.mem.indexOfScalar(u8, f[0], '[') != null) {
            const pin = if (f.len > 0) f[0] else "?";
            return .{ .err = try lib.no(a, "{s}: pin {s} is not a plain one", .{ rel, pin }) };
        }
        const name = try a.dupe(u8, f[0]);
        const x = std.fmt.parseInt(i32, f[2], 10) catch null;
        const y = std.fmt.parseInt(i32, f[3], 10) catch null;
        const off = "{s}: pin {s} is not on the grid";
        if (x == null or y == null) return .{ .err = try lib.no(a, off, .{ rel, name }) };
        try out.append(a, .{ .name = name, .x = x.?, .y = y.? });
    }
    return .{ .ok = out.items };
}

/// It is on the net that was given).
const Pin = struct {
    port: []const u8,
    x: i32,
    y: i32,
    role: []const u8 = "",
    net: []const u8 = "",
};
/// Between two instances of a bench.
const INST_STEP: i32 = 600;

/// Which role each port of the cell plays: as `given` says (`role=port`, or `port=net` for one the
/// bench has no role for), else by its name; a supply named as one is. Every port and every role is
/// taken, or why not.
fn rolePins(
    a: Allocator,
    e: *const lib.Entry,
    ports: []const Port,
    given: []const []const u8,
) Allocator.Error!platform.Res([]const Pin) {
    assert(e.first("roles").len > 0);
    const out = try a.alloc(Pin, ports.len);
    for (out, ports) |*o, p| o.* = .{ .port = p.name, .x = p.x, .y = p.y };
    for (given) |g| {
        const eq = std.mem.indexOfScalar(u8, g, '=') orelse
            return .{ .err = try lib.no(a, "pins `{s}`: write role=port or port=net", .{g}) };
        const is, const of = .{ g[0..eq], g[eq + 1 ..] };
        if (isRole(e, is)) {
            const pin = pinOf(out, of) orelse
                return .{ .err = try lib.no(a, "the cell has no port `{s}`", .{of}) };
            pin.role = is;
        } else if (pinOf(out, is)) |pin| {
            pin.net = of;
        } else {
            return .{ .err = try lib.no(a, "pins `{s}`: {s} is no role and no port", .{ g, is }) };
        }
    }
    for (out) |*o| if (o.role.len == 0 and o.net.len == 0) {
        o.role = guess(e, o.port) orelse "";
    };
    var missing: Out = .empty;
    for (out) |o| if (o.role.len == 0 and o.net.len == 0) try missing.print(a, " {s}", .{o.port});
    const ask = "what are the ports{s}? Give pins: role=port (roles: {s} vss) or port=net";
    if (missing.items.len > 0) {
        return .{ .err = try lib.no(a, ask, .{ missing.items, e.first("roles") }) };
    }
    var roles = std.mem.tokenizeScalar(u8, e.first("roles"), ' ');
    while (roles.next()) |r| {
        if (std.mem.eql(u8, r, "ib")) continue; // a cell that biases itself has none
        for (out) |o| {
            if (std.mem.eql(u8, o.role, r)) break;
        } else {
            const why = try lib.no(a, "no port plays `{s}`: give pins {s}=<port>", .{ r, r });
            return .{ .err = why };
        }
    }
    return .{ .ok = out };
}

fn pinOf(pins: []Pin, port: []const u8) ?*Pin {
    for (pins) |*p| if (std.ascii.eqlIgnoreCase(p.port, port)) return p;
    return null;
}

fn isRole(e: *const lib.Entry, name: []const u8) bool {
    if (std.mem.eql(u8, name, "vss")) return true;
    var it = std.mem.tokenizeScalar(u8, e.first("roles"), ' ');
    while (it.next()) |r| if (std.mem.eql(u8, r, name)) return true;
    return false;
}

/// The role a port's name says, when the bench has it.
fn guess(e: *const lib.Entry, port: []const u8) ?[]const u8 {
    const names = [_]struct { []const u8, []const []const u8 }{
        .{ "inp", &.{ "inp", "vinp", "ip", "vip", "in+" } },
        .{ "inn", &.{ "inn", "vinn", "vin-", "vim", "inm" } },
        .{ "out", &.{ "out", "vout", "outp", "vo" } },
        .{ "vdd", &.{ "vdd", "avdd", "vcc" } },
        .{ "vss", &.{ "vss", "avss", "gnd", "0" } },
        .{ "ib", &.{ "ib", "ibias", "iref", "vb" } },
    };
    for (names) |n| for (n[1]) |x| {
        if (std.ascii.eqlIgnoreCase(x, port) and isRole(e, n[0])) return n[0];
    };
    return null;
}

/// Bench instance `i` (`name role=net ...`) of cell `stem` beside the bench, at `x`, and a label
/// on each of its pins.
fn instOps(
    a: Allocator,
    ops: *Out,
    i: []const u8,
    stem: []const u8,
    pins: []const Pin,
    x: i32,
) Allocator.Error!void {
    assert(i.len > 0);
    const p = lib.split(i);
    try ops.print(a, "insert inst - ./{s}\n  at {d} 0 R0\n  name {s}\n", .{ stem, x, p[0] });
    for (pins) |pin| {
        var nets = std.mem.tokenizeScalar(u8, p[1], ' ');
        const net = while (nets.next()) |n| {
            const eq = std.mem.indexOfScalar(u8, n, '=').?;
            if (std.mem.eql(u8, n[0..eq], pin.role)) break n[eq + 1 ..];
        } else pin.net;
        try ops.print(a, "insert label - {d} {d} R0 ", .{ pin.x + x, pin.y });
        try lib.quoted(a, ops, net);
        try ops.append(a, '\n');
    }
}

fn isBound(w: []const u8) bool {
    return std.mem.eql(u8, w, "min") or std.mem.eql(u8, w, "max");
}

/// The records of bench `e`: its variables, outputs, the specs asked for and its code.
fn benchOps(
    a: Allocator,
    e: *const lib.Entry,
    vars: []const Pair,
    specs: []const []const u8,
    under: struct { stem: []const u8, pins: []const Pin },
) Allocator.Error!platform.Res([]const u8) {
    assert(e.first("inst").len > 0);
    var ops: Out = .empty;
    var insts = e.all("inst");
    var x: i32 = 0;
    while (insts.next()) |i| : (x += INST_STEP) try instOps(a, &ops, i, under.stem, under.pins, x);
    try lib.insertVars(a, &ops, "var", vars);
    var outs = e.all("output");
    while (outs.next()) |o| {
        const name = lib.split(o);
        const unit = lib.split(name[1]);
        try ops.print(a, "insert output {s} ", .{name[0]});
        try lib.quoted(a, &ops, unit[1]);
        try ops.appendSlice(a, "\n  unit ");
        try lib.quoted(a, &ops, unit[0]);
        try ops.append(a, '\n');
    }
    for (specs) |s| {
        var w = std.mem.tokenizeScalar(u8, s, ' ');
        const name = w.next() orelse "";
        const bound, const value = .{ w.next() orelse "", w.next() orelse "" };
        const form = "specs `{s}`: write <output> min|max <value> [min|max <value>]";
        if (!isBound(bound) or value.len == 0) return .{ .err = try lib.no(a, form, .{s}) };
        outs = e.all("output");
        while (outs.next()) |o| {
            if (std.mem.eql(u8, lib.split(o)[0], name)) break;
        } else return .{ .err = try lib.no(a, "specs `{s}`: no output `{s}`", .{ s, name }) };
        try ops.print(a, "insert spec {s}\n  {s} {s}\n", .{ name, bound, value });
        if (w.next()) |b2| {
            const v2 = w.next() orelse "";
            const twice = std.mem.eql(u8, b2, bound);
            if (!isBound(b2) or v2.len == 0 or twice) return .{ .err = try lib.no(a, form, .{s}) };
            try ops.print(a, "  {s} {s}\n", .{ b2, v2 });
        }
    }
    try ops.appendSlice(a, "insert code bench spice\n");
    var plots = e.all("plot");
    while (plots.next()) |p| try ops.print(a, "  | *@ plot {s}\n", .{p});
    var code = e.all("code");
    while (code.next()) |l| try ops.print(a, "  | {s}\n", .{l});
    return .{ .ok = ops.items };
}
