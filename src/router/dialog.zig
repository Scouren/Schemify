//! Which dialog is open: at most one, with its payload, plus the UI side of it (the shown dialog
//! node, whether a backdrop click closes it, its anchor, the field focused after layout).
//!
//! Every string of an open dialog lives in `arena`, reset when the dialog closes, so a
//! payload lives exactly as long as its dialog. `shown` names a dialog node id: it starts
//! `dialog.` or `core.` (asserted). The settings, store and grants payloads are
//! those specs' and are carried empty here. Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const commands = @import("../entity/commands/cmd.zig");
const doc = @import("../entity/doc/doc.zig");
const Cmd = commands.Cmd;
const DocHandle = doc.open.DocHandle;

/// The properties form, which is no dialog.
pub const form = @import("form.zig");

/// The dialogs a backdrop click closes like Escape: the overlays that only browse or preview, never
/// a consent step.
const LIGHT_DIALOGS = [_][]const u8{
    "dialog.store",
    "dialog.settings",
    "dialog.palette",
    "dialog.chats",
    "dialog.chat_activity",
    "dialog.layers",
    "dialog.updates",
};

/// Which document a name is asked for, and what goes on once it has one.
pub const SaveAs = struct { doc: DocHandle, symbol: bool = false, then: []const u8 = "" };

/// What an enter-text dialog's text is for.
pub const TextFor = union(enum(u8)) {
    label,
    port: struct { output: bool },
    text,
    sym_pin,
    /// File → Save As (as a symbol, else a schematic) and the first save of document `doc`; `then`
    /// runs once it is saved ("" nothing).
    save_as: SaveAs,
    /// The file that export command goes to.
    export_to: Cmd,
    /// A one-number setting (snap, grid, line width…).
    setting: Cmd,
    /// The current layer's `rrggbb`.
    layer_color,
    /// The name to save the docks as.
    layout_name,
    /// The name of the cell the selection moves into (`subckt_cmd.zig`).
    new_cell,
    /// The new path of the cell file `from`, or its copy's.
    path: struct { from: []const u8, copy: bool },
    /// The folder of the project made of the xschem drawings in this one.
    import_to: []const u8,
};

/// What a right-clicked row of the Explorer or of Search is: an index row, a place for a new cell,
/// or a part or net of the open one, which is selected, by its name.
pub const RowMenu = union(enum(u8)) { cell: u32, new, part: []const u8, net: []const u8 };

/// One row of a fields dialog.
pub const Field = struct {
    key: []const u8,
    label: []const u8,
    value: []const u8,
    original: []const u8,
    /// What it is edited with: a text field, a check box (`true` or `false`), or a dropdown of
    /// `choices`.
    control: enum(u8) { text, flag, choice } = .text,
    choices: []const form.Choice = &.{},
};

/// What a fields dialog edits.
const PropsFor = enum(u8) { header, search, pull };

/// A fields dialog (`dialog.props`).
pub const Props = struct { of: PropsFor, title: []const u8, fields: []Field };

/// What a chooser picks for; the last four browse the disk's folders (`browse.zig`).
pub const ChooseFor = enum(u8) {
    insert,
    open,
    waves,
    merge,
    delete,
    compare,
    deck,
    project,
    import,
    package,
    virtuoso,
    theme,
};

/// A chooser row's target: an index row, a path, a folder to go into, or the n-th theme.
pub const Pick = union(enum(u8)) { cell: u32, file: []const u8, folder: []const u8, theme: u16 };

/// Chooser rows listed at most: the UI's record tables hold 65,534 nodes in all.
pub const CHOOSER_ROWS = 50_000;

/// The chooser dialog (`dialog.choose`): ≤ `CHOOSER_ROWS` rows.
const Chooser = struct {
    purpose: ChooseFor,
    filter: []const u8 = "",
    labels: [][]const u8 = &.{},
    /// What each row's cell says it is ("": nothing, or a file).
    abouts: [][]const u8 = &.{},
    picks: []Pick = &.{},
    /// Why no row is there, when that is not that nothing matches.
    note: []const u8 = "",
};

/// What `dialog.ask` asks, before work is lost or where something is wrong (`asks.zig`): its two
/// lines, the words of its first button and of the second ("" it has none), and the file it is
/// about, a delete's with its library row, a save's with its document, or the chat's (`chat`: its
/// ms).
pub const Ask = struct {
    what: enum {
        close,
        quit,
        leave,
        delete,
        symbol,
        chat,
        broken,
        replace,
        read_only,
        export_over,
    },
    title: []const u8,
    why: []const u8,
    yes: []const u8,
    no: []const u8 = "",
    path: []const u8 = "",
    lib: u8 = 0,
    save: ?SaveAs = null,
    cmd: ?Cmd = null,
};

