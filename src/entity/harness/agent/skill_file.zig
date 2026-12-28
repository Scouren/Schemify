//! A skill's `SKILL.md` as text: its YAML front matter (the keys
//! of the Agent Skills standard and the few more the harness reads) and the arguments a person
//! gives it. The text is input from a file: what is wrong with it is said, never guessed at, and
//! no key of it grants a tool or a permission. Pure; allocation failure is the only error.
//!
//! The YAML read is the part front matters use: `key: value` at the margin, plain, 'single' or
//! "double" quoted (over several lines too), folded `>` and literal `|` blocks, `[a, b]` and
//! `- a` lists, `#` comments. A nested map is passed over.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

/// Bytes of a skill's file.
pub const TEXT_MAX: usize = 32 << 10;
/// Bytes of the front matter it begins with.
pub const HEAD_MAX: usize = 8 << 10;
/// Bytes of a name.
pub const NAME_MAX = 64;
/// Skills of one plugin package.
pub const PACK_MAX = 16;
/// Bytes of a description.
pub const ABOUT_MAX = 1024;
/// Bytes kept of the other texts.
const WORDS_MAX = 512;

/// What a skill says of itself; every text is one line.
pub const Head = struct {
    /// "" when the front matter names none.
    name: []const u8 = "",
    /// Its description, else the body's first line that says something.
    about: []const u8 = "",
    /// When the model should use it (`when_to_use`).
    when: []const u8 = "",
    /// What the person gives it (`argument-hint`), and their names (`arguments`).
    hint: []const u8 = "",
    arguments: []const u8 = "",
    /// The model may open it on its own (not `disable-model-invocation`).
    model: bool = true,
    /// The person may call it (`user-invocable`).
    user: bool = true,
    /// The byte its body starts at.
    body: usize = 0,
    /// Why it is no skill ("" = it is one).
    bad: []const u8 = "",
};

const Key = enum {
    name,
    description,
    when_to_use,
    @"argument-hint",
    arguments,
    @"disable-model-invocation",
    @"user-invocable",
};

/// Reads the front matter of `text` (a whole skill, or at least its front matter).
pub fn parse(a: Allocator, text: []const u8) Allocator.Error!Head {
    const bom = "\xef\xbb\xbf";
    var lines: Lines = .{ .text = text };
    if (std.mem.startsWith(u8, text, bom)) lines.at = bom.len;
    var h: Head = .{ .body = lines.at };
    if (!std.mem.eql(u8, trim(lines.peek() orelse ""), "---")) {
        h.about = try firstLine(a, text[h.body..]);
        return h;
    }
    _ = lines.next();
    while (true) { // bound: ends with the text, a line each
        const l = lines.next() orelse {
            h.bad = "its front matter has no end (a line `---`)";
            return h;
        };
        const said = trim(l);
        if (std.mem.eql(u8, said, "---") or std.mem.eql(u8, said, "...")) break;
        if (said.len == 0 or said[0] == '#' or indent(l) > 0) continue;
        const colon = std.mem.indexOfScalar(u8, l, ':') orelse continue;
        const key = std.meta.stringToEnum(Key, trim(l[0..colon]));
        const value = try valueOf(a, &lines, trim(l[colon + 1 ..])) orelse {
            h.bad = "a quote in its front matter is not closed";
            return h;
        };
        if (key) |k| set(&h, k, value);
        if (h.bad.len > 0) return h;
    }
    h.body = lines.at;
    if (h.about.len == 0) h.about = try firstLine(a, text[h.body..]);
    assert(h.about.len <= ABOUT_MAX);
    assert(h.body <= text.len);
    return h;
}

fn set(h: *Head, key: Key, value: []const u8) void {
    assert(h.bad.len == 0);
    switch (key) {
        .name => if (value.len <= NAME_MAX) {
            h.name = value;
        } else {
            h.bad = "its name has over 64 bytes";
        },
        .description => if (value.len <= ABOUT_MAX) {
            h.about = value;
        } else {
            h.bad = "its description has over 1024 bytes";
        },
        .when_to_use => h.when = clip(value, WORDS_MAX),
        .@"argument-hint" => h.hint = clip(value, WORDS_MAX),
        .arguments => h.arguments = clip(value, WORDS_MAX),
        .@"disable-model-invocation" => if (truth(value)) |x| {
            h.model = !x;
        } else {
            h.bad = "disable-model-invocation is not true or false";
        },
        .@"user-invocable" => if (truth(value)) |x| {
            h.user = x;
        } else {
            h.bad = "user-invocable is not true or false";
        },
    }
}

