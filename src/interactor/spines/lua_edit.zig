//! Changes a config file in its text: the fields of the table it returns (`setFields`), and the
//! rows of a project's `schemify.lua`: `libs = { { name = "x", ... } }`
//! and `set = { NAME = "value", ... }` of the table it returns. A small lexer (strings, long
//! brackets, comments, brackets) finds the rows; only those that differ are replaced, taken out or
//! added, one to a line. It understands plain tables: whoever calls it reads the result back
//! (`project_file.change`). Pure; allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const format = @import("../../entity/format/format.zig");

/// A project file with nothing in it.
pub const NEW = "---@type schemify.Project\nreturn {\n}\n";

/// A row: its name, and the Lua of it (a table for a library, a value for a `set`).
pub const Row = struct { name: []const u8, lua: []const u8 };

/// The rows the app edits, each list in the file's order.
pub const Rows = struct {
    libs: []const Row,
    set: []const Row,

    /// The same rows, in any order.
    pub fn eql(x: Rows, y: Rows) bool {
        return same(x.libs, y.libs) and same(x.set, y.set);
    }

    fn same(x: []const Row, y: []const Row) bool {
        if (x.len != y.len) return false;
        for (x) |r| {
            const o = byName(y, r.name) orelse return false;
            if (!std.mem.eql(u8, o.lua, r.lua)) return false;
        }
        return true;
    }
};

fn byName(list: []const Row, name: []const u8) ?Row {
    for (list) |r| if (std.mem.eql(u8, r.name, name)) return r;
    return null;
}

/// The library and `set` rows of project records; none of a text that is none.
pub fn rowsOf(a: Allocator, text: []const u8) Allocator.Error!Rows {
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    var d = format.parse(a, text, &diags) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .libs = &.{}, .set = &.{} },
    };
    var libs: std.ArrayList(Row) = .empty;
    var set: std.ArrayList(Row) = .empty;
    for (1..d.recordCount()) |i| {
        const r: u32 = @intCast(i);
        const f = d.fieldTexts(r);
        switch (d.recordKind(r)) {
            .lib => {
                var out: std.ArrayList(u8) = .empty;
                try out.appendSlice(a, "{ name = ");
                try quote(a, &out, f.get(0));
                try out.print(a, ", {s} = ", .{f.get(1)});
                try quote(a, &out, f.get(2));
                if (f.len() > 3) {
                    const git = std.mem.eql(u8, f.get(1), "git");
                    try out.appendSlice(a, if (git) ", rev = " else ", sha256 = ");
                    try quote(a, &out, f.get(3));
                }
                if (d.findAttr(r, "subdir")) |at| if (d.attrValue(at, 0)) |v| {
                    try out.appendSlice(a, ", subdir = ");
                    try quote(a, &out, v);
                };
                try out.appendSlice(a, " }");
                try libs.append(a, .{ .name = f.get(0), .lua = out.items });
            },
            .set => {
                var out: std.ArrayList(u8) = .empty;
                try quote(a, &out, f.get(1));
                // The last of a name wins, as where they are read.
                for (set.items) |*s| {
                    if (std.mem.eql(u8, s.name, f.get(0))) s.lua = out.items;
                }
                if (byName(set.items, f.get(0)) != null) continue;
                try set.append(a, .{ .name = f.get(0), .lua = out.items });
            },
            else => {},
        }
    }
    return .{ .libs = libs.items, .set = set.items };
}

fn quote(a: Allocator, out: *std.ArrayList(u8), v: []const u8) Allocator.Error!void {
    try out.append(a, '"');
    for (v) |c| {
        if (c == '"' or c == '\\') try out.append(a, '\\');
        try out.append(a, c);
    }
    try out.append(a, '"');
}

/// The rows of `to` that `from` has not, as Lua, for a message.
pub fn missing(a: Allocator, from: Rows, to: Rows) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for ([_][2][]const Row{ .{ from.libs, to.libs }, .{ from.set, to.set } }, 0..) |x, i| {
        for (x[1]) |r| {
            if (byName(x[0], r.name)) |o| if (std.mem.eql(u8, o.lua, r.lua)) continue;
            if (out.items.len > 0) try out.appendSlice(a, ", ");
            if (i == 1) try out.print(a, "{s} = ", .{r.name});
            try out.appendSlice(a, r.lua);
        }
    }
    return out.items;
}

