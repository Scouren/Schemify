//! What a window keeps for the next one: in the state directory the person's recent files, the
//! projects they trust, the panes shown and where their dividers are; in the project
//! (`.schemify/tabs`) the cells its tabs show. A file that is damaged or gone is as if it were not
//! there.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const editor = @import("../interactor/commands/editor.zig");
const format = @import("../entity/format/format.zig");
const session_mod = @import("../entity/session/session.zig");
const panes = @import("../entity/panes/panes.zig");
const platform = @import("../interactor/platform/platform.zig");
const gui = @import("../view/gui/gui.zig");
const layout_file = panes.layout_file;

const Screen = @import("../app.zig").Screen;

/// The dock layout file in the state directory.
const LAYOUT = panes.docks.FILE;
/// The project's tabs, under its root.
const TABS = ".schemify/tabs";

/// The panes and the tabs as they were written last (hashes of what the files hold).
pub const Kept = struct { panes: u64 = 0, tabs: u64 = 0 };

/// Loads the recent files, the trusted projects, the panes shown and their dividers.
pub fn load(s: *Screen, ctx: *const platform.Context, a: Allocator) !void {
    const e = &s.ed;
    const dir = try platform.env.stateDir(ctx, a) orelse return;
    const file = try std.fs.path.join(a, &.{ dir, session_mod.recent.FILE });
    e.saves.recent_path = try s.gpa.dupe(u8, file);
    if (try bytesOf(ctx.io, a, file)) |bytes| try e.session.recent.load(s.gpa, a, bytes);
    const trusted = try std.fs.path.join(a, &.{ dir, editor.trust_cmd.TRUSTED_FILE });
    try e.trust.attach(s.gpa, dir, try bytesOf(ctx.io, a, trusted));
    const layout = try bytesOf(ctx.io, a, try std.fs.path.join(a, &.{ dir, LAYOUT })) orelse return;
    try loadSplits(s, try layout_file.splits(a, layout));
    _ = try layout_file.parse(s.gpa, a, layout, &e.docks);
    s.kept.panes = panesHash(&e.docks);
}

/// Each shown dock's split starts at its pane's `size` until the person drags it, so a pane's
/// content never sizes the dock. A layout's sizes (`ed.dock_size.want`) go into the splits, and
/// the splits' sizes back to the editor (`ed.dock_size.px`) for "Save layout as...". A saved
/// size is one of the interface at its normal size: the docks grow and shrink with it.
pub fn dockSizes(s: *Screen) void {
    const splits = [_][]const u8{ "dock.left.split", "dock.right.split", "dock.bottom.split" };
    comptime assert(splits.len == panes.docks.Dock.COUNT);
    const size = @as(f32, @floatFromInt(s.ed.opts.ui_zoom)) / 100;
    const grown = size / s.docks_size;
    s.docks_size = size;
    for (std.enums.values(panes.docks.Dock)) |dock| {
        const i = @backingInt(dock);
        const split = s.strings.find(splits[i]) orelse continue;
        const was = s.chrome.kept(split, -1);
        if (was > 0 and grown != 1) s.chrome.keep(split, @round(was * grown));
        if (s.ed.dock_size.want[i]) |px| {
            s.chrome.keep(split, @as(f32, @floatFromInt(px)) * size);
            s.ed.dock_size.want[i] = null;
        }
        const id = s.ed.docks.shown(dock) orelse continue;
        const pane = s.strings.find(id) orelse continue;
        const row = s.tables.panes.find(pane) orelse continue;
        if (s.chrome.kept(split, 0) <= 0) { // never dragged, or a double click took it back
            const px = s.tables.panes.rows.items(.size)[row];
            assert(px > 0);
            s.chrome.keep(split, @as(f32, @floatFromInt(px)) * size);
        }
        const kept = s.chrome.kept(split, 0) / size;
        s.ed.dock_size.px[i] = @intFromFloat(std.math.clamp(@round(kept), 1, 4096));
    }
}

fn bytesOf(io: std.Io, a: Allocator, path: []const u8) !?[]const u8 {
    return switch (try platform.fs.read(io, a, path)) {
        .ok => |b| b,
        .err => null, // nothing kept yet
    };
}

/// Puts the dividers back where the person left them (`layout.records`), before the docks
/// take their panes' own sizes.
fn loadSplits(s: *Screen, saved: []const panes.docks.Split) !void {
    // The scroll panes' offsets share the chrome's table: most of it stays theirs.
    for (saved[0..@min(saved.len, gui.ui.KEPT_MAX / 4)]) |x| {
        assert(x.px >= 0);
        s.chrome.keep(try s.strings.intern(s.gpa, x.id), x.px);
    }
}

