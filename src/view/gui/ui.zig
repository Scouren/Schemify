//! The UI view: walks the composed `UiNodes` each frame and draws every `Kind` through LCGF's
//! runtime `Frame`, styled from `UiStyles` (`look.zig`). Reads only its `Model` (the composed
//! tables, the open dialog, the canvas model) and its `Chrome` (the view's own widget state: open
//! menus, the focused field's edit buffer, split sizes, scroll offsets, as LCGF widgets keep
//! theirs); writes this frame's `Intent` rows. No callbacks: a click is an `Intent.command` row the
//! app hands to the interactor.
//!
//! Walk: rows are in pre-order with `end` (one past the subtree), so the walk is one loop with
//! an explicit stack of open containers, never recursion on the tables' depth (≤ `DEPTH_MAX`,
//! deeper rows are dropped). Ids are `ROOT.with(node id symbol)`: stable across frames and
//! across composes. Overlays (dialog, then popups) are built after the page, at the root.
//! Scroll panes, splits, text fields and the canvas cell are drawn by `scroll.zig`, `split.zig`,
//! `field.zig` and `canvas.zig` over this file's `Walk`, as `overlay.zig` is.

const std = @import("std");
const assert = std.debug.assert;
const lcgf = @import("lcgf");
const ui = @import("../../entity/ui/ui.zig");
const icon = @import("../../presenter/ui/icon.zig");
const keymap = @import("../../entity/keymap/keymap.zig");
const presenter_canvas = @import("../../presenter/canvas/canvas.zig");
const look = @import("look.zig");
const row_mod = @import("row.zig");
const overlay = @import("overlay.zig");
const canvas_view = @import("canvas.zig");
const waves_view = @import("waves.zig");
const layout_view = @import("layout_preview.zig");
const icons_mod = @import("icons.zig");
const prose_mod = @import("prose.zig");
const prose_node = @import("prose_node.zig");
const select_mod = @import("select.zig");
const lines_view = @import("lines.zig");
const pictures_mod = @import("pictures.zig");
const tall = @import("tall.zig");
const scroll_view = @import("scroll.zig");
const strip_view = @import("strip.zig");
const share_view = @import("share.zig");
const split_view = @import("split.zig");
const field_view = @import("field.zig");
const keyed = @import("keyed.zig");

const Frame = lcgf.frame.Frame;
const Id = lcgf.types.Id;
const Style = lcgf.types.Style;
const Kind = ui.Kind;
const NodeIx = ui.NodeIx;
const Props = look.Props;
const NO_NODE = ui.NO_NODE;

/// Deepest nesting the walk follows.
pub const DEPTH_MAX = 64;
/// Most intents one frame carries; later ones are dropped (a frame has one click).
pub const INTENTS_MAX = 32;
/// A field's edit buffer.
const Text = lcgf.widgets_textfield.Text(ui.FIELD_MAX);
/// Splits and scroll panes whose state the chrome keeps; later ones use their defaults.
pub const KEPT_MAX = 64;
/// Lines a text area grows to with its wrapped text before it scrolls (`field.zig`).
pub const AREA_ROWS = field_view.AREA_ROWS;
/// Scroll panes built a window of rows at a time (`scroll.zig`).
pub const WINDOWED = scroll_view.WINDOWED;
/// The root of every node id.
pub const ROOT: Id = .from("sfy.ui");

/// What the view draws: the composed UI, the open dialog and the canvas.
pub const Model = struct {
    t: *const ui.UiTables,
    s: *const ui.Strings,
    /// The open dialog's node (router), else `NO_NODE`.
    dialog: NodeIx = NO_NODE,
    /// A dialog shown at a point (a context menu): its top-left.
    dialog_at: ?[2]f32 = null,
    /// A backdrop click closes the dialog (a light dialog, or one at a point).
    light: bool = false,
    canvas: ?*const presenter_canvas.Model = null,
    /// What the `graph` nodes draw (the app's): the Results pane's waves, and the graphs of the
    /// docs page, of which a node's `value` names one.
    waves: ?*const waves_view.Draw = null,
    graphs: ?*const waves_view.Draw = null,
    /// The picture of the block's GDS the canvas node `layout.canvas` draws.
    layout: ?*const layout_view.Draw = null,
};

