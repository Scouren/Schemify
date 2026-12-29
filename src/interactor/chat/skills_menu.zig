//! `/skills`: the composer's menu as the list of skills, each with whose
//! it is, its size, on or off, and when it was last used. The word behind `/skills` narrows it.
//! A picked row writes what it does into the box (`/skills off <name>`, `/skills new <name>`), and
//! sending that does it (`<state>/prompt/skills`, a template in the person's folder). A file that
//! cannot be used is a row that says why; one of a project that is not trusted says that only the
//! person's `/name` opens it. Only the person sends (`agent.send`), so only they change anything.
//! Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const editor = @import("../commands/editor.zig");
const harness = @import("../harness/harness.zig");
const presenter = @import("../../presenter/chat/chat.zig");
const menu = @import("menu.zig");
const Chat = @import("chat.zig").Chat;
const Editor = editor.Editor;
const Choice = presenter.Choice;
const Menu = menu.Menu;
const skills = harness.skills;

/// How a draft that lists the skills begins.
const WORD = "/skills ";
/// The row that makes a skill.
const NEW = "New skill";

/// The word behind `/skills` that ends at the caret; null: the draft is no such list.
pub fn wordOf(text: []const u8, caret: usize) ?[]const u8 {
    assert(caret <= text.len);
    if (caret < WORD.len or !std.mem.startsWith(u8, text, WORD)) return null;
    const word = std.mem.trim(u8, text[WORD.len..caret], " ");
    return if (std.mem.indexOfAny(u8, word, " \n") == null) word else null;
}

/// The person typed: the word is `word`. Returns whether the rows changed.
pub fn typed(
    m: *Menu,
    h: *const harness.Harness,
    word: []const u8,
    caret: usize,
) Allocator.Error!bool {
    if (m.shut) |s| if (m.of == .skills and s == 0) return false;
    m.shut = null;
    if (!m.open or m.of != .skills) try load(m, h);
    m.sort = .slash;
    m.start = 0;
    m.end = @intCast(caret);
    m.hl = 0;
    m.of = .skills;
    try narrow(m, word);
    assert(m.open);
    return true;
}

fn load(m: *Menu, h: *const harness.Harness) Allocator.Error!void {
    _ = m.arena.reset(.retain_capacity);
    m.all = &.{};
    const a = m.arena.allocator();
    var out: std.ArrayList(Choice) = .empty;
    const now: u64 = if (h.ports.ctx) |ctx|
        @intCast(@max(std.Io.Timestamp.now(ctx.io, .real).toMilliseconds(), 0))
    else
        0;
    for (try skills.list(h, a)) |*s| try out.append(a, .{
        .label = s.name,
        .note = try note(a, s, now),
    });
    m.all = out.items;
    assert(m.n <= menu.SHOWN);
}

/// What a row says of `s`.
fn note(a: Allocator, s: *const skills.Skill, now: u64) Allocator.Error![]const u8 {
    if (s.bad.len > 0) {
        return menu.noteOf(a, try std.fmt.allocPrint(a, "{s}: {s}", .{ s.source.word(), s.bad }));
    }
    const on: []const u8 = if (s.on) "on" else "off";
    if (!s.trusted) return std.fmt.allocPrint(a, "{s} · {s}", .{ skills.UNTRUSTED, on });
    var buf: [16]u8 = undefined;
    const used = if (s.used_ms > 0) presenter.log_rows.ago(&buf, now, s.used_ms) else "never used";
    const kib = @as(f64, @floatFromInt(s.size)) / 1024;
    return std.fmt.allocPrint(a, "{s} · {d:.1} KiB · {s} · {s}", .{
        s.source.word(), kib, on, used,
    });
}

