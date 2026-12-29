//! The session state plugins read: the editor's tabs, tool, status, options, camera and open dialog
//! as table rows, one field group per table. The plugin host fills its tables from them and sends
//! `state_changed` only when they differ from the last fill (`eql`). Data only: the words, marks
//! and titles are the UI plugin's.
//!
//! Pure: tables in, rows out; every string lives in the caller's arena. Allocation failure
//! is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const config = @import("../../entity/config/config.zig");
const router = @import("../../router/dialog.zig");
const editor = @import("../../interactor/commands/editor.zig");
const Editor = editor.Editor;
const List = std.ArrayList;

/// `Tabs.doc` of a text tab, and `Tool.owner` of a core tool.
pub const NONE: u32 = std.math.maxInt(u32);

/// The one row of the `Dialog` table.
pub const DialogRow = struct {
    /// `text`, `choose`, `props`, `ctx`, `pane_menu`, `row_menu`, `layers`, `file`, `ask`,
    /// `recover`, `plugins`, `store`, `grants`, `palette`, `settings`.
    kind: []const u8,
    /// What the dialog is for (`insert`, `label`, …); empty when the kind says it.
    purpose: []const u8 = "",
    title: []const u8 = "",
    /// The typed text (an enter-text field, a chooser filter, the palette's query).
    text: []const u8 = "",
    note: []const u8 = "",
};

/// The session-state tables' rows (column lists in the caller's arena).
pub const StateRows = struct {
    tab_doc: List(u32) = .empty,
    tab_title: List([]const u8) = .empty,
    tab_active: List(u8) = .empty,
    tab_dirty: List(u8) = .empty,
    tab_symbol: List(u8) = .empty,
    tab_text: List(u8) = .empty,
    tool: []const u8 = "idle",
    tool_owner: u32 = NONE,
    /// The snapped pointer, milli-units.
    pointer: [2]i32 = .{ 0, 0 },
    selected: u32 = 0,
    /// The hierarchy path.
    path: []const u8 = "",
    message: []const u8 = "",
    option_name: List([]const u8) = .empty,
    option_value: List([]const u8) = .empty,
    /// `(round cx, round cy, round(scale * 1e6))`, scale clamped to `1..u32 max`.
    camera: struct { i32, i32, u32 } = .{ 0, 0, 1 },
    dialog: ?DialogRow = null,
    row_label: List([]const u8) = .empty,
    row_value: List([]const u8) = .empty,
    row_editable: List(u8) = .empty,
};

/// The rows of `e`. `user` is the options' base (the user config's), `theme` the active
/// theme's id, `plugin_options` each plugin option's `(key, value or default)`.
pub fn build(
    a: Allocator,
    e: *const Editor,
    user: *const config.options.Options,
    theme: []const u8,
    plugin_options: []const [2][]const u8,
) Allocator.Error!StateRows {
    var r: StateRows = .{};
    try tabs(a, e, &r);
    try status(a, e, &r);
    var opts = e.opts.toOptions(user);
    opts.theme = theme;
    try options(a, &opts, &r);
    for (plugin_options) |o| {
        try r.option_name.append(a, o[0]);
        try r.option_value.append(a, o[1]);
    }
    const cam = e.camera();
    const scale = std.math.clamp(@round(cam.scale * 1e6), 1, @as(f64, NONE));
    const cx: i32 = @intFromFloat(@round(cam.cx));
    const cy: i32 = @intFromFloat(@round(cam.cy));
    r.camera = .{ cx, cy, @intFromFloat(scale) };
    try dialogRows(a, e, &r);
    assert(r.tab_doc.items.len == e.session.tabs.tabs.items.len);
    assert(r.row_label.items.len == r.row_editable.items.len);
    return r;
}