/// One canvas pointer event, logical px in the window.
pub const Pointer = union(enum(u8)) {
    move: [2]f32,
    down: struct { at: [2]f32, button: u8 },
    up: struct { at: [2]f32, button: u8 },
    wheel: struct { at: [2]f32, dy: f32 },
};

/// What a frame of the UI asks of the interactor.
pub const Intent = union(enum(u8)) {
    /// A click on node `node`: run its `command` (a field's with its text in `arg`).
    command: struct { node: NodeIx, arg: []const u8 = "" },
    /// A field's whole text changed: run its `input` command with it.
    input: struct { node: NodeIx, text: []const u8 },
    /// Typed or pasted text with no room for all of it: none was taken.
    refused: struct { bytes: usize },
    /// Escape or a backdrop click closed the dialog.
    close_dialog,
    /// Pointer input over the canvas (or held from a press there).
    canvas: Pointer,
    /// The same over the layout's picture: the wheel, a press and the drag after it.
    layout: Pointer,
    /// A right press on button or tab `node` at `at`: run its `input`, which opens a menu there.
    menu: struct { node: NodeIx, at: [2]f32 },
    /// Tab `node` was dropped at the place of tab `to`, one of its row.
    drop: struct { node: NodeIx, to: NodeIx },
    /// A key press (`keys.zig`); `typing` while a field has the keyboard.
    key: struct { chord: keymap.Chord, typing: bool },
};

/// This frame's intents, in order.
pub const Intents = struct {
    buf: [INTENTS_MAX]Intent = undefined,
    len: u8 = 0,

    /// Appends `i`; a full buffer drops it.
    pub fn push(o: *Intents, i: Intent) void {
        assert(o.len <= INTENTS_MAX);
        if (o.len == INTENTS_MAX) return;
        o.buf[o.len] = i;
        o.len += 1;
    }

    /// The intents pushed this frame.
    pub fn slice(o: *const Intents) []const Intent {
        return o.buf[0..o.len];
    }
};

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
    /// Where a held scroll bar was grabbed, px below its thumb's top.
    grab: f32 = 0,
    /// The box that scrolls sideways: how far it is, and how wide its rows are (`scroll.sideEnd`).
    side: struct { off: f32 = 0, wide: f32 = 0 } = .{},
    /// This frame shows rows no earlier one measured (the UI was composed, the window or a
    /// divider moved): every row is built. Else a scroll pane builds the rows it shows
    /// (`culled`). The app sets it; a host that never does builds every row.
    fresh: bool = true,
    /// A divider was dragged this frame: the next one is `fresh`.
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

/// The node's LCGF id.
pub fn idOf(t: *const ui.UiTables, i: NodeIx) Id {
    return ROOT.with(@backingInt(t.nodes.items(.id)[i]));
}

/// One open container while the rows are walked.
pub const Open = struct {
    end: NodeIx,
    node: NodeIx,
    kind: Kind,
    row: bool,
    stretch: bool,
    child: u32 = 0,
    /// A windowed scroll pane (`windowed`): its children `win_first..win_end` are built.
    win_first: u32 = 0,
    win_end: u32 = std.math.maxInt(u32),
    /// The px of all its rows (0: not windowed), for its scroll range (`scrollEnd`).
    win_total: f32 = 0,
    /// A scroll pane's offset as laid out (its floats scroll with it).
    scroll: f32 = 0,
    /// A scroll pane as last frame laid it out, once `culled` asked: its height and its first
    /// row's top, px. And the row of last frame's tree the next one is looked for from.
    cull: ?struct { high: f32, head: f32 } = null,
    cull_from: u32 = 0,
    cull_pad: f32 = 0,
    /// The section head last met (a `tree` child) is folded: its rows are not built.
    shut: bool = false,
};

