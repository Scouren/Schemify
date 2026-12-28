//! Which simulator a run starts and where, for the window, the agent and `schemify run`: the
//! person's named choice, else the dialect picks the simulator, the user's `schemify.sim` row its
//! command, the PDK's host (else the only host row, when the program is not found here) its ssh
//! destination, and an installed wrapper package (VACASK) supplies a description the built-ins
//! lack. The window's rig holds the wrappers the user installed; `run --trust` adds a project's.
//! Texts are in the caller's arena `a`.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const config = @import("../../entity/config/config.zig");
const doc = @import("../../entity/doc/doc.zig");
const elab = @import("../../entity/elab/elab.zig");
const platform = @import("../platform/platform.zig");
const run = @import("../run/run.zig");
const spines = @import("../spines/spines.zig");

const SimKind = config.table.SimKind;
const Table = config.Table;

/// What the app knows of the simulators, handed to the editor once at start.
pub const Rig = struct {
    /// The user's sim rows and host rows; null: none.
    table: ?*const Table = null,
    /// The user's installed simulator wrappers (consented), read once.
    wrappers: run.wrappers.Found = .{ .descs = &.{}, .python_path = &.{}, .refused = &.{} },
    /// SPRack's directory for the deck step (after the wrappers'); empty: none.
    sprack: []const []const u8 = &.{},
    /// The door to the plugin that writes the netlist (`netlist.emit`); null: the runner
    /// starts a plugin host of its own.
    deck: ?run.deck.Door = null,
    /// The environment `${NAME}` reads: the process's and the PDK roots'.
    env: []const doc.Assignment = &.{},
    /// The Verilog-A compiler (`schemify.sim("openvaf")`, else from `PATH`).
    openvaf: []const u8 = "openvaf",
    /// The ssh client runs on a host go through.
    ssh: []const u8 = "ssh",
    /// Jobs run at once.
    workers: u16 = 1,
    /// This program, which keeps the runs that go on without the window (`run/kept.zig`); "": every
    /// run is the window's own and ends with it.
    keeper: []const u8 = "",
};

/// The rig the user's rows alone give: their sim table and Verilog-A compiler (the app adds
/// the wrappers, SPRack, the environment and the worker count).
pub fn rigOf(table: *const Table) Rig {
    const va = if (table.sim(.openvaf)) |s| s.path else "openvaf";
    return .{ .table = table, .openvaf = va };
}

/// Where the jobs go when not here: the ssh destination, and whether the model files travel.
pub const Remote = struct { host: []const u8, send_models: bool };

/// The run's description, command, host and `PYTHONPATH`.
pub const Ok = struct {
    desc: *const run.SimDesc,
    command: run.tools.Command,
    remote: ?Remote,
    python_path: []const []const u8,
};

/// What `pick` gives: a simulator, or the refusal text.
const Picked = union(enum) { ok: Ok, err: []const u8 };

/// The simulator for dialect `word` (the editor's netlist dialect) on project `p`.
pub fn pick(
    ctx: *const platform.Context,
    a: Allocator,
    rig: *const Rig,
    p: *const doc.project.Project,
    word: []const u8,
) Allocator.Error!Picked {
    assert(word.len > 0);
    if (try namedChoice(ctx, a, rig)) |picked| return picked;
    const d = elab.Dialect.parse(word) catch return .{
        .err = try std.fmt.allocPrint(a, "{s}: not a netlist dialect", .{word}),
    };
    return pickFor(ctx, a, rig, p, d);
}

/// The simulator of a run asked for dialect `explicit`; null: the choice of the user's config,
/// the kit and what is installed.
pub fn pickFor(
    ctx: *const platform.Context,
    a: Allocator,
    rig: *const Rig,
    p: *const doc.project.Project,
    explicit: ?elab.Dialect,
) Allocator.Error!Picked {
    if (explicit == null) if (try namedChoice(ctx, a, rig)) |picked| return picked;
    const user = try simUser(ctx, rig);
    const chosen = switch (try spines.sim.simDialect(a, explicit, p, user)) {
        .ok => |d| d,
        .err => |e| return .{ .err = e },
    };
    const dialect = switch (try spines.sim.runDialect(a, chosen, p, user)) {
        .ok => |d| d,
        .err => |e| return .{ .err = e },
    };
    assert(spines.sim.isSimulator(dialect));
    const placed = switch (try place(ctx, a, rig, dialect, p)) {
        .ok => |x| x,
        .err => |e| return .{ .err = e },
    };
    const desc = run.wrappers.find(&rig.wrappers, dialect.asStr()) orelse return .{
        .err = try std.fmt.allocPrint(a, "no simulator package for {s}: install its wrapper " ++
            "and grant it run_python (it runs Python for its decks)", .{dialect.asStr()}),
    };
    const builtin = run.tools.builtin(dialect.asStr()) != null;
    return .{ .ok = .{
        .desc = desc,
        .command = placed.command,
        .remote = placed.remote,
        .python_path = try std.mem.concat(a, []const u8, &.{
            if (builtin) &.{} else rig.wrappers.python_path,
            rig.sprack,
        }),
    } };
}