/// Where a row stands: the whole of it, and its value.
const Span = struct { name: []const u8, from: usize, to: usize };
/// A table of rows: its braces, and the rows in it.
const Table = struct { open: usize, close: usize, rows: []const Span };

/// `text` with its rows made those of `to`; `from` are the rows it has.
pub fn apply(a: Allocator, text: []const u8, from: Rows, to: Rows) Allocator.Error![]const u8 {
    var out = text;
    // The later one first: an edit does not move what is before it. Each finds its table anew.
    inline for (.{ "set", "libs" }) |key| {
        out = try applyTo(a, out, key, @field(from, key), @field(to, key));
    }
    return out;
}

/// A field of the table a file returns, and the Lua it is set to; null: taken out.
pub const Field = struct { name: []const u8, lua: ?[]const u8 };

/// `text` with `fields` set in the table it returns: one that is there keeps its place, a new one
/// goes on a line of its own at the end. The rest of the text is left alone; so is all of one that
/// returns no table written there.
pub fn setFields(a: Allocator, text: []const u8, fields: []const Field) Allocator.Error![]const u8 {
    var out = text;
    var added: std.ArrayList(u8) = .empty;
    for (fields) |f| {
        const t = try table(a, out, null) orelse return text;
        const row = for (t.rows) |r| {
            if (std.mem.eql(u8, r.name, f.name)) break r;
        } else {
            if (f.lua) |v| try added.print(a, "  {s} = {s},\n", .{ try keyOf(a, f.name), v });
            continue;
        };
        const v = f.lua orelse {
            const cut = lineOf(out, row);
            out = try std.mem.concat(a, u8, &.{ out[0..cut[0]], out[cut[1]..] });
            continue;
        };
        const new = try std.fmt.allocPrint(a, "{s} = {s}", .{ try keyOf(a, f.name), v });
        if (std.mem.eql(u8, out[row.from..row.to], new)) continue;
        out = try std.mem.concat(a, u8, &.{ out[0..row.from], new, out[row.to..] });
    }
    if (added.items.len == 0) return out;
    const t = try table(a, out, null) orelse return text;
    return insert(a, out, t.close, added.items);
}

fn applyTo(
    a: Allocator,
    text: []const u8,
    key: []const u8,
    from: []const Row,
    to: []const Row,
) Allocator.Error![]const u8 {
    const named = std.mem.eql(u8, key, "set");
    var added: std.ArrayList(u8) = .empty;
    for (to) |r| if (byName(from, r.name) == null) {
        try added.appendSlice(a, "    ");
        if (named) try added.print(a, "{s} = ", .{try keyOf(a, r.name)});
        try added.print(a, "{s},\n", .{r.lua});
    };
    const root = try table(a, text, null) orelse return text;
    const t = try table(a, text, key) orelse {
        if (added.items.len == 0) return text;
        const all = try std.fmt.allocPrint(a, "  {s} = {{\n{s}  }},\n", .{ key, added.items });
        return insert(a, text, root.close, all);
    };
    var out: std.ArrayList(u8) = .empty;
    var at: usize = 0;
    for (t.rows) |s| {
        const now = byName(to, s.name) orelse {
            const cut = lineOf(text, s);
            try out.appendSlice(a, text[at..cut[0]]);
            at = cut[1];
            continue;
        };
        const was = byName(from, s.name) orelse continue;
        if (std.mem.eql(u8, was.lua, now.lua)) continue;
        try out.appendSlice(a, text[at..s.from]);
        if (named) try out.print(a, "{s} = ", .{try keyOf(a, s.name)});
        try out.appendSlice(a, now.lua);
        at = s.to;
    }
    try out.appendSlice(a, text[at..]);
    if (added.items.len == 0) return out.items;
    const close = (try table(a, out.items, key) orelse return text).close;
    return insert(a, out.items, close, added.items);
}

/// `name` as a table's key.
fn keyOf(a: Allocator, name: []const u8) Allocator.Error![]const u8 {
    for (name, 0..) |c, i| {
        if (std.ascii.isAlphabetic(c) or c == '_' or (i > 0 and std.ascii.isDigit(c))) continue;
        return std.fmt.allocPrint(a, "[\"{s}\"]", .{name});
    }
    return name;
}