/// The walk's state for one frame.
pub const Walk = struct {
    f: *Frame,
    m: *const Model,
    ch: *Chrome,
    out: *Intents,
    stack: [DEPTH_MAX]Open = undefined,
    depth: u8 = 0,
    /// The row with the keyboard.
    focus: NodeIx = NO_NODE,

    /// Node `i`'s string property `p`.
    pub fn str(w: *const Walk, i: NodeIx, p: ui.Prop) []const u8 {
        return w.m.s.get(w.m.t.nodes.prop(p)[i]);
    }

    /// Whether node `i`'s property `p` is true.
    pub fn flag(w: *const Walk, i: NodeIx, p: ui.Prop) bool {
        return w.m.t.nodes.isTrue(w.m.s, i, p);
    }

    /// The container the walk is in, null at the root.
    pub fn parent(w: *const Walk) ?*const Open {
        return if (w.depth == 0) null else &w.stack[w.depth - 1];
    }
};

/// Draws the composed UI into `f`: the first parentless `window` filling the viewport, then
/// the open dialog, then the open popups. Asserts the tables have a window.
pub fn draw(f: *Frame, m: *const Model, ch: *Chrome, out: *Intents) void {
    const nodes = &m.t.nodes;
    const root = windowOf(m.t) orelse return;
    assert(nodes.items(.kind)[root] == .window);
    var w: Walk = .{ .f = f, .m = m, .ch = ch, .out = out, .focus = focusIx(m.t, ch) };
    ch.ptr.take(f.in);
    ch.lines.next();
    ch.typed = ch.focus != .none;
    field_view.leave(&w);
    ch.select.frame(f);
    var s = look.frame(Props.of(m.t, root));
    s.size = .{ .fill, .fill };
    s.shrink = true; // the window is the viewport, however tall its rows
    ch.menus_was = ch.menus_len;
    if (m.dialog == NO_NODE and ch.menus_len == 0) ch.hl = NO_NODE;
    ch.was_keyed = ch.keyed;
    ch.keyed = NO_NODE;
    keyed.begin(&w);
    _ = f.open(idOf(m.t, root), s);
    strip_view.begin(ch);
    // Out of sight it still holds the reader's place; gone from the page it holds nothing.
    const output = if (m.s.find(scroll_view.OUTPUT)) |id| nodes.find(id) else null;
    if (output == null) ch.output_held = false;
    walkChildren(&w, root);
    if (m.dialog == NO_NODE) keyed.ring(&w);
    f.close();
    field_view.askShown(&w);
    if (m.dialog != NO_NODE) {
        overlay.dialog(&w, m.dialog);
        keyed.ring(&w); // over the dialog that has the keyboard
    }
    overlay.popups(&w);
    overlay.tooltip(&w);
    warnFull(f, ch);
    assert(w.depth == 0);
}

/// Logs, once, that this frame ran past the context's node or text rows: LCGF then rewrites
/// its last row, so what was built after it is missing from the window.
fn warnFull(f: *const Frame, ch: *Chrome) void {
    const full = f.tree().overflow or f.texts().overflow;
    if (!full or ch.full_warned) return;
    ch.full_warned = true;
    std.log.warn("ui frame past its limits ({d} nodes, {d} texts): later rows are not drawn", .{
        f.tree().len, f.texts().len,
    });
}

fn focusIx(t: *const ui.UiTables, ch: *const Chrome) NodeIx {
    if (ch.focus == .none) return NO_NODE;
    return t.nodes.find(ch.focus) orelse NO_NODE;
}

/// The first parentless `window` node.
pub fn windowOf(t: *const ui.UiTables) ?NodeIx {
    const kinds = t.nodes.items(.kind);
    const parents = t.nodes.items(.parent);
    for (kinds, parents, 0..) |k, p, i| {
        if (k == .window and p == NO_NODE) return @intCast(i);
    }
    return null;
}