/// The catalogue of this rig: Schemify's rows, the simulators the user defined with
/// `schemify.sim(name, { grammar = ... })` and the consented wrapper packages. Unfiltered:
/// a name the user chose resolves even when its program is missing (the run says so); the
/// lists the person picks from filter with `usable`.
pub fn catalogue(a: Allocator, rig: *const Rig) Allocator.Error!run.catalogue.Catalogue {
    const defined = if (rig.table) |t| try run.catalogue.definedOf(a, t.named_sims.items) else &.{};
    return run.catalogue.build(a, defined, rig.wrappers, null);
}

/// The built-ins usable here: found on `PATH`, or given a path or a host by `table`'s rows.
pub fn usable(
    ctx: *const platform.Context,
    a: Allocator,
    table: ?*const Table,
) Allocator.Error!run.catalogue.Here {
    const t = table orelse return run.catalogue.hereOf(ctx, &.{});
    const links = try a.alloc(run.catalogue.Link, run.tools.builtins.len);
    for (links, &run.tools.builtins) |*l, *d| {
        l.* = .{ .name = d.name };
        const k = SimKind.parse(d.name) orelse {
            if (t.namedSim(d.name)) |n| {
                l.path = n.sim.path;
                l.hosted = n.host.len > 0;
            }
            continue;
        };
        if (t.sim(k)) |row| l.path = row.path;
        for (t.hosts.items) |h| l.hosted = l.hosted or h.kind == k;
    }
    return run.catalogue.hereOf(ctx, links);
}

// ---- private ----

/// `schemify.opt.simulator` naming a simulator that is no netlist dialect (vacask, one the
/// user defined): the catalogue's entry, its command row from `schemify.sim`, the wrapper's
/// directory first on `PYTHONPATH` when it is a package. Null: the option does not choose.
fn namedChoice(
    ctx: *const platform.Context,
    a: Allocator,
    rig: *const Rig,
) Allocator.Error!?Picked {
    const t = rig.table orelse return null;
    const name = t.opts.chosenSimulator() orelse return null;
    if (elab.Dialect.parse(name)) |_| return null else |_| {}
    const cat = try catalogue(a, rig);
    const e = switch (try run.catalogue.resolve(a, cat, name)) {
        .ok => |e| e,
        .err => |m| return .{ .err = m },
    };
    var command: run.tools.Command = .{};
    var remote: ?Remote = null;
    if (t.namedSim(name)) |n| {
        if (n.sim.grammar) |g| if (try run.catalogue.grammarRefusal(ctx.io, a, g)) |why| {
            return .{ .err = try std.fmt.allocPrint(a, "{s}: {s}", .{ name, why }) };
        };
        const here = n.host.len == 0;
        const gone = n.sim.path.len == 0 or (here and stale(ctx, n.sim.path));
        command = .{
            .path = if (gone) null else n.sim.path,
            .args = if (n.sim.args.len > 0) n.sim.args else null,
            .env = try envPairs(a, n.sim.env),
        };
        if (!here) remote = .{ .host = n.host, .send_models = true };
    }
    const pkg: []const []const u8 = if (e.origin == .package) rig.wrappers.python_path else &.{};
    return .{ .ok = .{
        .desc = e.desc,
        .command = command,
        .remote = remote,
        .python_path = try std.mem.concat(a, []const u8, &.{ pkg, rig.sprack }),
    } };
}

const Placed = struct { command: run.tools.Command, remote: ?Remote };

/// The `SIMULATORS` order (detection order).
const SIMS = spines.sim.SIMULATORS;

fn kindOf(d: elab.Dialect) SimKind {
    const k = SimKind.parse(d.asStr()) orelse unreachable; // every simulator names a row
    assert(k.isSimulator());
    return k;
}

/// What the choice reads of this machine: which programs run here, which have a host row.
pub fn simUser(ctx: *const platform.Context, rig: *const Rig) Allocator.Error!spines.sim.User {
    var u: spines.sim.User = .{};
    if (rig.table) |t| u.simulator = t.opts.chosenSimulator();
    for (SIMS) |d| {
        const k = kindOf(d);
        const prog = config.programs.program(k).binary;
        const row = if (rig.table) |t| t.sim(k) else null;
        const p = if (row) |s| if (stale(ctx, s.path)) prog else s.path else prog;
        if (found(ctx, p)) u.installed.insert(d);
        if (rig.table) |t| for (t.hosts.items) |h| if (h.kind == k) u.hosted.insert(d);
    }
    assert(u.simulator == null or u.simulator.?.len > 0);
    return u;
}

const PlaceRes = union(enum) { ok: Placed, err: []const u8 };

