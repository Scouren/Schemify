//! What the window tells the editor about simulators (`editor.sim_pick.Rig`): the user's
//! sim and host rows, the consented simulator wrapper packages (VACASK), SPRack's directory
//! for the deck step, the environment `${NAME}` reads (the process's and the PDK roots')
//! and the workers a run may use. Read once at start, as the CLI's `run` reads them per
//! call (`view/cli/run_cmd.zig`, `sim_pick.zig`). Texts live in the caller's arena `a`.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const config = @import("entity/config/config.zig");
const doc = @import("entity/doc/doc.zig");
const editor = @import("interactor/commands/editor.zig");
const packages = @import("interactor/packages/packages.zig");
const pdk = @import("interactor/pdk/pdk.zig");
const platform = @import("interactor/platform/platform.zig");
const run = @import("interactor/run/run.zig");
const spines = @import("interactor/spines/spines.zig");

/// Jobs one window runs at once at most (the CLI's default is every core).
pub const WORKERS_MAX = 8;

/// The rig for the user config `cfg` (null: no rows); `exe` is this program's path, where
/// SPRack's `python/` directory is looked for.
pub fn make(
    ctx: *const platform.Context,
    a: Allocator,
    cfg: ?*const config.Config,
    exe: ?[]const u8,
) Allocator.Error!editor.sim_pick.Rig {
    var rig: editor.sim_pick.Rig = if (cfg) |c| editor.sim_pick.rigOf(&c.table) else .{};
    rig.env = try environment(ctx, a, if (cfg) |c| &c.table else null);
    rig.sprack = try platform.toolpath.pythonDir(ctx, a, exe);
    const cpus = std.Thread.getCpuCount() catch 1;
    rig.keeper = exe orelse "";
    rig.workers = @intCast(std.math.clamp(cpus, 1, WORKERS_MAX));
    if (cfg) |c| rig.wrappers = try wrappers(ctx, a, c);
    assert(rig.workers >= 1);
    return rig;
}

/// The process environment with the PDK roots' variables added where the process has none.
fn environment(
    ctx: *const platform.Context,
    a: Allocator,
    table: ?*const config.Table,
) Allocator.Error![]const doc.Assignment {
    const base = try spines.envPairs(a, ctx.environ);
    const t = table orelse return base;
    var out: std.ArrayList(doc.Assignment) = try .initCapacity(a, base.len + t.pdk_roots.items.len);
    out.appendSliceAssumeCapacity(base);
    for (try pdk.rootEnv(a, t.pdk_roots.items)) |kv| {
        const have = for (base) |b| {
            if (std.mem.eql(u8, b.name, kv[0])) break true;
        } else false;
        if (!have) try out.append(a, .{ .name = kv[0], .value = kv[1] });
    }
    std.mem.sortUnstable(doc.Assignment, out.items, {}, lessName);
    return out.items;
}

fn lessName(_: void, x: doc.Assignment, y: doc.Assignment) bool {
    return std.mem.order(u8, x.name, y.name) == .lt;
}

/// The consented `simulator` packages of the user's lockfile (none without a config root).
fn wrappers(
    ctx: *const platform.Context,
    a: Allocator,
    cfg: *const config.Config,
) Allocator.Error!run.wrappers.Found {
    const none: run.wrappers.Found = .{ .descs = &.{}, .python_path = &.{}, .refused = &.{} };
    const root = cfg.root orelse return none;
    const where = platform.env.dirEnv(ctx);
    const data = switch (config.dirs.stdpath(a, .data, platform.env.os, where) catch return none) {
        .ok => |d| d,
        .err => return none,
    };
    const paths = switch (try packages.Paths.user(a, root, data, "git")) {
        .ok => |p| p,
        .err => return none,
    };
    const w = try packages.wrappers(ctx, a, cfg.table.packs.items, &paths, null, .simulator);
    const inst = try a.alloc(run.wrappers.Installed, w.installed.len);
    for (inst, w.installed) |*i, x| i.* = .{ .name = x.name, .dir = x.dir };
    return run.wrappers.discover(ctx.io, a, inst, w.consented);
}