/// Walks the children of open node `top` (already opened by the caller), closing the
/// containers the walk opens. Bounded by the rows of `top`'s subtree.
pub fn walkChildren(w: *Walk, top: NodeIx) void {
    const nodes = &w.m.t.nodes;
    const ends = nodes.items(.end);
    const base = w.depth;
    assert(base < DEPTH_MAX);
    assert(top < nodes.len());
    const p = Props.of(w.m.t, top);
    w.stack[w.depth] = .{
        .end = ends[top],
        .node = top,
        .kind = nodes.items(.kind)[top],
        .row = p.row(),
        .stretch = p.get(.stretch) != 0,
    };
    w.depth += 1;
    var i: NodeIx = top + 1;
    while (i < ends[top]) {
        while (w.stack[w.depth - 1].end <= i) closeTop(w);
        if (scroll_view.outside(w, &i) or scroll_view.culled(w, &i)) continue;
        const at = w.depth - 1;
        const opened = node(w, i);
        w.stack[at].child += 1;
        i = if (opened) i + 1 else ends[i];
    }
    while (w.depth > base + 1) closeTop(w);
    w.depth = base;
    assert(w.depth == base);
}

fn closeTop(w: *Walk) void {
    assert(w.depth > 1);
    const o = w.stack[w.depth - 1];
    if (o.kind == .scroll) scroll_view.scrollEnd(w, o.node);
    if (scroll_view.sideways(w, o.node)) scroll_view.sideEnd(w, o.node);
    if (o.kind == .tabs and o.row) strip_view.end(w, o.node);
    w.f.close();
    w.depth -= 1;
}

/// Draws node `i` under the open top; true when it opened a container whose rows follow.
fn node(w: *Walk, i: NodeIx) bool {
    const t = w.m.t;
    const kind = t.nodes.items(.kind)[i];
    const top = w.parent().?;
    assert(i > top.node);
    assert(i < top.end);
    if (top.kind == .split and top.child == 1) split_view.splitDivider(w, top.node);
    if (folded(w, i, kind)) return false;
    const p = Props.of(t, i);
    switch (kind) {
        .dialog, .window => return false, // roots draw elsewhere
        .item => itemRow(w, i, p), // a popup's rows draw in `overlay.zig`; this one is inline
        .separator => row_mod.separator(w.f, p, top.row),
        .button => if (scroll_view.jumps(w, i)) scroll_view.jump(w, i, p) else {
            rowNode(w, i, kind, p);
        },
        .tab => {
            const holds = t.nodes.items(.end)[i] > i + 1 and w.depth < DEPTH_MAX;
            rowNode(w, i, kind, p);
            if (holds) push(w, i, kind);
            return holds;
        },
        .label, .checkbox, .dropdown, .menu => rowNode(w, i, kind, p),
        .text_input => field_view.field(w, i, p, false),
        .text_area => field_view.field(w, i, p, true),
        .graph => graphNode(w, i, p),
        .math, .prose => if (lines_view.owns(w.m.s.get(t.nodes.items(.id)[i])))
            lines_view.node(w, i, p)
        else
            prose_node.node(w, i, p),
        .canvas => return canvas_view.canvasNode(w, i, p),
        else => return container(w, i, kind, p),
    }
    return false;
}

/// Whether row `i` is folded away. A `tree` row is a section's head: a click folds the rows
/// after it, up to the next head in the same container; a label in it with `checked` shows
/// only in that state (1 open, 0 folded), so a head has both its chevrons.
fn folded(w: *Walk, i: NodeIx, kind: Kind) bool {
    const t = w.m.t;
    const top = &w.stack[w.depth - 1];
    assert(w.depth > 0);
    if (kind == .tree) {
        top.shut = isShut(w, i);
        return false;
    }
    if (top.kind == .tree and kind == .label and t.nodes.items(.checked)[i] != .none) {
        return w.flag(i, .checked) == isShut(w, top.node);
    }
    return top.shut;
}

fn isShut(w: *const Walk, head: NodeIx) bool {
    return w.ch.kept(w.m.t.nodes.items(.id)[head], 0) != 0;
}

