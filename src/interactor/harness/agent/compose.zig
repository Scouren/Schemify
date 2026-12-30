//! What a sent message means before it reaches the model: `/clear` starts over, `/compact`
//! summarizes, `/help` is a note; anything else, a word after `/` included, goes to the model as
//! written. Core ships no skills. Pure.

const std = @import("std");
const assert = std.debug.assert;

/// What a word the person types after a blank is: a project file or folder (`@`), or a plugin
/// or chat command (`/`).
pub const Sort = enum { file, slash };

/// Such a word: `text[start..end]` is all of it, `word` its name (no `@`, `/` or quotes).
pub const Token = struct { sort: Sort, start: u32, end: u32, word: []const u8 };

/// The word that starts at `at`, or null. `@"a b"` may hold blanks, up to its quote.
pub fn token(text: []const u8, at: usize) ?Token {
    assert(at <= text.len);
    if (at == text.len or (at > 0 and !std.ascii.isWhitespace(text[at - 1]))) return null;
    const sort: Sort = switch (text[at]) {
        '@' => .file,
        '/' => .slash,
        else => return null,
    };
    const quoted = sort == .file and at + 1 < text.len and text[at + 1] == '"';
    const from = at + @as(usize, if (quoted) 2 else 1);
    const stop: []const u8 = if (quoted) "\"\n" else " \t\r\n";
    const to = std.mem.indexOfAnyPos(u8, text, from, stop) orelse text.len;
    const closed = quoted and to < text.len and text[to] == '"';
    const end = to + @intFromBool(closed);
    return .{ .sort = sort, .start = @intCast(at), .end = @intCast(end), .word = text[from..to] };
}

/// The word the caret at byte `caret` is in or ends, cut at the caret; null when none is.
/// O(text).
pub fn tokenAt(text: []const u8, caret: usize) ?Token {
    assert(caret <= text.len);
    var i: usize = 0;
    while (i < caret) {
        const t = token(text, i) orelse {
            i += 1;
            continue;
        };
        // Cut at the caret: what follows it is not typed yet, and a closing quote ends the word.
        if (caret <= t.end) return if (text[caret - 1] == '"' and caret - i > 2) null else token(text[0..caret], i);
        i = t.end;
    }
    return null;
}

pub const Said = union(enum) {
    plain,
    clear,
    /// Summarize the conversation now, with this in focus ("": nothing in particular).
    compact: []const u8,
    /// The note's words (static).
    help: []const u8,
};

/// The `/help` note, Markdown.
pub const HELP = "Type what you want done. Besides words, the box takes\n\n" ++
    "- `@` and a name: a file or folder of the project\n" ++
    "- `/` and a name: a plugin or a skill to use, or one of your agent's own commands\n" ++
    "- `/model` and a part of a name: another model\n" ++
    "- `/skills`: your skills, on, off or new\n" ++
    "- `/compact`: sums the chat up to make room\n" ++
    "- `/clear`: a new chat\n\n" ++
    "Enter sends, Shift+Enter begins a new line. While the agent works Enter puts the message " ++
    "in a queue, Alt+Enter sends it at once, and Escape stops the agent.\n\n" ++
    "A skill is a file you write, `skills/<name>/SKILL.md` in your config folder or in the " ++
    "project. The agent opens the project's own only once you trust it. Those in " ++
    "`~/.claude/skills` are there too, when you call them.";

/// What a sent `/skills` says: the list is the composer's menu.
pub const SKILLS = "/skills and a blank list them over the box; /skills on <name>, off <name> " ++
    "and new <name> do what they say.";

/// What a sent `/model` says: the list is the composer's menu.
pub const MODEL = "Type /model and part of a name: the list over the box picks it. The agent " ++
    "says which models it has once it runs.";

/// Reads `text` (the person's words).
pub fn parse(text: []const u8) Said {
    assert(text.len < 1 << 30);
    if (text.len < 2 or text[0] != '/') return .plain;
    const end = std.mem.indexOfAny(u8, text, " \n\t") orelse text.len;
    const word = text[1..end];
    if (std.mem.eql(u8, word, "clear")) return .clear;
    if (std.mem.eql(u8, word, "compact")) {
        return .{ .compact = std.mem.trim(u8, text[end..], " \n\t") };
    }
    if (std.mem.eql(u8, word, "help")) return .{ .help = HELP };
    if (std.mem.eql(u8, word, "skills")) return .{ .help = SKILLS };
    if (std.mem.eql(u8, word, "model")) return .{ .help = MODEL };
    return .plain;
}

test "slash words" {
    try std.testing.expect(parse("hello") == .plain);
    try std.testing.expect(parse("/clear") == .clear);
    try std.testing.expectEqualStrings(HELP, parse("/help").help);
    try std.testing.expect(parse("/gmid size it") == .plain);
    try std.testing.expect(parse("/") == .plain);
    try std.testing.expectEqualStrings("", parse("/compact").compact);
    try std.testing.expectEqualStrings("the mirror", parse("/compact  the mirror").compact);
    try std.testing.expect(parse("/compaction") == .plain);
}

test "the word at the caret" {
    const t = std.testing;
    try t.expectEqualStrings("am", tokenAt("size @amp.shcomp now", 8).?.word);
    try t.expectEqual(@as(u32, 5), tokenAt("size @amp.shcomp now", 8).?.start);
    try t.expectEqualStrings("", tokenAt("@", 1).?.word);
    try t.expectEqual(Sort.slash, tokenAt("/gm", 3).?.sort);
    try t.expectEqualStrings("a b", tokenAt("see @\"a b", 9).?.word);
    try t.expect(tokenAt("see @\"a b\"", 10) == null); // closed
    try t.expect(tokenAt("me@site.org", 11) == null); // no blank before it
    try t.expect(tokenAt("@a b", 4) == null); // past the word
    try t.expect(tokenAt("1/2", 3) == null);
    try t.expect(tokenAt("", 0) == null);
    const q = token("@\"a b\" x", 0).?;
    try t.expectEqualStrings("a b", q.word);
    try t.expectEqual(@as(u32, 6), q.end);
}
