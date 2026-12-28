//! The bytes a tool row shows (`show.zig`), written into a caller's buffer: no allocation, no
//! error. `Out.text` is the one way an untrusted text gets in: control and hidden characters
//! become `‹U+…›`, a line end a space, every Markdown mark is escaped, a table's bar is `¦`.
//! What does not fit sets `full`; the writer of a row rewinds to its `mark`, so a row is whole
//! or not there.

const std = @import("std");
const assert = std.debug.assert;
const hidden = @import("../../entity/harness/harness.zig").transcript.hidden;

/// Bytes of one value drawn in a cell, a list item or a summary.
pub const CELL_MAX = 200;
/// Bytes of a member's or column's name drawn.
pub const NAME_MAX = 48;
/// Bytes the longest mark of a character needs past a limit (`‹U+E0000›`, `…`).
pub const MARK_MAX = 16;
/// How a fence ends.
pub const FENCE = "\n~~~\n";
/// Bytes kept for the line that counts what was left out.
const MORE_MAX = 48;

/// Where a text stands: a label is drawn as it is, the others are Markdown; a name's `_` are
/// spaces.
pub const Mode = enum(u2) { label, cell, name };

/// A bounded writer.
pub const Out = struct {
    buf: []u8,
    len: usize = 0,
    /// Something did not fit.
    full: bool = false,

    /// A place to go back to.
    pub const Mark = struct { len: usize, full: bool };

    pub fn mark(o: *const Out) Mark {
        return .{ .len = o.len, .full = o.full };
    }

    pub fn rewind(o: *Out, m: Mark) void {
        assert(m.len <= o.len);
        o.len = m.len;
        o.full = m.full;
    }

    pub fn written(o: *const Out) []const u8 {
        return o.buf[0..o.len];
    }

    /// Writes the app's own `s`, whole or not at all.
    pub fn put(o: *Out, s: []const u8) void {
        assert(o.len <= o.buf.len);
        if (o.full or s.len > o.buf.len -| (o.len + o.kept())) {
            o.full = true;
            return;
        }
        @memcpy(o.buf[o.len..][0..s.len], s);
        o.len += s.len;
    }

    /// The bytes at the end only `more` and `fence` write; a head line keeps none.
    fn kept(o: *const Out) usize {
        return if (o.buf.len > 8 * MORE_MAX) MORE_MAX else 0;
    }

    /// Writes untrusted `s` on one line, at most `max` bytes of it.
    pub fn text(o: *Out, s: []const u8, mode: Mode, max: usize) void {
        const from = o.len;
        assert(max > 0);
        var i: usize = 0;
        while (i < s.len) {
            if (o.len - from >= max) return o.put("…");
            const n, const c = decode(s[i..]);
            switch (c) {
                '\n', '\t', '\r', ' ' => o.space(),
                '|' => o.put(if (mode == .label) "|" else "¦"),
                '_' => o.put(switch (mode) {
                    .label => "_",
                    .cell => "\\_",
                    .name => " ",
                }),
                '\\', '`', '*', '[', ']', '$', '!', '~', '<', '>', '#' => {
                    if (mode != .label) o.put("\\");
                    o.put(s[i..][0..n]);
                },
                // At a value's start they could begin a block or a table's separator.
                '-', '+' => o.put(if (mode != .label and o.len == from)
                    (if (c == '-') "\\-" else "\\+")
                else
                    s[i..][0..n]),
                else => o.char(c, s[i..][0..n]),
            }
            i += n;
        }
    }

    fn space(o: *Out) void {
        if (o.len > 0 and o.buf[o.len - 1] != ' ' and o.buf[o.len - 1] != '\n') o.put(" ");
    }

    fn char(o: *Out, c: u21, bytes: []const u8) void {
        if (c != 0xfffd and !hidden(c)) return o.put(bytes);
        var b: [MARK_MAX]u8 = undefined;
        // tidy: allow(swallowed-error) ‹U+10FFFF› is 14 bytes
        o.put(std.fmt.bufPrint(&b, "‹U+{X:0>4}›", .{c}) catch unreachable);
    }

    /// Writes untrusted `s` as a fence's lines, what is past the room left out and counted by
    /// `fence`. A line that would end the fence is moved off its start.
    pub fn code(o: *Out, s: []const u8) void {
        assert(o.len > 0); // inside a fence
        if (o.buf[o.len - 1] != '\n') o.put("\n");
        var i: usize = 0;
        while (i < s.len and !o.full) {
            const at_start = o.buf[o.len - 1] == '\n';
            if (at_start and std.mem.startsWith(u8, std.mem.trimStart(u8, s[i..], " \t"), "~~~")) {
                o.put("· ");
            }
            const n, const c = decode(s[i..]);
            switch (c) {
                '\n', '\t' => o.put(s[i..][0..n]),
                '\r' => {},
                else => o.char(c, s[i..][0..n]),
            }
            i += n;
        }
    }

    /// Ends the fence `code` wrote in, saying when it is not whole.
    pub fn fence(o: *Out) void {
        const cut = o.full;
        o.len = std.mem.trimEnd(u8, o.buf[0..o.len], "\n").len;
        o.tail(if (cut) "\n… more than is shown here" ++ FENCE else FENCE);
        o.full = cut;
    }

    /// Says how many rows are not shown.
    pub fn more(o: *Out, n: usize) void {
        assert(n > 0);
        var b: [MORE_MAX]u8 = undefined;
        // tidy: allow(swallowed-error) a u64 is at most 20 digits
        o.tail(std.fmt.bufPrint(&b, "\n… {d} more\n", .{n}) catch unreachable);
    }

    fn tail(o: *Out, s: []const u8) void {
        if (s.len > o.buf.len - o.len) return;
        @memcpy(o.buf[o.len..][0..s.len], s);
        o.len += s.len;
        o.full = o.full or o.len + MORE_MAX > o.buf.len;
    }

    /// Writes `x` to read: whole, four digits, or with its engineering letter.
    pub fn number(o: *Out, x: f64) void {
        if (!std.math.isFinite(x)) return;
        var b: [64]u8 = undefined;
        const m = @abs(x);
        if (m == @floor(m) and m < 1e15) return o.put(print(&b, "{d}", .{x}));
        if (m >= 0.01 and m < 1e5) return o.put(trimmed(&b, x));
        const letters = "afpnum kMGT";
        const e = std.math.clamp(@floor(@log10(m) / 3), -6, 4);
        const scaled = x / std.math.pow(f64, 10, 3 * e);
        if (@abs(scaled) >= 1e5 or @abs(scaled) < 1e-3) return o.put(print(&b, "{e:.3}", .{x}));
        o.put(trimmed(&b, scaled));
        const k: usize = @intFromFloat(e + 6);
        if (letters[k] != ' ') o.put(letters[k..][0..1]);
    }

    /// `x` (|x| in 1e-3..1e5) to four significant digits, no trailing zeros.
    fn trimmed(b: *[64]u8, x: f64) []const u8 {
        const places: usize = @intFromFloat(std.math.clamp(3 - @floor(@log10(@abs(x))), 0, 6));
        const s = print(b, "{d:.[1]}", .{ x, places });
        if (std.mem.indexOfScalar(u8, s, '.') == null) return s;
        return std.mem.trimEnd(u8, std.mem.trimEnd(u8, s, "0"), ".");
    }

    fn print(b: *[64]u8, comptime f: []const u8, args: anytype) []const u8 {
        // tidy: allow(swallowed-error) |x| < 1e15 is at most 26 bytes, a `{e}` fewer
        return std.fmt.bufPrint(b, f, args) catch unreachable;
    }
};