/// Writes `layout.records` with the divider the person just moved (`Chrome.sized`). Only
/// what was dragged is saved: a pane's own size is never frozen.
pub fn saveSplit(s: *Screen) !void {
    const id = s.chrome.sized;
    assert(id != .none);
    s.chrome.sized = .none;
    const e = &s.ed;
    const dir = std.fs.path.dirname(e.saves.recent_path orelse return) orelse return;
    var arena: std.heap.ArenaAllocator = .init(s.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const file = try std.fs.path.join(a, &.{ dir, LAYOUT });
    const old: []const u8 = switch (try platform.fs.read(s.writer.io, a, file)) {
        .ok => |bytes| bytes,
        .err => "", // the first divider dragged
    };
    // A dock's px, at the interface's normal size; the others' share of their room.
    const kept = s.chrome.kept(id, 0);
    const dock = std.mem.startsWith(u8, s.strings.get(id), "dock.");
    const px = if (dock) @round(kept / s.docks_size) else kept;
    try write(s, a, file, try layout_file.withSplit(a, a, old, s.strings.get(id), px));
}

/// Writes a state file. One that cannot be written (a folder of someone else's) is not kept: the
/// next window opens without it, and nobody is told at each step.
fn write(s: *Screen, a: Allocator, path: []const u8, bytes: []const u8) !void {
    const why = try platform.fs.writeAtomic(s.writer.io, a, path, bytes) orelse return;
    std.log.info("{s}", .{why});
}

/// Opens the project's tabs as they were left, the shown one in front. A cell that is gone or
/// damaged now is left out.
pub fn openTabs(s: *Screen, io: std.Io) !void {
    const e = &s.ed;
    s.kept.tabs = 0;
    var arena: std.heap.ArenaAllocator = .init(s.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const root = e.session.root;
    const text = try bytesOf(io, a, try std.fs.path.join(a, &.{ root, TABS })) orelse return;
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    var d = format.parse(a, text, &diags) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Invalid => return,
    };
    var front: ?usize = null;
    for (1..d.recordCount()) |r| {
        const key = d.field(@intCast(r), 0) orelse continue;
        const rel = d.field(@intCast(r), 1) orelse continue;
        var words = std.mem.splitScalar(u8, key, '.'); // `tab.<i>.schematic[.shown]`
        if (!std.mem.eql(u8, words.first(), "tab")) continue;
        _ = words.next();
        const word = words.next() orelse continue;
        const view = std.meta.stringToEnum(session_mod.View, word) orelse continue;
        const path = try std.fs.path.resolve(a, &.{ root, rel });
        const h = try editor.opening.openQuiet(e, io, path) orelse continue;
        try e.session.tabs.openTab(s.gpa, &e.sel, h, view, false);
        if (words.next() != null) front = e.session.tabs.active;
    }
    if (front) |i| e.session.tabs.switchTab(i);
    s.kept.tabs = try tabsHash(s, a);
}

/// Writes the panes and the tabs when they are other ones than the files hold.
pub fn keep(s: *Screen) !void {
    const e = &s.ed;
    const shown = if (e.zen) |*z| z else &e.docks; // the docks that come back
    var arena: std.heap.ArenaAllocator = .init(s.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    if (e.saves.recent_path) |p| if (panesHash(shown) != s.kept.panes) {
        s.kept.panes = panesHash(shown);
        const file = try std.fs.path.join(a, &.{ std.fs.path.dirname(p).?, LAYOUT });
        const old = try bytesOf(s.writer.io, a, file) orelse "";
        try write(s, a, file, try layout_file.withDocks(a, old, shown));
    };
    const now = try tabsHash(s, a);
    if (now == s.kept.tabs) return;
    s.kept.tabs = now;
    const file = try std.fs.path.join(a, &.{ e.session.root, TABS });
    try write(s, a, file, try tabsText(s, a));
}

fn panesHash(d: *const panes.docks.Docks) u64 {
    var h: std.hash.Wyhash = .init(0);
    for (d.pane, d.is_shown) |p, on| {
        h.update(p orelse "");
        h.update(if (on) "+" else "-");
    }
    for (d.moved.items) |m| {
        h.update(m.id);
        h.update(@tagName(m.dock));
    }
    return h.final();
}

/// 0 for a project with no saved cell in a tab: there is nothing to keep of it.
fn tabsHash(s: *Screen, a: Allocator) !u64 {
    const text = try tabsText(s, a);
    return if (std.mem.indexOf(u8, text, "\nset ") == null) 0 else std.hash.Wyhash.hash(0, text);
}

/// The tabs that show a cell of a file, in order: `set tab.<i>.<view>[.shown] <path>`.
fn tabsText(s: *Screen, a: Allocator) ![]const u8 {
    const e = &s.ed;
    const t = &e.session.tabs;
    var d: format.Document = try .init(a, .config);
    for (t.tabs.items, 0..) |tab, i| {
        const top = t.levelsOf(tab)[0];
        const path = e.session.docs.pathOf(top.doc) orelse continue;
        const saved = if (e.project.openRef(top.doc)) |o| o.disk.len > 0 else false;
        if (tab.text != null or path[0] != '/' or !saved) continue;
        const on = if (i == t.active) ".shown" else "";
        _ = try d.beginRecord(a, .set);
        const key = try std.fmt.allocPrint(a, "tab.{d}.{s}{s}", .{ i, @tagName(top.view), on });
        try d.pushField(a, key);
        const root = e.session.root;
        const inside = std.mem.startsWith(u8, path, root) and path.len > root.len + 1 and
            path[root.len] == '/';
        try d.pushField(a, if (inside) path[root.len + 1 ..] else path);
    }
    return format.write(a, &d);
}
