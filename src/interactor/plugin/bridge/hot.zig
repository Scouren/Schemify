//! Hot load: a package the store installs or enables loads without a restart, and one it removes or
//! disables unloads, and so does one a person adds or takes out by hand. The Marketplace writes the
//! plugin files (`lua/plugins/*.lua`) and then installs what they name, so the host looks at them
//! once a second: when one changed, or a spec that did not load yet may now (its files arrived),
//! the wanted specs (the start's own, minus the files', plus the files' now) are compared with the
//! plugins this loaded. A wasm plugin loads and unloads; a
//! spec that cannot load yet is retried for `TRIES_MAX` ticks. The packages the bridge starts
//! itself (a child, records) start and stop the same way (`Bridge.enableProcesses`, `stopProcess`);
//! the ones the app starts with no spec stay. ponytail: an unloaded plugin's last log lines are
//! dropped. Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const config = @import("../../../entity/config/config.zig");
const packages = @import("../../packages/packages.zig");
const platform = @import("../../platform/platform.zig");
const editor = @import("../../commands/editor.zig");
const Bridge = @import("bridge.zig").Bridge;
const lazy = @import("lazy.zig");
const load = @import("load.zig");
const packs = @import("packs.zig");
const plugin_files = @import("../../store/plugin_files.zig");

const Editor = editor.Editor;

/// Ticks a spec that did not load is retried (a download takes a while).
const TRIES_MAX = 120;
/// Milliseconds between two looks at the plugin files.
const TICK_MS = 1000;

/// What the host watches and what it loaded.
pub const Hot = struct {
    /// The config root.
    root: []const u8,
    /// The start's specs that did not come from the plugin files, copied into `keep`: the
    /// caller's config may be reloaded and freed while the watch lives.
    base: []const packages.PackSpec,
    /// Copied into `keep`, as `base`.
    paths: packages.Paths,
    /// Where shipped process built-ins live (`Sources.pydirs`); copied into `keep`.
    pydirs: []const []const u8 = &.{},
    /// The organisation's policy, as at start (set by the app; its strings outlive the host).
    policy: config.policy.Policy = .{},
    /// Owns `base`, `paths` and `pydirs` for the watch's life.
    keep: std.heap.ArenaAllocator,
    /// `plugin_files.stamp` when they were read last.
    stamp: u64 = 0,
    next_ms: u64 = 0,
    /// Specs wanted but not loaded yet, and ticks tried.
    pending: u32 = 0,
    tries: u32 = 0,
    /// The names of the plugins loaded from specs here or at start (`gpa`-owned).
    loaded: std.ArrayList([]u8) = .empty,
    /// The process plugins this started (the ones to stop when the file drops them; the app's
    /// own and the start's stay).
    procs: std.ArrayList([]u8) = .empty,
    arena: std.heap.ArenaAllocator,

    /// Frees the names and the wanted specs.
    pub fn deinit(h: *Hot, gpa: Allocator) void {
        h.keep.deinit();
        gpa.free(h.root);
        for (h.loaded.items) |n| gpa.free(n);
        h.loaded.deinit(gpa);
        for (h.procs.items) |n| gpa.free(n);
        h.procs.deinit(gpa);
        h.arena.deinit();
    }
};

/// A watch of the plugin files under `root` for a host started with `specs` (the config's, theirs
/// among them) and `names` already loaded from them.
pub fn watch(
    b: *Bridge,
    ctx: *const platform.Context,
    root: []const u8,
    specs_at_start: []const packages.PackSpec,
    paths: packages.Paths,
    pydirs: []const []const u8,
) Allocator.Error!void {
    assert(b.hot == null);
    var h: Hot = .{
        .root = try b.gpa.dupe(u8, root),
        .base = &.{},
        .paths = paths,
        .arena = .init(b.gpa),
        .keep = .init(b.gpa),
    };
    errdefer h.deinit(b.gpa);
    const k = h.keep.allocator();
    h.paths = .{
        .pack = try k.dupe(u8, paths.pack),
        .lock = try k.dupe(u8, paths.lock),
        .git = try k.dupe(u8, paths.git),
    };
    h.pydirs = try dupeAll(k, pydirs);
    const a = h.arena.allocator();
    const stored = (try plugin_files.read(ctx, a, root)).specs.items; // the ones off among them
    var base: std.ArrayList(packages.PackSpec) = .empty;
    for (specs_at_start) |s| if (!has(stored, s.name)) try base.append(k, try s.dupe(k));
    h.base = base.items;
    _ = h.arena.reset(.retain_capacity);
    // A process package of theirs that the start already runs is this watch's to stop.
    for (specs_at_start) |s| if (!has(h.base, s.name) and packs.listed(b, s.name)) {
        try h.procs.append(b.gpa, try b.gpa.dupe(u8, s.name));
    };
    for (b.plugins.ids()) |id| {
        const name = b.plugins.name(id) orelse continue;
        if (!has(specs_at_start, name)) continue; // a part of the app: no spec keeps it loaded
        try h.loaded.append(b.gpa, try b.gpa.dupe(u8, name));
    }
    h.stamp = try plugin_files.stamp(ctx, a, root);
    b.hot = h;
}