/// `r` with every string copied into `a` (`build`'s arena): rows that outlive the editor's
/// own strings.
pub fn owned(a: Allocator, r: *const StateRows) Allocator.Error!StateRows {
    assert(r.tab_doc.items.len == r.tab_title.items.len);
    var out = r.*;
    out.tool = try a.dupe(u8, r.tool);
    out.path = try a.dupe(u8, r.path);
    out.message = try a.dupe(u8, r.message);
    if (out.dialog) |*d| inline for (@typeInfo(DialogRow).@"struct".field_names) |name| {
        @field(d, name) = try a.dupe(u8, @field(d, name));
    };
    for ([_][]([]const u8){
        out.tab_title.items, out.option_name.items, out.option_value.items,
        out.row_label.items, out.row_value.items,
    }) |col| for (col) |*s| {
        s.* = try a.dupe(u8, s.*);
    };
    assert(eql(r, &out));
    return out;
}

/// Whether two fills show the same state (the host skips an unchanged one).
pub fn eql(x: *const StateRows, y: *const StateRows) bool {
    assert(x.tab_doc.items.len == x.tab_title.items.len);
    assert(y.tab_doc.items.len == y.tab_title.items.len);
    const sm = std.mem;
    const scalars = sm.eql(u8, x.tool, y.tool) and x.tool_owner == y.tool_owner and
        sm.eql(i32, &x.pointer, &y.pointer) and x.selected == y.selected and
        sm.eql(u8, x.path, y.path) and sm.eql(u8, x.message, y.message) and
        std.meta.eql(x.camera, y.camera);
    const cols = sm.eql(u32, x.tab_doc.items, y.tab_doc.items) and
        sm.eql(u8, x.tab_active.items, y.tab_active.items) and
        sm.eql(u8, x.tab_dirty.items, y.tab_dirty.items) and
        sm.eql(u8, x.tab_symbol.items, y.tab_symbol.items) and
        sm.eql(u8, x.tab_text.items, y.tab_text.items) and
        sm.eql(u8, x.row_editable.items, y.row_editable.items);
    const texts = strsEql(x.tab_title.items, y.tab_title.items) and
        strsEql(x.option_name.items, y.option_name.items) and
        strsEql(x.option_value.items, y.option_value.items) and
        strsEql(x.row_label.items, y.row_label.items) and
        strsEql(x.row_value.items, y.row_value.items);
    return scalars and cols and texts and dialogEql(x.dialog, y.dialog);
}

/// Fills `r`'s status fields from `e`: the tool, the pointer, the selection, the path and the
/// message (what the status line shows).
pub fn status(a: Allocator, e: *const Editor, r: *StateRows) Allocator.Error!void {
    r.tool, r.tool_owner = e.g.tool.stateName();
    r.pointer = e.pointerWorld();
    r.selected = std.math.cast(u32, e.selected().len) orelse NONE;
    var path: std.Io.Writer.Allocating = .init(a);
    e.session.tabs.hierPath(&path.writer) catch return error.OutOfMemory;
    r.path = path.written();
    // One line of the window, whatever a program it ran said.
    const said = try a.dupe(u8, e.status());
    std.mem.replaceScalar(u8, said, '\n', ' ');
    r.message = said;
}

/// Fills `r`'s tab columns from `e`'s tabs, in tab order.
pub fn tabs(a: Allocator, e: *const Editor, r: *StateRows) Allocator.Error!void {
    const t = &e.session.tabs;
    const n = t.tabs.items.len;
    for (t.tabs.items, 0..) |tab, i| {
        const l = t.shownAt(i);
        const text = tab.text != null;
        const h = l.doc;
        assert(h.index < 1 << 16); // doc::DOCS_MAX
        try r.tab_doc.append(a, if (text) NONE else (h.generation << 16) | h.index);
        try r.tab_title.append(a, if (tab.text) |v| v.title else e.session.docs.name(h));
        try r.tab_active.append(a, @intFromBool(i == t.active));
        try r.tab_dirty.append(a, @intFromBool(!text and e.project.isDirty(h)));
        try r.tab_symbol.append(a, @intFromBool(!text and l.view == .symbol and tab.depth > 1));
        try r.tab_text.append(a, @intFromBool(text));
    }
    var active: usize = 0;
    for (r.tab_active.items) |x| active += x;
    assert(active == @intFromBool(n > 0));
}

