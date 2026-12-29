//! The field with the keyboard (`Chrome.focus`) as the editor's state moves it: a command asks for
//! one (`dialogs.focus_next`), a closed dialog's or bar's field gives it back, a field of the
//! properties form keeps to its own row when the rows are read again, and one of the docs page
//! applies what was typed when the keyboard leaves it.

const std = @import("std");
const assert = std.debug.assert;
const lcgf = @import("lcgf");
const ui = @import("../entity/ui/ui.zig");
const editor = @import("../interactor/commands/editor.zig");
const view = @import("../view/gui/gui.zig").ui;
const Screen = @import("../app.zig").Screen;

/// The prefix of the properties form's nodes, its close button, which Escape presses, and the pane
/// of its rows.
const FORM = "props.form.";
const FORM_CLOSE = FORM ++ "x";
const FORM_BODY = FORM ++ "body";

/// After the UI is presented: a command asked for the keyboard in a field
/// (`dialogs.focus_next`, once its node is in the composed tables): the view's focus goes to it,
/// editing the node's value.
pub fn take(s: *Screen) void {
    assert(view.windowOf(&s.tables) != null);
    if (s.chrome.focus != .none and !reachable(s, s.chrome.focus)) {
        s.chrome.focus = .none;
        s.toolkit_focus = .none;
    }
    if (s.form_serial != s.ed.form.serial) {
        s.form_serial = s.ed.form.serial;
        if (formField(s)) |i| {
            const value = s.strings.get(s.tables.nodes.prop(.value)[i]);
            if (!std.mem.eql(u8, s.chrome.edit.text(), value)) s.chrome.setEdit(value);
        }
    }
    if (s.form_visit != s.ed.form.visit) {
        s.form_visit = s.ed.form.visit;
        if (s.strings.find(FORM_BODY)) |body| s.chrome.keep(body, 0); // another object's rows
    }
    const id = s.ed.dialogs.focus_next orelse return;
    const sym = s.strings.find(id) orelse return;
    const i = s.tables.nodes.find(sym) orelse {
        if (!s.ed.flags.ui_stale) s.ed.dialogs.focus_next = null; // no such field
        return;
    };
    s.ed.dialogs.focus_next = null;
    s.toolkit_focus = view.idOf(&s.tables, i); // the toolkit's keyboard (`give`)
    s.chrome.focus = sym;
    s.chrome.revealed = .none; // scrolled into view, though it was there before
    s.chrome.setEdit(s.strings.get(s.tables.nodes.prop(.value)[i]));
    // The form opens to change a value, the search for another word, a chat's find bar and name to
    // write another: what is typed replaces it.
    const again = for ([_][]const u8{
        editor.panes_cmd.SEARCH, "agent.find.text", "dialog.chats.name",
    }) |x| {
        if (std.mem.eql(u8, id, x)) break true;
    } else false;
    // So it does a new variable of the docs page.
    const named = docsField(s, sym) and !std.mem.endsWith(u8, id, ".edit");
    if (again or named or formField(s) != null) s.chrome.edit.editor().anchor = 0;
    // A file is renamed: its name is marked, between its folder and its extension.
    const d = &s.ed.dialogs.open;
    if (d.* == .text and d.text.purpose == .path) {
        const ed = s.chrome.edit.editor();
        const path = s.chrome.edit.text();
        ed.caret = @intCast(path.len - std.fs.path.extension(path).len);
        ed.anchor = @intCast(path.len - std.fs.path.basename(path).len);
    }
}

/// The docs page's blocks (`presenter/editor/docs.zig`).
const DOCS = "docs.b.";

fn docsField(s: *const Screen, sym: ui.Sym) bool {
    return sym != .none and std.mem.startsWith(u8, s.strings.get(sym), DOCS);
}

/// The command that applies what was typed in the field of the docs page the keyboard left this
/// frame; null when it left none, by Escape (that drops it) or by a command of its own (Enter).
pub fn docsLeft(s: *Screen, intents: []const view.Intent, escaped: bool) ?[]const u8 {
    const was = s.docs_field;
    s.docs_field = if (docsField(s, s.chrome.focus)) s.chrome.focus else .none;
    if (was == .none or was == s.docs_field) return null;
    if (escaped) {
        editor.docs_cmd.drop(&s.ed);
        return null;
    }
    const ids = s.tables.nodes.items(.id);
    for (intents) |i| if (i == .command and ids[i.command.node] == was) return null;
    if (s.ed.page.editing != null) return "docs.prose_ok";
    return if (s.ed.page.field != null) "docs.var_ok" else null;
}

/// Whether the caret is in a field of the agent's pane.
pub fn inChat(s: *const Screen) bool {
    const id = s.chrome.focus;
    return id != .none and std.mem.startsWith(u8, s.strings.get(id), "agent.");
}

/// The Tab key (USB HID).
const TAB = 0x2b;

/// Gives the toolkit's keyboard to the field `take` chose, in this frame and once more in the next:
/// the toolkit hands it back to what had it before a dialog one frame after that is gone.
pub fn give(s: *Screen, f: *lcgf.frame.Frame) void {
    for (f.in.events) |e| if (e.code == TAB and e.mods.ctrl) {
        // It goes from one tab to the next: the toolkit, for which each Tab is one, moved it.
        f.ctx.inter.focus = s.toolkit_had;
        f.ctx.focus.last = s.toolkit_had;
    };
    const again = s.toolkit_again;
    s.toolkit_again = s.toolkit_focus;
    if (s.toolkit_focus) |id| {
        s.toolkit_focus = null;
        f.ctx.inter.focus = @backingInt(id);
        f.ctx.waker.post();
    } else if (again) |id| {
        const still = s.chrome.focus != .none and id == view.ROOT.with(@backingInt(s.chrome.focus));
        if (still) f.ctx.inter.focus = @backingInt(id);
    }
}

/// The node of the properties form's field that has the keyboard, if one has.
fn formField(s: *const Screen) ?ui.NodeIx {
    if (s.chrome.focus == .none) return null;
    if (!std.mem.startsWith(u8, s.strings.get(s.chrome.focus), FORM)) return null;
    return s.tables.nodes.find(s.chrome.focus);
}

/// The properties form's close button while a field of it has the keyboard: Escape there is Cancel.
pub fn formClose(s: *const Screen) ?ui.NodeIx {
    if (formField(s) == null) return null;
    return s.tables.nodes.find(s.strings.find(FORM_CLOSE) orelse return null);
}

/// Whether the keyboard may be in field `sym`: it is in the composed tables (its bar did
/// not close) and in the dialog shown, or in the page while none is. A closed dialog's
/// field, or the page's under a dialog, gives the keyboard back.
fn reachable(s: *const Screen, sym: ui.Sym) bool {
    assert(sym != .none);
    const nodes = &s.tables.nodes;
    var i = nodes.find(sym) orelse return false;
    while (nodes.items(.parent)[i] != ui.NO_NODE) i = nodes.items(.parent)[i];
    const id = s.ed.dialogs.shown orelse return nodes.items(.kind)[i] != .dialog;
    const shown = s.strings.find(id) orelse return true;
    const d = nodes.find(shown) orelse return true; // not composed yet
    return i == d;
}