/// The config was loaded anew and has `now`: those of them no plugin file names are the start's.
pub fn rebase(b: *Bridge, now: []const packages.PackSpec) Allocator.Error!void {
    const h = &(b.hot orelse return);
    const ctx = b.io.ctx orelse return;
    var arena: std.heap.ArenaAllocator = .init(b.gpa);
    defer arena.deinit();
    const stored = (try plugin_files.read(ctx, arena.allocator(), h.root)).specs.items;
    const k = h.keep.allocator(); // ponytail: the list of before stays until the host goes
    var base: std.ArrayList(packages.PackSpec) = .empty;
    for (now) |s| if (!has(stored, s.name)) try base.append(k, try s.dupe(k));
    h.base = base.items;
    h.stamp = 0; // the next tick compares
    h.next_ms = 0;
}

fn dupeAll(k: Allocator, list: []const []const u8) Allocator.Error![]const []const u8 {
    const out = try k.alloc([]const u8, list.len);
    for (out, list) |*o, s| o.* = try k.dupe(u8, s);
    return out;
}

/// Looks at the plugin files when a tick is due and loads and unloads what changed. Returns
/// whether the plugin table changed.
pub fn tick(b: *Bridge, e: *Editor) Allocator.Error!bool {
    const h = &(b.hot orelse return false);
    assert(h.root.len > 0);
    if (e.now_ms < h.next_ms) return false;
    h.next_ms = e.now_ms + TICK_MS;
    const ctx = b.io.ctx orelse return false;
    _ = h.arena.reset(.retain_capacity);
    const a = h.arena.allocator();
    const now = try plugin_files.stamp(ctx, a, h.root);
    if (now == h.stamp and h.pending == 0) return false;
    h.stamp = now;
    const file = try plugin_files.read(ctx, a, h.root);
    if (file.broken) return false; // a file being written: what runs stays (`config_watch.zig`)
    const wanted = try specs(a, h, &file);
    var changed = false;
    // Unload what is no longer wanted.
    var i: usize = 0;
    while (i < h.loaded.items.len) {
        const name = h.loaded.items[i];
        if (has(wanted, name)) {
            i += 1;
            continue;
        }
        changed = try unloadName(b, e, name) or changed;
        b.gpa.free(h.loaded.orderedRemove(i));
    }
    lazy.keepOnly(b, wanted, false);
    try lazy.hold(b, wanted, &h.paths, false);
    // Load what is wanted and not loaded.
    var fresh: std.ArrayList(packages.PackSpec) = .empty;
    for (wanted) |s| {
        if (s.project or s.isLazy() or load.isProcess(&s) or b.runsProcess(s.name)) continue;
        if (idOf(b, s.name) != null) continue;
        try fresh.append(a, s);
    }
    var notes: std.ArrayList([]const u8) = .empty;
    const n = try load.user(&b.plugins, ctx, a, fresh.items, &h.paths, &notes);
    for (fresh.items) |s| if (idOf(b, s.name) != null) {
        try h.loaded.append(b.gpa, try b.gpa.dupe(u8, s.name));
        try e.sayf("{s}: loaded", .{s.name});
    };
    // Process plugins: start the wanted ones that are not running.
    const before = notes.items.len;
    const src: Bridge.Sources = .{
        .specs = wanted,
        .paths = &h.paths,
        .pydirs = h.pydirs,
        .notes = &notes,
    };
    const gone = try stopUnwanted(b, e, h, wanted);
    const started = b.procs;
    _ = try b.enableProcesses(ctx, a, e.session.root, src);
    for (wanted) |s| {
        if (!packs.listed(b, s.name) or indexOf(h.procs.items, s.name) != null) continue;
        if (has(h.base, s.name)) continue; // the start's own: not this one's to stop
        try h.procs.append(b.gpa, try b.gpa.dupe(u8, s.name));
    }
    const began = started == null and b.procs != null;
    h.pending = @intCast(fresh.items.len - n + @intFromBool(notes.items.len > before));
    h.tries = if (h.pending == 0) 0 else h.tries + 1;
    if (h.tries > TRIES_MAX) h.pending = 0; // give up: the next change of the file tries again
    if (h.pending > 0 and notes.items.len > 0 and h.tries == 1) try e.say(notes.items[0]);
    return changed or n > 0 or began or gone;
}

