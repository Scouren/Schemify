//! The composition sets the host hands the app: each plugin's `ui` and `keymap` sets and `state`
//! projections as record text for the UI composition, the composed plugin options as
//! `(key, default)` rows for the `options` snapshot table, and the housekeeping of projections
//! whose plugin is gone. Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const plugin = @import("../plugin.zig");
const editor = @import("../../commands/editor.zig");
const Bridge = @import("bridge.zig").Bridge;

const Editor = editor.Editor;

/// A contribution set as record text, named for its owner (`uiSets`, `stateSets`).
pub const Set = struct { name: []const u8, body: []const u8 };

/// Each loaded plugin's `ui` and `keymap` sets in load order, for the UI composition.
pub fn uiSets(b: *Bridge, a: Allocator) Allocator.Error![]const Set {
    assert(b.plugins.ids().len <= plugin.plugins_max);
    var out: std.ArrayList(Set) = .empty;
    const c = b.plugins.contributions();
    for (b.plugins.ids()) |id| {
        const ui_set = c.get(id, .ui, "") orelse "";
        const keys = c.get(id, .keymap, "") orelse "";
        if (ui_set.len + keys.len == 0) continue;
        const name = b.plugins.name(id) orelse "plugin";
        const body = try std.fmt.allocPrint(a, "{s}\n{s}", .{ ui_set, keys });
        try out.append(a, .{ .name = name, .body = body });
    }
    return out.items;
}

/// The plugins' `state` projections in load order.
pub fn stateSets(b: *const Bridge, a: Allocator) Allocator.Error![]const Set {
    var out: std.ArrayList(Set) = .empty;
    for (b.plugins.ids()) |id| for (b.states.items) |p| if (p.plugin == id) {
        const who = b.plugins.name(id) orelse "plugin";
        const name = try std.fmt.allocPrint(a, "{s}.state", .{who});
        try out.append(a, .{ .name = name, .body = p.body });
    };
    return out.items;
}

/// The composed plugin options as `(key, default)` rows, in `a`; a record that does not
/// parse is left out (intake validated them).
pub fn pluginOptions(b: *const Bridge, a: Allocator) Allocator.Error![]const [2][]const u8 {
    const recs = b.plugins.composed().of(.options);
    var rows: std.ArrayList([2][]const u8) = .empty;
    for (recs) |r| {
        const o = plugin.parseOption(a, r.text) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Parse => continue,
        };
        try rows.append(a, .{ o.key, o.default });
    }
    return rows.items;
}

/// Drops the projections of plugins that are gone.
pub fn pruneStates(b: *Bridge, e: *Editor) void {
    var i: usize = 0;
    while (i < b.states.items.len) {
        const p = b.states.items[i];
        if (std.mem.indexOfScalar(u32, b.plugins.ids(), p.plugin) != null) {
            i += 1;
            continue;
        }
        b.gpa.free(p.body);
        _ = b.states.orderedRemove(i);
        e.flags.ui_stale = true;
    }
}
