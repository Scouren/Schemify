//! The store's Simulators tab on disk (simulator form spec): the rows it lists (`run.catalogue`:
//! the built-in programs of `run.tools`, the user's own simulators, the installed wrappers of
//! `run.wrappers`, each with the user's `schemify.sim` row over it) and the Save and Forget of that
//! row in the tools file `lua/tools.lua` (`config.tools`), which the next start lays over the
//! config before init.lua runs, and in the loaded config, so the next run has it. Nothing here runs
//! a program: a row is only written, after `rowRefusal` (`path`, `host`, `env` names) accepts it
//! and a grammar file is one (`run.catalogue.grammarRefusal`).
//!
//! Memory: every text is in the caller's arena. Failure: a refusal is a text; only
//! `error.OutOfMemory` is a Zig error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const config = @import("../../entity/config/config.zig");
const platform = @import("../platform/platform.zig");
const run = @import("../run/run.zig");
const store = @import("../../entity/store/store.zig");

const tools = config.tools;
const SimKind = config.table.SimKind;
const Sim = config.table.Sim;
const view = store.view;

/// The tools file under the user config root `root`.
pub fn file(a: Allocator, root: []const u8) Allocator.Error![]const u8 {
    assert(root.len > 0);
    return std.fs.path.join(a, &.{ root, tools.FILE });
}

/// The tools file as the config reads it (no file or a bad line: the rows that read).
pub fn read(
    ctx: *const platform.Context,
    a: Allocator,
    root: []const u8,
) Allocator.Error!tools.Tools {
    assert(root.len > 0);
    const text = switch (try platform.fs.read(ctx.io, a, try file(a, root))) {
        .ok => |b| b,
        .err => return .{},
    };
    var warnings: std.ArrayList([]const u8) = .empty;
    return tools.Tools.parse(a, text, &warnings);
}

/// The rows the tab lists: each built-in, its host rows, then each wrapper. `saved` is the
/// tools file, `table` the config loaded at start (its rows lie under the file's).
pub fn rows(
    ctx: *const platform.Context,
    a: Allocator,
    saved: *const tools.Tools,
    table: ?*const config.table.Table,
    found: run.wrappers.Found,
) Allocator.Error![]const view.SimRow {
    var out: std.ArrayList(view.SimRow) = .empty;
    const c: Reader = .{ .ctx = ctx, .a = a, .saved = saved, .table = table };
    const defined = if (table) |t| try run.catalogue.definedOf(a, t.named_sims.items) else &.{};
    const cat = try run.catalogue.build(a, defined, found, null); // the store lists them all
    for (cat.entries) |e| try c.kindRows(&out, e.desc, switch (e.origin) {
        .builtin => "built-in",
        .user => "grammar",
        .package => "wrapper",
    });
    assert(out.items.len >= run.tools.builtins.len);
    return out.items;
}

/// What listing the rows reads.
const Reader = struct {
    ctx: *const platform.Context,
    a: Allocator,
    saved: *const tools.Tools,
    table: ?*const config.table.Table,

    fn kindRows(
        c: Reader,
        out: *std.ArrayList(view.SimRow),
        d: *const run.tools.SimDesc,
        origin: []const u8,
    ) Allocator.Error!void {
        assert(d.name.len > 0);
        const kind = SimKind.parse(d.name) orelse {
            const n = c.named(d.name) orelse {
                try out.append(c.a, try rowOf(c.ctx, c.a, d, origin, null, ""));
                return;
            };
            var r = try rowOf(c.ctx, c.a, d, origin, &n.sim, n.host);
            r.grammar = n.sim.grammar orelse "";
            r.raw = try std.mem.join(c.a, " ", n.raw);
            r.format = n.raw_format;
            return out.append(c.a, r);
        };
        const mine = userRow(c.saved, c.table, kind);
        try out.append(c.a, try rowOf(c.ctx, c.a, d, origin, mine, ""));
        for (c.saved.rows.items) |*r| switch (r.*) {
            .sim => |s| if (s.kind == kind and s.host != null) {
                try out.append(c.a, try rowOf(c.ctx, c.a, d, origin, &s.sim, s.host.?));
            },
            else => {},
        };
        const t = c.table orelse return;
        for (t.hosts.items) |*h| if (h.kind == kind and !savedHas(c.saved, kind, h.host)) {
            try out.append(c.a, try rowOf(c.ctx, c.a, d, origin, &h.sim, h.host));
        };
        assert(out.items.len > 0);
    }

    /// The person's row of `name`, the file's before the config's.
    fn named(c: Reader, name: []const u8) ?*const config.table.NamedSim {
        assert(name.len > 0);
        for (c.saved.rows.items) |*r| switch (r.*) {
            .named => |*n| if (std.mem.eql(u8, n.name, name)) return n,
            else => {},
        };
        return if (c.table) |t| t.namedSim(name) else null;
    }
};

