//! `run <bench> [flags]`: plan -> expand -> design hash (gate) -> per job `deck.py` + submit ->
//! wait -> the results file on stdout, saved under the bench name the editor's history looks for.
//! The run is the `run` module's, so the netlist a simulator reads is SPRack's.
//!
//! Which simulator, with which command and where, is the window's own choice
//! (`commands/sim_pick.zig`) over what `sim_pick.zig` here reads.

const std = @import("std");
const assert = std.debug.assert;
const config = @import("../../entity/config/config.zig");
const elab = @import("../../entity/elab/elab.zig");
const platform = @import("../../interactor/platform/platform.zig");
const run_mod = @import("../../interactor/run/run.zig");
const run_entity = @import("../../entity/run/run.zig");
const spines = @import("../../interactor/spines/spines.zig");
const cli = @import("cli.zig");
const args_mod = @import("args.zig");
const design = @import("design.zig");
const choice = @import("../../interactor/commands/editor.zig").sim_pick;
const sim_pick = @import("sim_pick.zig");

const Cli = cli.Cli;

/// The verb: exit 1 when a job errored or a spec failed.
pub fn run(c: *const Cli, cfg: *const config.Config, words: []const []const u8) !u8 {
    const d = (try args_mod.design(c.a, words)) orelse return c.usageError();
    const explicit = (try design.explicitDialect(c, d.dialect)) orelse return cli.USAGE_ERROR;
    if (explicit.d) |x| if (!spines.sim.isSimulator(x)) return noSimulator(c, x);
    var o = switch (try design.openDesign(c, d.cell)) {
        .ok => |x| x,
        .code => |code| return code,
    };
    defer o.deinit();
    const t = &cfg.table;
    const root = try spines.load.projectRoot(c.context(), c.a, c.cwd, d.cell);
    const got = try sim_pick.rig(c, cfg, root, d.trust);
    for (try sim_pick.stale(c, t)) |n| try c.err.print("warning: {s}\n", .{n});
    const picked = try choice.pickFor(&c.ctx, c.a, &got.rig, &o.project, explicit.d);
    if (picked == .err or run_mod.tools.builtin(picked.ok.desc.name) == null) {
        for (got.notes) |n| try c.err.print("{s}\n", .{n});
    }
    const it = switch (picked) {
        .ok => |x| x,
        .err => |e| return design.fail(c, try fmtA(c.a, "run: {s}", .{e}), cli.DESIGN_ERROR),
    };
    const lib_dirs = try c.a.alloc([]const u8, o.lib_dir.len);
    for (lib_dirs, o.lib_dir) |*x, y| x.* = y orelse root;
    const env = try design.envFor(c, t);
    if (!try openConfigs(c, &o, d.configs, env, run_mod.prepare.emitDialect(it.desc))) return 1;
    var in: run_mod.prepare.Design = .{ .project = &o.project, .top = o.top, .env = env };
    in.dirs = try cornerDirs(c, d.cell, root);
    const start: run_mod.spine.Start = .{
        .design = in,
        .select = .{
            .configs = d.configs,
            .corners = d.corners,
            .sweeps = d.sweeps,
            .montecarlo = d.montecarlo,
            .overrides = d.sets,
        },
        .cfg = .{
            .sim = it.desc,
            .command = it.command,
            .host = if (it.remote) |r| r.host else null,
            .send_models = if (it.remote) |r| r.send_models else false,
            .python_path = it.python_path,
            .openvaf = got.rig.openvaf,
            .dir = "",
            .lib_dirs = lib_dirs,
            .workers = d.jobs orelse workers(it.remote != null),
        },
        .root = root,
    };
    var r = switch (try run_mod.Run.start(c.context(), c.a, start)) {
        .ok => |r| r,
        .err => |e| return design.fail(c, e, cli.DESIGN_ERROR),
    };
    defer r.deinit(c.ctx.gpa);
    _ = try r.submitNext(c.ctx.gpa, in, @intCast(r.jobs.len()));
    try r.runner.wait(&r.plan, &r.jobs, &r.results, &r.finished);
    assert(r.idle()); // wait returns with every job finished
    return finish(c, &o, &r, d.cell);
}

// ---- private ----

/// Where relative corner paths (`lib ${PDK_MODELS} tt` of an installed kit) resolve: a job runs in
/// its own directory, so they are made absolute first.
fn cornerDirs(c: *const Cli, bench: []const u8, root: []const u8) !run_mod.sources.Dirs {
    const abs = try platform.paths.absolute(c.a, c.cwd, bench);
    return .ofBench(abs, try platform.paths.absolute(c.a, c.cwd, root));
}

fn noSimulator(c: *const Cli, d: elab.Dialect) !u8 {
    assert(!spines.sim.isSimulator(d));
    try c.err.print("run: no simulator for `{s}` (ngspice espice xyce ltspice spectre " ++
        "hspice)\n", .{d.asStr()});
    return cli.USAGE_ERROR;
}

/// Elaborates the bench under each selected config (the default when none), so every cell a job
/// reaches is open before the design gate. False after printing why one did not elaborate.
fn openConfigs(
    c: *const Cli,
    o: *spines.Opened,
    configs: []const []const u8,
    env: []const @import("../../entity/doc/doc.zig").Assignment,
    dialect: elab.Dialect,
) !bool {
    assert(configs.len < 1 << 16);
    const none = [_]?[]const u8{null};
    var named: std.ArrayList(?[]const u8) = .empty;
    for (configs) |x| try named.append(c.a, x);
    const views: []const ?[]const u8 = if (configs.len == 0) &none else named.items;
    for (views) |v| {
        const req: elab.Request = .{ .config = v, .env = env, .dialect = dialect };
        _ = (try design.elaborateAll(c, o, req)) orelse return false;
    }
    assert(views.len >= 1);
    return true;
}

fn fmtA(a: std.mem.Allocator, comptime f: []const u8, args: anytype) ![]const u8 {
    return std.fmt.allocPrint(a, f, args);
}

/// Saves the run, prints the results file and each job error; the exit code.
fn finish(c: *const Cli, o: *const spines.Opened, r: *run_mod.Run, cell: []const u8) !u8 {
    assert(cell.len > 0);
    assert(r.idle());
    const abs = try platform.paths.absolute(c.a, c.cwd, cell);
    const bench = (try spines.open.benchName(c.a, &o.project, o.lib_dir, abs)) orelse
        std.fs.path.stem(cell);
    switch (try r.save(c.ctx.io, c.a, bench)) {
        .ok => {},
        .err => |e| try c.err.print("results: {s}\n", .{e}),
    }
    var text: std.ArrayList(u8) = .empty;
    try run_entity.results_file.write(c.a, &r.jobs, &r.results, &text);
    try c.out.writeAll(text.items);
    const res = &r.results;
    for (res.error_job.items, res.error_message.items) |j, m| {
        try c.err.print("job {d}: {s}\n", .{ j, m });
    }
    var spec_fail = false;
    for (0..r.jobs.len()) |j| for (0..res.specs.len) |s| {
        spec_fail = spec_fail or res.passOf(@intCast(j), @intCast(s)) == .fail;
    };
    const failed = res.error_job.items.len > 0;
    return if (failed or spec_fail) cli.DESIGN_ERROR else cli.OK;
}

/// The default: the available parallelism, 1..1024, at most 8 on a remote host.
fn workers(remote: bool) u16 {
    const n = std.Thread.getCpuCount() catch 1;
    const top: usize = if (remote) 8 else 1024;
    return @intCast(std.math.clamp(n, 1, top));
}
