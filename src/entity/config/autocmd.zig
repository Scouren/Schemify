//! Which hooks an event runs and the user-command rules: `due`, `validCommandName`, `nargsOk`,
//! `glob`, and Rust's `split_whitespace` (`Words`). The Lua-facing half is `api_autocmd.zig`. Pure;
//! no allocation except `due`'s output list.

const std = @import("std");
const assert = std.debug.assert;
const unicode = @import("../text/text.zig").unicode;
const table = @import("table.zig");

const Event = table.Event;
const FnId = table.FnId;
const Hook = table.Hook;
const Nargs = table.Nargs;

/// Longest pattern a hook keeps, and most patterns per hook.
pub const PATTERN_MAX = 256;
/// Most patterns per hook.
pub const PATTERNS_MAX = 64;

/// One hook an event runs: its autocommand id and function.
pub const Due = struct { id: u32, function: FnId };

/// Rust's `str::split_whitespace` (Unicode White_Space); `s` is valid UTF-8.
pub const Words = struct {
    s: []const u8,
    i: usize = 0,

    /// The next word, or null.
    pub fn next(w: *Words) ?[]const u8 {
        assert(w.i <= w.s.len);
        var i = w.i;
        while (i < w.s.len) {
            const c = unicode.decode(w.s, i);
            if (!unicode.isWhitespace(c[0])) break;
            i += c[1];
        }
        if (i == w.s.len) {
            w.i = i;
            return null;
        }
        const start = i;
        while (i < w.s.len) {
            const c = unicode.decode(w.s, i);
            if (unicode.isWhitespace(c[0])) break;
            i += c[1];
        }
        assert(i > start);
        w.i = i;
        return w.s[start..i];
    }

    /// How many words are left.
    pub fn count(s: []const u8) usize {
        var it: Words = .{ .s = s };
        var n: usize = 0;
        while (it.next()) |_| n += 1;
        assert(n <= s.len);
        return n;
    }
};

/// `(id, function)` of each hook `event` runs, in registration order: its pattern is empty
/// or one glob matches `cell`.
// tidy: allow-fn(allocation-in-loop) a writer: length known only as written
pub fn due(
    gpa: std.mem.Allocator,
    hooks: []const Hook,
    event: Event,
    cell: ?[]const u8,
    out: *std.ArrayList(Due),
) !void {
    const start = out.items.len;
    for (hooks) |h| {
        if (h.event != event) continue;
        if (h.pattern.len != 0) {
            const name = cell orelse continue;
            var any = false;
            for (h.pattern) |p| any = any or glob(p, name);
            if (!any) continue;
        }
        try out.append(gpa, .{ .id = h.id, .function = h.function });
    }
    assert(out.items.len - start <= hooks.len);
}

/// Whether `name` is a user command name: `[A-Z][A-Za-z0-9_]*`, at most 64 bytes.
pub fn validCommandName(name: []const u8) bool {
    if (name.len < 1 or name.len > 64) return false;
    if (!std.ascii.isUpper(name[0])) return false;
    for (name) |b| {
        if (!std.ascii.isAlphanumeric(b) and b != '_') return false;
    }
    assert(!std.mem.startsWith(u8, name, "core."));
    return true;
}

/// Whether argument string `args` fits `nargs` (Neovim: `"1"` and `"?"` take the whole
/// string as their one argument).
pub fn nargsOk(nargs: Nargs, args: []const u8) bool {
    const n = Words.count(args);
    const ok = switch (nargs) {
        .zero => n == 0,
        .one, .some => n >= 1,
        .optional, .any => true,
    };
    assert(ok or nargs != .any);
    return ok;
}

/// Glob match of a whole cell name: `*` any run, `?` one UTF-8 character, other bytes
/// literal. Classic star backtrack over bytes, O(|pattern| * |name|).
pub fn glob(pattern: []const u8, name: []const u8) bool {
    const p = pattern;
    const n = name;
    var i: usize = 0;
    var j: usize = 0;
    var star: ?[2]usize = null;
    var steps: usize = 0;
    while (j < n.len) {
        steps += 1;
        assert(steps <= (p.len + 2) * (n.len + 1));
        if (i < p.len and (p[i] == '?' or p[i] == n[j])) {
            const step = if (p[i] == '?') width(n, j) else 1;
            i += 1;
            j += step;
        } else if (i < p.len and p[i] == '*') {
            star = .{ i, j };
            i += 1;
        } else if (star) |s| {
            const nx = s[1] + width(n, s[1]);
            i = s[0] + 1;
            j = nx;
            star = .{ s[0], nx };
        } else {
            return false;
        }
    }
    while (i < p.len and p[i] == '*') i += 1;
    assert(j == n.len);
    return i == p.len;
}

