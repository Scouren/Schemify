//! One PDK command on a lent task, for the store's PDKs tab: `parse` then `ops.run` with an
//! `install.Watch` that leaves the step the install has reached in a mailbox the frame reads, then
//! the project's installs read again as the tab's rows. The session creates the job, starts `run`
//! on a task, polls `done` and `step`, reads `out`, and destroys it.
//!
//! Memory: the job's arena owns every text (its inputs are copied in). The mailbox is the
//! only state both threads touch (`mutex`; `done` is the release flag). Failure: a refusal
//! is `out.message` with `failed`; running out of memory is `message = "out of memory"`.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const pdk = @import("pdk.zig");
const view = @import("../../entity/store/store.zig").view;
const project_file = @import("../spines/project_file.zig");

/// Bytes of the step line the frame shows.
pub const STEP_MAX = 160;

/// What a finished job tells the session.
pub const Out = struct {
    /// One line: the outcome's message (and its failing step's last output line).
    message: []const u8 = "",
    failed: bool = false,
    /// The project file was written (`pdk.use`, a remote refresh).
    reload: bool = false,
    /// `pdk.list_remote`: the family and its versions.
    family: []const u8 = "",
    versions: []const []const u8 = &.{},
    /// The project's installs after the command.
    installs: []const view.PdkInstall = &.{},
    remotes: []const view.PdkRemote = &.{},
    /// `pdk.prune` listing: what a confirm would remove.
    prune: []const pdk.Fv = &.{},
};

/// A command in flight. Create with `create`, free with `destroy`.
pub const Job = struct {
    gpa: Allocator,
    arena: std.heap.ArenaAllocator,
    pctx: pdk.platform.Context,
    root: []const u8,
    state: ?[]const u8,
    env: []const [2][]const u8,
    /// The plugin host's long jobs (ciel runs there); null: none.
    jobs: ?pdk.Jobs = null,
    name: []const u8,
    args: []const u8,
    /// The plan the last `pdk.prune` listing showed (a confirm removes from it); borrowed.
    plan: []const pdk.Fv = &.{},
    mutex: Io.Mutex = .init,
    step_buf: [STEP_MAX]u8 = undefined,
    step_len: u8 = 0,
    done: std.atomic.Value(bool) = .init(false),
    task: ?Io.Future(void) = null,
    out: Out = .{},

    /// The step line now, copied into `buf`.
    pub fn step(j: *Job, buf: *[STEP_MAX]u8) []const u8 {
        j.mutex.lockUncancelable(j.pctx.io);
        defer j.mutex.unlock(j.pctx.io);
        @memcpy(buf[0..j.step_len], j.step_buf[0..j.step_len]);
        return buf[0..j.step_len];
    }

    /// Waits for the task and frees the job.
    pub fn destroy(j: *Job) void {
        if (j.task) |*t| t.await(j.pctx.io);
        const gpa = j.gpa;
        j.arena.deinit();
        gpa.destroy(j);
    }
};

/// What a job runs: command `name` (`pdk.install`, …; empty: only read the installs) with
/// `args` (line-record values) in the project at absolute `root`, `env` set over the
/// inherited one (`pdk.rootEnv` of the user's kit paths).
pub const Args = struct {
    pctx: *const pdk.platform.Context,
    root: []const u8,
    state: ?[]const u8 = null,
    env: []const [2][]const u8 = &.{},
    jobs: ?pdk.Jobs = null,
    name: []const u8 = "",
    args: []const u8 = "",
};

/// A job for `x`; every text is copied.
pub fn create(gpa: Allocator, x: Args) Allocator.Error!*Job {
    assert(std.fs.path.isAbsolute(x.root));
    assert(x.name.len == 0 or std.mem.startsWith(u8, x.name, "pdk."));
    const j = try gpa.create(Job);
    errdefer gpa.destroy(j);
    j.* = .{
        .gpa = gpa,
        .arena = .init(gpa),
        .pctx = x.pctx.*,
        .root = "",
        .state = null,
        .env = &.{},
        .jobs = x.jobs,
        .name = "",
        .args = "",
    };
    errdefer j.arena.deinit();
    const a = j.arena.allocator();
    j.root = try a.dupe(u8, x.root);
    j.state = if (x.state) |s| try a.dupe(u8, s) else null;
    const own = try a.alloc([2][]const u8, x.env.len);
    for (own, x.env) |*o, kv| o.* = .{ try a.dupe(u8, kv[0]), try a.dupe(u8, kv[1]) };
    j.env = own;
    j.name = try a.dupe(u8, x.name);
    j.args = try a.dupe(u8, x.args);
    assert(!j.done.load(.acquire));
    return j;
}

/// The task: runs the command, reads the installs, raises `done`.
pub fn run(j: *Job) void {
    defer j.done.store(true, .release);
    j.out = work(j) catch .{ .message = "out of memory", .failed = true };
    assert(j.out.message.len > 0 or j.name.len == 0);
}

