//! `run(ctx, op)`: one function per `Op`. The status is read first; a reference list that did not
//! read refuses every delete. Every outcome has a non-empty message, and none quotes a kit byte (an
//! export's tool output is never shown).

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const platform = @import("../platform/platform.zig");
const Res = platform.Res;
const pdk = @import("pdk.zig");
const recipe = @import("recipe.zig");
const store = @import("store.zig");
const install = @import("install.zig");
const manifest = @import("manifest.zig");
const remote = @import("remote.zig");
const RustLines = @import("../../abi/abi.zig").text.RustLines;
const scan = @import("scan.zig");
const project_file = @import("../spines/project_file.zig");
const Ctx = pdk.Ctx;
const Op = pdk.Op;
const Outcome = pdk.Outcome;
const Fv = store.Fv;
const Status = store.Status;

/// Runs `op` (from `pdk.parse`) in `c`, blocking on its programs, telling `watch` an
/// install's steps as they start.
pub fn run(c: *const Ctx, a: Allocator, op: Op, watch: install.Watch) Allocator.Error!Outcome {
    const s = try store.status(c.p, a, c.root, c.state);
    if (s.problem) |why| if (op == .remove or (op == .prune and op.prune != null))
        return fail(try std.fmt.allocPrint(a, "refused: the references do not read ({s})", .{why}));
    const out: Outcome = switch (op) {
        .list_remote => |f| try listRemote(c, a, f),
        .install => |x| blk: {
            const r = recipe.recipe(x.fv.family).?;
            const steps = try install.installSteps(a, r, x.fv.version, x.local);
            break :blk try installed(a, x.fv, try install.runSteps(c, a, x.fv, steps, watch));
        },
        .sync => |x| blk: {
            const r = recipe.recipe(x.fv.family).?;
            const steps = try install.syncSteps(a, r, x.fv.version, x.dest);
            break :blk try installed(a, x.fv, try install.runSteps(c, a, x.fv, steps, watch));
        },
        .use => |fv| try useVersion(c, a, &s, fv),
        .remove => |fv| if (store.removeRefusal(fv, s.active, s.locked)) |why|
            fail(
                try std.fmt.allocPrint(
                    a,
                    "pdk.remove {s} {s}: refused: {s}",
                    .{ fv.family, fv.version, why },
                ),
            )
        else
            done(try removeBatch(c, a, &s, &.{fv})),
        .prune => |listed| try prune(c, a, &s, listed),
        .@"export" => |x| done(try exportOp(c, a, &s, x.fv, x.to)),
        .remote_add => |r| done(try scan.add(c, a, s.remotes, r)),
        .trust => |f| done(switch (try record(a, &s, f)) {
            .ok => |r| try scan.trust(c, a, s.trusted, &r),
            .err => |e| .{ .err = e },
        }),
        .refresh => |f| blk: {
            const r = switch (try record(a, &s, f)) {
                .ok => |r| try scan.refresh(c, a, s.trusted, &r),
                .err => |e| Res([]const u8){ .err = e },
            };
            var o = done(r);
            o.reload = r == .ok;
            break :blk o;
        },
        .forget => |f| switch (try scan.forget(c, a, f)) {
            .ok => |x| .{ .message = x.message, .reload = x.reload },
            .err => |e| fail(e),
        },
    };
    assert(out.message.len > 0);
    return out;
}

fn fail(message: []const u8) Outcome {
    return .{ .message = message, .failed = true };
}

fn done(r: Res([]const u8)) Outcome {
    return switch (r) {
        .ok => |m| .{ .message = m },
        .err => |m| fail(m),
    };
}

fn record(a: Allocator, s: *const Status, f: []const u8) Allocator.Error!Res(remote.Remote) {
    for (s.remotes) |r| if (std.mem.eql(u8, r.family, f)) return .{ .ok = r };
    return .{
        .err = try std.fmt.allocPrint(
            a,
            "{s}: no such record in " ++ remote.REMOTES ++ " (pdk.remote.add)",
            .{f},
        ),
    };
}

fn last(lines: []const []const u8) []const u8 {
    return if (lines.len > 0) lines[lines.len - 1] else "";
}

/// `pdk.list_remote`: ciel's versions, or a git/url family's pinned one (nothing spawned).
fn listRemote(c: *const Ctx, a: Allocator, f: []const u8) Allocator.Error!Outcome {
    assert(f.len > 0);
    const r = recipe.recipe(f).?;
    if (recipe.pinnedVersion(r)) |pin| {
        const from: []const u8 = if (r.source == .git) "git" else "url";
        return .{
            .message = try std.fmt.allocPrint(a, "{s}: the pinned {s} version", .{ f, from }),
            .versions = .{ .family = f, .list = try a.dupe([]const u8, &.{pin}) },
        };
    }
    const out = switch (try c.job(a, "pdk.fetch", try recipe.lsRemoteArgs(a, r), .{})) {
        .ok => |j| j.output,
        .err => |why| {
            const m = try std.fmt.allocPrint(a, "ciel ls-remote {s}: {s}", .{ f, why });
            return fail(std.mem.trimEnd(u8, m, " \t\r\n"));
        },
    };
    const v = try recipe.parseVersions(a, out, pdk.VERSIONS_MAX);
    return .{
        .message = try std.fmt.allocPrint(a, "{d} {s} versions", .{ v.len, f }),
        .versions = .{ .family = f, .list = v },
    };
}

