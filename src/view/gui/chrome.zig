//! The view's own widget state, kept by the app between frames: open menus, the focused field's
//! edit buffer, split sizes, scroll offsets, the keyboard's place, as LCGF widgets keep theirs.
//! Nodes are held by row and moved when the tables are composed again (`Chrome.moveTo`).

const std = @import("std");
const assert = std.debug.assert;
const lcgf = @import("lcgf");
const ui = @import("../../entity/ui/ui.zig");
const canvas_view = @import("canvas.zig");
const field_view = @import("field.zig");
const icons_mod = @import("icons.zig");
const lines_view = @import("lines.zig");
const overlay = @import("overlay.zig");
const pictures_mod = @import("pictures.zig");
const prose_mod = @import("prose.zig");
const select_mod = @import("select.zig");
const strip_view = @import("strip.zig");
const tall = @import("tall.zig");
const waves_view = @import("waves.zig");

const NodeIx = ui.NodeIx;
const NO_NODE = ui.NO_NODE;
/// A field's edit buffer.
const Text = lcgf.widgets_textfield.Text(ui.FIELD_MAX);
/// Splits and scroll panes whose state is kept; later ones use their defaults.
pub const KEPT_MAX = 64;

/// The view's own widget state, kept by the app between frames.
pub const Chrome = struct {
    /// The open popup chain: a menubar title or dropdown, then each cascade.
    menus: [overlay.MENU_DEPTH]NodeIx = undefined,
    menus_len: u8 = 0,
    /// How far each popup of the chain is scrolled, px (`overlay.turn`).
    menus_off: [overlay.MENU_DEPTH]f32 = @splat(0),
    /// `menus_len` as this frame began: the key that closes a popup is the popup's (`keys.push`).
    menus_was: u8 = 0,
    /// The field with the keyboard (its id symbol), and its edit buffer.
    focus: ui.Sym = .none,
    edit: Text = .{},
    undo: field_view.Undo = .{},
    /// The text of the field being drawn while it does not have the keyboard (`field.zig`).
    idle: Text = .{},
    /// A field had the keyboard as this frame began: the Enter it took is not the canvas's too.
    typed: bool = false,
    /// What the field that lost the keyboard this frame held (`field.leave`).
    left: [ui.FIELD_MAX]u8 = undefined,
    /// Kept-pane px per split, and offset px per scroll pane, by node id symbol.
    kept_id: [KEPT_MAX]ui.Sym = @splat(.none),
    kept_px: [KEPT_MAX]f32 = @splat(0),
    /// The split a person sized since the app last took it (a drag, a double click), whose
    /// size the app saves once the button is up.
    sized: ui.Sym = .none,
    /// The button (0 left, 1 middle, 2 right) of a press on the canvas still held (pointer
    /// capture).
    canvas_held: ?u8 = null,
    /// The nodes this frame drew the schematic with (`canvas.redraw`), null without one.
    canvas: ?canvas_view.Nodes = null,
    /// The same of a press on the layout's picture.
    layout_held: ?u8 = null,
    /// What the pointer did since last frame (`canvas.zig`).
    ptr: canvas_view.Pointing = .{},
    /// The main area's halves lay above each other (the app's, `trackWork`).
    stacked: u1 = 0,
    /// The icon atlas the rows draw from (the app's, filled on compose); none: labels.
    icons: ?*const icons_mod.Icons = null,
    /// The row whose tooltip is timed or shown (`overlay.tooltip`), and its timer.
    tip_node: NodeIx = NO_NODE,
    tip: lcgf.widgets_tooltip.Tip = .{},
    /// The address of the link under the pointer, its tooltip ("" none); of this frame.
    tip_link: []const u8 = "",
    /// A row reported the pointer resting on `tip_node` this frame.
    tip_seen: bool = false,
    /// The popup item or dialog row the keyboard highlights (Up, Down; Enter runs it).
    hl: NodeIx = NO_NODE,
    /// Where the pointer was last frame, and until when it is on its way to a cascade
    /// (`overlay.aim`).
    aim_from: [2]f32 = @splat(0),
    aim_until: f64 = 0,
    /// Where the press on the tab being dragged was, and where in the window it would land
    /// (`strip.drag`).
    drag_from: ?[2]f32 = null,
    drop_x: ?f32 = null,
    /// The pointer over the waves (`waves.zig`).
    wave: waves_view.Pointer = .{},
    /// The prose view's buffers (`prose.zig`), and the pictures it draws (the app's, filled
    /// on compose; none: images show their alt text).
    prose: prose_mod.Scratch = .{},
    pictures: ?*const pictures_mod.Pictures = null,
    /// The text of a message the person selected (`select.zig`).
    select: select_mod.Select = .{},
    /// What is marked in a text tab (`lines.zig`).
    lines: lines_view.Mark = .{},
    /// Row heights of the windowed pane of uneven rows (`tall.zig`, the agent's log).
    tall: tall.Heights = .{},
    /// The chat's node with the keyboard, drawn this frame (`keyed.zig`), and last frame's.
    keyed: NodeIx = NO_NODE,
    was_keyed: NodeIx = NO_NODE,
    /// Tab or an arrow moved the keyboard's focus since the last press, and the node it is on is
    /// in a list that takes the arrows (`keyed.zig`).
    tabbed: bool = false,
    in_list: bool = false,
    /// What each `tabs` row last brought into view (`strip.zig`).
    strips: [4]strip_view.Shown = @splat(.{}),
    /// The form's field last scrolled into view (`scroll.zig`).
    revealed: ui.Sym = .none,
    /// The pinned ask's Allow as it was first on screen, and when (`field.zig`).
    ask_for: ui.Sym = .none,
    ask_at: f64 = 0,
    /// The end of the running install's output as it was last laid out, and whether the person
    /// turned its box back from there (`scroll.zig`).
    output_end: f32 = 0,
    output_held: bool = false,
    /// Frames to draw though nothing asks for one: a scroll bar came or went (`scroll.zig`).
    owed: u8 = 0,
    /// Where a held scroll bar was grabbed, px below its thumb's top.
    grab: f32 = 0,
    /// The box that scrolls sideways: how far it is, and how wide its rows are (`scroll.sideEnd`).
    side: struct { off: f32 = 0, wide: f32 = 0 } = .{},
    /// This frame shows rows no earlier one measured (the UI was composed, the window was sized
    /// or a divider let go): every row is built. Else a scroll pane builds the rows it shows
    /// (`culled`). The app sets it; a host that never does builds every row.
    fresh: bool = true,
    /// A divider moved: the first frame with the button up is `fresh`.
    resized: bool = false,
    /// A frame ran past the context's limits and that was logged (once).
    full_warned: bool = false,

    /// The kept value of node `id` (`dflt` when none).
    pub fn kept(c: *const Chrome, id: ui.Sym, dflt: f32) f32 {
        assert(id != .none);
        const k = std.mem.indexOfScalar(ui.Sym, &c.kept_id, id) orelse return dflt;
        return c.kept_px[k];
    }

    /// Puts `text` in the edit buffer: another text than was edited, with nothing to undo.
    pub fn setEdit(c: *Chrome, text: []const u8) void {
        c.edit.ed.history = .{};
        c.edit.set(text);
    }

    /// Moves every node this chrome holds from tables `old` to `new` (a compose renumbers the
    /// nodes): found again by id. A popup whose node is gone closes with the ones after it.
    pub fn moveTo(c: *Chrome, old: *const ui.UiTables, new: *const ui.UiTables) void {
        assert(c.menus_len <= overlay.MENU_DEPTH);
        for (c.menus[0..c.menus_len], 0..) |*m, k| {
            m.* = movedNode(old, new, m.*);
            if (m.* != NO_NODE) continue;
            c.menus_len = @intCast(k);
            break;
        }
        c.hl = movedNode(old, new, c.hl);
        c.keyed = movedNode(old, new, c.keyed);
        c.tip_node = movedNode(old, new, c.tip_node);
        if (c.tip_node == NO_NODE) c.tip = .{};
    }

    /// Keeps `v` for node `id`; a full table keeps nothing new.
    pub fn keep(c: *Chrome, id: ui.Sym, v: f32) void {
        assert(id != .none);
        const k = std.mem.indexOfScalar(ui.Sym, &c.kept_id, id) orelse
            std.mem.indexOfScalar(ui.Sym, &c.kept_id, .none) orelse return;
        c.kept_id[k] = id;
        c.kept_px[k] = v;
    }
};

/// Node `i` of tables `old` in tables `new`, by its id; `NO_NODE` when it is gone or its
/// kind changed.
fn movedNode(old: *const ui.UiTables, new: *const ui.UiTables, i: NodeIx) NodeIx {
    if (i == NO_NODE) return NO_NODE;
    const j = new.nodes.find(old.nodes.items(.id)[i]) orelse return NO_NODE;
    const same = old.nodes.items(.kind)[i] == new.nodes.items(.kind)[j];
    return if (same) j else NO_NODE;
}
