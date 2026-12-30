//! The built-ins' on and off, the store session's two jobs beside install and uninstall. Disable
//! turns the plugin off in its file (`enabled = false`), which stays the person's: the file
//! is all it changes, so it needs no worker. Enable writes a `builtin` spec holding the grants the
//! person allowed in the permission dialog (`store_cmd.enableBuiltin` asked) and installs it like
//! any package. Neither loads or unloads the package in the running app: the status line says to
//! reopen the project.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const packages = @import("../packages/packages.zig");
const plugin_files = @import("plugin_files.zig");
const store = @import("../../entity/store/store.zig");
const store_ops = @import("store_ops.zig");
const config = @import("../../entity/config/config.zig");
const editor = @import("../commands/editor.zig");
const overlay = @import("overlay.zig");
const installs = @import("installs.zig");
const listing = @import("listing.zig");

const Session = overlay.Session;
const Editor = editor.Editor;
const PackSpec = config.table.PackSpec;

/// Writes `name`'s off line in place of its spec (`startUninstall`'s twin without the worker).
pub fn disable(s: *Session, e: *Editor, name: []const u8) Allocator.Error!void {
    assert(name.len > 0);
    if (s.job != null) return e.say("the store is busy with another install");
    if (s.setup.root.len == 0) return e.say("the store needs a user config directory");
    var arena: std.heap.ArenaAllocator = .init(s.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    // A built-in's spec goes; an installed package's stays, so Enable needs no new install.
    const it = store.items.byNameIn(e.store.items, name);
    const keep = if (it) |x| x.canDisable() else false;
    var next = try installs.without(a, &s.file, if (keep) "" else name);
    try next.off.append(a, name);
    if (try plugin_files.save(&s.ctx, a, s.setup.root, &next)) |why| {
        return e.sayf("{s}: {s}", .{ config.store.DIR, why });
    }
    e.config_written_ms = @max(e.now_ms, 1);
    try s.readFile();
    try listing.rebuild(s, e);
    if (keep) return e.sayf("Disabled {s}; its store page turns it on again", .{name});
    try e.sayf("Disabled {s}; reopen the project to unload it", .{name});
}

/// Drops the `off` line of the installed package `name`: the host starts it again.
pub fn on(s: *Session, e: *Editor, name: []const u8) Allocator.Error!void {
    assert(name.len > 0);
    if (s.job != null) return e.say("the store is busy with another install");
    if (s.setup.root.len == 0) return e.say("the store needs a user config directory");
    var arena: std.heap.ArenaAllocator = .init(s.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var next = try installs.without(a, &s.file, "");
    var n: usize = 0;
    for (next.off.items) |o| if (!std.mem.eql(u8, o, name)) {
        next.off.items[n] = o;
        n += 1;
    };
    next.off.shrinkRetainingCapacity(n);
    if (try plugin_files.save(&s.ctx, a, s.setup.root, &next)) |why| {
        return e.sayf("{s}: {s}", .{ config.store.DIR, why });
    }
    e.config_written_ms = @max(e.now_ms, 1);
    try s.readFile();
    try listing.rebuild(s, e);
    try e.sayf("Enabled {s}", .{name});
}

/// Installs the `builtin` spec of `name` with `grant` (an Enable the person allowed).
pub fn enable(
    s: *Session,
    e: *Editor,
    name: []const u8,
    grant: []const []const u8,
) Allocator.Error!void {
    assert(name.len > 0);
    const paths = s.ready(e) orelse return;
    const b = packages.builtin.byName(name) orelse
        return e.sayf("{s}: not a first-party built-in", .{name});
    const j = try s.job_(packages.Report);
    const a = j.arena.allocator();
    const g = try a.alloc([]const u8, grant.len);
    for (g, grant) |*o, w| o.* = try a.dupe(u8, w);
    const own = try a.dupe(u8, name); // the request's text is gone before the worker reads it
    const spec: PackSpec = .{
        .name = own,
        .source = .{ .builtin = own },
        .grant = g,
        .fuel = b.fuel,
    };
    var next = try installs.without(a, &s.file, name); // drops the off line too
    try next.specs.append(a, spec);
    j.label = try std.fmt.allocPrint(a, "Enabled {s}", .{name});
    if (!try s.save(e, j, &next)) return;
    const specs = try a.dupe(PackSpec, &.{spec});
    s.spawn(j, installs.updateTask, .{ j, &s.ctx, specs, paths });
    try e.sayf("Enabling {s}…", .{name});
}