/// The length of the character starting at byte `j` (1 past the end).
fn width(n: []const u8, j: usize) usize {
    if (j >= n.len) return 1;
    const w = std.unicode.utf8ByteSequenceLength(n[j]) catch 1;
    assert(w >= 1);
    return w;
}

fn globChars(pattern: []const u8, name: []const u8) bool {
    assert(pattern.len <= 16);
    var pb: [16]u21 = undefined;
    var nb: [16]u21 = undefined;
    const p = chars(pattern, &pb);
    const n = chars(name, &nb);
    var i: usize = 0;
    var j: usize = 0;
    var star: ?[2]usize = null;
    while (j < n.len) {
        if (i < p.len and (p[i] == '?' or p[i] == n[j])) {
            i += 1;
            j += 1;
        } else if (i < p.len and p[i] == '*') {
            star = .{ i, j };
            i += 1;
        } else if (star) |s| {
            i = s[0] + 1;
            j = s[1] + 1;
            star = .{ s[0], s[1] + 1 };
        } else return false;
    }
    while (i < p.len and p[i] == '*') i += 1;
    return i == p.len;
}

fn chars(s: []const u8, buf: *[16]u21) []const u21 {
    var k: usize = 0;
    var i: usize = 0;
    while (i < s.len) : (k += 1) {
        const c = unicode.decode(s, i);
        buf[k] = c[0];
        i += c[1];
    }
    return buf[0..k];
}

test "glob matches whole names" {
    const Case = struct { []const u8, []const u8, bool };
    const cases = [_]Case{
        .{ "inv*", "inverter", true }, .{ "inv*", "xinv", false },
        .{ "*", "", true },            .{ "", "", true },
        .{ "", "a", false },           .{ "a?c", "abc", true },
        .{ "a?c", "ac", false },       .{ "*_tb", "amp_tb", true },
        .{ "*_tb", "amp_tb2", false }, .{ "a*b*c", "aXbYbZc", true },
        .{ "a*b*c", "aXbYbZ", false }, .{ "top", "top", true },
        .{ "top", "Top", false },
        .{ "??", "µA", true },
        .{ "?", "µ", true },
        .{ "*?", "µ", true },
        .{ "*??", "µ", false },
        .{ "µ*", "µA", true },
    };
    for (cases) |cs| {
        try std.testing.expectEqual(cs[2], glob(cs[0], cs[1]));
        try std.testing.expectEqual(cs[2], globChars(cs[0], cs[1]));
    }
}

// tidy: allow-fn(allocation-in-loop) a writer: length known only as written
fn wordsOf(gpa: std.mem.Allocator, alphabet: []const []const u8, out: *std.ArrayList([]u8)) !void {
    try out.append(gpa, try gpa.dupe(u8, ""));
    for (0..4) |_| {
        const n = out.items.len;
        for (0..n) |k| for (alphabet) |c| {
            try out.append(gpa, try std.mem.concat(gpa, u8, &.{ out.items[k], c }));
        };
    }
}

test "byte glob agrees with the char glob" {
    var arena_state = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var ps: std.ArrayList([]u8) = .empty;
    var ns: std.ArrayList([]u8) = .empty;
    // Duplicates (as Rust's unsorted extension yields) only repeat checks.
    try wordsOf(arena, &.{ "a", "µ", "?", "*" }, &ps);
    try wordsOf(arena, &.{ "a", "b", "µ", "*", "?" }, &ns);
    for (ps.items) |p| for (ns.items) |n| {
        if (glob(p, n) != globChars(p, n)) {
            std.debug.print("`{s}` vs `{s}`\n", .{ p, n });
            return error.Disagree;
        }
    };
}

test "nargs counts words" {
    const t = std.testing;
    try t.expect(nargsOk(.zero, "") and !nargsOk(.zero, "a"));
    try t.expect(nargsOk(.one, "a b") and !nargsOk(.one, " "));
    try t.expect(nargsOk(.some, "a") and !nargsOk(.some, ""));
    try t.expect(nargsOk(.optional, "") and nargsOk(.optional, "a b"));
    try t.expect(nargsOk(.any, "") and nargsOk(.any, "a b c"));
    try t.expect(validCommandName("Netlist2") and !validCommandName("netlist"));
    const a65: [65]u8 = @splat('A');
    try t.expect(!validCommandName("Core.x") and !validCommandName(&a65));
}