fn truth(value: []const u8) ?bool {
    if (std.ascii.eqlIgnoreCase(value, "true")) return true;
    return if (std.ascii.eqlIgnoreCase(value, "false")) false else null;
}

/// The lines of a text, one ahead.
const Lines = struct {
    text: []const u8,
    at: usize = 0,

    fn peek(l: *const Lines) ?[]const u8 {
        assert(l.at <= l.text.len);
        if (l.at == l.text.len) return null;
        const rest = l.text[l.at..];
        return rest[0 .. std.mem.indexOfScalar(u8, rest, '\n') orelse rest.len];
    }

    fn next(l: *Lines) ?[]const u8 {
        const line = l.peek() orelse return null;
        l.at = @min(l.at + line.len + 1, l.text.len);
        return line;
    }

    /// The next line when it goes on with the value above it: indented, or blank before such.
    fn more(l: *Lines) ?[]const u8 {
        const line = l.peek() orelse return null;
        if (trim(line).len > 0 and indent(line) == 0) return null;
        return l.next();
    }
};

/// The value that begins with `first` after its key, as one line; null: a quote stays open.
fn valueOf(a: Allocator, lines: *Lines, first: []const u8) Allocator.Error!?[]const u8 {
    assert(lines.at <= lines.text.len);
    var raw: std.ArrayList(u8) = .empty;
    const mark = if (first.len > 0) first[0] else 0;
    if (mark == '"' or mark == '\'') return quoted(a, lines, first);
    const block = (mark == '>' or mark == '|') and blockMark(first);
    const list = first.len == 0 or mark == '[';
    if (!block) try raw.appendSlice(a, uncomment(first));
    // A line that is not the value's is left for the next key.
    while (true) { // bound: ends with the text, a line each
        if (first.len == 0) if (lines.peek()) |l| if (std.mem.startsWith(u8, l, "- ")) {
            _ = lines.next(); // a list at its key's margin
            try raw.print(a, " {s}", .{uncomment(trim(l[2..]))});
            continue;
        };
        const l = lines.more() orelse break;
        var said = trim(l);
        if (!block) said = uncomment(said);
        if (list and std.mem.startsWith(u8, said, "- ")) said = trim(said[2..]);
        try raw.print(a, " {s}", .{said});
    }
    if (mark == '[') for (raw.items) |*c| {
        if (std.mem.indexOfScalar(u8, "[],\"'", c.*) != null) c.* = ' ';
    };
    return try oneLine(a, raw.items);
}

/// `>` or `|` with its chomping and indentation marks.
fn blockMark(first: []const u8) bool {
    assert(first.len > 0);
    for (uncomment(first)[1..]) |c| {
        if (c != '-' and c != '+' and !std.ascii.isDigit(c)) return false;
    }
    return true;
}

fn quoted(a: Allocator, lines: *Lines, first: []const u8) Allocator.Error!?[]const u8 {
    const q = first[0];
    assert(q == '"' or q == '\'');
    var out: std.ArrayList(u8) = .empty;
    var part = first[1..];
    while (true) { // bound: ends with the text, a line each
        var i: usize = 0;
        while (i < part.len) : (i += 1) {
            const c = part[i];
            const ahead: u8 = if (i + 1 < part.len) part[i + 1] else 0;
            if (c == '\\' and q == '"' and ahead != 0) {
                i += 1;
                try out.append(a, if (ahead == 'n' or ahead == 't') ' ' else ahead);
            } else if (c == q and q == '\'' and ahead == q) {
                i += 1;
                try out.append(a, q);
            } else if (c == q) {
                return try oneLine(a, out.items);
            } else try out.append(a, c);
        }
        try out.append(a, ' ');
        part = trim(lines.more() orelse return null);
    }
}

