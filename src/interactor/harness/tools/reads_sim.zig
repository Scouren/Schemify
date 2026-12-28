//! `sim.active`, `sim.list` and `python.env`: what Simulate would start now, the simulators this
//! machine has, the interpreter a deck step runs. Over the same pieces the CLI's `run` picks with:
//! the project's tech map pin and the user's `schemify.opt.simulator` (`spines.sim`), the built-in
//! rows (`run.tools.builtins`) and the run the app set up (`Ports.sim`).
//!
//! No simulator is started; the one process spawned is `python3` asked for its version.
//! The installed wrappers arrive as `Ports.sims` (the app reads them, as Simulate does).
// tidy: allow-file(missing-reserve) cold, arena-backed, one call's rows

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const json = @import("../../../entity/json/json.zig");
const config = @import("../../../entity/config/config.zig");
const elab = @import("../../../entity/elab/elab.zig");
const spines = @import("../../spines/spines.zig");
const platform = @import("../../platform/platform.zig");
const run_mod = @import("../../run/run.zig");
const editor = @import("../../commands/editor.zig");
const call_mod = @import("call.zig");
const reply = @import("reply.zig");
const design = @import("design.zig");
const Harness = call_mod.Harness;
const Reply = call_mod.Reply;
const SimDesc = run_mod.SimDesc;
const Out = std.ArrayList(u8);

/// Whether program `prog` runs here: a path is an executable file, a bare name is on `path`.
pub fn found(io: Io, prog: []const u8, path: ?[]const u8) bool {
    assert(prog.len > 0);
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const at = platform.process.onPath(io, &buf, prog, path);
    if (at.len != prog.len) return true;
    if (std.mem.indexOfScalar(u8, prog, '/') == null) return false;
    Io.Dir.cwd().access(io, prog, .{ .execute = true }) catch return false;
    return true;
}

/// What the simulator choice reads of the user config and this machine (the CLI's `simUser`).
pub fn simUser(h: *const Harness) spines.sim.User {
    var u: spines.sim.User = .{};
    const ctx = h.ports.ctx orelse return u;
    const path_var = ctx.environ.get("PATH");
    const table: ?*const config.table.Table = if (h.ports.config) |c| &c.table else null;
    if (table) |t| u.simulator = t.opts.chosenSimulator();
    for (config.table.SimKind.SIMULATORS) |k| {
        // Every simulator word is a dialect word; a miss is skipped, never a failure.
        const d = elab.Dialect.parse(k.word()) catch continue;
        const row = if (table) |t| t.sim(k) else null;
        const prog = if (row) |s| s.path else config.programs.program(k).binary;
        if (found(ctx.io, prog, path_var)) u.installed.insert(d);
        if (table) |t| for (t.hosts.items) |x| if (x.kind == k) u.hosted.insert(d);
    }
    return u;
}

/// The user's `schemify.sim` row for simulator `name`: a `SimKind` word's, else the named row
/// of a catalogue simulator (`vacask`, a user grammar), if any.
fn userRow(h: *const Harness, name: []const u8) ?*const config.table.Sim {
    const t: *const config.table.Table = if (h.ports.config) |c| &c.table else return null;
    for (config.table.SimKind.SIMULATORS) |k| {
        if (std.mem.eql(u8, k.word(), name)) return t.sim(k);
    }
    if (t.namedSim(name)) |n| return &n.sim;
    return null;
}

/// The program `d` starts: the run's command override, else the user's row, else its own.
fn programOf(h: *const Harness, d: *const SimDesc) []const u8 {
    if (h.ports.sim) |s| if (s.desc == d) if (s.command.path) |p| return p;
    if (userRow(h, d.name)) |r| if (r.path.len > 0) return r.path;
    return d.program;
}

/// Every simulator a run can use: Schemify's rows, the user's grammars (`named_sims`) and the
/// installed wrappers (`Ports.sims`).
fn catalogueOf(
    h: *const Harness,
    a: Allocator,
    usable: bool,
) Allocator.Error!run_mod.catalogue.Catalogue {
    const table: ?*const config.table.Table = if (h.ports.config) |c| &c.table else null;
    const named = if (table) |t| t.named_sims.items else &.{};
    const defined = try run_mod.catalogue.definedOf(a, named);
    const wrapped: run_mod.wrappers.Found = .{
        .descs = h.ports.sims,
        .python_path = &.{},
        .refused = &.{},
    };
    const here = if (usable) try editor.sim_pick.usable(h.ports.ctx.?, a, table) else null;
    return run_mod.catalogue.build(a, defined, wrapped, here);
}