/// `lines` before the brace at `close`, on lines of their own, the row before them closed with a
/// comma.
fn insert(
    a: Allocator,
    text: []const u8,
    close: usize,
    lines: []const u8,
) Allocator.Error![]const u8 {
    assert(text[close] == '}');
    const line = std.mem.lastIndexOfScalar(u8, text[0..close], '\n');
    const alone = line != null and std.mem.trim(u8, text[line.?..close], " \t\n").len == 0;
    const cut = if (alone) line.? + 1 else close;
    // The last thing before the brace that is no comment: a row needs a comma behind it.
    var last: ?Token = null;
    while (next(text, if (last) |x| x.to else 0)) |t| {
        if (t.from >= close) break;
        last = t;
    }
    const l = last orelse return text;
    const comma = !(l.kind == .mark and std.mem.indexOfScalar(u8, "{,;", text[l.from]) != null);
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, text[0..l.to]);
    if (comma) try out.append(a, ',');
    const between = text[l.to..cut];
    try out.appendSlice(a, if (alone) between else std.mem.trimEnd(u8, between, " \t"));
    if (!alone) try out.append(a, '\n');
    try out.appendSlice(a, lines);
    if (!alone) try out.appendSlice(a, "  ");
    try out.appendSlice(a, text[cut..]);
    return out.items;
}

/// The span to take out with row `s`: its comma, and its line when nothing else stands on it.
fn lineOf(text: []const u8, s: Span) [2]usize {
    var from, var to = .{ s.from, s.to };
    while (to < text.len and (text[to] == ' ' or text[to] == '\t')) to += 1;
    if (to < text.len and (text[to] == ',' or text[to] == ';')) to += 1;
    while (from > 0 and (text[from - 1] == ' ' or text[from - 1] == '\t')) from -= 1;
    const first = from == 0 or text[from - 1] == '\n';
    var end = to;
    while (end < text.len and (text[end] == ' ' or text[end] == '\t')) end += 1;
    const comment = std.mem.startsWith(u8, text[end..], "--") and
        !std.mem.startsWith(u8, text[end..], "--[");
    if (comment) end = std.mem.indexOfScalarPos(u8, text, end, '\n') orelse text.len;
    if (first and (end == text.len or text[end] == '\n')) return .{ from, @min(end + 1, text.len) };
    return .{ s.from, to };
}

const Token = struct {
    kind: enum { name, string, mark, other },
    from: usize,
    to: usize,
};

/// Lua's next token at or after `from`, as far as finding a table's rows needs it; comments are
/// passed over. Null at the end.
fn next(t: []const u8, from: usize) ?Token {
    var at = from;
    while (at < t.len) {
        const c = t[at];
        if (std.ascii.isWhitespace(c)) {
            at += 1;
            continue;
        }
        if (std.mem.startsWith(u8, t[at..], "--")) {
            const line = std.mem.indexOfScalarPos(u8, t, at, '\n') orelse t.len;
            at = long(t, at + 2) orelse line;
            continue;
        }
        if (long(t, at)) |end| return .{ .kind = .string, .from = at, .to = end };
        var to = at + 1;
        if (c == '"' or c == '\'') {
            while (to < t.len and t[to] != c) to += if (t[to] == '\\') 2 else 1;
            return .{ .kind = .string, .from = at, .to = @min(to + 1, t.len) };
        }
        if (std.ascii.isAlphanumeric(c) or c == '_') {
            while (to < t.len and (std.ascii.isAlphanumeric(t[to]) or t[to] == '_')) to += 1;
            return .{ .kind = .name, .from = at, .to = to };
        }
        const mark = std.mem.indexOfScalar(u8, "{}[](),;=", c) != null;
        return .{ .kind = if (mark) .mark else .other, .from = at, .to = to };
    }
    return null;
}