/// The outcome of install `fv`'s steps.
fn installed(a: Allocator, fv: Fv, ran: ?install.Failure) Allocator.Error!Outcome {
    const f, const v = .{ fv.family, fv.version };
    const failure = ran orelse return .{ .message = try std.fmt.allocPrint(
        a,
        "installed {0s} {1s}: Use in this project (pdk.use) makes it the kit here",
        .{ f, v },
    ) };
    const m = try std.fmt.allocPrint(a, "pdk.install {s} {s}: {s} failed ({s}) {s}", .{
        f, v, failure.step, failure.what, last(failure.tail),
    });
    return .{ .message = std.mem.trimEnd(u8, m, " \t\r\n"), .failed = true, .tail = failure.tail };
}

/// `pdk.use`: refused unless `STATE` is `ok`; reads the kit root and the install's library
/// manifest, and rewrites the project file in one write.
fn useVersion(c: *const Ctx, a: Allocator, s: *const Status, fv: Fv) Allocator.Error!Outcome {
    assert(fv.family.len > 0);
    assert(s.installs.len == s.complete.bit_length);
    const f, const v = .{ fv.family, fv.version };
    if (!s.isComplete(fv))
        return fail(
            try std.fmt.allocPrint(
                a,
                "pdk.use {s} {s}: refused: not installed (STATE is not ok)",
                .{ f, v },
            ),
        );
    const dir = try store.versionDir(a, fv);
    var root = try kitRoot(c, a, dir);
    // A kit the user keeps where their own config says: the manifest names the variable.
    const var_name = try pdk.pdkRootVar(a, f);
    for (c.env) |kv| if (std.mem.eql(u8, kv[0], var_name) and std.mem.eql(u8, kv[1], root)) {
        root = try std.fmt.allocPrint(a, "${{{s}}}", .{var_name});
    };
    const lib = try c.path(a, try std.fmt.allocPrint(a, "{s}/lib", .{dir}));
    const import = switch (try project_file.read(c.p.io, a, lib)) {
        .ok => |b| b orelse return fail(try std.fmt.allocPrint(
            a,
            "pdk.use {s} {s}: no import manifest (install it again)",
            .{ f, v },
        )),
        .err => |e| return fail(try std.fmt.allocPrint(a, "pdk.use {s} {s}: {s}", .{ f, v, e })),
    };
    const m = switch (try project_file.readOr(c.p.io, a, c.root)) {
        .ok => |t| t,
        .err => |e| return fail(try std.fmt.allocPrint(a, "pdk.use: {s}", .{e})),
    };
    const t = switch (try manifest.useManifest(a, m, import, recipe.recipe(f).?, dir, root)) {
        .ok => |t| t,
        .err => |e| return fail(try std.fmt.allocPrint(a, "pdk.use: {s}", .{e})),
    };
    if (try project_file.write(c.p.io, a, c.root, t)) |e|
        return fail(try std.fmt.allocPrint(a, "pdk.use {s} {s}: {s}", .{ f, v, e }));
    return .{
        .message = try std.fmt.allocPrint(a, "using {s} {s} (project reloaded)", .{ f, v }),
        .reload = true,
    };
}

/// A synced install's path on its host (`HOST`), a `local` install's path (`ROOT`), else
/// the install's own `root/`.
fn kitRoot(c: *const Ctx, a: Allocator, dir: []const u8) Allocator.Error![]const u8 {
    const host = try store.readOr(c.p, a, c.root, try std.fmt.allocPrint(a, "{s}/HOST", .{dir}));
    var hl = RustLines{ .rest = host };
    if (hl.next()) |l| {
        const d = std.mem.trim(u8, l, " \t\r\x0b\x0c");
        if (std.mem.indexOfScalar(u8, d, ':')) |at| return d[at + 1 ..];
    }
    const at = try store.readOr(c.p, a, c.root, try std.fmt.allocPrint(a, "{s}/ROOT", .{dir}));
    var rl = RustLines{ .rest = at };
    if (rl.next()) |l| {
        const p = std.mem.trim(u8, l, " \t\r\x0b\x0c");
        if (p.len > 0) return p;
    }
    return std.fmt.allocPrint(a, "{s}/root", .{dir});
}