/// The open dialog.
pub const Dialog = union(enum(u8)) {
    none,
    ask: Ask,
    choose: Chooser,
    props: Props,
    text: struct {
        purpose: TextFor,
        title: []const u8,
        typed: []const u8 = "",
        /// A line under the title: what it is for, or what was wrong with the text.
        note: []const u8 = "",
    },
    /// The canvas context menu; `selected`: something was selected when it opened.
    ctx: struct { selected: bool },
    /// A pane's menu (the dock header's `···`), by pane id.
    pane_menu: []const u8,
    /// A tab's menu (its right click), by its place in the bar.
    tab_menu: u8,
    /// The menu of a row of the Explorer.
    row_menu: RowMenu,
    /// The menu of a button of the view strip: its place in the strip (`work_cmd.Name`).
    view_menu: u8,
    layers,
    /// Edit file: the edited canonical text.
    file: []const u8,
    /// Project trust (`core.trust`) and its note.
    plugins: struct { note: []const u8 = "" },
    /// The settings spec's overlay.
    settings,
    /// The store spec's overlay.
    store,
    /// The command palette (its rows: `Editor.palette`, drawn by the palette presenter).
    palette,
    /// The agent's past conversations (its rows are the chat pane's).
    chats,
    chat_activity,
    /// The store's permission dialog.
    grants,
    /// Crash recovery of a document.
    recover: struct { doc: DocHandle, records: u32 },
    /// The update check's answer (`Editor.update`).
    updates,
};

/// The open dialog and its UI state.
pub const Dialogs = struct {
    arena: std.heap.ArenaAllocator,
    open: Dialog = .none,
    /// The dialog node the UI shows (static id), null for none.
    shown: ?[]const u8 = null,
    /// A backdrop click closes it.
    light: bool = false,
    /// Screen point the dialog is anchored at (the context menu).
    anchor: ?[2]f32 = null,
    /// The field to focus after the next layout (static id or arena text).
    focus_next: ?[]const u8 = null,

    /// No dialog, strings from `gpa`.
    pub fn init(gpa: Allocator) Dialogs {
        return .{ .arena = .init(gpa) };
    }

    /// Frees the payload strings.
    pub fn deinit(d: *Dialogs) void {
        assert(d.shown == null or d.shown.?.len > 0);
        d.arena.deinit();
        d.* = undefined;
    }

    /// The allocator payload strings live in until the dialog closes.
    pub fn strings(d: *Dialogs) Allocator {
        return d.arena.allocator();
    }

    /// Whether a dialog is open, ours or the UI's: only dialog commands run then.
    pub fn modal(d: *const Dialogs) bool {
        return d.open != .none or d.shown != null;
    }

    /// Whether the dialog open asks for something: it is no menu, and no page beside which the
    /// menus stay live.
    pub fn asking(d: *const Dialogs) bool {
        return switch (d.open) {
            .none, .ctx, .pane_menu, .tab_menu, .row_menu, .view_menu, .settings, .store => false,
            else => true,
        };
    }

    /// Opens `dialog` shown as node `id` (light when `LIGHT_DIALOGS` lists it).
    pub fn show(d: *Dialogs, dialog: Dialog, id: []const u8) void {
        assert(std.mem.startsWith(u8, id, "dialog.") or std.mem.startsWith(u8, id, "core."));
        d.open = dialog;
        d.shown = id;
        d.light = isLight(id);
        d.anchor = null;
        assert(!std.mem.startsWith(u8, id, "core.") or !d.light);
    }

    /// Opens `dialog` as node `id` anchored at screen point `at`.
    pub fn showAt(d: *Dialogs, dialog: Dialog, id: []const u8, at: [2]f32) void {
        assert(std.math.isFinite(at[0]));
        assert(std.math.isFinite(at[1]));
        d.show(dialog, id);
        d.anchor = at;
    }

    /// Closes the dialog and frees its strings (a payload read before must be copied).
    pub fn close(d: *Dialogs) void {
        d.open = .none;
        d.shown = null;
        d.light = false;
        d.anchor = null;
        _ = d.arena.reset(.retain_capacity);
        assert(!d.modal());
    }
};

/// Whether node `id` is a light dialog.
fn isLight(id: []const u8) bool {
    for (LIGHT_DIALOGS) |l| if (std.mem.eql(u8, l, id)) return true;
    return false;
}

test "a dialog opens, anchors and closes with its strings" {
    const gpa = std.testing.allocator;
    var d: Dialogs = .init(gpa);
    defer d.deinit();
    try std.testing.expect(!d.modal());
    const title = try d.strings().dupe(u8, "Net label");
    d.show(.{ .text = .{ .purpose = .label, .title = title } }, "dialog.enter_text");
    try std.testing.expect(d.modal() and !d.light);
    d.show(.layers, "dialog.layers");
    try std.testing.expect(d.light);
    d.showAt(.{ .ctx = .{ .selected = false } }, "dialog.ctx", .{ 3, 4 });
    try std.testing.expectEqual(@as(f32, 4), d.anchor.?[1]);
    d.close();
    try std.testing.expect(!d.modal() and d.anchor == null);
    try std.testing.expect(isLight("dialog.palette") and !isLight("core.trust"));
}
