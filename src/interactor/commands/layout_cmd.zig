//! Named dock layouts: `view.layout.<name>` shows the panes a layout the config defines names,
//! `view.layout_save` asks a name and keeps the docks as that layout in `lua/layouts.lua` (written
//! whole through `Editor.saves.plain`, off the frame; the user's `init.lua` is never touched), and
//! `view.layout_delete.<name>` forgets it. View, Layouts lists them.
//!
//! The docks' split sizes belong to the view: the app copies each shown dock's size into
//! `Editor.dock_size.px` every frame and takes `Editor.dock_size.want` (a layout's sizes)
//! back into the splits. Allocation failure is the only error; a refusal is the status line.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const config = @import("../../entity/config/config.zig");
const panes_mod = @import("../../entity/panes/panes.zig");
const panes = @import("panes.zig");
const ed = @import("editor.zig");
const saving = @import("saving.zig");
const work_cmd = @import("work_cmd.zig");
const Editor = ed.Editor;
const Dock = panes_mod.docks.Dock;
const layout = config.layout;

/// The docks' split sizes in logical px, by `Dock` index: what the view shows now (the app
/// copies them in each frame) and what a layout asks for (the app moves them into the splits
/// and clears them).
pub const Sizes = struct {
    px: [Dock.COUNT]?u16 = @splat(null),
    want: [Dock.COUNT]?u16 = @splat(null),
    /// The palette's rows of the config: the named layouts, `(view.layout.<name>, Layout:
    /// <name>)`, the person's commands and the keymap functions they described, in `names`
    /// (`Editor.palette_extra` lists them).
    rows: std.ArrayList([2][]const u8) = .empty,
    names: std.heap.ArenaAllocator.State = .{},

    /// Frees the palette rows.
    pub fn deinit(s: *Sizes, gpa: Allocator) void {
        s.names.promote(gpa).deinit();
        s.rows.deinit(gpa);
        s.* = undefined;
    }
};

/// `view.layout.<name>`: the docks of the layout the config defines, and its sizes.
pub fn apply(e: *Editor, name: []const u8) Allocator.Error!bool {
    assert(name.len < 1 << 16);
    e.flags.ui_stale = true;
    const want = std.mem.trim(u8, name, " \t\r\n");
    const cfg = e.cfg orelse {
        try e.say("view.layout: no config in this session");
        return true;
    };
    const found = for (cfg.table.layouts.items) |l| {
        if (std.mem.eql(u8, l.name, want)) break l;
    } else {
        try e.sayf("view.layout: no layout named \"{s}\"", .{want});
        return true;
    };
    panes.dropZen(e);
    // A layout saved while the Layout view was two panes: it opens where they were
    // (the picture's dock, else the checks').
    var docks = found.panes;
    var old: ?Dock = null;
    for (&docks, std.enums.values(Dock)) |*p, dock| {
        const id = p.* orelse continue;
        if (!work_cmd.isOld(id)) continue;
        if (old == null or std.mem.eql(u8, id, "klayout")) old = dock;
        p.* = null;
    }
    e.docks.apply(e.gpa, e.panes, docks) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.UnknownPane, error.EmptyDock => try e.sayf("view.layout.{s}: {t}", .{ want, err }),
    };
    for (found.sizes, &e.dock_size.want) |px, *w| if (px != null) {
        w.* = px;
    };
    if (old) |dock| try work_cmd.oldDock(e, dock);
    e.flags.tree_stale = true;
    assert(e.zen == null);
    return true;
}

/// Makes the palette list the config's named layouts.
pub fn syncPalette(e: *Editor) Allocator.Error!void {
    const s = &e.dock_size;
    var arena = s.names.promote(e.gpa);
    defer s.names = arena.state;
    _ = arena.reset(.retain_capacity);
    s.rows.clearRetainingCapacity();
    e.palette_extra = &.{};
    const cfg = e.cfg orelse return;
    const a = arena.allocator();
    for (cfg.table.layouts.items) |l| {
        const cmd = try std.fmt.allocPrint(a, "view.layout.{s}", .{l.name});
        const title = try std.fmt.allocPrint(a, "Layout: {s}", .{l.name});
        try s.rows.append(e.gpa, .{ cmd, title });
    }
    for (cfg.table.commands.items) |c| {
        const title = if (c.description.len > 0) c.description else c.name;
        try s.rows.append(e.gpa, .{ try a.dupe(u8, c.name), try a.dupe(u8, title) });
    }
    const keys = cfg.table.keymaps.slice();
    for (keys.items(.target), keys.items(.description)) |target, words| {
        if (target != .function or words.len == 0) continue;
        const cmd = try std.fmt.allocPrint(a, config.table.FN_COMMAND ++ "{d}", .{target.function});
        try s.rows.append(e.gpa, .{ cmd, try a.dupe(u8, words) });
    }
    e.palette_extra = s.rows.items;
}

