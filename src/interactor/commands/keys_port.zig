//! The editor's side of `keymap.list`: the composed keymap (the default UI's `key` records and
//! every plugin's, as the app composed them) as chord, command and context text. The harness merges
//! the person's config rows over it. Everything is allocated in the caller's arena.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const keymap = @import("../../entity/keymap/keymap.zig");
const ed = @import("editor.zig");
const Editor = ed.Editor;

/// One binding as text; `context` is `always` or a `keymap.When` word.
pub const Row = struct { chord: []const u8, command: []const u8, context: []const u8 };

/// Every row of the composed keymap, in its (chord, context) order; none without a composed UI.
pub fn rows(e: *const Editor, a: Allocator) Allocator.Error![]const Row {
    const strings = e.ui_strings orelse return &.{};
    const k = &e.keymap;
    assert(k.chord.items.len == k.command.items.len);
    const out = try a.alloc(Row, k.chord.items.len);
    for (out, k.chord.items, k.when.items, k.command.items) |*r, chord, when, cmd| {
        const name: []const u8 = if (cmd == keymap.Keymap.UNBOUND)
            "-"
        else
            keymap.commands.current(strings.get(@fromBackingInt(cmd)));
        r.* = .{
            .chord = try std.fmt.allocPrint(a, "{f}", .{chord}),
            .command = name,
            .context = @tagName(when),
        };
    }
    return out;
}
