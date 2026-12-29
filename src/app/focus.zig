//! The field with the keyboard (`Chrome.focus`) as the editor's state moves it: a command asks for
//! one (`dialogs.focus_next`), a closed dialog's or bar's field gives it back, and a field of the
//! properties form keeps to its own row when the rows are read again.

const std = @import("std");
const assert = std.debug.assert;
const lcgf = @import("lcgf");
const ui = @import("../entity/ui/ui.zig");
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
    // The form opens to change a value, a chat's find bar and name to write another: what is typed
    // replaces what is there.
    const whole = for ([_][]const u8{ "agent.find.text", "dialog.chats.name" }) |x| {
        if (std.mem.eql(u8, s.strings.get(sym), x)) break true;
    } else formField(s) != null;
    if (whole) s.chrome.edit.editor().anchor = 0;
}

/// Gives the toolkit's keyboard to the field `take` chose, in this frame and once more in the next:
/// the toolkit hands it back to what had it before a dialog one frame after that is gone.
pub fn give(s: *Screen, f: *lcgf.frame.Frame) void {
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