/// Every option row but the layer colours, in table units: a boolean `0`/`1`, an integer
/// (or a word's index) in decimal, a name as is, `nil` empty.
fn options(a: Allocator, o: *const config.options.Options, r: *StateRows) Allocator.Error!void {
    assert(r.option_name.items.len == 0);
    for (config.options.OPTIONS, 0..) |spec, i| {
        const text: []const u8 = switch (o.get(i)) {
            .bool => |b| if (b) "1" else "0",
            .int => |x| try std.fmt.allocPrint(a, "{d}", .{x}),
            .name => |s| try a.dupe(u8, s),
            .nil => "",
            .colors => continue,
        };
        try r.option_name.append(a, spec.key);
        try r.option_value.append(a, text);
    }
    assert(r.option_name.items.len == r.option_value.items.len);
    assert(r.option_name.items.len < config.options.OPTIONS.len + 1);
}

fn dialogRows(a: Allocator, e: *const Editor, r: *StateRows) Allocator.Error!void {
    assert(r.row_label.items.len == 0);
    r.dialog = switch (e.dialogs.open) {
        .none => null,
        .text => |t| .{
            .kind = "text",
            .purpose = textPurpose(t.purpose),
            .title = t.title,
            .text = t.typed,
            .note = t.note,
        },
        .choose => |c| blk: {
            for (c.labels, c.abouts) |l, x| try row(a, r, l, x, false);
            break :blk .{
                .kind = "choose",
                .purpose = @tagName(c.purpose),
                .text = c.filter,
                .note = c.note,
            };
        },
        .props => |p| blk: {
            for (p.fields) |f| try row(a, r, f.label, f.value, true);
            break :blk .{ .kind = "props", .purpose = @tagName(p.of), .title = p.title };
        },
        .ctx => |c| .{ .kind = "ctx", .purpose = if (c.selected) "selected" else "" },
        .pane_menu => |p| .{ .kind = "pane_menu", .title = p },
        .tab_menu => .{ .kind = "tab_menu" },
        .view_menu => .{ .kind = "view_menu" },
        .row_menu => .{ .kind = "row_menu" },
        .layers => .{ .kind = "layers" },
        .file => .{ .kind = "file" },
        .recover => .{ .kind = "recover" },
        .ask => |q| .{ .kind = "ask", .title = q.title },
        .updates => .{ .kind = "updates" },
        .plugins => |p| .{ .kind = "plugins", .note = p.note },
        // ponytail: the store, grants and settings payloads are their specs' (empty here).
        .store => .{ .kind = "store" },
        .grants => .{ .kind = "grants" },
        .settings => .{ .kind = "settings", .purpose = "user" },
        .chats => .{ .kind = "chats" },
        .chat_activity => .{ .kind = "chat_activity" },
        .palette => .{ .kind = "palette", .text = e.palette.query.items },
    };
    assert(r.row_label.items.len == r.row_value.items.len);
}

fn row(a: Allocator, r: *StateRows, label: []const u8, value: []const u8, editable: bool) !void {
    assert(r.row_label.items.len == r.row_editable.items.len);
    try r.row_label.append(a, label);
    try r.row_value.append(a, value);
    try r.row_editable.append(a, @intFromBool(editable));
}

/// The `Dialog.purpose` of an enter-text dialog.
fn textPurpose(p: router.TextFor) []const u8 {
    return switch (p) {
        .port => |x| if (x.output) "port_out" else "port_in",
        .save_as => |x| if (x.symbol) "save_as_symbol" else "save_as",
        .label, .text, .sym_pin, .setting, .layer_color => @tagName(p),
        .layout_name, .new_cell, .path, .export_to => @tagName(p),
    };
}

fn strsEql(x: []const []const u8, y: []const []const u8) bool {
    if (x.len != y.len) return false;
    for (x, y) |p, q| if (!std.mem.eql(u8, p, q)) return false;
    return true;
}

fn dialogEql(x: ?DialogRow, y: ?DialogRow) bool {
    const p = x orelse return y == null;
    const q = y orelse return false;
    const s = std.mem.eql;
    return s(u8, p.kind, q.kind) and s(u8, p.purpose, q.purpose) and s(u8, p.title, q.title) and
        s(u8, p.text, q.text) and s(u8, p.note, q.note);
}