/// `s` with no comment behind it.
fn uncomment(s: []const u8) []const u8 {
    if (std.mem.startsWith(u8, s, "#")) return "";
    const at = std.mem.indexOf(u8, s, " #") orelse return s;
    return trim(s[0..at]);
}

fn indent(line: []const u8) usize {
    return line.len - std.mem.trimStart(u8, line, " \t").len;
}

fn trim(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, " \t\r");
}

/// `s` on one line: each run of blanks, line ends and controls is one blank. A text that is
/// listed beside others can then not look like the next entry.
fn oneLine(a: Allocator, s: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = try .initCapacity(a, s.len);
    for (s) |c| {
        const blank = c <= ' ' or c == 127;
        if (!blank) out.appendAssumeCapacity(c) else if (out.items.len > 0 and
            out.items[out.items.len - 1] != ' ') out.appendAssumeCapacity(' ');
    }
    assert(out.items.len <= s.len);
    return std.mem.trimEnd(u8, out.items, " ");
}

/// The first line of `body` that says something, without its heading marks.
fn firstLine(a: Allocator, body: []const u8) Allocator.Error![]const u8 {
    var lines = std.mem.splitScalar(u8, body, '\n');
    while (lines.next()) |l| {
        const said = std.mem.trimStart(u8, trim(l), "# ");
        if (said.len > 0) return oneLine(a, clip(said, ABOUT_MAX));
    }
    return "";
}

/// `s`, at most `max` bytes, cut at a character.
pub fn clip(s: []const u8, max: usize) []const u8 {
    var n = @min(s.len, max);
    while (n < s.len and n > 0 and s[n] & 0xc0 == 0x80) n -= 1;
    return s[0..n];
}

/// Whether `name` can be one word of a message, and no path.
pub fn named(name: []const u8) bool {
    if (name.len == 0 or name.len > NAME_MAX or name[0] == '.') return false;
    for (name) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_' and c != '.') return false;
    }
    return name[name.len - 1] != '.';
}

/// Why a skill in folder (or file) `name` with front matter `h` is none ("" = it is one).
pub fn wrong(name: []const u8, h: Head) []const u8 {
    if (!named(name)) return "its name is not letters, digits, - _ . (at most 64)";
    if (h.bad.len > 0) return h.bad;
    if (h.name.len > 0 and !std.mem.eql(u8, h.name, name)) return "its `name` is not its folder's";
    return "";
}

/// Appends `body` with the person's arguments in it: `$ARGUMENTS` is all of them, `$1` to `$9`
/// one word each (quotes hold blanks together). Arguments no placeholder takes come at the end.
/// Without arguments only `$ARGUMENTS` goes: `$1` may be a script's own.
pub fn fill(
    a: Allocator,
    out: *std.ArrayList(u8),
    body: []const u8,
    args: []const u8,
) Allocator.Error!void {
    var words: [9][]const u8 = @splat("");
    split(args, &words);
    const all = "$ARGUMENTS";
    var took = args.len == 0;
    var i: usize = 0;
    while (i < body.len) {
        if (std.mem.startsWith(u8, body[i..], all)) {
            try out.appendSlice(a, args);
            took = true;
            i += all.len;
            continue;
        }
        const digit = if (body[i] == '$' and i + 1 < body.len) body[i + 1] else 0;
        const two = i + 2 < body.len and std.ascii.isDigit(body[i + 2]);
        if (args.len > 0 and digit >= '1' and digit <= '9' and !two) {
            try out.appendSlice(a, words[digit - '1']);
            took = true;
            i += 2;
            continue;
        }
        try out.append(a, body[i]);
        i += 1;
    }
    assert(took or args.len > 0);
    if (!took) try out.print(a, "\n\nARGUMENTS: {s}", .{args});
}

fn split(args: []const u8, words: *[9][]const u8) void {
    var i: usize = 0;
    for (words) |*w| {
        while (i < args.len and std.ascii.isWhitespace(args[i])) i += 1;
        if (i == args.len) return;
        const quote: []const u8 = if (args[i] == '"') "\"" else if (args[i] == '\'') "'" else "";
        const from = i + quote.len;
        const stop = if (quote.len > 0) quote else " \t\r\n";
        const to = std.mem.indexOfAnyPos(u8, args, from, stop) orelse args.len;
        w.* = args[from..to];
        i = @min(to + quote.len, args.len);
    }
}

