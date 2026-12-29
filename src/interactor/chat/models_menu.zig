//! `/model <part of a name>` in the composer: the models the agent program offers, in the menu over
//! the box. A program may offer hundreds, more than a list in the picker can show. Allocation
//! failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const editor = @import("../commands/editor.zig");
const agents = @import("../../entity/agent/agents.zig");
const menu = @import("menu.zig");
const Menu = menu.Menu;
const Chat = @import("chat.zig").Chat;
const Editor = editor.Editor;

const WORD = "/model ";

/// The words behind `/model` that end at the caret (a name has blanks); null: the draft is no such
/// list.
pub fn wordOf(text: []const u8, caret: usize) ?[]const u8 {
    assert(caret <= text.len);
    if (caret < WORD.len or !std.mem.startsWith(u8, text, WORD)) return null;
    const word = std.mem.trim(u8, text[WORD.len..caret], " ");
    return if (std.mem.indexOfScalar(u8, word, '\n') == null) word else null;
}

/// The person typed: the word is `word`. Returns whether the rows changed.
pub fn typed(m: *Menu, word: []const u8, caret: usize) Allocator.Error!bool {
    if (m.shut) |s| if (m.of == .models and s == 0) return false;
    m.shut = null;
    _ = m.arena.reset(.retain_capacity);
    const a = m.arena.allocator();
    const all = try a.alloc(menu.Choice, m.models.len);
    for (all, m.models) |*o, x| o.* = .{ .label = nameOf(x) };
    m.all = all;
    m.sort = .slash;
    m.start = 0;
    m.end = @intCast(caret);
    m.hl = 0;
    m.of = .models;
    m.n, m.more = menu.best(all, word, &m.shown);
    m.open = m.n > 0;
    return true;
}

/// What a model is called: the program's own choice as in the picker.
fn nameOf(m: agents.Model) []const u8 {
    return if (std.mem.eql(u8, m.id, "default")) "Default" else m.name;
}

/// Row `k` was picked: the conversation runs with that model from its next message.
pub fn pick(c: *Chat, e: *Editor, k: u32) !void {
    const m = &c.menu;
    assert(m.of == .models);
    if (!m.open or k >= m.n) return;
    const name = m.shown[k].label;
    for (m.models) |x| if (std.mem.eql(u8, nameOf(x), name)) {
        c.pane.pick(if (std.mem.eql(u8, x.id, "default")) "" else x.id);
        try c.picked(e.frame.allocator());
        try c.tellf("{s}, from your next message on.", .{name});
        break;
    };
    m.close();
    try c.pane.setDraft(c.gpa, "");
    c.pane.sent +%= 1;
    try c.focusInput(e);
}

test "the word behind /model, and the rows it lists" {
    const t = std.testing;
    try t.expectEqualStrings("son", wordOf("/model son", 10).?);
    try t.expectEqualStrings("haiku 4", wordOf("/model haiku 4", 14).?);
    try t.expect(wordOf("/model", 6) == null and wordOf("/models x", 9) == null);
    var m: Menu = .init(t.allocator);
    defer m.deinit();
    m.models = &.{
        .{ .id = "x/opus", .name = "x/Opus" },
        .{ .id = "x/sonnet", .name = "x/Sonnet" },
    };
    try t.expect(try typed(&m, "son", 10));
    try t.expectEqual(1, m.rows().len);
    try t.expectEqualStrings("x/Sonnet", m.rows()[0].label);
    try t.expect(try typed(&m, "none", 11));
    try t.expectEqual(0, m.rows().len);
}