/// A `graph` node: the waves in the room its parent has, or a graph of a page (its `value` says
/// which) in a box of its `height`. The pointer over the waves runs the node's command.
fn graphNode(w: *Walk, i: NodeIx, p: Props) void {
    assert(w.depth > 0);
    const top = w.parent().?;
    const page = w.str(i, .value);
    const g: Style = .{ .size = .{ .fill, .px(@max(p.px(.height), 1)) }, .clip = true };
    const id = idOf(w.m.t, i);
    const n = w.f.open(id, look.sized(g, p, .{ .row = top.row, .stretch = true }));
    defer w.f.close();
    const k = std.fmt.parseInt(usize, page, 10) catch 0;
    const d = (if (page.len > 0) w.m.graphs else w.m.waves) orelse return;
    if (!d.ready(k)) return;
    _ = waves_view.node(w.f, id.with(0), d, k);
    if (page.len > 0) { // a click opens its block's text
        if (w.f.interact(n, .button).clicked) w.out.push(.{ .command = .{ .node = i } });
        return;
    }
    const in = w.f.in;
    const r = w.f.interact(n, .any);
    const over = r.hovered and w.m.dialog == NO_NODE and w.ch.menus_len == 0;
    const said = waves_view.pointer(&w.ch.wave, &d.docks[k], .{
        .over = over,
        .x = in.pointer[0] - w.f.lastRect(id).x0,
        .down = w.ch.ptr.buttons,
        .pressed = w.ch.ptr.pressed,
        .wheel = in.wheel,
        .shift = in.mods.shift,
        .now = in.time,
    }) orelse return;
    w.out.push(.{ .command = .{ .node = i, .arg = said } });
}

/// How a child of `top` sits: a column stretches its children, a row only with `stretch`.
pub fn inOf(top: *const Open) look.In {
    return .{ .row = top.row, .stretch = !top.row or top.stretch };
}

/// A container (`window panel toolbar tabs list tree status scroll split menubar`): its frame
/// around its children; one with a `command` runs it on a click its children do not take.
fn container(w: *Walk, i: NodeIx, kind: Kind, p: Props) bool {
    assert(kind != .canvas);
    if (w.depth >= DEPTH_MAX) return false;
    const top = w.parent().?;
    var s = look.sized(look.frame(p), p, inOf(top));
    const along = share_view.along(w, p, top.node);
    if (!along) s.dir = .y;
    if (kind == .split) s.gap = 0;
    if (kind == .status) s.clip = true; // a long message ends at the window's edge
    if (top.kind == .split) s = split_view.splitCell(w, top.node, i, s);
    if (top.kind == .canvas) s = canvas_view.floating(w, i, top.node, kind, s, p.px(.height));
    share_view.box(w, i, p, top.node, &s);
    // A box filling its parent's room along it gives way, so a tall scroll pane deep inside a
    // dock scrolls instead of growing every box up to the window past the viewport; a scroll
    // pane's own rows keep their height (they scroll). Filling across is not enough: LCGF cuts
    // every shrinkable child by the whole overflow, so a pane's fixed rows (the chat's foot and
    // composer) collapsed with its log.
    const fills = s.size[if (top.row) 0 else 1].kind == .grow;
    if (fills and top.kind != .scroll) s.shrink = true;
    if (i == top.node + 1 and canvas_view.isTopRow(w, top.node)) s.shrink = true;
    var win: scroll_view.Window = .{};
    if (kind == .scroll) win = scroll_view.paneFrame(w, i, p, top, &s);
    if (kind == .tabs and p.row()) strip_view.frame(w, i, &s);
    scroll_view.sideFrame(w, i, top.node, &s);
    const n = w.f.open(idOf(w.m.t, i), s);
    if (kind == .scroll or kind == .tabs) _ = w.f.interact(n, .{ .hover = true });
    if (kind == .scroll and w.ch.tabbed and keyed.isList(w, i)) {
        w.f.focusScope(n, lcgf.focus.Scopes.group);
    }
    // What floats on the canvas takes the presses between its own rows: they are not the canvas's.
    if (top.kind == .canvas and !canvas_view.isTopRow(w, i)) {
        _ = w.f.interact(n, .{ .hover = true, .click = true });
    }
    if (w.m.t.nodes.items(.command)[i] != .none and !w.flag(i, .disabled)) {
        const r = w.f.interact(n, keyed.sense(w, i));
        // The class's own `hover-bg` only: the `*` row's is a row's, not a box's.
        const hot = w.m.t.styles.lookup(w.m.t.nodes.items(.class)[i], .@"hover-bg");
        if (r.hovered) if (hot) |v| w.f.setFill(n, look.orBase(.hex(v), p.color(.bg)));
        overlay.tipTarget(w, i, r);
        if (r.clicked or keyed.pressed(w, i, r)) w.out.push(.{ .command = .{ .node = i } });
    }
    if (kind == .tree) {
        const r = w.f.interact(n, .button);
        const turned = r.clicked or keyed.pressed(w, i, r);
        if (turned) w.ch.keep(w.m.t.nodes.items(.id)[i], if (isShut(w, i)) 0 else 1);
    }
    w.stack[w.depth] = .{
        .end = w.m.t.nodes.items(.end)[i],
        .node = i,
        .kind = kind,
        .scroll = s.scroll[1],
        .row = kind == .menubar or along,
        .stretch = p.get(.stretch) != 0,
        .win_first = win.first,
        .win_end = win.end,
        .win_total = win.total,
    };
    w.depth += 1;
    assert(w.depth <= DEPTH_MAX);
    return true;
}

