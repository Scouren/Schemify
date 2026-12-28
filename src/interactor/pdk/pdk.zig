//! The PDK store: installs PDKs per project under `.schemify/pdks/<family>/<version>/` (a ciel
//! build through `schemify-interop ciel`, a pinned git checkout, a sha256-checked url archive, or a
//! `local` kit referenced in place), switches the project between versions by rewriting
//! `schemify.project`, removes what nothing references, exports installs, and serves remote kits
//! over ssh.
//!
//! Spine: `parse(name, args) → Op` → `run(ctx, op)` (`ops.zig`), which blocks on child
//! processes (the editor calls it on a worker). Rows: ≤ 256 installs, ≤ 64 remotes, ≤ 24
//! listed versions, ≤ 64 steps per install. Memory: every call takes `a`, an arena for one
//! command, which owns every text and row. Failure: a refusal is a text (`Res.err`,
//! `Outcome.failed`); only `error.OutOfMemory` is a Zig error. No kit byte ever reaches an
//! `Outcome` message.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
pub const platform = @import("../platform/platform.zig");
const config = @import("../../entity/config/config.zig");
const text = @import("../../abi/abi.zig").text;
const json = @import("../../entity/json/json.zig");
const Res = platform.Res;

pub const recipe = @import("recipe.zig");
pub const store = @import("store.zig");
pub const manifest = @import("manifest.zig");
pub const install = @import("install.zig");
pub const remote = @import("remote.zig");
pub const scan = @import("scan.zig");
pub const facts = @import("facts.zig");
pub const ops = @import("ops.zig");
pub const job = @import("job.zig");

pub const Fv = store.Fv;
pub const Status = store.Status;
pub const status = store.status;
pub const Progress = install.Progress;
pub const Watch = install.Watch;
pub const Remote = remote.Remote;
pub const run = ops.run;

/// Most versions `pdk.list_remote` lists (newest first, as ciel prints them).
pub const VERSIONS_MAX = 24;

/// Where a long job's progress lines go (the worker's mailbox); both null: nowhere.
pub const Sink = struct {
    ctx: ?*anyopaque = null,
    call: ?*const fn (?*anyopaque, []const u8) void = null,
};

/// The plugin host's long-job API as the store sees it (the app lends it): runs tool `name`
/// (`pdk.fetch`) with JSON `args` on whichever plugin provides it, waits on the calling
/// thread, tells `sink` the progress lines, and answers the result JSON or the failure.
pub const Jobs = struct {
    ctx: *anyopaque,
    run: *const fn (
        ctx: *anyopaque,
        a: Allocator,
        name: []const u8,
        args: []const u8,
        sink: Sink,
    ) Allocator.Error!Res([]const u8),
};

/// What the plugin host answers when no installed plugin provides the capability asked for.
pub const NO_PROVIDER = "no plugin provides";

/// The refusal for capability `name` with no plugin to ask: what to install, and for what.
fn missing(a: Allocator, name: []const u8) Allocator.Error![]const u8 {
    const actions = [_][2][]const u8{
        .{ "pdk.fetch", "list or download ciel kits" },
        .{ "pdk.import_kit", "import a kit's symbols" },
        .{ "pdk.export_xschem", "export a kit's library to xschem" },
        .{ "pdk.export_virtuoso", "export a kit's library to Virtuoso" },
        .{ "pdk.models", "convert a kit's models" },
        .{ "pdk.scan", "scan a remote kit" },
        .{ "pdk.remote_models", "convert a remote kit's models" },
    };
    for (actions) |x| if (std.mem.eql(u8, x[0], name)) {
        return std.fmt.allocPrint(a, "{s}: `schemify-interop` is not on this computer: install " ++
            "it beside Schemify to {s}", .{ name, x[1] });
    };
    return std.fmt.allocPrint(a, "{s}: install the plugin that provides it from the store", .{name});
}

/// A finished plugin job: its output text, whether it was written with notes (exit 1 of a
/// conversion), and the status of the command behind it.
const JobOut = struct { output: []const u8, notes: bool = false, status: i32 = 0 };