/// `sim.active`: the simulator `sim.run` starts, the editor's dialect and what it loads.
pub fn active(h: *Harness, a: Allocator) Allocator.Error!Reply {
    assert(h.ports.root.len > 0);
    var p = switch (try design.loadProject(h, a, "sim.active")) {
        .ok => |l| l,
        .err => |e| return .{ .err = e },
    };
    defer design.dropProject(h, &p);
    const user = simUser(h);
    var named: ?*const SimDesc = null;
    var dialect: []const u8 = "";
    // A chosen simulator that is no dialect word (`vacask`, a user grammar) is a catalogue
    // entry: simDialect would fall back to espice for it.
    if (user.simulator) |w| if (std.meta.isError(elab.Dialect.parse(w))) {
        const cat = try catalogueOf(h, a, false);
        switch (try run_mod.catalogue.resolve(a, cat, w)) {
            .ok => |e| named = e.desc,
            .err => |why| return .{ .err = try std.fmt.allocPrint(a, "sim.active: {s}", .{why}) },
        }
        dialect = run_mod.prepare.emitDialect(named.?).asStr();
    };
    if (named == null) {
        const chosen = switch (try spines.sim.simDialect(a, null, &p.project, user)) {
            .ok => |d| d,
            .err => |e| return .{ .err = try std.fmt.allocPrint(a, "sim.active: {s}", .{e}) },
        };
        const run = switch (try spines.sim.runDialect(a, chosen, &p.project, user)) {
            .ok => |d| d,
            .err => |e| return .{ .err = try std.fmt.allocPrint(a, "sim.active: {s}", .{e}) },
        };
        named = run_mod.tools.builtin(run.asStr());
        dialect = chosen.asStr();
    }
    const desc: ?*const SimDesc = if (h.ports.sim) |s| s.desc else named;
    const name = if (desc) |d| d.name else "";
    const io = h.ports.ctx.?.io;
    const path_var = h.ports.ctx.?.environ.get("PATH");
    const there = if (desc) |d| found(io, programOf(h, d), path_var) else false;
    const va = if (desc) |d| switch (d.veriloga) {
        .none => false,
        .hdl => there,
        .osdi => there and found(io, "openvaf", path_var),
    } else false;
    const v = if (desc) |d| switch (d.verilog) {
        .none => false,
        .native => there,
        .d_cosim => there and found(io, "iverilog", path_var),
    } else false;
    var out: Out = .empty;
    try out.appendSlice(a, "{\"simulator\":");
    try json.writeStr(name, a, &out);
    try reply.field(a, &out, "dialect", dialect);
    try reply.flag(a, &out, "veriloga", va);
    try reply.flag(a, &out, "verilog", v);
    try out.append(a, '}');
    return .{ .done = out.items };
}

/// One simulator row of `sim.list`; a row not installed names the command that installs it.
/// `state`: where it is, as the Simulators tab says it ("" no window).
fn simRow(
    h: *const Harness,
    a: Allocator,
    out: *Out,
    e: run_mod.catalogue.Entry,
    state: []const u8,
) !void {
    const d = e.desc;
    assert(d.name.len > 0);
    const kind = switch (e.origin) {
        .builtin => "builtin",
        .user => "grammar",
        .package => "wrapper",
    };
    const ctx = h.ports.ctx.?;
    const prog = programOf(h, d);
    const there = found(ctx.io, prog, ctx.environ.get("PATH"));
    try out.appendSlice(a, "{\"name\":");
    try json.writeStr(d.name, a, out);
    try reply.field(a, out, "kind", kind);
    try reply.field(a, out, "program", prog);
    try reply.flag(a, out, "found", there);
    try reply.field(a, out, "veriloga", @tagName(d.veriloga));
    try reply.field(a, out, "verilog", @tagName(d.verilog));
    try out.appendSlice(a, ",\"runs\":");
    var hosts: std.ArrayList([]const u8) = .empty;
    if (h.ports.config) |c| for (c.table.hosts.items) |x| {
        if (std.mem.eql(u8, x.kind.word(), d.name)) try hosts.append(a, x.host);
    };
    if (h.ports.config) |c| if (c.table.namedSim(d.name)) |n| {
        if (n.host.len > 0) try hosts.append(a, n.host);
    };
    if (hosts.items.len == 0) {
        try out.appendSlice(a, "\"here\"");
    } else try reply.writeStrs(a, out, hosts.items);
    if (state.len > 0) try reply.field(a, out, "state", state);
    if (!e.installed) {
        try reply.field(a, out, "install", try std.fmt.allocPrint(a, "sim.install {s}", .{d.name}));
    }
    try out.append(a, '}');
}