fn work(j: *Job) Allocator.Error!Out {
    assert(!j.done.load(.acquire));
    assert(j.root.len > 0);
    const a = j.arena.allocator();
    const c: pdk.Ctx = .{
        .p = &j.pctx,
        .root = j.root,
        .state = j.state,
        .env = j.env,
        .jobs = j.jobs,
    };
    var out: Out = .{};
    if (j.name.len > 0) {
        switch (try pdk.parse(a, j.name, j.args)) {
            .err => |why| {
                out.message = why;
                out.failed = true;
            },
            .ok => |parsed| {
                var op = parsed;
                if (op == .prune and op.prune != null) op = .{ .prune = j.plan };
                const o = try pdk.ops.run(&c, a, op, .{ .ctx = j, .call = tell });
                out.prune = o.prune orelse &.{};
                out.message = o.message;
                out.failed = o.failed;
                out.reload = o.reload;
                if (o.tail.len > 0 and o.failed) out.message = try std.fmt.allocPrint(
                    a,
                    "{s} ({s})",
                    .{ o.message, o.tail[o.tail.len - 1] },
                );
                if (o.versions) |v| {
                    out.family = v.family;
                    out.versions = v.list;
                }
            },
        }
    }
    try read(j, a, &out);
    return out;
}

/// The `Watch` callback: leaves `<args>: <step>` in the mailbox.
fn tell(ctx: ?*anyopaque, p: pdk.Progress) void {
    const j: *Job = @ptrCast(@alignCast(ctx.?));
    var buf: [STEP_MAX]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, "{s}: {s}", .{ j.args, p.step }) catch buf[0..0];
    j.mutex.lockUncancelable(j.pctx.io);
    defer j.mutex.unlock(j.pctx.io);
    @memcpy(j.step_buf[0..line.len], line);
    j.step_len = @intCast(line.len);
}

/// The project's installs and its kits on servers, as the tab's rows.
fn read(j: *Job, a: Allocator, out: *Out) Allocator.Error!void {
    const s = try pdk.store.status(&j.pctx, a, j.root, j.state);
    const manifest = switch (try project_file.readOr(j.pctx.io, a, j.root)) {
        .ok => |t| t,
        .err => "",
    };
    const far = try a.alloc(view.PdkRemote, s.remotes.len);
    for (far, s.remotes) |*o, r| {
        const trusted = for (s.trusted) |t| {
            if (std.mem.eql(u8, t, r.dest)) break true;
        } else false;
        const cache = try pdk.remote.cacheDir(a, r.family);
        o.* = .{
            .family = r.family,
            .dest = r.dest,
            .models = r.models,
            .dialect = r.dialect,
            .trusted = trusted,
            .active = std.mem.indexOf(u8, manifest, cache) != null,
        };
    }
    out.remotes = far;
    const rows = try a.alloc(view.PdkInstall, s.installs.len);
    for (rows, s.installs, 0..) |*r, fv, i| r.* = .{
        .family = fv.family,
        .version = fv.version,
        .flags = .{
            .complete = s.complete.isSet(i),
            .active = has(s.active, fv),
            .locked = has(s.locked, fv),
        },
    };
    assert(rows.len == s.installs.len);
    out.installs = rows;
}

fn has(list: []const pdk.Fv, fv: pdk.Fv) bool {
    for (list) |x| if (x.eql(fv)) return true;
    return false;
}

/// The page's facts of `family`, in the words a person reads.
fn factsOf(a: Allocator, family: []const u8) Allocator.Error![]const [2][]const u8 {
    const words = [_][2][]const u8{
        .{ "node", "Node" },       .{ "supply", "Supplies" }, .{ "devices", "Devices" },
        .{ "lmin", "Length" },     .{ "wmin", "Width" },      .{ "metals", "Metals" },
        .{ "corners", "Corners" },
    };
    const all = try pdk.facts.facts(a, family);
    var out: std.ArrayList([2][]const u8) = .empty;
    for (words) |w| for (all) |f| if (std.mem.eql(u8, f.key, w[0])) {
        try out.append(a, .{ w[1], f.value });
    };
    return out.items;
}

/// The tab's family rows: every recipe, with the versions listed so far (`known`: family →
/// versions, from earlier `pdk.list_remote` answers) in `a`.
pub fn families(
    a: Allocator,
    known: []const view.PdkFamily,
) Allocator.Error![]const view.PdkFamily {
    const rows = try a.alloc(view.PdkFamily, pdk.recipe.RECIPES.len);
    for (rows, &pdk.recipe.RECIPES) |*r, *rc| {
        r.* = .{
            .family = rc.family,
            .source = @tagName(rc.source),
            .title = rc.title,
            .maker = rc.maker,
            .about = rc.about,
            .facts = try factsOf(a, rc.family),
            .pinned = pdk.recipe.pinnedVersion(rc) orelse "",
        };
        for (known) |k| if (std.mem.eql(u8, k.family, rc.family)) {
            r.versions = k.versions;
        };
    }
    assert(rows.len == pdk.recipe.RECIPES.len);
    return rows;
}