/// The colour item or label `i` stands for: its `value`, `rrggbb`; null with another or none.
pub fn swatchOf(w: *const Walk, i: NodeIx) ?lcgf.types.Color {
    const text = w.str(i, .value);
    if (text.len != 6) return null;
    const rgb = std.fmt.parseInt(u32, text, 16) catch return null;
    return .hex((rgb << 8) | 0xff);
}

/// An `item` under a container (the palette's ranked rows): its label, its `accel` key
/// right-aligned, a click runs its command.
fn itemRow(w: *Walk, i: NodeIx, p: Props) void {
    const t = w.m.t;
    const top = w.parent().?;
    assert(t.nodes.items(.kind)[i] == .item);
    const r = row_mod.row(w.f, .{
        .id = idOf(t, i),
        .props = p,
        .label = w.str(i, .label),
        .accel = w.m.s.get(t.nodes.items(.accel)[i]),
        .check = if (t.nodes.items(.checked)[i] != .none) w.flag(i, .checked) else null,
        .tick = if (w.ch.icons) |ic| ic.get(icon.TICK) else null,
        .swatch = swatchOf(w, i),
        .room = row_mod.room(w.f.lastRect(idOf(t, i)), p),
        .disabled = w.flag(i, .disabled),
        .active = w.m.dialog != NO_NODE and w.ch.hl == i,
        .clickable = t.nodes.items(.command)[i] != .none,
        .rests = w.flag(i, .disabled) and t.nodes.items(.tooltip)[i] != .none,
        .parent_row = top.row,
        .stretch = !top.row or top.stretch,
    });
    overlay.tipTarget(w, i, r);
    if (r.clicked or keyed.pressed(w, i, r)) w.out.push(.{ .command = .{ .node = i } });
}

