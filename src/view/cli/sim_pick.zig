//! What a `run` knows of the simulators: the window's choice (`commands/sim_pick.zig`) over a rig
//! read for this call: the user's rows, SPRack's directory, and the wrapper packages (the user's
//! installed `simulator` packages granted `run_python`, plus a trusted project's, pinned by hash in
//! its lockfile). A project is trusted when its lockfile's digest is in
//! `<state>/trusted-projects`; `run --trust` records it.
//!
//! ponytail: the trusted digest covers the project lockfile only (what pins its wrappers); the
//! window's covers the init file, its modules and every package spec.

const std = @import("std");
const assert = std.debug.assert;
const config = @import("../../entity/config/config.zig");
const editor = @import("../../interactor/commands/editor.zig");
const packages = @import("../../interactor/packages/packages.zig");
const platform = @import("../../interactor/platform/platform.zig");
const run_mod = @import("../../interactor/run/run.zig");
const cli = @import("cli.zig");
const pack_cmd = @import("pack_cmd.zig");

const Cli = cli.Cli;
const choice = editor.sim_pick;

/// The trusted digests' file in the state directory.
pub const TRUSTED_FILE = "trusted-projects";
/// Digests kept; trusting one more drops the oldest.
const TRUSTED_MAX = 1024;

/// The rig, and what to say of the wrappers when the run needs one.
const Got = struct { rig: choice.Rig, notes: []const []const u8 };

/// The rig for a run of the project at `root`; `trust` records the project as trusted first.
pub fn rig(c: *const Cli, cfg: *const config.Config, root: []const u8, trust: bool) !Got {
    assert(root.len > 0);
    var r = choice.rigOf(&cfg.table);
    r.sprack = try platform.toolpath.pythonDir(&c.ctx, c.a, c.exe);
    const git = pack_cmd.git(c, cfg);
    const user = switch (try pack_cmd.userPaths(c, cfg)) {
        .ok => |p| p,
        .err => null,
    };
    const proj = try packages.Paths.project(c.a, root, git);
    const trusted = try trustProject(c, proj.lock, trust);
    const w = try packages.wrappers(
        c.context(),
        c.a,
        cfg.table.packs.items,
        if (user) |*u| u else null,
        if (trusted) .{ .paths = proj } else null,
        .simulator,
    );
    const inst = try c.a.alloc(run_mod.wrappers.Installed, w.installed.len);
    for (inst, w.installed) |*x, y| x.* = .{ .name = y.name, .dir = y.dir };
    r.wrappers = try run_mod.wrappers.discover(c.ctx.io, c.a, inst, w.consented);
    var notes: std.ArrayList([]const u8) = .empty;
    try notes.ensureTotalCapacity(c.a, w.notes.len + r.wrappers.refused.len + 1);
    for ([_][]const []const u8{ w.notes, r.wrappers.refused }) |list| for (list) |n| {
        notes.appendAssumeCapacity(try std.fmt.allocPrint(c.a, "warning: {s}", .{n}));
    };
    if (!trusted and platform.fs.exists(c.ctx.io, proj.lock)) {
        notes.appendAssumeCapacity("note: the project's wrappers stay off until it is trusted " ++
            "(run --trust)");
    }
    return .{ .rig = r, .notes = notes.items };
}

/// One note per local row whose program is gone: ``schemify.sim("<d>"): <path> does not exist;
/// running `<default>` from PATH``.
pub fn stale(c: *const Cli, t: *const config.Table) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (config.table.SimKind.SIMULATORS) |k| {
        const s = t.sim(k) orelse continue;
        if (!choice.stale(&c.ctx, s.path)) continue;
        try out.append(c.a, try std.fmt.allocPrint(
            c.a,
            "schemify.sim(\"{s}\"): {s} does not exist; running `{s}` from PATH",
            .{ k.word(), s.path, config.programs.program(k).binary },
        ));
    }
    return out.items;
}

// ---- private ----

/// Whether the project lockfile at `lock` is trusted; `trust` adds its digest first.
fn trustProject(c: *const Cli, lock: []const u8, trust: bool) !bool {
    const io = c.ctx.io;
    const bytes = switch (try platform.fs.read(io, c.a, lock)) {
        .ok => |b| b,
        .err => return false, // no project lockfile: no project wrappers
    };
    const digest = packages.sha256Hex(bytes);
    const state = (try platform.env.stateDir(c.context(), c.a)) orelse return false;
    const file = try std.fs.path.join(c.a, &.{ state, TRUSTED_FILE });
    const old = switch (try platform.fs.read(io, c.a, file)) {
        .ok => |b| b,
        .err => "",
    };
    var lines = std.mem.tokenizeScalar(u8, old, '\n');
    var kept: std.ArrayList([]const u8) = .empty;
    var found = false;
    while (lines.next()) |l| {
        if (std.mem.eql(u8, l, &digest)) found = true else try kept.append(c.a, l);
    }
    if (!trust) return found;
    try kept.append(c.a, &digest);
    const from = kept.items.len -| TRUSTED_MAX;
    var out: std.ArrayList(u8) = .empty;
    for (kept.items[from..]) |l| try out.print(c.a, "{s}\n", .{l});
    if (try platform.fs.writeAtomic(io, c.a, file, out.items)) |e| {
        try c.err.print("warning: trusted projects: {s}\n", .{e});
    }
    assert(kept.items.len >= 1);
    return true;
}
