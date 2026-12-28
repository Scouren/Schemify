//! Python call text for the `sprack` builder script: one statement = one call
//! `<indent><scope>.<method>(args, kwargs)`. Strings are Python literals (`quoted`); keyword names
//! Python cannot spell (`is`, `a.b`) go in one `**{...}` at the end. Owns nothing; appends to
//! caller lists. Cannot fail but for memory.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const uni = @import("../../entity/text/text.zig").unicode;
const List = std.ArrayList(u8);

/// One argument: a string value (written as a Python string) or Python text as is
/// (`sprack.quoted("x")`, `True`, a tuple).
pub const Arg = union(enum) { str: []const u8, raw: []const u8 };

/// One keyword argument.
pub const Kw = struct { k: []const u8, v: Arg };

/// One builder call.
pub const Call = struct {
    method: []const u8,
    args: []const Arg = &.{},
    kws: []const Kw = &.{},
};

/// Where calls go: the scope variable (`c`, `s`, `b`) and its indent in spaces.
pub const Scope = struct { name: []const u8 = "c", indent: u8 = 0 };

/// Appends `call` as one line in `scope`.
pub fn write(gpa: Allocator, out: *List, scope: Scope, call: Call) Allocator.Error!void {
    assert(call.method.len > 0);
    const start = out.items.len;
    try out.appendNTimes(gpa, ' ', scope.indent);
    try out.print(gpa, "{s}.{s}(", .{ scope.name, call.method });
    var n: usize = 0;
    for (call.args) |a| {
        if (n > 0) try out.appendSlice(gpa, ", ");
        try arg(gpa, out, a);
        n += 1;
    }
    var odd: usize = 0;
    for (call.kws) |kw| {
        if (!identifier(kw.k)) {
            odd += 1;
            continue;
        }
        if (n > 0) try out.appendSlice(gpa, ", ");
        try out.print(gpa, "{s}=", .{kw.k});
        try arg(gpa, out, kw.v);
        n += 1;
    }
    if (odd > 0) {
        if (n > 0) try out.appendSlice(gpa, ", ");
        try out.appendSlice(gpa, "**{");
        var k: usize = 0;
        for (call.kws) |kw| {
            if (identifier(kw.k)) continue;
            if (k > 0) try out.appendSlice(gpa, ", ");
            try quoted(gpa, out, kw.k);
            try out.appendSlice(gpa, ": ");
            try arg(gpa, out, kw.v);
            k += 1;
        }
        try out.append(gpa, '}');
    }
    try out.appendSlice(gpa, ")\n");
    assert(out.items.len > start);
}

/// Appends `with <scope>.<method>(…) as <inner>:`.
pub fn with(gpa: Allocator, out: *List, scope: Scope, call: Call, inner: []const u8) !void {
    assert(inner.len > 0);
    try out.appendNTimes(gpa, ' ', scope.indent);
    try out.appendSlice(gpa, "with ");
    try write(gpa, out, .{ .name = scope.name }, call);
    assert(std.mem.endsWith(u8, out.items, ")\n"));
    out.items.len -= 1; // the newline write put
    try out.print(gpa, " as {s}:\n", .{inner});
}

fn arg(gpa: Allocator, out: *List, a: Arg) !void {
    assert(out.items.len < std.math.maxInt(u32));
    const start = out.items.len;
    switch (a) {
        .str => |s| try quoted(gpa, out, s),
        .raw => |r| try out.appendSlice(gpa, r),
    }
    assert(out.items.len >= start + 2 or a == .raw);
}

const keywords = [_][]const u8{
    "False",   "None",     "True",     "and",    "as",   "assert", "async",  "await",
    "break",   "class",    "continue", "def",    "del",  "elif",   "else",   "except",
    "finally", "for",      "from",     "global", "if",   "import", "in",     "is",
    "lambda",  "nonlocal", "not",      "or",     "pass", "raise",  "return", "try",
    "while",   "with",     "yield",
};

/// A Python identifier that is not a keyword (ASCII).
fn identifier(word: []const u8) bool {
    comptime assert(keywords.len == 35);
    assert(word.len < std.math.maxInt(u32));
    if (word.len == 0 or !(std.ascii.isAlphabetic(word[0]) or word[0] == '_')) return false;
    for (word) |c| if (!(std.ascii.isAlphanumeric(c) or c == '_')) return false;
    for (keywords) |kw| if (std.mem.eql(u8, kw, word)) return false;
    return true;
}

/// A Python string literal of `text` (`\\ \" \n \r \t` escaped, other control characters
/// `\xNN`). `text` is valid UTF-8.
pub fn quoted(gpa: Allocator, out: *List, text: []const u8) Allocator.Error!void {
    assert(std.unicode.utf8ValidateSlice(text));
    const start = out.items.len;
    try out.ensureUnusedCapacity(gpa, text.len + 2);
    out.appendAssumeCapacity('"');
    var i: usize = 0;
    while (i < text.len) {
        const c = uni.decode(text, i);
        switch (c[0]) {
            '\\' => try out.appendSlice(gpa, "\\\\"),
            '"' => try out.appendSlice(gpa, "\\\""),
            '\n' => try out.appendSlice(gpa, "\\n"),
            '\r' => try out.appendSlice(gpa, "\\r"),
            '\t' => try out.appendSlice(gpa, "\\t"),
            0...8, 0x0B...0x0C, 0x0E...0x1F, 0x7F...0x9F => try out.print(
                gpa,
                "\\x{x:0>2}",
                .{c[0]},
            ),
            else => try out.appendSlice(gpa, text[i..][0..c[1]]),
        }
        i += c[1];
    }
    try out.append(gpa, '"');
    assert(out.items.len >= start + text.len + 2);
}

/// `(a, b, …)` (or `[a, b, …]` when `list`) of string items, as raw Python text in `a`.
pub fn seq(a: Allocator, items: []const []const u8, list: bool) Allocator.Error![]const u8 {
    assert(items.len < std.math.maxInt(u32));
    var out: List = .empty;
    try out.append(a, if (list) '[' else '(');
    for (items, 0..) |x, i| {
        if (i > 0) try out.appendSlice(a, ", ");
        try quoted(a, &out, x);
    }
    if (!list and items.len == 1) try out.append(a, ',');
    try out.append(a, if (list) ']' else ')');
    assert(out.items.len >= 2);
    return out.items;
}

test "calls spell Python" {
    const t = std.testing;
    var out: List = .empty;
    defer out.deinit(t.allocator);
    try write(t.allocator, &out, .{}, .{
        .method = "model",
        .args = &.{ .{ .str = "dm" }, .{ .str = "diode" } },
        .kws = &.{ .{ .k = "is", .v = .{ .str = "1e-14" } }, .{ .k = "n", .v = .{ .str = "1" } } },
    });
    try with(t.allocator, &out, .{}, .{ .method = "subckt", .args = &.{.{ .str = "a\"b" }} }, "s");
    try write(t.allocator, &out, .{ .name = "s", .indent = 4 }, .{ .method = "op" });
    try t.expectEqualStrings(
        "c.model(\"dm\", \"diode\", n=\"1\", **{\"is\": \"1e-14\"})\n" ++
            "with c.subckt(\"a\\\"b\") as s:\n    s.op()\n",
        out.items,
    );
}