/// `pdk.prune`: lists the unreferenced installs, or removes those of `listed` still
/// unreferenced.
fn prune(
    c: *const Ctx,
    a: Allocator,
    s: *const Status,
    listed: ?[]const Fv,
) Allocator.Error!Outcome {
    assert(s.installs.len <= store.INSTALLS_MAX);
    var plan: std.ArrayList(Fv) = .empty;
    for (
        try store.prunePlan(a, s.installs, s.active, s.locked),
    ) |i| try plan.append(a, s.installs[i]);
    if (listed) |l| {
        var go: std.ArrayList(Fv) = .empty;
        for (plan.items) |x| if (store.indexOf(l, x) != null) try go.append(a, x);
        if (go.items.len == 0) return .{ .message = "nothing to prune" };
        return done(try removeBatch(c, a, s, go.items));
    }
    if (plan.items.len == 0) return .{
        .message = "pdk.prune: nothing to remove",
        .prune = plan.items,
    };
    const list = try joinFv(a, plan.items);
    return .{
        .message = try std.fmt.allocPrint(
            a,
            "pdk.prune: would remove {s}; run pdk.prune confirm",
            .{list},
        ),
        .prune = plan.items,
    };
}

fn joinFv(a: Allocator, rows: []const Fv) Allocator.Error![]const u8 {
    var t: std.ArrayList(u8) = .empty;
    for (
        rows,
        0..,
    ) |fv, i| try t.print(a, "{s}{s} {s}", .{ if (i > 0) ", " else "", fv.family, fv.version });
    assert(rows.len == 0 or t.items.len > 0);
    return t.items;
}

/// Removes each version directory of `list` (never a `local` kit), then rewrites the index
/// without them.
fn removeBatch(
    c: *const Ctx,
    a: Allocator,
    s: *const Status,
    list: []const Fv,
) Allocator.Error!Res([]const u8) {
    assert(list.len > 0);
    var removed: std.ArrayList(Fv) = .empty;
    for (list) |fv| {
        assert(store.removeRefusal(fv, s.active, s.locked) == null);
        const dir = try c.path(a, try store.versionDir(a, fv));
        if (try install.removeAll(c, a, dir)) |e|
            return .{
                .err = try std.fmt.allocPrint(
                    a,
                    "pdk.remove {s} {s}: {s}",
                    .{ fv.family, fv.version, e },
                ),
            };
        try removed.append(a, fv);
    }
    var rows: std.ArrayList(Fv) = .empty;
    for (s.installs) |x| if (store.indexOf(removed.items, x) == null) try rows.append(a, x);
    const t = try store.writeIndex(a, rows.items);
    if (try platform.fs.writeAtomic(
        c.p.io,
        a,
        try c.path(a, store.INDEX),
        t,
    )) |e| return .{ .err = e };
    return .{ .ok = try std.fmt.allocPrint(a, "removed {s}", .{try joinFv(a, removed.items)}) };
}

/// `pdk.export`: refused for a remote family or an incomplete install; asks the plugin's
/// export into `<dir>/export/`. The tool's output stays unshown: it reads the kit.
fn exportOp(
    c: *const Ctx,
    a: Allocator,
    s: *const Status,
    fv: Fv,
    to: []const u8,
) Allocator.Error!Res([]const u8) {
    assert(to.len > 0);
    assert(fv.family.len > 0);
    const f, const v = .{ fv.family, fv.version };
    const refusal = try exportRefusal(a, s, fv);
    if (refusal) |why| return .{
        .err = try std.fmt.allocPrint(a, "pdk.export {s} {s}: refused: {s}", .{ f, v, why }),
    };
    const r = recipe.recipe(f).?;
    const dir = try store.versionDir(a, fv);
    const model = recipe.contains(&recipe.MODEL_DIALECTS, to);
    const cap = if (model) "pdk.models" else recipe.exportCapability(to);
    const args = if (model)
        try recipe.modelsExportArgs(a, r, dir, try kitRoot(c, a, dir), to)
    else
        try recipe.exportArgs(a, r, dir, to);
    // pdk.models: written, or written with notes (losses); an export: written.
    const ran = switch (try c.job(a, cap, args, .{})) {
        .ok => |d| d,
        .err => |why| return .{
            .err = try std.fmt.allocPrint(a, "pdk.export {s} {s}: {s}", .{ f, v, why }),
        },
    };
    if (!ran.notes) return .{
        .ok = try std.fmt.allocPrint(a, "exported {s} {s} into {s}/export", .{ f, v, dir }),
    };
    return .{ .ok = try std.fmt.allocPrint(
        a,
        "exported {s} {s} into {s}/export, with losses (lines interop could not read, or files " ++
            "the kit lacks)",
        .{ f, v, dir },
    ) };
}

/// Why `pdk.export` of `fv` is refused: a remote family, not a local install, or not
/// complete; null when it may run.
fn exportRefusal(a: Allocator, s: *const Status, fv: Fv) Allocator.Error!?[]const u8 {
    assert(fv.family.len > 0);
    for (s.remotes) |*r| if (std.mem.eql(u8, r.family, fv.family)) return try std.fmt.allocPrint(
        a,
        "a remote family is never exported (its kit stays on {s})",
        .{r.host()},
    );
    if (recipe.recipe(fv.family) == null or !recipe.validVersion(fv.version))
        return "not a local install";
    if (!s.isComplete(fv)) return "not installed (STATE is not ok)";
    return null;
}