fn savedHas(saved: *const tools.Tools, kind: SimKind, host: []const u8) bool {
    for (saved.rows.items) |*r| switch (r.*) {
        .sim => |s| {
            if (s.kind == kind and s.host != null and std.mem.eql(u8, s.host.?, host)) return true;
        },
        else => {},
    };
    return false;
}

fn userRow(
    saved: *const tools.Tools,
    table: ?*const config.table.Table,
    kind: SimKind,
) ?*const Sim {
    for (saved.rows.items) |*r| switch (r.*) {
        .sim => |*s| if (s.kind == kind and s.host == null) return &s.sim,
        else => {},
    };
    return if (table) |t| t.sim(kind) else null;
}

fn rowOf(
    ctx: *const platform.Context,
    a: Allocator,
    d: *const run.tools.SimDesc,
    origin: []const u8,
    sim: ?*const Sim,
    host: []const u8,
) Allocator.Error!view.SimRow {
    var r: view.SimRow = .{ .name = d.name, .origin = origin, .program = d.program, .host = host };
    if (sim) |s| {
        r.path = s.path;
        r.args = try std.mem.join(a, " ", s.args);
        const env = try a.alloc([]const u8, s.env.len);
        for (env, s.env) |*e, v| e.* = try std.fmt.allocPrint(a, "{s}={s}", .{ v.name, v.value });
        r.env = try std.mem.join(a, " ", env);
    }
    r.found = host.len > 0 or present(ctx, if (r.path.len > 0) r.path else d.program);
    return r;
}

/// Whether program `name` (a path, or a word on `PATH`) is an executable file here.
pub fn present(ctx: *const platform.Context, name: []const u8) bool {
    assert(name.len > 0);
    if (std.mem.indexOfScalar(u8, name, '/') != null) return platform.fs.exists(ctx.io, name);
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const got = platform.process.onPath(ctx.io, &buf, name, ctx.environ.get("PATH"));
    return std.mem.indexOfScalar(u8, got, '/') != null;
}

/// The row `req` as the tools file keeps it, or why it cannot.
pub fn rowOfSave(
    io: std.Io,
    a: Allocator,
    req: view.SimSave,
) Allocator.Error!platform.Res(tools.Row) {
    assert(req.args.len < 1 << 16);
    for (req.checks) |c| if (c.len > 0) return toolRow(a, req);
    const env = try a.alloc(config.table.EnvVar, req.env.len);
    for (env, req.env) |*e, kv| e.* = .{ .name = kv[0], .value = kv[1] };
    std.mem.sort(config.table.EnvVar, env, {}, struct {
        fn lt(_: void, l: config.table.EnvVar, r: config.table.EnvVar) bool {
            return std.mem.order(u8, l.name, r.name) == .lt;
        }
    }.lt);
    const sim: Sim = .{ .path = req.path, .args = req.args, .env = env };
    const kind = SimKind.parse(req.kind) orelse return named(io, a, req, sim);
    const host: ?[]const u8 = if (req.host.len > 0) req.host else null;
    return .{ .ok = .{ .sim = .{
        .kind = kind,
        .host = host,
        .sim = sim,
    } } };
}