/// "Save layout as..." with the name typed: each dock's shown pane and size into the config's table
/// and `<config>/lua/layouts.lua`. Says the result.
pub fn save(e: *Editor, typed: []const u8) Allocator.Error!void {
    assert(typed.len < 1 << 16);
    const cfg = e.cfg orelse return e.say("layout: no config in this session");
    var buf: [NAME_MAX]u8 = undefined;
    const name = wordOf(&buf, typed) orelse
        return e.say("a layout's name needs a letter or a digit");
    const a = cfg.arena_state.allocator(); // the table keeps `l`: its texts live as long
    var l: layout.Layout = .{ .name = try a.dupe(u8, name) };
    for (std.enums.values(Dock)) |d| {
        const i = @backingInt(d);
        if (e.docks.shown(d)) |p| l.panes[i] = try a.dupe(u8, p);
        if (e.dock_size.px[i]) |px| l.sizes[i] = std.math.clamp(px, 1, 4096);
    }
    var scratch: std.heap.ArenaAllocator = .init(e.gpa);
    defer scratch.deinit();
    var text: std.ArrayList(u8) = .empty; // the arena's: `saveLayout` appends with it
    if (try cfg.saveLayout(l, &text, scratch.allocator())) |why| {
        return e.sayf("layout: {s}", .{why});
    }
    if (try stored(e, cfg, text.items)) {
        try e.sayf("layout {s} saved: View, Layouts opens it", .{name});
    } else try e.sayf("layout {s} saved for this session (no config directory)", .{name});
}

/// `view.layout_delete.<name>`: the saved layout goes from the table and the file.
pub fn delete(e: *Editor, arg: []const u8) Allocator.Error!bool {
    assert(arg.len < 1 << 16);
    e.flags.ui_stale = true;
    const name = std.mem.trim(u8, arg, " \t\r\n");
    const cfg = e.cfg orelse {
        try e.say("view.layout_delete: no config in this session");
        return true;
    };
    var scratch: std.heap.ArenaAllocator = .init(e.gpa);
    defer scratch.deinit();
    var text: std.ArrayList(u8) = .empty; // the arena's: `removeLayout` appends with it
    if (try cfg.removeLayout(name, &text, scratch.allocator())) {
        _ = try stored(e, cfg, text.items);
        try e.sayf("layout {s} deleted", .{name});
    } else try e.sayf("no saved layout is named \"{s}\"", .{name});
    return true;
}

/// The layouts changed: the palette lists them again and the file is queued with `text`; false
/// without a config directory to keep it in.
fn stored(e: *Editor, cfg: *const config.Config, text: []const u8) Allocator.Error!bool {
    try syncPalette(e);
    const root = cfg.root orelse return false;
    const path = try std.fs.path.join(e.frame.allocator(), &.{ root, layout.FILE });
    try saving.write(e, path, text);
    return true;
}

const NAME_MAX = 64;

/// `typed` as the one word a layout is named by: each run of other characters than `[A-Za-z0-9_-]`
/// is a dash. Null when nothing is left of it.
fn wordOf(buf: *[NAME_MAX]u8, typed: []const u8) ?[]const u8 {
    var n: usize = 0;
    var gap = false;
    for (typed) |c| {
        const kept = std.ascii.isAlphanumeric(c) or c == '_' or c == '-';
        if (!kept) gap = n > 0;
        if (!kept) continue;
        if (n + @intFromBool(gap) >= buf.len) break;
        if (gap) buf[n] = '-';
        n += @intFromBool(gap);
        gap = false;
        buf[n] = c;
        n += 1;
    }
    assert(n <= buf.len);
    return if (n == 0) null else buf[0..n];
}

test "a layout's name is one word of what was typed" {
    const t = std.testing;
    var buf: [NAME_MAX]u8 = undefined;
    try t.expectEqualStrings("two-col_1", wordOf(&buf, "two-col_1").?);
    try t.expectEqualStrings("My-layout-2", wordOf(&buf, " My layout: 2 ").?);
    try t.expectEqual(null, wordOf(&buf, " ?! "));
    const long: [2 * NAME_MAX]u8 = @splat('a');
    try t.expectEqual(NAME_MAX, wordOf(&buf, &long).?.len);
}
