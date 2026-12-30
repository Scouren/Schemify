//! Packages that load on first use (`lazy = { cmd, event }` of their spec). At start such a spec
//! is held here instead of loaded; its commands are rows of the editor's command table that reach
//! a stand-in owner. The frame's first of its commands, or of its events, loads it: that command,
//! or event, is the first thing the plugin hears after `load`. A package whose file is not there
//! yet stays held, so the next use tries again.
//!
//! A package with a child is not held: its module, tools and tab come from its files at the start,
//! and its child starts by itself at its first use (`process/host.zig`) or at an event it waits for
//! (`byEvent`). Nor is one with an event `load`, which is there with the window. The stand-in
//! owners count down from the broadcast id, which plugin ids, counting up, never reach.
//! Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const abi = @import("../../../abi/abi.zig");
const config = @import("../../../entity/config/config.zig");
const keymap = @import("../../../entity/keymap/keymap.zig");
const packages = @import("../../packages/packages.zig");
const plugin = @import("../plugin.zig");
const editor = @import("../../commands/editor.zig");
const Bridge = @import("bridge.zig").Bridge;
const hot = @import("hot.zig");
const load = @import("load.zig");

const Editor = editor.Editor;

/// One held package. Its row stays when it is loaded or dropped (`waits` false): the stand-in
/// owner is its place in the list.
const Row = struct {
    spec: packages.PackSpec,
    paths: packages.Paths,
    /// Of the trusted project (`trusted.zig`), else the user's.
    project: bool,
    waits: bool = true,
};

/// The held packages; their texts live as long as the host.
pub const Lazy = struct {
    rows: std.ArrayList(Row) = .empty,
    arena: std.heap.ArenaAllocator,

    /// Frees the rows.
    pub fn deinit(z: *Lazy, gpa: Allocator) void {
        z.rows.deinit(gpa);
        z.arena.deinit();
    }

    /// Whether any package waits.
    pub fn any(z: *const Lazy) bool {
        for (z.rows.items) |*r| if (r.waits) return true;
        return false;
    }

    fn find(z: *const Lazy, name: []const u8) ?*Row {
        for (z.rows.items) |*r| if (r.waits and std.mem.eql(u8, r.spec.name, name)) return r;
        return null;
    }
};

/// The owner of the command rows of held package `i`.
fn ownerOf(i: usize) u32 {
    assert(i < plugin.broadcast / 2);
    return plugin.broadcast - 1 - @as(u32, @intCast(i));
}

/// Holds the lazy specs of `specs` that are not loaded, not held and have no child.
pub fn hold(
    b: *Bridge,
    specs: []const packages.PackSpec,
    paths: *const packages.Paths,
    project: bool,
) Allocator.Error!void {
    const z = &b.lazy;
    const keep = z.arena.allocator();
    for (specs) |*s| {
        if (!s.isLazy() or s.project or b.runsProcess(s.name)) continue;
        if (z.find(s.name) != null or hot.idOf(b, s.name) != null) continue;
        try z.rows.append(b.gpa, .{ .spec = try s.dupe(keep), .project = project, .paths = .{
            .pack = try keep.dupe(u8, paths.pack),
            .lock = try keep.dupe(u8, paths.lock),
            .git = try keep.dupe(u8, paths.git),
        } });
        changed(b);
    }
}

/// Drops the held packages of the project (`project`), or of the user, that `wanted` lacks.
pub fn keepOnly(b: *Bridge, wanted: []const packages.PackSpec, project: bool) void {
    for (b.lazy.rows.items) |*r| if (r.waits and r.project == project) {
        r.waits = for (wanted) |*s| {
            if (s.isLazy() and std.mem.eql(u8, s.name, r.spec.name)) break true;
        } else false;
        if (!r.waits) changed(b);
    };
}

/// The command table is made again after this delivery.
fn changed(b: *Bridge) void {
    b.commands_epoch = b.plugins.composedEpoch() -% 1;
}