/// The character at the start of `s` and its bytes; one that is none is U+FFFD.
fn decode(s: []const u8) struct { usize, u21 } {
    assert(s.len > 0);
    const n = std.unicode.utf8ByteSequenceLength(s[0]) catch return .{ 1, 0xfffd };
    if (n > s.len) return .{ 1, 0xfffd };
    const c = std.unicode.utf8Decode(s[0..n]) catch return .{ 1, 0xfffd };
    return .{ n, c };
}

/// Whether `path` names a picture of the project: relative, `.png`, plain characters, no `..`.
pub fn picture(path: []const u8) bool {
    if (path.len == 0 or path.len > CELL_MAX or path[0] == '/') return false;
    if (!std.mem.endsWith(u8, path, ".png")) return false;
    for (path) |c| switch (c) {
        'a'...'z', 'A'...'Z', '0'...'9', '.', '_', '-', '/' => {},
        else => return false,
    };
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |p| {
        if (p.len == 0 or std.mem.eql(u8, p, ".") or std.mem.eql(u8, p, "..")) return false;
    }
    return true;
}

test "numbers read as an engineer writes them" {
    const t = std.testing;
    var b: [64]u8 = undefined;
    for ([_]struct { f64, []const u8 }{
        .{ 0, "0" },                      .{ 4, "4" },                   .{ -7, "-7" },
        .{ 1014, "1014" },                .{ 1796132609, "1796132609" }, .{ 0.2299964, "0.23" },
        .{ 1.6e-5, "16u" },               .{ -2.5e-12, "-2.5p" },        .{ 0.95, "0.95" },
        .{ 1.0010045802929022, "1.001" }, .{ 123456.78, "123.5k" },      .{ 2.5e9 + 0.5, "2.5G" },
        .{ 1e-30, "1.000e-30" },
    }) |c| {
        var o: Out = .{ .buf = &b };
        o.number(c[0]);
        try t.expectEqualStrings(c[1], o.written());
    }
    var o: Out = .{ .buf = &b };
    o.number(std.math.nan(f64));
    o.number(std.math.inf(f64));
    try t.expectEqualStrings("", o.written());
}

test "a picture is a project's png" {
    const t = std.testing;
    try t.expect(picture(".schemify/images/doc-ota.png") and picture("a.png"));
    for ([_][]const u8{
        "",               "/a.png",  "../a.png", "a/../b.png",    "a/./b.png",     "a//b.png",
        "a.svg",          "a b.png", "a).png",   "store:m:a.png", "a\u{202e}.png", "..\\a.png",
        "http://x/a.png",
    }) |p| try t.expect(!picture(p));
}