/// `sim.list`: every simulator a run can use (the built-ins installed or linked here, the
/// user's grammars, the installed wrappers) and where each runs; with none, ngspice and the
/// command that installs it.
pub fn list(h: *Harness, a: Allocator) Allocator.Error!Reply {
    if (h.ports.ctx == null) return reply.notYet(a, "sim.list");
    const cat = try catalogueOf(h, a, true);
    var out: Out = .empty;
    try out.appendSlice(a, "{\"simulators\":[");
    const choices = if (h.ports.choices) |c| c.* else &.{};
    if (choices.len > 0) return listed(h, a, choices);
    for (cat.entries, 0..) |e, i| {
        if (i > 0) try out.append(a, ',');
        try simRow(h, a, &out, e, "");
    }
    try out.appendSlice(a, "],\"note\":\"no program was started; only simulators installed or " ++
        "linked here are listed; `kind` grammar is a simulator the user defined, wrapper an " ++
        "installed package; a `schemify.sim` row sets `program`\"}");
    return .{ .done = out.items };
}

/// `sim.list` with a window: the rows of its Simulators tab, the ones a run can start first.
fn listed(
    h: *Harness,
    a: Allocator,
    choices: []const @import("../../../entity/store/store.zig").view.Choice,
) Allocator.Error!Reply {
    assert(choices.len > 0);
    const cat = try catalogueOf(h, a, false);
    var out: Out = .empty;
    try out.appendSlice(a, "{\"simulators\":[");
    var n: usize = 0;
    for (choices) |c| if (c.usable) {
        const e = run_mod.catalogue.find(cat, c.name) orelse continue;
        if (n > 0) try out.append(a, ',');
        n += 1;
        try simRow(h, a, &out, e.*, c.state);
    };
    try out.appendSlice(a, "],\"not_ready\":[");
    n = 0;
    for (choices) |c| if (!c.usable) {
        if (n > 0) try out.append(a, ',');
        n += 1;
        try out.appendSlice(a, "{\"name\":");
        try json.writeStr(c.name, a, &out);
        try reply.field(a, &out, "state", c.state);
        try reply.field(a, &out, "needs", c.needs);
        try out.append(a, '}');
    };
    try out.append(a, ']');
    if (h.ports.chosen) |c| {
        try reply.field(a, &out, "simulate_starts", c.runs);
        try reply.field(a, &out, "why", c.why);
    }
    try reply.field(a, &out, "note", "no program was started; `not_ready` lists what the " ++
        "Simulators tab offers and what each needs; the person installs and chooses there");
    try out.append(a, '}');
    return .{ .done = out.items };
}

/// The program `python.env` asks: its version and which bundle modules import.
const PROBE =
    "import sys,importlib.util as u;sys.path[:0]=sys.argv[1:];print(sys.version.split()[0]);" ++
    "print(','.join(m for m in ('sprack','cktimg','gmidw','rla') if u.find_spec(m)))";

/// `python.env`: the interpreter, its version, the modules a script may import. Asked as
/// `python.run` runs one: the same interpreter, module directories and clean environment.
pub fn pythonEnv(h: *Harness, a: Allocator) Allocator.Error!Reply {
    assert(PROBE.len > 0);
    const ctx = h.ports.ctx orelse return reply.notYet(a, "python.env");
    const bundle = ctx.environ.get("SCHEMIFY_SPRACK") orelse "";
    const path = try @import("python_run.zig").pythonPath(h, a);
    var env = try platform.sandbox.cleanEnv(a, "/", "");
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const python = platform.process.onPath(ctx.io, &buf, "python3", ctx.environ.get("PATH"));
    const head = [_][]const u8{ python, "-I", "-c", PROBE };
    const r = std.process.run(a, ctx.io, .{
        .argv = try std.mem.concat(a, []const u8, &.{ &head, path }),
        .environ_map = &env,
        .timeout = .{ .duration = .{ .raw = .fromSeconds(10), .clock = .awake } },
    }) catch |e| {
        return .{ .err = try std.fmt.allocPrint(a, "python.env: python3: {t}", .{e}) };
    };
    var lines = std.mem.splitScalar(u8, r.stdout, '\n');
    const version = std.mem.trim(u8, lines.next() orelse "", " \r");
    const mods = std.mem.trim(u8, lines.next() orelse "", " \r");
    var out: Out = .empty;
    try out.appendSlice(a, "{\"interpreter\":\"python3\"");
    try reply.field(a, &out, "version", version);
    try out.appendSlice(a, ",\"modules\":[");
    var it = std.mem.tokenizeScalar(u8, mods, ',');
    var n: usize = 0;
    while (it.next()) |m| : (n += 1) {
        if (n > 0) try out.append(a, ',');
        try json.writeStr(m, a, &out);
    }
    try out.appendSlice(a, "],\"bundle\":");
    try json.writeStr(if (bundle.len > 0) "SCHEMIFY_SPRACK" else "", a, &out);
    try reply.flag(a, &out, "sandbox", platform.sandbox.available());
    try out.append(a, '}');
    return .{ .done = out.items };
}