test "front matter: folded, literal, quoted, lists, comments and the keys' limits" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = "\xef\xbb\xbf---\r\nname: gated-flow # the folder's\r\ndescription: >-\n" ++
        "  Size an OTA\n  with headroom.\n\n  Then check: it.\n" ++
        "when_to_use: |\n  After G1\n  - listed\n" ++
        "argument-hint: \"<cell> \\\"spec\\\"\"\narguments: [cell, 'corner']\nmetadata:\n" ++
        "  name: other\n  description: nested\nuser-invocable: 'true'\n" ++
        "disable-model-invocation: True\n---\n# Body\n---\n";
    const h = try parse(a, text);
    try t.expectEqualStrings("", h.bad);
    try t.expectEqualStrings("gated-flow", h.name);
    try t.expectEqualStrings("Size an OTA with headroom. Then check: it.", h.about);
    try t.expectEqualStrings("After G1 - listed", h.when);
    try t.expectEqualStrings("<cell> \"spec\"", h.hint);
    try t.expectEqualStrings("cell corner", h.arguments);
    try t.expect(h.user and !h.model);
    try t.expectEqualStrings("# Body\n---\n", text[h.body..]);
    const list = try parse(a, "---\narguments:\n- cell\n  # no\n- corner\n" ++
        "description: 'it''s\n  two'\n---\n");
    try t.expectEqualStrings("cell corner", list.arguments);
    try t.expectEqualStrings("it's two", list.about);
    try t.expectEqualStrings("My notes", (try parse(a, "\n# My notes\nmore")).about);
    try t.expectEqualStrings("First", (try parse(a, "---\nname: x\n---\n\n## First\n")).about);
    const long: [ABOUT_MAX + 1]u8 = @splat('x');
    for ([_][]const u8{
        "---\nname: x\n",
        "---\ndescription: \"open\n---\n",
        "---\nuser-invocable: maybe\n---\n",
        "---\ndescription: " ++ long ++ "\n---\n",
        "---\nname: " ++ long[0 .. NAME_MAX + 1] ++ "\n---\n",
    }) |bad| try t.expect((try parse(a, bad)).bad.len > 0);
    try t.expectEqualStrings("", wrong("gated-flow", h));
    try t.expect(wrong("other", h).len > 0);
    try t.expect(wrong("a/b", .{}).len > 0 and wrong("..", .{}).len > 0);
}

test "arguments: all, one by one, quoted, appended when nothing takes them" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][3][]const u8{
        .{ "do $ARGUMENTS.", "ota tt", "do ota tt." },
        .{ "at $1 $2, $3; $10 $x $", "\"my ota\" 'ss 125' ", "at my ota ss 125, ; $10 $x $" },
        .{ "just do it", "ota", "just do it\n\nARGUMENTS: ota" },
        .{ "awk $1 $ARGUMENTS", "", "awk $1 " },
        .{ "plain", "", "plain" },
        .{ "$1", "\"open", "open" },
    }) |x| {
        var out: std.ArrayList(u8) = .empty;
        try fill(a, &out, x[0], x[1]);
        try t.expectEqualStrings(x[2], out.items);
    }
}

test "fuzz: no text breaks the reader, and what it says is one line within its limits" {
    try std.testing.fuzz({}, fuzzOne, .{});
}

fn fuzzOne(_: void, smith: *std.testing.Smith) !void {
    const t = std.testing;
    var bytes: [256]u8 = undefined;
    const len = smith.valueRangeAtMost(u16, 0, bytes.len - 4);
    @memcpy(bytes[0..4], "---\n");
    smith.bytes(bytes[4..][0..len]);
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const text = bytes[0 .. 4 + len];
    const h = try parse(arena.allocator(), text);
    try t.expect(h.body <= text.len);
    for ([_][]const u8{ h.name, h.about, h.when, h.hint, h.arguments }) |s| {
        try t.expect(std.mem.indexOfScalar(u8, s, '\n') == null);
    }
    var out: std.ArrayList(u8) = .empty;
    try fill(arena.allocator(), &out, text, text);
}