/// The row of a layout tool of the person's own (`schemify.tool`).
fn toolRow(a: Allocator, req: view.SimSave) Allocator.Error!platform.Res(tools.Row) {
    var c: config.programs.Custom = .{
        .name = req.kind,
        .path = req.path,
        .host = if (req.host.len > 0) req.host else null,
        .roles = .{},
    };
    var list: std.ArrayList(config.programs.Template) = .empty;
    for (config.programs.Role.CHECKS, req.checks) |role, args| if (args.len > 0) {
        c.roles.bits |= config.programs.Roles.of(&.{role}).bits;
        try list.append(a, .{ .role = role, .args = args });
    };
    c.templates = list.items;
    if (try config.programs.customRefusal(a, &c)) |why| return .{ .err = why };
    return .{ .ok = .{ .tool = c } };
}

/// The row of a simulator that is no `SimKind`: VACASK's command, or one of the person's own.
fn named(
    io: std.Io,
    a: Allocator,
    req: view.SimSave,
    sim: Sim,
) Allocator.Error!platform.Res(tools.Row) {
    assert(SimKind.parse(req.kind) == null);
    var n: config.table.NamedSim = .{ .name = req.kind, .sim = sim, .host = req.host };
    const known = run.tools.builtin(req.kind);
    if (req.grammar.len == 0) {
        const d = known orelse return .{
            .err = try std.fmt.allocPrint(a, "`{s}`: not a program", .{req.kind}),
        };
        if (req.host.len > 0 and !d.flags.remote) return .{
            .err = try std.fmt.allocPrint(a, "{s} runs on this computer only", .{req.kind}),
        };
        return .{ .ok = .{ .named = n } };
    }
    if (known != null) return .{
        .err = try std.fmt.allocPrint(a, "{s} is taken: give yours another name", .{req.kind}),
    };
    if (try run.catalogue.grammarRefusal(io, a, req.grammar)) |why| return .{ .err = why };
    n.sim.grammar = req.grammar;
    n.raw = req.raw;
    n.raw_format = if (req.format.len > 0) req.format else "spice3";
    if (run.tools.builtin(req.grammar)) |d| n.veriloga = @tagName(d.veriloga);
    if (sim.args.len == 0) n.sim.args = &.{"{netlist}"};
    return .{ .ok = .{ .named = n } };
}

/// Writes `row` into the tools file under `root` (replacing the row with its key) and the loaded
/// config `cfg`; null, or why not.
pub fn save(
    ctx: *const platform.Context,
    a: Allocator,
    root: []const u8,
    cfg: ?*config.Config,
    row: tools.Row,
) Allocator.Error!?[]const u8 {
    if (cfg) |c| if (try c.setTool(row, a)) |why| return why;
    var t = try read(ctx, a, root);
    if (try t.set(a, row)) |why| return why;
    return write(ctx, a, root, &t);
}

/// Removes the tools-file row of `kind` on `host` (empty: here), from `cfg` too; null, or why
/// not.
pub fn forget(
    ctx: *const platform.Context,
    a: Allocator,
    root: []const u8,
    cfg: ?*config.Config,
    kind: []const u8,
    host: []const u8,
) Allocator.Error!?[]const u8 {
    assert(kind.len > 0);
    var t = try read(ctx, a, root);
    const at: ?[]const u8 = if (host.len > 0) host else null;
    const k = SimKind.parse(kind);
    var key: tools.Key = if (k) |x|
        .{ .sim = .{ .kind = x, .host = at } }
    else
        .{ .named = kind };
    const tool: tools.Key = .{ .tool = kind };
    const own = for (t.rows.items) |*r| {
        if (r.key().eql(tool)) break true;
    } else false;
    if (own) key = tool;
    if (cfg) |c| switch (c.removeTool(key)) {
        .ok => {},
        .err => |why| return why,
    };
    if (!t.remove(key)) return "no such row in " ++ tools.FILE;
    return write(ctx, a, root, &t);
}

fn write(
    ctx: *const platform.Context,
    a: Allocator,
    root: []const u8,
    t: *const tools.Tools,
) Allocator.Error!?[]const u8 {
    var text: std.ArrayList(u8) = .empty;
    try t.write(a, &text);
    assert(text.items.len > 0);
    return platform.fs.writeAtomic(ctx.io, a, try file(a, root), text.items);
}