/// Where a command runs: the project directory (the manifest's, absolute), the user state
/// directory holding the remote trust list, variables set for every program over the
/// inherited environment, and the user's local programs by binary.
pub const Ctx = struct {
    p: *const platform.Context,
    root: []const u8,
    /// `stdpath("state")`; null refuses `pdk.remote.trust`.
    state: ?[]const u8 = null,
    env: []const [2][]const u8 = &.{},
    /// `config.Table.localPrograms`: the argv words resolved through them.
    programs: []const config.programs.Local = &.{},
    /// The plugin host's long jobs (ciel runs there); null: no plugin provides them.
    jobs: ?Jobs = null,

    /// Plugin job `name` (a capability: `pdk.fetch`, `pdk.models`, `pdk.scan`,
    /// `pdk.remote_models`) with JSON `args`: its result, or why it failed. Blocks; `sink` hears
    /// the plugin's progress lines.
    pub fn job(
        c: *const Ctx,
        a: Allocator,
        name: []const u8,
        args: []const u8,
        sink: Sink,
    ) Allocator.Error!Res(JobOut) {
        assert(std.mem.startsWith(u8, name, "pdk."));
        const jobs = c.jobs orelse return .{ .err = try missing(a, name) };
        const done = switch (try jobs.run(jobs.ctx, a, name, args, sink)) {
            .ok => |t| t,
            .err => |why| return .{
                .err = if (std.mem.startsWith(u8, why, NO_PROVIDER)) try missing(a, name) else why,
            },
        };
        var t: json.Tree = .empty;
        const root = switch (try json.parse(&t, a, done)) {
            .ok => |n| n,
            .err => return .{
                .err = try std.fmt.allocPrint(a, "{s}: the answer is not JSON", .{name}),
            },
        };
        const out = if (t.get(root, "output")) |n| t.asStr(n) else null;
        const code = if (t.get(root, "status")) |n| t.asNum(n) else null;
        return .{ .ok = .{
            .output = out orelse "",
            .notes = if (t.get(root, "notes")) |n| t.asBool(n) orelse false else false,
            .status = if (code) |x| @intFromFloat(x) else 0,
        } };
    }

    /// `root/rel`.
    pub fn path(c: *const Ctx, a: Allocator, rel: []const u8) Allocator.Error![]const u8 {
        assert(rel.len > 0);
        assert(std.fs.path.isAbsolute(c.root));
        return std.fs.path.join(a, &.{ c.root, rel });
    }

    /// Runs `argv` (its first word resolved through `programs`) in `root` with `stdin`.
    pub fn spawn(
        c: *const Ctx,
        a: Allocator,
        argv: []const []const u8,
        stdin: []const u8,
    ) Allocator.Error!Ran {
        assert(argv.len > 0);
        const words = try a.dupe([]const u8, argv);
        _ = config.programs.resolve(words, c.programs);
        const name = words[0];
        var out = try platform.process.spawn(c.p, c.root, words, stdin, c.env);
        defer out.deinit(c.p.gpa);
        const r: Ran = .{ .status = out.status, .bytes = try a.dupe(u8, out.bytes), .argv0 = name };
        assert(r.argv0.len > 0);
        return r;
    }
};

/// A finished child: its status, stdout then stderr, and the program it ran.
pub const Ran = struct { status: i32, bytes: []const u8, argv0: []const u8 };

/// One PDK command, its arguments checked.
pub const Op = union(enum) {
    list_remote: []const u8,
    install: struct { fv: Fv, local: ?[]const u8 },
    use: Fv,
    remove: Fv,
    /// null lists; a slice removes those of it still unreferenced (`[]` from `parse`: the
    /// caller hands in the listed plan).
    prune: ?[]const Fv,
    /// A library export or a model dialect.
    @"export": struct { fv: Fv, to: []const u8 },
    remote_add: Remote,
    trust: []const u8,
    refresh: []const u8,
    forget: []const u8,
    /// The symbols copied here, the models left on the host.
    sync: struct { fv: Fv, dest: []const u8 },
};

/// What a command did: one line, and what the editor does next.
pub const Outcome = struct {
    /// Never a kit byte; never empty.
    message: []const u8,
    failed: bool = false,
    /// `schemify.project` was written: the editor runs `project.reload`.
    reload: bool = false,
    /// `pdk.list_remote`: the family and its versions.
    versions: ?struct { family: []const u8, list: []const []const u8 } = null,
    /// `pdk.prune` listing: what a confirm would remove.
    prune: ?[]const Fv = null,
    /// A failed install's program output tail.
    tail: []const []const u8 = &.{},
};

/// `PDK_ROOT_` and the family uppercased, `-` as `_` (`ihp-sg13g2` → `PDK_ROOT_IHP_SG13G2`).
pub fn pdkRootVar(a: Allocator, fam: []const u8) Allocator.Error![]const u8 {
    const v = try std.fmt.allocPrint(a, "PDK_ROOT_{s}", .{fam});
    for (v[9..]) |*ch| ch.* = if (ch.* == '-') '_' else std.ascii.toUpper(ch.*);
    assert(v.len == fam.len + 9);
    return v;
}

