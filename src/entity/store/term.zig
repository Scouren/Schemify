//! A program's output as plain lines: what a terminal would have left on its screen, without being
//! one. Escape sequences go, a line written over (`\r`, a progress bar) shows as it ended, control
//! and text-direction characters go, bytes that are no UTF-8 become `?`. What comes out is text to
//! show and nothing else. Pure; in the caller's arena.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

/// Most bytes of a file's end that are shown.
pub const READ = 48 << 10;
/// Most lines shown, and most bytes of one.
pub const LINES = 600;
const LINE = 240;

/// The last `LINES` whole lines of `bytes`; `partial`: they begin inside a line, which is left out.
pub fn last(bytes: []const u8, partial: bool) []const u8 {
    var src = bytes;
    if (partial) src = src[if (std.mem.indexOfScalar(u8, src, '\n')) |i| i + 1 else 0..];
    var from = src.len;
    var lines: usize = 0;
    while (from > 0) : (from -= 1) {
        if (src[from - 1] != '\n') continue;
        if (lines == LINES) break;
        lines += 1;
    }
    assert(from <= src.len);
    return src[from..];
}

/// `bytes` as the lines they left.
pub fn clean(a: Allocator, bytes: []const u8) Allocator.Error![]const u8 {
    assert(bytes.len <= READ);
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(a, bytes.len * 2);
    var it = std.mem.splitScalar(u8, bytes, '\n');
    while (it.next()) |raw| {
        // A line written over shows as it was last: the part after the last carriage return.
        const l = std.mem.trimEnd(u8, raw, "\r");
        const at = if (std.mem.lastIndexOfScalar(u8, l, '\r')) |i| i + 1 else 0;
        const before = out.items.len;
        try line(a, l[at..], &out);
        out.items.len = before + cut(out.items[before..], LINE).len;
        if (it.peek() != null) try out.append(a, '\n');
    }
    assert(std.unicode.utf8ValidateSlice(out.items));
    return out.items;
}

/// `s` at most `max` bytes long, at a whole character.
pub fn cut(s: []const u8, max: usize) []const u8 {
    if (s.len <= max) return s;
    var n = max;
    while (n > 0 and s[n] & 0xc0 == 0x80) n -= 1;
    return s[0..n];
}

fn line(a: Allocator, s: []const u8, out: *std.ArrayList(u8)) Allocator.Error!void {
    assert(std.mem.indexOfAny(u8, s, "\r\n") == null);
    var i: usize = 0;
    while (i < s.len) {
        if (s[i] == 0x1b) {
            i = escape(s, i + 1);
            continue;
        }
        const n = std.unicode.utf8ByteSequenceLength(s[i]) catch 0;
        const whole = n > 0 and i + n <= s.len;
        const c = if (whole) std.unicode.utf8Decode(s[i..][0..n]) catch null else null;
        if (c) |x| {
            if (x == '\t') try out.appendSlice(a, "    ") else if (shows(x)) {
                try out.appendSlice(a, s[i..][0..n]);
            }
            i += n;
        } else {
            try out.append(a, '?');
            i += 1;
        }
    }
}

/// Whether character `c` stands for itself: no control, no direction or joining mark.
fn shows(c: u21) bool {
    return switch (c) {
        0...0x1f, 0x7f...0x9f => false,
        0x200b...0x200f, 0x2028...0x202e, 0x2060...0x206f, 0xfeff => false,
        else => true,
    };
}

/// Past the escape sequence whose byte after ESC is at `i`.
fn escape(s: []const u8, i: usize) usize {
    assert(s[i - 1] == 0x1b);
    if (i >= s.len) return s.len;
    var k = i + 1;
    switch (s[i]) {
        '[' => { // CSI: parameters, then one byte of @ to ~
            while (k < s.len and (s[k] < 0x40 or s[k] > 0x7e)) k += 1;
            return @min(k + 1, s.len);
        },
        ']', 'P', 'X', '^', '_' => { // a string, to BEL or ESC \
            while (k < s.len) : (k += 1) {
                if (s[k] == 0x07) return k + 1;
                if (s[k] == 0x1b) return @min(k + 2, s.len);
            }
            return s.len;
        },
        ' '...'/' => return @min(k + 1, s.len), // a character set: one more byte
        else => return k,
    }
}

test "output is shown as a terminal would have left it, and is text only" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][2][]const u8{
        .{ "plain\nlines", "plain\nlines" },
        .{ "\x1b[1;31merror:\x1b[0m no", "error: no" },
        .{ " 1 %\r 50 %\r100 %\r\ndone", "100 %\ndone" },
        .{ "\x1b]0;title\x07a\x1b]8;;http://x\x1b\\link\x1b]8;;\x1b\\b", "alinkb" },
        .{ "a\x00\x08\x07b\tc", "ab    c" },
        .{ "bad \xff\xc3 byte", "bad ?? byte" },
        .{ "safe \u{202e}txt.exe\u{2066}", "safe txt.exe" },
        .{ "node x button\n  command core.grants.ok", "node x button\n  command core.grants.ok" },
        .{ "cut short \x1b[", "cut short " },
        .{ "\x1b(Bset \x1b=x", "set x" },
        .{ "über Ω", "über Ω" },
    }) |c| try t.expectEqualStrings(c[1], try clean(a, c[0]));
    // Many lines: the last ones, whole.
    var many: std.ArrayList(u8) = .empty;
    for (0..LINES + 50) |i| try many.print(a, "{d}\n", .{i});
    const got = last(many.items, true);
    try t.expectEqual(LINES, std.mem.count(u8, got, "\n"));
    try t.expect(std.mem.startsWith(u8, got, "50\n"));
    try t.expectEqualStrings("whole", last("half a line\nwhole", true));
    const long = try a.alloc(u8, 1000);
    @memset(long, 'x');
    try t.expectEqual(LINE, (try clean(a, long)).len);
}
