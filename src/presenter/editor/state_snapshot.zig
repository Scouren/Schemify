//! The session-state snapshot tables: the rows of `state_rows.zig` written into the plugin host's
//! `Snapshots`, only when they differ from the last fill. The plugin host calls `Filler.fill`
//! through its `State` hook (the app wires it), because the rows are the presenter's and the host
//! may not import a presenter. Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const abi = @import("../../abi/abi.zig");
const config = @import("../../entity/config/config.zig");
const editor = @import("../../interactor/commands/editor.zig");
const state_rows = @import("state_rows.zig");

const Editor = editor.Editor;
const Rows = state_rows.StateRows;

/// Builds the rows and fills the tables when they moved. Two arenas alternate: the rows of
/// the last fill stay alive to be compared with the next build.
pub const Filler = struct {
    arenas: [2]std.heap.ArenaAllocator,
    last: ?Rows = null,
    flip: u1 = 0,
    /// The user's options under the session's (null: the defaults).
    user: ?*const config.options.Options = null,
    theme: []const u8 = "modern",

    /// A filler with nothing filled yet.
    pub fn init(gpa: Allocator) Filler {
        return .{ .arenas = .{ .init(gpa), .init(gpa) } };
    }

    /// Frees the rows.
    pub fn deinit(f: *Filler) void {
        for (&f.arenas) |*a| a.deinit();
        f.* = undefined;
    }

    /// The host's `State.fill`: `ctx` is a `*Filler`. `plugin_options` are the composed
    /// plugin options' `(key, default)`; the tables are written when the rows differ from
    /// the last fill. Returns whether they did.
    pub fn fill(
        f: *Filler,
        e: *Editor,
        snap: *abi.Snapshots,
        gpa: Allocator,
        plugin_options: []const [2][]const u8,
    ) Allocator.Error!bool {
        const next = f.flip ^ 1;
        _ = f.arenas[next].reset(.retain_capacity);
        const a = f.arenas[next].allocator();
        const base: config.options.Options = if (f.user) |u| u.* else .{};
        const rows = try state_rows.build(a, e, &base, f.theme, plugin_options);
        if (f.last) |old| if (state_rows.eql(&old, &rows)) return false;
        try write(snap, gpa, &rows);
        // The rows borrow the editor's strings (the status line, titles, the dialog's texts),
        // which change before the next fill compares them.
        f.last = try state_rows.owned(a, &rows);
        f.flip = next;
        return true;
    }
};

/// The plugin host's `State.fill` over a `*Filler`.
pub fn fillHook(
    ctx: ?*anyopaque,
    e: *Editor,
    snap: *abi.Snapshots,
    gpa: Allocator,
    plugin_options: []const [2][]const u8,
) Allocator.Error!bool {
    const f: *Filler = @ptrCast(@alignCast(ctx.?));
    return f.fill(e, snap, gpa, plugin_options);
}

/// Writes every session-state table from `r`.
pub fn write(s: *abi.Snapshots, gpa: Allocator, r: *const Rows) Allocator.Error!void {
    const col = abi.col;
    assert(r.tab_doc.items.len == r.tab_title.items.len);
    assert(r.row_label.items.len == r.row_value.items.len);
    try s.fill(gpa, .tabs, col.tabs.doc, u32, r.tab_doc.items);
    try s.fillStrings(gpa, .tabs, col.tabs.title, r.tab_title.items);
    try s.fill(gpa, .tabs, col.tabs.active, u8, r.tab_active.items);
    try s.fill(gpa, .tabs, col.tabs.dirty, u8, r.tab_dirty.items);
    try s.fill(gpa, .tabs, col.tabs.symbol, u8, r.tab_symbol.items);
    try s.fill(gpa, .tabs, col.tabs.text, u8, r.tab_text.items);
    try s.fillStrings(gpa, .tool, col.tool.name, &.{r.tool});
    try s.fill(gpa, .tool, col.tool.owner, u32, &.{r.tool_owner});
    try s.fill(gpa, .status, col.status.x, i32, &.{r.pointer[0]});
    try s.fill(gpa, .status, col.status.y, i32, &.{r.pointer[1]});
    try s.fill(gpa, .status, col.status.selected, u32, &.{r.selected});
    try s.fillStrings(gpa, .status, col.status.path, &.{r.path});
    try s.fillStrings(gpa, .status, col.status.message, &.{r.message});
    try s.fillStrings(gpa, .options, col.options.name, r.option_name.items);
    try s.fillStrings(gpa, .options, col.options.value, r.option_value.items);
    try s.fill(gpa, .camera, col.camera.x, i32, &.{r.camera[0]});
    try s.fill(gpa, .camera, col.camera.y, i32, &.{r.camera[1]});
    try s.fill(gpa, .camera, col.camera.scale, u32, &.{r.camera[2]});
    // The `dialog` table: one row while a core dialog is open, else none.
    const n: usize = @intFromBool(r.dialog != null);
    var one: [5][1][]const u8 = @splat(.{""});
    if (r.dialog) |d| one = .{ .{d.kind}, .{d.purpose}, .{d.title}, .{d.text}, .{d.note} };
    try s.fillStrings(gpa, .dialog, col.dialog.kind, one[0][0..n]);
    try s.fillStrings(gpa, .dialog, col.dialog.purpose, one[1][0..n]);
    try s.fillStrings(gpa, .dialog, col.dialog.title, one[2][0..n]);
    try s.fillStrings(gpa, .dialog, col.dialog.text, one[3][0..n]);
    try s.fillStrings(gpa, .dialog, col.dialog.note, one[4][0..n]);
    try s.fillStrings(gpa, .dialog_rows, col.dialog_rows.label, r.row_label.items);
    try s.fillStrings(gpa, .dialog_rows, col.dialog_rows.value, r.row_value.items);
    try s.fill(gpa, .dialog_rows, col.dialog_rows.editable, u8, r.row_editable.items);
    assert(s.check() == null);
}

test "a filler writes every session table, one dialog row or none" {
    const t = std.testing;
    var s = try abi.Snapshots.init(t.allocator);
    defer s.deinit(t.allocator);
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var r: Rows = .{};
    try r.tab_doc.append(a, 7);
    try r.tab_title.append(a, "x");
    try r.tab_active.append(a, 1);
    try r.tab_dirty.append(a, 0);
    try r.tab_symbol.append(a, 0);
    try r.tab_text.append(a, 0);
    try r.option_name.append(a, "snap");
    try r.option_value.append(a, "10");
    r.message = "hi";
    try write(&s, t.allocator, &r);
    try t.expectEqual(@as(u32, 1), s.rows(.tabs));
    try t.expectEqual(@as(u32, 1), s.rows(.status));
    try t.expectEqual(@as(u32, 1), s.rows(.camera));
    try t.expectEqual(@as(u32, 0), s.rows(.dialog));
    r.dialog = .{ .kind = "text", .purpose = "label", .title = "T" };
    try r.row_label.append(a, "a");
    try r.row_value.append(a, "b");
    try r.row_editable.append(a, 1);
    try write(&s, t.allocator, &r);
    try t.expectEqual(@as(u32, 1), s.rows(.dialog));
    try t.expectEqual(@as(u32, 1), s.rows(.dialog_rows));
    try t.expect(s.check() == null);
}