/// The user config's kit paths (`Table.pdk_roots`) as `(PDK_ROOT_<FAMILY>, path)` pairs.
pub fn rootEnv(
    a: Allocator,
    roots: []const config.table.PdkRoot,
) Allocator.Error![]const [2][]const u8 {
    const env = try a.alloc([2][]const u8, roots.len);
    for (roots, env) |r, *e| e.* = .{ try pdkRootVar(a, r.family), r.path };
    assert(env.len == roots.len);
    return env;
}

/// Reads command `name` (`pdk.install`, …; `pdk.prune.confirm` is `pdk.prune confirm`)
/// with `args` in line-record value form. Every refusal is prefixed `<name>: `.
pub fn parse(a: Allocator, name: []const u8, args: []const u8) Allocator.Error!Res(Op) {
    var words: std.ArrayList([]const u8) = .empty;
    var vals = text.values(args);
    while (true) { // until the values end: each turn consumes one

        const v = vals.next(a) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Parse => return .{ .err = try std.fmt.allocPrint(a, "{s}: bad value", .{name}) },
        };
        try words.append(a, (v orelse break).bytes);
    }
    const why: []const u8 = switch (try parseOp(a, name, words.items)) {
        .ok => |op| return .{ .ok = op },
        .err => |e| e,
    };
    return .{ .err = try std.fmt.allocPrint(a, "{s}: {s}", .{ name, why }) };
}

fn eq(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
}

fn parseOp(a: Allocator, name: []const u8, w: []const []const u8) Allocator.Error!Res(Op) {
    assert(name.len < std.math.maxInt(u16));
    assert(w.len < std.math.maxInt(u32));
    const n = w.len;
    if (eq(name, "pdk.list_remote") and n == 1) {
        if (try family(a, w[0])) |e| return .{ .err = e };
        return .{ .ok = .{ .list_remote = w[0] } };
    }
    if (eq(name, "pdk.install") and (n == 2 or n == 3)) return parseInstall(a, w);
    if ((eq(name, "pdk.use") or eq(name, "pdk.remove")) and n == 2) {
        const fv = switch (try checkFv(a, w[0], w[1])) {
            .ok => |x| x,
            .err => |e| return .{ .err = e },
        };
        return .{ .ok = if (eq(name, "pdk.use")) .{ .use = fv } else .{ .remove = fv } };
    }
    const prune = eq(name, "pdk.prune") or eq(name, "pdk.prune.confirm");
    if (eq(name, "pdk.prune") and n == 0) return .{ .ok = .{ .prune = null } };
    if (prune and n == 1 and eq(w[0], "confirm")) return .{ .ok = .{ .prune = &.{} } };
    if (eq(name, "pdk.prune.confirm") and n == 0) return .{ .ok = .{ .prune = &.{} } };
    if (eq(name, "pdk.export") and n == 3) {
        for (recipe.LIBRARY_EXPORTS ++ recipe.MODEL_DIALECTS) |d| if (eq(d, w[2]))
            return .{
                .ok = .{ .@"export" = .{ .fv = .{ .family = w[0], .version = w[1] }, .to = d } },
            };
        return .{
            .err = try std.fmt.allocPrint(
                a,
                "`{s}`: xschem|virtuoso|spice|hspice|spectre|vacask|xyce",
                .{w[2]},
            ),
        };
    }
    if (eq(name, "pdk.remote.add") and (n == 4 or n == 5)) {
        const r: Remote = .{
            .family = w[0],
            .dest = w[1],
            .models = w[2],
            .dialect = w[3],
            .section = if (n == 5) w[4] else null,
        };
        if (try remote.remoteRefusal(a, &r)) |e| return .{ .err = e };
        return .{ .ok = .{ .remote_add = r } };
    }
    if (eq(name, "pdk.remote.sync") and n == 3) return parseSync(a, w);
    const one = eq(name, "pdk.remote.trust") or eq(name, "pdk.remote.refresh") or
        eq(name, "pdk.remote.forget");
    if (one and n == 1 and remote.validFamily(
        w[0],
    )) return .{ .ok = if (eq(name, "pdk.remote.trust"))
        .{ .trust = w[0] }
    else if (eq(name, "pdk.remote.refresh"))
        .{ .refresh = w[0] }
    else
        .{ .forget = w[0] } };
    return .{ .err = usage(name) };
}