/// A row widget; a `menu` in a menubar is a title that opens its popup, a `dropdown` opens
/// its items (or runs its command when it has none).
fn rowNode(w: *Walk, i: NodeIx, kind: Kind, p0: Props) void {
    const t = w.m.t;
    const top = w.parent().?;
    assert(kind != .item);
    const title = kind == .menu and top.kind == .menubar;
    const p = if (title) titleProps(w, i) else p0;
    const has_items = kind == .dropdown and t.nodes.items(.end)[i] > i + 1;
    const opens = title or has_items;
    const open = opens and w.ch.menus_len > 0 and w.ch.menus[0] == i;
    const checkable = (kind == .checkbox) and t.nodes.items(.checked)[i] != .none;
    // An icon stands before the words of a label, and of a button whose class has a gap for it.
    const lead = kind == .label or ((kind == .button or kind == .dropdown) and p.get(.gap) > 0);
    const drops = kind == .dropdown and (lead or t.nodes.items(.icon)[i] == .none);
    const r = row_mod.row(w.f, .{
        .id = idOf(t, i),
        .props = p,
        .label = w.str(i, .label),
        .accel = if (kind == .dropdown) w.str(i, .accel) else "",
        .beside = true,
        .room = overlay.room(w, top.node, kind) orelse row_mod.room(w.f.lastRect(idOf(t, i)), p),
        .cap = if (kind == .tab) strip_view.TAB_MAX else share_view.row(w, i, p),
        .check = if (checkable) w.flag(i, .checked) else null,
        .tick = if (w.ch.icons) |ic| ic.get(icon.TICK) else null,
        .swatch = if (kind == .label) swatchOf(w, i) else null,
        .disabled = w.flag(i, .disabled),
        .active = open or ((kind == .tab or kind == .button) and w.flag(i, .checked)),
        .clickable = opens or t.nodes.items(.command)[i] != .none,
        .rests = t.nodes.items(.tooltip)[i] != .none and
            (w.flag(i, .disabled) or (kind == .label and
                (top.kind == .status or keyed.inForm(w, i)))),
        .arrow = if (drops) .down else .none,
        .arrow_icon = if (w.ch.icons) |ic| ic.get(icon.CARET) else null,
        .icon = iconOf(w, i, kind),
        .lead = lead,
        .parent_row = top.row,
        .stretch = !top.row or top.stretch,
        .open = kind == .tab and t.nodes.items(.end)[i] > i + 1 and w.depth < DEPTH_MAX,
        .mouse_only = kind == .button and keyed.passes(w, i),
    });
    overlay.tipTarget(w, i, r);
    // The middle button on a tab presses the button in it, which closes it.
    if (kind == .tab and r.hovered and w.ch.ptr.pressed[1] and t.nodes.items(.end)[i] > i + 1) {
        w.out.push(.{ .command = .{ .node = i + 1 } });
    }
    if (kind == .tab) strip_view.drag(w, i, r);
    // A button's or a tab's `input` is its right press: the menu of what it opens.
    const has_menu = (kind == .button or kind == .tab) and t.nodes.items(.input)[i] != .none;
    const menu = has_menu and !w.flag(i, .disabled);
    if (menu and r.hovered and w.ch.ptr.pressed[2] and w.m.dialog == NO_NODE) {
        w.out.push(.{ .menu = .{ .node = i, .at = w.f.in.pointer } });
    }
    if (opens) {
        // Hovering another title while a menu is open switches to it.
        const switch_to = title and w.ch.menus_len > 0 and !open and r.hovered;
        const clicked = r.clicked or keyed.pressed(w, i, r);
        if (clicked or switch_to) {
            w.ch.menus[0] = i;
            w.ch.menus_len = if (open and clicked) 0 else 1;
        }
        return;
    }
    if (r.clicked or keyed.pressed(w, i, r)) w.out.push(.{ .command = .{ .node = i } });
}

/// Tab `i` is open for the rows it holds, at its end.
fn push(w: *Walk, i: NodeIx, kind: Kind) void {
    assert(w.depth < DEPTH_MAX);
    w.stack[w.depth] = .{
        .end = w.m.t.nodes.items(.end)[i],
        .node = i,
        .kind = kind,
        .row = true,
        .stretch = false,
    };
    w.depth += 1;
}

/// The icon of row `i` (a button, dropdown or label), null when it has none placed.
fn iconOf(w: *const Walk, i: NodeIx, kind: Kind) ?icons_mod.Icon {
    return rowIcon(w.m, w.ch, i, kind);
}

/// The placed icon of node `i` of kind `kind` in `m`, from `ch`'s atlas.
fn rowIcon(m: *const Model, ch: *const Chrome, i: NodeIx, kind: Kind) ?icons_mod.Icon {
    switch (kind) {
        .button, .dropdown, .label, .checkbox => {},
        else => return null,
    }
    const sym = m.t.nodes.items(.icon)[i];
    if (sym == .none) return null;
    const c = ch.icons orelse return null;
    return c.get(m.s.get(sym));
}

/// A menu title's look: its class row, else `menu-title`, then kind `item`.
fn titleProps(w: *const Walk, i: NodeIx) Props {
    const t = w.m.t;
    const class = t.nodes.items(.class)[i];
    if (class != ui.NO_STYLE) return Props.ofClass(t, class, .item);
    const sym = w.m.s.find("menu-title") orelse return Props.ofClass(t, ui.NO_STYLE, .item);
    return Props.ofClass(t, t.styles.row(sym), .item);
}