/// Appends the commands of the held packages, in `a`.
pub fn commandRows(
    b: *const Bridge,
    a: Allocator,
    out: *std.ArrayList(keymap.commands.PluginRecord),
) Allocator.Error!void {
    for (b.lazy.rows.items, 0..) |*r, i| if (r.waits) {
        for (r.spec.lazy_command) |c| {
            const key = try std.fmt.allocPrint(a, "command {s}", .{c});
            try out.append(a, .{ .key = key, .owner = ownerOf(i) });
        }
    };
}

/// Loads the packages whose command the editor sent this frame; the command goes to the plugin,
/// and an answer waited for is the plugin's. One that does not load takes its command with it.
pub fn byCommand(b: *Bridge, e: *Editor) Allocator.Error!bool {
    const out = &e.out.events;
    var any = false;
    for (b.lazy.rows.items, 0..) |*r, i| {
        const owner = ownerOf(i);
        const asked = for (out.items) |c| {
            if (c.owner == owner) break true;
        } else false;
        if (!asked) continue;
        const id = if (r.waits) try wake(b, e, r) else hot.idOf(b, r.spec.name);
        any = any or id != null;
        var n: usize = 0;
        for (out.items) |c| {
            if (c.owner == owner and id == null) {
                b.gpa.free(c.name);
                b.gpa.free(c.arg);
                continue;
            }
            out.items[n] = c;
            if (c.owner == owner) out.items[n].owner = id.?;
            n += 1;
        }
        out.shrinkRetainingCapacity(n);
        for (e.q.said.items) |*s| if (s.plugin == owner) {
            s.plugin = id orelse owner; // no plugin of that id: answered with what was said
        };
    }
    return any;
}

/// Loads the packages that wait for an event of `b.events`, before they are delivered, and starts
/// the children that do: one hears the event once it is up.
pub fn byEvent(b: *Bridge, e: *Editor) Allocator.Error!bool {
    if (b.procs) |h| for (b.packs.items) |*p| if (p.tools) |i| {
        if (happened(&b.events, p.pkg.events)) _ = h.start(i);
    };
    var any = false;
    for (b.lazy.rows.items) |*r| {
        if (!r.waits or !happened(&b.events, r.spec.lazy_event)) continue;
        any = try wake(b, e, r) != null or any;
    }
    return any;
}

/// Whether a broadcast event of `events` is one of `wanted`.
fn happened(events: *const plugin.PluginEvents, wanted: []const config.Event) bool {
    if (wanted.len == 0) return false;
    for (0..events.len()) |i| {
        const item = events.get(i);
        if (item.target != null) continue;
        const ev = abi.Event.parse(item.bytes) catch continue;
        for (wanted) |w| if (std.mem.eql(u8, w.word(), @tagName(ev))) return true;
    }
    return false;
}

/// Loads package `r` as the start would have; its id, or null with the reason on the status line.
fn wake(b: *Bridge, e: *Editor, r: *Row) Allocator.Error!?u32 {
    const ctx = b.io.ctx orelse return null;
    assert(r.waits);
    var arena: std.heap.ArenaAllocator = .init(b.gpa);
    defer arena.deinit();
    var spec = r.spec;
    spec.lazy_command = &.{};
    spec.lazy_event = &.{};
    var notes: std.ArrayList([]const u8) = .empty;
    const a = arena.allocator();
    _ = try load.user(&b.plugins, ctx, a, &.{spec}, &r.paths, &notes);
    const id = hot.idOf(b, spec.name) orelse {
        const why = if (notes.items.len > 0) notes.items[0] else "it did not load";
        try e.say(why);
        return null;
    };
    r.waits = false;
    changed(b);
    // The list that unloads it when its spec goes.
    const name = try b.gpa.dupe(u8, spec.name);
    errdefer b.gpa.free(name);
    if (r.project) {
        try b.project.loaded.append(b.gpa, name);
    } else if (b.hot) |*h| try h.loaded.append(b.gpa, name) else b.gpa.free(name);
    try e.sayf("{s}: loaded", .{spec.name});
    return id;
}