fn parseInstall(a: Allocator, w: []const []const u8) Allocator.Error!Res(Op) {
    assert(w.len == 2 or w.len == 3);
    const fv = switch (try checkFv(a, w[0], w[1])) {
        .ok => |x| x,
        .err => |e| return .{ .err = e },
    };
    const r = recipe.recipe(w[0]).?;
    const local: ?[]const u8 = if (w.len == 3) w[2] else null;
    if (local) |p| {
        if (recipe.localRefusal(r, p)) |why| return .{
            .err = try std.fmt.allocPrint(a, "`{s}`: {s}", .{ p, why }),
        };
    } else if (recipe.pinnedVersion(r)) |pin| if (!eq(
        pin,
        w[1],
    )) return .{ .err = try std.fmt.allocPrint(
        a,
        "{0s} installs version {1s} (or a kit on disk: pdk.install {0s} <name> <path>)",
        .{ w[0], pin },
    ) };
    return .{ .ok = .{ .install = .{ .fv = fv, .local = local } } };
}

fn parseSync(a: Allocator, w: []const []const u8) Allocator.Error!Res(Op) {
    assert(w.len == 3);
    const fv = switch (try checkFv(a, w[0], w[1])) {
        .ok => |x| x,
        .err => |e| return .{ .err = e },
    };
    if (recipe.recipe(w[0]).?.source != .ciel)
        return .{
            .err = try std.fmt.allocPrint(
                a,
                "{s} has no libs.tech/xschem to copy (a ciel family)",
                .{w[0]},
            ),
        };
    if (remote.destRefusal(w[2])) |why| return .{
        .err = try std.fmt.allocPrint(a, "`{s}`: {s}", .{ w[2], why }),
    };
    return .{ .ok = .{ .sync = .{ .fv = fv, .dest = w[2] } } };
}

/// The argument shape of command `name`, for a refusal.
fn usage(name: []const u8) []const u8 {
    assert(name.len < std.math.maxInt(u16));
    const table = [_][2][]const u8{
        .{ "pdk.list_remote", "expected <family>" },
        .{ "pdk.install", "expected <family> <version> [path]" },
        .{ "pdk.use", "expected <family> <version>" },
        .{ "pdk.remove", "expected <family> <version>" },
        .{ "pdk.prune", "expected nothing, or confirm" },
        .{ "pdk.prune.confirm", "expected nothing, or confirm" },
        .{
            "pdk.export",
            "expected <family> <version> xschem|virtuoso|spice|hspice|spectre|vacask|xyce",
        },
        .{ "pdk.remote.add", "expected <family> <user@host:/path> <models> <dialect> [section]" },
        .{ "pdk.remote.sync", "expected <family> <version> <user@host:/path>" },
        .{ "pdk.remote.trust", "expected <family> ([a-z][a-z0-9_]*)" },
        .{ "pdk.remote.refresh", "expected <family> ([a-z][a-z0-9_]*)" },
        .{ "pdk.remote.forget", "expected <family> ([a-z][a-z0-9_]*)" },
    };
    for (table) |row| if (eq(row[0], name)) return row[1];
    return "not a PDK command";
}

/// Null when `f` is a family, else the refusal naming the known ones.
fn family(a: Allocator, f: []const u8) Allocator.Error!?[]const u8 {
    if (recipe.recipe(f) != null) return null;
    return try std.fmt.allocPrint(
        a,
        "unknown family `{s}` (sky130, gf180mcu, ihp-sg13g2, freepdk45, asap7)",
        .{f},
    );
}

fn checkFv(a: Allocator, f: []const u8, v: []const u8) Allocator.Error!Res(Fv) {
    if (try family(a, f)) |e| return .{ .err = e };
    if (!recipe.validVersion(v))
        return .{
            .err = try std.fmt.allocPrint(a, "`{s}` is not a version id (never `latest`)", .{v}),
        };
    return .{ .ok = .{ .family = f, .version = v } };
}

comptime {
    // The family list in `family` is the table's, in order.
    var names: []const u8 = "";
    for (recipe.RECIPES, 0..) |r, i| names = names ++ (if (i > 0) ", " else "") ++ r.family;
    assert(std.mem.eql(u8, names, "sky130, gf180mcu, ihp-sg13g2, freepdk45, asap7"));
}

test {
    // Importing `config` links its C Lua, whose callbacks live in `Config.load`'s files.
    _ = &config.Config.load;
    _ = @import("test_unit.zig");
    _ = @import("test_manifest.zig");
    _ = @import("test_install.zig");
    _ = @import("test_remote.zig");
    _ = @import("test_flow.zig");
    _ = @import("test_flow_kits.zig");
    _ = @import("test_flow_remote.zig");
    _ = @import("test_job.zig");
}