/// The end of the long bracket (`[[`, `[==[`) at `from`; null: none there.
fn long(t: []const u8, from: usize) ?usize {
    if (from >= t.len or t[from] != '[') return null;
    var n = from + 1;
    while (n < t.len and t[n] == '=') n += 1;
    if (n >= t.len or t[n] != '[') return null;
    const eq = t[from + 1 .. n];
    var i = n + 1;
    while (std.mem.indexOfScalarPos(u8, t, i, ']')) |e| : (i = e + 1) {
        const rest = t[e + 1 ..];
        if (!std.mem.startsWith(u8, rest, eq) or rest.len == eq.len) continue;
        if (rest[eq.len] == ']') return e + eq.len + 2;
    }
    return t.len;
}

/// The table the file returns (`key` null), or the one `key` names in it, with its rows; null when
/// it is not written there.
fn table(a: Allocator, text: []const u8, key: ?[]const u8) Allocator.Error!?Table {
    var tokens: std.ArrayList(Token) = .empty;
    var end: usize = 0;
    while (next(text, end)) |t| : (end = t.to) try tokens.append(a, t);
    const all = tokens.items;
    var from: usize = all.len; // the last `return {` at the top
    for (all, 0..) |t, i| {
        const here = t.kind == .name and std.mem.eql(u8, text[t.from..t.to], "return");
        if (here and i + 1 < all.len and is(text, all[i + 1], '{')) from = i + 1;
    }
    if (from == all.len) return null;
    if (key == null) return try rows(a, text, all, from);
    const root = try rows(a, text, all, from) orelse return null;
    for (all, 0..) |t, i| {
        if (t.from <= root.open or t.from >= root.close or i + 2 >= all.len) continue;
        const named = t.kind == .name and std.mem.eql(u8, text[t.from..t.to], key.?);
        if (!named or !is(text, all[i + 1], '=') or !is(text, all[i + 2], '{')) continue;
        if (depth(text, all[from + 1 .. i]) == 0) return try rows(a, text, all, i + 2);
    }
    return null;
}

fn is(text: []const u8, t: Token, c: u8) bool {
    return t.kind == .mark and text[t.from] == c;
}

/// How many brackets `tokens` leave open.
fn depth(text: []const u8, tokens: []const Token) usize {
    var n: usize = 0;
    for (tokens) |t| if (t.kind == .mark) switch (text[t.from]) {
        '{', '[', '(' => n += 1,
        '}', ']', ')' => n -|= 1,
        else => {},
    };
    return n;
}

/// The table whose brace is token `open`, and its rows: `KEY = ...`, `["KEY"] = ...`, or `{ name =
/// "KEY", ... }`. Null when it does not end.
fn rows(a: Allocator, text: []const u8, all: []const Token, open: usize) Allocator.Error!?Table {
    var out: std.ArrayList(Span) = .empty;
    var n: usize = 0;
    var first = open + 1; // the first token of the row being read
    for (all[open..], open..) |t, i| {
        if (t.kind != .mark) continue;
        const c = text[t.from];
        if (c == '{' or c == '[' or c == '(') n += 1;
        if (c == '}' or c == ']' or c == ')') n -|= 1;
        const ends = n == 0;
        if (!ends and !(n == 1 and (c == ',' or c == ';'))) continue;
        if (i > first) if (nameOf(text, all[first..i])) |name| try out.append(a, .{
            .name = name,
            .from = all[first].from,
            .to = all[i - 1].to,
        });
        first = i + 1;
        if (ends) return .{ .open = all[open].from, .close = t.from, .rows = out.items };
    }
    return null;
}

/// What the row of tokens `r` is called.
fn nameOf(text: []const u8, r: []const Token) ?[]const u8 {
    const word = struct {
        fn of(t: []const u8, x: Token) []const u8 {
            return if (x.kind == .string) t[x.from + 1 .. x.to - 1] else t[x.from..x.to];
        }
    }.of;
    if (r.len > 2 and r[0].kind == .name and is(text, r[1], '=')) return word(text, r[0]);
    if (r.len > 4 and is(text, r[0], '[') and r[1].kind == .string) return word(text, r[1]);
    if (r.len == 0 or !is(text, r[0], '{')) return null;
    for (r[0..r.len -| 2], 0..) |t, i| {
        const key = t.kind == .name and std.mem.eql(u8, text[t.from..t.to], "name");
        const own = key and is(text, r[i + 1], '=') and r[i + 2].kind == .string;
        if (own and depth(text, r[0..i]) == 1) return word(text, r[i + 2]);
    }
    return null;
}