/// Stops the listed packages no spec names any more: the plugin files', and the start's own that one
/// of them turned off. What the app starts with no spec stays. Whether any stopped.
fn stopUnwanted(
    b: *Bridge,
    e: *Editor,
    h: *Hot,
    wanted: []const packages.PackSpec,
) Allocator.Error!bool {
    assert(h.root.len > 0);
    var gone = false;
    var k: usize = b.packageList().len;
    while (k > 0) {
        k -= 1;
        const name = b.packageList()[k].name;
        if (has(wanted, name)) continue;
        const at = indexOf(h.procs.items, name);
        if (at == null and !has(h.base, name)) continue;
        gone = try b.stopProcess(name) or gone;
        try e.sayf("{s}: stopped", .{name});
        if (at) |row| b.gpa.free(h.procs.orderedRemove(row));
    }
    return gone;
}

/// The specs wanted now: the start's own, then the plugin files' that are not off.
fn specs(
    a: Allocator,
    h: *const Hot,
    file: *const config.store.StoreFile,
) Allocator.Error![]const packages.PackSpec {
    const all = try std.mem.concat(a, packages.PackSpec, &.{ h.base, file.specs.items });
    var out: std.ArrayList(packages.PackSpec) = .fromOwnedSlice(try on(a, all, file.off.items));
    var warnings: std.ArrayList([]const u8) = .empty;
    var bundles: std.ArrayList(config.table.BundleRow) = .empty;
    for (file.bundles.items) |x| try bundles.append(a, .{ .name = x.name, .location = x.from });
    try h.policy.filterPacks(a, &out, bundles.items, &warnings);
    return out.items;
}

/// The specs of `all` no `off` line names, allocated in `a`.
pub fn on(
    a: Allocator,
    all: []const packages.PackSpec,
    off: []const []const u8,
) Allocator.Error![]packages.PackSpec {
    var out: std.ArrayList(packages.PackSpec) = .empty;
    for (all) |s| if (!isOff(off, s.name)) try out.append(a, s);
    assert(out.items.len <= all.len);
    return out.toOwnedSlice(a);
}

fn indexOf(list: []const []u8, name: []const u8) ?usize {
    for (list, 0..) |n, i| if (std.mem.eql(u8, n, name)) return i;
    return null;
}

fn isOff(off: []const []const u8, name: []const u8) bool {
    for (off) |o| if (std.mem.eql(u8, o, name)) return true;
    return false;
}

fn has(list: []const packages.PackSpec, name: []const u8) bool {
    for (list) |s| if (std.mem.eql(u8, s.name, name)) return true;
    return false;
}

/// Unloads the wasm plugin named `name` when it is loaded (its last requests are dropped).
/// Whether it was.
pub fn unloadName(b: *Bridge, e: *Editor, name: []const u8) Allocator.Error!bool {
    const id = idOf(b, name) orelse return false;
    try unloadId(b, id);
    try e.sayf("{s}: unloaded", .{name});
    return true;
}

/// Unloads wasm plugin `id` (already gone is fine) and drops the requests it left queued.
pub fn unloadId(b: *Bridge, id: u32) Allocator.Error!void {
    b.plugins.unload(id, &b.snapshots, &b.queues) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Gone => {},
    };
    b.queues.clear();
}

/// The id of the loaded wasm plugin `name`.
pub fn idOf(b: *const Bridge, name: []const u8) ?u32 {
    for (b.plugins.ids()) |id| {
        if (std.mem.eql(u8, b.plugins.name(id) orelse "", name)) return id;
    }
    return null;
}
