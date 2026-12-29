//! Key chords from LCGF input: each press (and auto-repeat) of this frame, its USB HID scancode
//! mapped through a US layout to the keymap's key code (`keymap.Key`: a character, or a named key),
//! with its modifiers, as one `Intent.key` row. Keys are not read while a popup is open; the app
//! looks the chord up in the contexts the focus allows (`keymap.activeContexts`).

const std = @import("std");
const assert = std.debug.assert;
const lcgf = @import("lcgf");
const keymap = @import("../../entity/keymap/keymap.zig");
const ui = @import("../../entity/ui/ui.zig");
const view = @import("ui.zig");
const field = @import("field.zig");
const keyed = @import("keyed.zig");

const Input = lcgf.input.Input;
const Key = keymap.Key;
const ESCAPE = lcgf.widgets_popover.keys.escape;

/// The printable keys from HID 0x2d (`-`) to 0x38 (`/`), unshifted then shifted (0x32 is
/// the non-US `#`, mapped as `\`).
const PUNCT = "-=[]\\\\;'`,./";
const PUNCT_SHIFT = "_+{}||:\"~<>?";
const DIGIT_SHIFT = "!@#$%^&*()";

/// The keymap code of HID scancode `code` with `shift` held; null for a key the keymap has
/// no name for (modifiers, locks).
pub fn keyOf(code: u8, shift: bool) ?u32 {
    const k: ?u32 = switch (code) {
        0x04...0x1d => 'a' + @as(u32, code - 0x04),
        0x1e...0x27 => digit(code - 0x1e, shift),
        0x28 => Key.ENTER,
        0x29 => Key.ESCAPE,
        0x2a => Key.BACKSPACE,
        0x2b => Key.TAB,
        0x2c => ' ',
        0x2d...0x38 => if (shift) PUNCT_SHIFT[code - 0x2d] else PUNCT[code - 0x2d],
        0x3a...0x45 => Key.f(code - 0x3a + 1),
        0x46 => Key.PRINT,
        0x49 => Key.INSERT,
        0x4a => Key.HOME,
        0x4b => Key.PAGE_UP,
        0x4c => Key.DELETE,
        0x4d => Key.END,
        0x4e => Key.PAGE_DOWN,
        0x4f => Key.RIGHT,
        0x50 => Key.LEFT,
        0x51 => Key.DOWN,
        0x52 => Key.UP,
        0x68...0x73 => Key.f(code - 0x68 + 13),
        else => null,
    };
    assert(k == null or k.? < 1 << 24);
    assert(k == null or k.? != 0);
    return k;
}

fn digit(k: u8, shift: bool) u32 {
    assert(k < 10);
    if (shift) return DIGIT_SHIFT[k];
    return if (k == 9) '0' else '1' + @as(u32, k);
}

/// The keymap's modifier bits of LCGF's.
pub fn modsOf(m: Input.Mods) u8 {
    var out: u8 = 0;
    if (m.ctrl) out |= keymap.Mods.CTRL;
    if (m.shift) out |= keymap.Mods.SHIFT;
    if (m.alt) out |= keymap.Mods.ALT;
    if (m.cmd) out |= keymap.Mods.SUPER;
    assert(out & 0xf0 == 0);
    return out;
}

/// Pushes one `Intent.key` per key press of `in`: none while a popup or a context menu is open,
/// nor for the key that closes one, and the Escape that closes dialog `m.dialog` is the dialog's.
pub fn push(
    in: *const Input,
    ch: *const view.Chrome,
    m: *const view.Model,
    out: *view.Intents,
) void {
    if (ch.menus_len > 0 or ch.menus_was > 0 or m.dialog_at != null) return;
    for (in.events) |e| {
        if (e.kind != .press and e.kind != .repeat) continue;
        if (m.dialog != ui.NO_NODE and e.code == ESCAPE) continue;
        // Ctrl+C over selected chat text copied that (`select.zig`), not the canvas's objects.
        if (ch.focus == .none and (ch.select.takes(e) or ch.lines.takes(e))) continue;
        if (ch.focus == .none and keyed.own(ch, e.code)) continue; // it pressed a row of the chat
        if (field.answers(ch, e)) continue; // the agent's question's
        // Up, Down and Enter are the list's whose row they mark (`overlay.walkList`).
        const walks = e.code == 0x52 or e.code == 0x51 or e.code == 0x28;
        if (walks and ch.hl != ui.NO_NODE) continue;
        const code = keyOf(e.code, e.mods.shift) orelse continue;
        const chord = keymap.Chord.init(modsOf(e.mods), code);
        out.push(.{ .key = .{ .chord = chord, .typing = ch.focus != .none or ch.typed } });
    }
}

test "HID scancodes map to keymap keys through the US layout" {
    const t = std.testing;
    try t.expectEqual(@as(?u32, 'a'), keyOf(0x04, false));
    try t.expectEqual(@as(?u32, 'z'), keyOf(0x1d, true));
    try t.expectEqual(@as(?u32, '0'), keyOf(0x27, false));
    try t.expectEqual(@as(?u32, '%'), keyOf(0x22, true));
    try t.expectEqual(@as(?u32, Key.ESCAPE), keyOf(0x29, false));
    try t.expectEqual(@as(?u32, Key.f(12)), keyOf(0x45, false));
    try t.expectEqual(@as(?u32, '/'), keyOf(0x38, false));
    try t.expectEqual(@as(?u32, '?'), keyOf(0x38, true));
    try t.expectEqual(@as(?u32, null), keyOf(0xe0, false));
    const c = keymap.Chord.init(modsOf(.{ .ctrl = true, .shift = true }), keyOf(0x16, true).?);
    try t.expectEqual(keymap.Chord.parse("Ctrl+Shift+S").?, c);
}
