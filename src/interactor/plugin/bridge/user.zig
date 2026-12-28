//! The person's own `init.lua` while the window runs: its user commands and keymap functions run
//! when they are asked for (`Out.lua`), its hooks (`schemify.on`) hear the events the plugins
//! hear, and what the Lua asks back (`schemify.cmd`, `notify`, an option it set) reaches the
//! editor. A command it asks for runs in the next frame, as the config's: never as the person's
//! consent. A failure is the status line and the log. Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const abi = @import("../../../abi/abi.zig");
const config = @import("../../../entity/config/config.zig");
const editor = @import("../../commands/editor.zig");
const plugin = @import("../plugin.zig");
const snapshot = @import("snapshot.zig");

const Editor = editor.Editor;
const Config = config.Config;
const Request = config.Request;
const Event = config.table.Event;
const FN_COMMAND = config.table.FN_COMMAND;

/// What was already done for the config.
pub const Seen = struct {
    /// `Table.epoch` the command rows were made from.
    epoch: ?u32 = null,
    /// The `load` hooks ran.
    loaded: bool = false,
};

/// The rows of the person's commands follow the config, and the first call runs its `load`
/// hooks; then the calls of this frame. `snap` is filled. Returns whether any Lua ran.
pub fn calls(e: *Editor, seen: *Seen, snap: *const abi.Snapshots) Allocator.Error!bool {
    const cfg = e.cfg orelse return drop(e);
    const a = e.frame.allocator();
    if (seen.epoch != cfg.table.epoch) {
        seen.epoch = cfg.table.epoch;
        const own = cfg.table.commands.items;
        const names = try a.alloc([]const u8, own.len);
        for (names, own) |*n, c| n.* = c.name;
        try e.commands.setUserRows(e.gpa, a, names);
        try editor.layout_cmd.syncPalette(e);
    }
    const first = !seen.loaded and hears(cfg, .load);
    seen.loaded = true;
    if (!first and e.out.lua.items.len == 0) return false;
    const v = try viewOf(e, a, snap);
    var reqs: std.ArrayList(Request) = .empty;
    const was = cfg.table.opts;
    if (first) try cfg.fire(.load, &.{}, &v, a, &reqs);
    for (e.out.lua.items) |c| {
        if (std.mem.cutPrefix(u8, c.name, FN_COMMAND)) |n| {
            const id = std.fmt.parseInt(config.FnId, n, 10) catch continue;
            try cfg.call(id, &v, a, &reqs);
        } else _ = try cfg.runCommand(c.name, c.arg, &v, a, &reqs);
    }
    _ = drop(e);
    try editor.settings_cmd.follow(e, &was);
    try asked(e, reqs.items);
    return true;
}

/// Runs the hooks of the broadcast events in `events`. Returns whether any Lua ran.
pub fn hear(
    e: *Editor,
    snap: *const abi.Snapshots,
    events: *const plugin.PluginEvents,
) Allocator.Error!bool {
    const cfg = e.cfg orelse return false;
    if (cfg.table.hooks.items.len == 0) return false;
    const a = e.frame.allocator();
    var v: ?config.View = null;
    var reqs: std.ArrayList(Request) = .empty;
    const was = cfg.table.opts;
    for (0..events.len()) |i| {
        const item = events.get(i);
        if (item.target != null) continue;
        const ev = abi.Event.parse(item.bytes) catch continue;
        const what: Event, const fields: []const config.Field = switch (ev) {
            .doc_opened => |d| .{ .doc_opened, &.{.{ .name = "doc", .value = d.doc }} },
            .doc_closed => |d| .{ .doc_closed, &.{.{ .name = "doc", .value = d.doc }} },
            .doc_changed => |d| .{ .doc_changed, &.{
                .{ .name = "doc", .value = d.doc }, .{ .name = "epoch", .value = d.epoch },
            } },
            .saved => |d| .{ .saved, &.{.{ .name = "doc", .value = d.doc }} },
            .run_done => |j| .{ .run_done, &.{.{ .name = "job", .value = j.job }} },
            .selection_changed => .{ .selection_changed, &.{} },
            else => continue,
        };
        if (!hears(cfg, what)) continue;
        if (v == null) v = try viewOf(e, a, snap);
        try cfg.fire(what, fields, &v.?, a, &reqs);
    }
    if (v == null) return false;
    try editor.settings_cmd.follow(e, &was);
    try asked(e, reqs.items);
    return true;
}

/// Whether the config hears events at all.
pub fn listens(e: *const Editor) bool {
    const cfg = e.cfg orelse return false;
    return cfg.table.hooks.items.len > 0;
}

/// Does what Lua asked: commands are queued as the config's, a word goes to the status line.
pub fn asked(e: *Editor, reqs: []const Request) Allocator.Error!void {
    for (reqs) |r| switch (r) {
        .command => |c| try editor.queue.configCommand(e, c.name, c.args),
        .notify => |n| {
            if (n.level == .err) std.log.warn("init.lua: {s}", .{n.text});
            try e.say(n.text);
            e.flags.status_stale = true;
        },
    };
}

fn hears(cfg: *const Config, what: Event) bool {
    for (cfg.table.hooks.items) |h| if (h.event == what) return true;
    return false;
}

/// Empties the frame's calls; false: nothing ran.
fn drop(e: *Editor) bool {
    for (e.out.lua.items) |c| {
        e.gpa.free(c.name);
        e.gpa.free(c.arg);
    }
    e.out.lua.clearRetainingCapacity();
    return false;
}

/// What `schemify.api` reads: the plugins' snapshot, in `a`.
// ponytail: every row of the active document, once a call or a heard event: a lazy read if a
// hook on `doc_changed` ever shows in a frame of a very large cell.
fn viewOf(e: *const Editor, a: Allocator, snap: *const abi.Snapshots) Allocator.Error!config.View {
    var v: config.View = .{ .current = if (e.active()) |x| snapshot.idOf(x[0]) else null };
    inline for (.{ "docs", "selection", "instances", "wires", "labels" }) |name| {
        const t = @field(abi.schema.Table, name);
        const cols = abi.schema.columns(t);
        const rows = try a.alloc([]const config.view.Cell, snap.rows(t));
        const cells = try a.alloc(config.view.Cell, rows.len * cols.len);
        for (rows, 0..) |*row, r| {
            const own = cells[r * cols.len ..][0..cols.len];
            for (own, cols, 0..) |*c, def, k| c.* = if (def.ty == .str)
                .{ .text = snap.text(t, @intCast(k), @intCast(r)) orelse "" }
            else
                .{ .int = snap.int(t, @intCast(k), @intCast(r)) orelse 0 };
            row.* = own;
        }
        @field(v, name) = .{ .rows = rows };
    }
    return v;
}
