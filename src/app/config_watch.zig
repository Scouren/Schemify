//! The person's config while the window is open: `init.lua` and every file under `lua/` are looked
//! at once a second, and a change takes effect, whoever made it. The whole config is loaded anew
//! beside the running one. One that reports an error is thrown away and the person told where it
//! is; one that loads takes the other's place: its options, keys, commands and hooks at once, its
//! plugins through the plugin host (`hot.zig`), a trusted project's own config over it again.
//!
//! What a config asks for as it is read (`schemify.cmd`, `schemify.notify`) is for the start and is
//! not done again; neither are its `load` hooks. The app's own writes are applied without a word.
//! Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const config = @import("../entity/config/config.zig");
const editor = @import("../interactor/commands/editor.zig");
const plugin_host = @import("../interactor/plugin/bridge/bridge.zig");
const platform = @import("../interactor/platform/platform.zig");
const setup = @import("../interactor/chat/setup.zig");
const listing = @import("../interactor/store/listing.zig");
const Screen = @import("../app.zig").Screen;

const Editor = editor.Editor;
const Seen = struct { path: []const u8, hash: u64 };

/// What the watch keeps; it lives as long as the screen.
pub const Watch = struct {
    /// What the start ran: the user's init file, or another (`-u`).
    start: config.Startup,
    build: config.options.Build,
    /// The files as they were read last, by path; in `seen_arena`.
    seen: []const Seen = &.{},
    seen_arena: std.heap.ArenaAllocator,
    /// The stamp of the folder when it was looked at last.
    stamp: u64 = 0,
    next_ms: u64 = 0,
    /// The configs of before, whose texts others still hold, and what the policy says.
    // ponytail: a few hundred KB a change, until the window closes; copy the texts out of the
    // config where they are kept if somebody edits all day.
    keep: std.heap.ArenaAllocator,
    old: std.ArrayList(*config.Config) = .empty,

    /// Frees what the watch keeps.
    pub fn deinit(w: *Watch) void {
        for (w.old.items) |c| c.deinit();
        w.keep.deinit();
        w.seen_arena.deinit();
    }
};

/// Starts the watch of the config `s.ed` runs; none without a config directory.
pub fn begin(s: *Screen, start: config.Startup, build: config.options.Build) !void {
    assert(s.config_watch == null);
    const cfg = s.ed.cfg orelse return;
    const ctx = s.ctx orelse return;
    if (start == .clean or cfg.root == null) return;
    s.config_watch = .{
        .start = start,
        .build = build,
        .keep = .init(s.gpa),
        .seen_arena = .init(s.gpa),
    };
    const w = &s.config_watch.?;
    w.stamp = try stampOf(ctx, w, s.arena.allocator(), cfg.root.?);
    _ = try changes(ctx, w, s.arena.allocator(), cfg.root.?);
}

/// Once a second: applies a change of the config's files.
pub fn look(s: *Screen) !void {
    const w = if (s.config_watch) |*x| x else return;
    const e = &s.ed;
    if (e.now_ms < w.next_ms) return;
    w.next_ms = e.now_ms + editor.disk.LOOK_MS;
    const ctx = s.ctx orelse return;
    const root = e.cfg.?.root orelse return;
    const a = s.arena.allocator();
    const stamp = try stampOf(ctx, w, a, root);
    if (stamp == w.stamp) return;
    w.stamp = stamp;
    const names = try changes(ctx, w, a, root);
    if (names.len == 0) return; // written again as it was
    const own = e.now_ms -| e.config_written_ms < OWN_MS and e.config_written_ms > 0;
    e.config_written_ms = 0;
    if (own and onlyTables(names)) return; // the running config has what the app wrote
    try reload(s, w, ctx, a, if (own) null else names);
}

/// How long a write of the app's own explains a change, ms.
const OWN_MS = 5_000;

/// Whether `names` are all files the app keeps in step with the running config as it writes them.
fn onlyTables(names: []const []const u8) bool {
    const own = [_][]const u8{ config.settings.FILE, config.tools.FILE, config.layout.FILE };
    for (names) |n| {
        for (own) |o| {
            if (std.mem.eql(u8, n, o)) break;
        } else return false;
    }
    return true;
}

fn initPath(w: *const Watch, a: Allocator, root: []const u8) Allocator.Error![]const u8 {
    return switch (w.start) {
        .file => |f| f,
        else => std.fs.path.join(a, &.{ root, "init.lua" }),
    };
}

/// A number that changes when a file of the config does, comes or goes.
fn stampOf(
    ctx: *const platform.Context,
    w: *const Watch,
    a: Allocator,
    root: []const u8,
) Allocator.Error!u64 {
    var h = std.hash.Wyhash.init(0);
    var paths: std.ArrayList([]const u8) = .empty;
    try paths.append(a, try initPath(w, a, root));
    const dir = try std.fs.path.join(a, &.{ root, "lua" });
    if (platform.fs.isDir(ctx.io, dir)) {
        try platform.fs.listFiles(ctx.io, a, dir, &.{}, &paths);
    }
    for (paths.items) |p| {
        const st = std.Io.Dir.cwd().statFile(ctx.io, p, .{}) catch continue; // gone meanwhile
        h.update(p);
        h.update(std.mem.asBytes(&st.mtime.nanoseconds));
        h.update(std.mem.asBytes(&st.size));
    }
    return h.final();
}

