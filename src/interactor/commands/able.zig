//! Why a command of the menus and the toolbar can do nothing now: they grey it with these words.
//! A key runs it all the same, and the command answers by itself. Pure.

const std = @import("std");
const assert = std.debug.assert;
const commands = @import("../../entity/commands/cmd.zig");
const doc = @import("../../entity/doc/doc.zig");
const ed = @import("editor.zig");
const family_mod = @import("family.zig");
const Cmd = commands.Cmd;
const Editor = ed.Editor;

/// What of the editor the answers depend on.
// tidy: allow-fn(bool-heavy-struct) the key the presenter keeps its greyed rows by
pub const State = bitpack struct(u16) {
    undo: bool,
    redo: bool,
    /// The cell has a change of the agent's that waits.
    staged: bool,
    /// A simulation runs.
    running: bool,
    /// The cell shown was entered from the one above it.
    below: bool,
    selected: bool,
    /// Exactly one part is selected, and at least one.
    part: bool,
    parts: bool,
    copied: bool,
    /// A read-only text is in front, and no dialog that asks for something.
    text: bool,
    _: u6 = 0,

    /// The state of `e`.
    pub fn of(e: *const Editor) State {
        const t = &e.session.tabs;
        const h: ?doc.open.DocHandle = if (e.active()) |a| a[0] else null;
        const steps = if (h) |x| e.project.historyLen(x) else .{ 0, 0 };
        var parts: usize = 0;
        for (e.selected()) |k| parts += @intFromBool(k.table() == .instances);
        assert(parts <= e.selected().len);
        return .{
            .undo = steps[0] > 0,
            .redo = steps[1] > 0,
            .staged = if (h) |x| doc.requests.stages(&e.project, x).len > 0 else false,
            .running = e.sim.running,
            .below = t.tabs.items.len > 0 and t.tabs.items[t.active].depth > 1,
            .selected = e.selected().len + e.partialEnds().len > 0,
            .part = parts == 1,
            .parts = parts > 0,
            .copied = e.clipboard.len > 0,
            .text = t.textView() != null and !e.dialogs.asking(),
        };
    }

    /// Why `cmd` can do nothing; null when it can.
    pub fn why(s: State, cmd: Cmd) ?[]const u8 {
        if (s.text and !cmd.textTab() and !family_mod.family(cmd).early()) {
            return "go to a drawing's tab first: this one shows a text";
        }
        const off, const text = switch (cmd) {
            .undo => .{ !s.undo, "nothing to undo" },
            .redo => .{ !s.redo, "nothing to redo" },
            .accept_staged, .reject_staged => .{ !s.staged, "no change of the agent waits here" },
            .sim_cancel => .{ !s.running, "nothing runs" },
            .ascend => .{ !s.below, "this is the top cell" },
            .toggle_ignore => .{ !s.parts, "select a part first" },
            .paste => .{ !s.copied, "nothing was copied yet" },
            .descend, .descend_symbol, .open_sub_tab, .open_symbol_tab => .{
                !s.part,
                "select one part first",
            },
            .props,
            .props_editor,
            .props_view,
            .copy,
            .cut,
            .delete,
            .duplicate,
            .move,
            .move_kiss,
            .move_stretch,
            .rotate,
            .flip,
            .v_flip,
            .rotate_in_place,
            .flip_in_place,
            .v_flip_in_place,
            => .{ !s.selected, "select something first" },
            else => return null,
        };
        return if (off) text else null;
    }
};

test "the menus grey what can do nothing now" {
    const t = std.testing;
    const idle: State = @bitCast(@as(u16, 0));
    try t.expectEqualStrings("nothing to undo", idle.why(.undo).?);
    try t.expect(idle.why(.delete) != null and idle.why(.sim_cancel) != null);
    try t.expect(idle.why(.save) == null and idle.why(.insert_wire) == null);
    var busy = idle;
    busy.undo = true;
    busy.running = true;
    try t.expect(busy.why(.undo) == null and busy.why(.sim_cancel) == null);
    try t.expect(busy.why(.redo) != null);
    var text = idle;
    text.text = true;
    try t.expect(text.why(.insert_wire) != null);
    try t.expect(text.why(.netlist) == null and text.why(.palette) == null);
}