/// The rows for `word`: the best of the list, and behind them the one that makes a skill.
fn narrow(m: *Menu, word: []const u8) Allocator.Error!void {
    m.n, m.more = menu.best(m.all, word, &m.shown);
    m.n = @min(m.n, menu.SHOWN - 1);
    const a = m.arena.allocator();
    m.shown[m.n] = if (word.len == 0)
        .{ .label = NEW, .note = "Type its name behind /skills" }
    else
        .{ .label = try std.fmt.allocPrint(a, NEW ++ ": {s}", .{word}), .note = "writes its file" };
    m.n += 1;
    m.open = true;
    m.hl = @min(m.hl, m.n - 1);
    assert(m.n <= menu.SHOWN);
}

/// Row `k` was picked: what it would do is written into the draft, and nothing is done until the
/// person sends it.
pub fn pick(c: *Chat, e: *Editor, k: u32) !void {
    const m = &c.menu;
    assert(m.of == .skills);
    if (!m.open or k >= m.n) return;
    const a = e.frame.allocator();
    const draft = c.pane.draft.items;
    const word = wordOf(draft, @min(m.end, draft.len)) orelse return;
    const name = m.shown[k].label;
    const text = if (k + 1 == m.n) blk: {
        if (word.len == 0) return e.say("Type the new skill's name behind /skills.");
        break :blk try std.fmt.allocPrint(a, WORD ++ "new {s}", .{word});
    } else blk: {
        const s = try named(c, a, name) orelse return; // its file is gone
        if (s.bad.len > 0) return e.sayf("{s}: {s}", .{ name, s.bad });
        const to: []const u8 = if (s.on) "off" else "on";
        break :blk try std.fmt.allocPrint(a, WORD ++ "{s} {s}", .{ to, name });
    };
    m.close();
    try c.pane.setDraft(c.gpa, text);
    c.pane.sent +%= 1;
    try c.focusInput(e);
    try e.sayf("Enter: {s}", .{text[1..]});
}

/// The skill the list shows as `name`: the one that counts before those it hides.
fn named(c: *const Chat, a: Allocator, name: []const u8) Allocator.Error!?skills.Skill {
    for (try skills.list(&c.h, a)) |s| if (std.mem.eql(u8, s.name, name)) return s;
    return null;
}

/// Whether the person's message `text` is about the skills: then `said` takes it, and it is not
/// sent.
pub fn is(text: []const u8) bool {
    return std.mem.startsWith(u8, text, WORD);
}

/// Does what the person's message `text` says: `/skills on <name>`, `off <name>`, `new <name>`.
pub fn said(c: *Chat, e: *Editor, text: []const u8) !void {
    assert(is(text));
    const a = e.frame.allocator();
    var words = std.mem.tokenizeAny(u8, text[WORD.len..], " \t\r\n");
    const Verb = enum { on, off, new };
    const verb = std.meta.stringToEnum(Verb, words.next() orelse "");
    const name = words.next() orelse "";
    if (verb == null or name.len == 0 or words.next() != null) {
        return e.say(harness.compose.SKILLS);
    }
    if (verb.? == .new) return switch (try skills.create(&c.h, a, name)) {
        .ok => |path| e.sayf("Wrote {s}: open it and say what to do.", .{path}),
        .err => |why| e.sayf("{s}: {s}", .{ name, why }),
    };
    const s = try named(c, a, name) orelse return e.sayf("There is no skill {s}.", .{name});
    if (s.bad.len > 0) return e.sayf("{s}: {s}", .{ name, s.bad });
    if (try skills.setOn(&c.h, a, &s, verb.? == .on)) |why| {
        return e.sayf("{s}: {s}", .{ name, why });
    }
    try e.sayf("Skill {s} is {t}.", .{ name, verb.? });
}

test "the word behind /skills, and what is no list" {
    const t = std.testing;
    try t.expectEqualStrings("", wordOf("/skills ", 8).?);
    try t.expectEqualStrings("fl", wordOf("/skills fl", 10).?);
    try t.expectEqualStrings("f", wordOf("/skills fl", 9).?);
    try t.expect(wordOf("/skills", 7) == null);
    try t.expect(wordOf("/skills a b", 11) == null);
    try t.expect(wordOf("see /skills ", 12) == null);
    try t.expect(wordOf("/skillset x", 11) == null);
}