/// The command and host of a run of simulator `run_d`.
// tidy: allow-fn(missing-reserve) the host rows of one kind: a handful
fn place(
    ctx: *const platform.Context,
    a: Allocator,
    rig: *const Rig,
    run_d: elab.Dialect,
    p: *const doc.project.Project,
) Allocator.Error!PlaceRes {
    assert(spines.sim.isSimulator(run_d));
    const k = kindOf(run_d);
    const t = rig.table orelse return .{ .ok = .{ .command = .{}, .remote = null } };
    const here = try localCommand(ctx, a, t, k);
    if (p.techMap()) |m| if (m.host) |h| {
        if (!config.programs.validHost(h)) return .{ .err = try std.fmt.allocPrint(
            a,
            "{s} names host `{s}`, which is not an ssh destination ([user@]host)",
            .{ m.pdk, h },
        ) };
        const row = hostRow(t, k, h) orelse return .{ .err = try std.fmt.allocPrint(
            a,
            "{s} runs on `{s}`, where the user config names no `sim {s}` row " ++
                "(schemify.sim with host = \"{s}\")",
            .{ m.pdk, h, run_d.asStr(), h },
        ) };
        return .{ .ok = .{
            .command = try hostCommand(a, row),
            .remote = .{ .host = h, .send_models = false },
        } };
    };
    if (found(ctx, here.path orelse config.programs.program(k).binary)) {
        return .{ .ok = .{ .command = here, .remote = null } };
    }
    var rows: std.ArrayList(*const config.table.HostSim) = .empty;
    for (t.hosts.items) |*h| if (h.kind == k) try rows.append(a, h);
    if (rows.items.len == 0) return .{ .ok = .{ .command = here, .remote = null } };
    if (rows.items.len > 1) {
        var names: std.ArrayList([]const u8) = .empty;
        for (rows.items) |r| try names.append(a, r.host);
        return .{ .err = try std.fmt.allocPrint(
            a,
            "{s} is not installed here and the user config names it on several hosts " ++
                "({s}): pin one with the PDK's tech map `host`",
            .{ run_d.asStr(), try std.mem.join(a, ", ", names.items) },
        ) };
    }
    return .{ .ok = .{
        .command = try hostCommand(a, rows.items[0]),
        .remote = .{ .host = rows.items[0].host, .send_models = true },
    } };
}

/// The local row's command: its path unless stale (then the default from `PATH`), its
/// args when it has any, its env.
fn localCommand(
    ctx: *const platform.Context,
    a: Allocator,
    t: *const Table,
    k: SimKind,
) Allocator.Error!run.tools.Command {
    const s = t.sim(k) orelse return .{};
    return .{
        .path = if (stale(ctx, s.path)) null else s.path,
        .args = if (s.args.len > 0) s.args else null,
        .env = try envPairs(a, s.env),
    };
}

fn hostRow(t: *const Table, k: SimKind, host: []const u8) ?*const config.table.HostSim {
    for (t.hosts.items) |*h| if (h.kind == k and std.mem.eql(u8, h.host, host)) return h;
    return null;
}

/// A host row's command: its program (else the default), args and env.
fn hostCommand(a: Allocator, row: *const config.table.HostSim) Allocator.Error!run.tools.Command {
    const s = row.sim;
    return .{
        .path = if (s.path.len > 0) s.path else config.programs.program(row.kind).binary,
        .args = if (s.args.len > 0) s.args else null,
        .env = try envPairs(a, s.env),
    };
}

fn envPairs(a: Allocator, env: []const config.table.EnvVar) Allocator.Error![]const [2][]const u8 {
    const out = try a.alloc([2][]const u8, env.len);
    for (out, env) |*o, e| o.* = .{ e.name, e.value };
    return out;
}

/// A path that is not a file here (a bare name is never stale).
pub fn stale(ctx: *const platform.Context, path: []const u8) bool {
    if (std.mem.indexOfScalar(u8, path, '/') == null) return false;
    return !isFile(ctx, path);
}

fn isFile(ctx: *const platform.Context, path: []const u8) bool {
    const st = std.Io.Dir.cwd().statFile(ctx.io, path, .{}) catch return false;
    return st.kind == .file;
}

/// Whether program `p` runs here: a path is a file, a bare name is on `PATH`.
pub fn found(ctx: *const platform.Context, p: []const u8) bool {
    if (std.mem.indexOfScalar(u8, p, '/') != null) return isFile(ctx, p);
    var dirs = std.mem.splitScalar(u8, ctx.environ.get("PATH") orelse return false, ':');
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    // Bounded by the PATH value: one directory per pass.
    while (dirs.next()) |dir| {
        if (dir.len == 0) continue;
        const full = std.fmt.bufPrint(&buf, "{s}/{s}", .{ dir, p }) catch continue;
        if (isFile(ctx, full)) return true;
    }
    return false;
}