/// The files whose text is another than when they were read last, and those that came or went;
/// `w.seen` is made what they are now. In `a`.
fn changes(
    ctx: *const platform.Context,
    w: *Watch,
    a: Allocator,
    root: []const u8,
) Allocator.Error![]const []const u8 {
    const init = try initPath(w, a, root);
    const src = try platform.config_files.sources(ctx.io, a, root, init, null);
    var now: std.ArrayList(Seen) = .empty;
    if (src.init) |t| try now.append(a, .{ .path = src.name, .hash = std.hash.Wyhash.hash(0, t) });
    for (src.files) |f| if (std.mem.endsWith(u8, f.path, ".lua")) {
        try now.append(a, .{ .path = f.path, .hash = std.hash.Wyhash.hash(0, f.bytes) });
    };
    var out: std.ArrayList([]const u8) = .empty;
    for (now.items) |n| {
        const was = hashOf(w.seen, n.path);
        if (was == null or was.? != n.hash) try out.append(a, n.path);
    }
    for (w.seen) |o| if (hashOf(now.items, o.path) == null) {
        try out.append(a, try a.dupe(u8, o.path));
    };
    _ = w.seen_arena.reset(.retain_capacity);
    const keep = try w.seen_arena.allocator().alloc(Seen, now.items.len);
    for (keep, now.items) |*k, n| k.* = .{
        .path = try w.seen_arena.allocator().dupe(u8, n.path),
        .hash = n.hash,
    };
    w.seen = keep;
    return out.items;
}

fn hashOf(list: []const Seen, path: []const u8) ?u64 {
    for (list) |s| if (std.mem.eql(u8, s.path, path)) return s.hash;
    return null;
}

/// Loads the config anew and puts it in the place of the running one; `names` changed (null: the
/// app wrote them, no word about it).
fn reload(
    s: *Screen,
    w: *Watch,
    ctx: *const platform.Context,
    a: Allocator,
    names: ?[]const []const u8,
) !void {
    const e = &s.ed;
    var reqs: std.ArrayList(config.Request) = .empty;
    var fresh = try setup.loadConfig(ctx, a, w.build, w.start, &reqs);
    if (firstError(reqs.items)) |why| {
        fresh.deinit();
        const text = try std.fmt.allocPrint(a, "{s}  (the config stays as it was)", .{why});
        return editor.notice.show(e, text, true);
    }
    {
        errdefer fresh.deinit();
        try setup.imposePolicy(ctx, w.keep.allocator(), w.build, &fresh, setup.POLICY_PATH);
        try w.old.ensureUnusedCapacity(w.keep.allocator(), 1);
    }
    try swap(s, w, fresh);
    const list = names orelse return;
    const text = if (list.len == 1)
        try std.fmt.allocPrint(a, "{s} changed: applied", .{list[0]})
    else
        try std.fmt.allocPrint(a, "{d} config files changed: applied", .{list.len});
    try editor.notice.show(e, text, false);
}

/// Puts `fresh` where the running config is, and brings the editor up to it.
fn swap(s: *Screen, w: *Watch, fresh: config.Config) !void {
    const e = &s.ed;
    const cfg = e.cfg.?;
    const was = try w.keep.allocator().create(config.Config);
    was.* = cfg.*;
    w.old.appendAssumeCapacity(was);
    cfg.* = fresh;
    // Other numbers than those the keys and commands were made from.
    cfg.table.keymaps_epoch = was.table.keymaps_epoch +% 1 +% fresh.table.keymaps_epoch;
    cfg.table.epoch = was.table.epoch +% 1 +% fresh.table.epoch;
    // Its functions are asked for by number: those numbers are the new one's now.
    if (was.vm) |*vm| vm.deinit();
    was.vm = null;
    const opts = was.user_opts;
    if (was.project_ran) try editor.trust_cmd.again(e);
    try editor.settings_cmd.follow(e, if (was.project_ran) &was.table.opts else &opts);
    editor.sim_choice.follow(e);
    if (s.host) |h| try plugin_host.hot.rebase(h, cfg.table.packs.items);
    e.theme.reload = true;
    if (s.store) |st| {
        try st.readFile();
        try listing.rebuild(st, e);
    }
    e.flags.ui_stale = true;
}

/// What the first error among `reqs` says; null: none.
fn firstError(reqs: []const config.Request) ?[]const u8 {
    for (reqs) |r| switch (r) {
        .notify => |n| if (n.level == .err) return n.text,
        .command => {},
    };
    return null;
}
