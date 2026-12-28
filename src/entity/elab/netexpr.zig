//! Net expressions: label, port, pin, `inherit` and instance-name text in, an ordered list of bit
//! `Name`s out.
//!
//! ```text
//! netexpr = term *("," term)
//! term    = [count "*"] base
//! base    = ident ["[" int [":" int] "]"]
//! ident   = ["~"] [A-Za-z_][A-Za-z0-9_$.]* ["!"]   ; or the literal "0"
//! ```
//!
//! Text outside the grammar is one scalar name, verbatim. A refused (too wide) expression
//! appends and interns nothing. No allocation besides the arena and `out`.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const names_mod = @import("names.zig");
const Name = names_mod.Name;
const Names = names_mod.Names;

/// Most bits one expression expands to (the plugin `Nets.width` column is `u16`).
const WIDTH_MAX: u32 = std.math.maxInt(u16);

/// `expand`'s failures: wider than `WIDTH_MAX` bits, or out of memory.
pub const Error = error{TooWide} || Allocator.Error;

/// Returns whether a bit name is global: `0`, or ending in `!`.
pub fn isGlobal(bit: []const u8) bool {
    assert(bit.len < 1 << 31);
    return std.mem.eql(u8, bit, "0") or std.mem.endsWith(u8, bit, "!");
}

/// Whether `text` is one scalar name as written (no `[`, `,`, `*`).
pub fn isPlain(text: []const u8) bool {
    assert(text.len < 1 << 31);
    return std.mem.indexOfAny(u8, text, "[,*") == null;
}

/// Appends the bit names of `text` to `out` and returns how many were appended. `buf` is
/// scratch for `name[i]` texts. O(bits).
pub fn expand(
    gpa: Allocator,
    text: []const u8,
    names: *Names,
    out: *std.ArrayList(Name),
    buf: *std.ArrayList(u8),
) Error!u32 {
    const before = out.items.len;
    const total = if (isPlain(text)) null else width(text);
    const w = total orelse {
        try out.append(gpa, try names.intern(gpa, text));
        return 1;
    };
    if (w > WIDTH_MAX) return error.TooWide;
    assert(w > 0);
    try out.ensureUnusedCapacity(gpa, @intCast(w));
    var it: Terms = .{ .text = text };
    while (it.next()) |t| {
        for (0..t.count) |_| {
            const r = t.range orelse {
                out.appendAssumeCapacity(try names.intern(gpa, t.ident));
                continue;
            };
            var i: i64 = r[0];
            const step: i64 = if (r[0] <= r[1]) 1 else -1;
            while (true) : (i += step) { // ends when i reaches r[1]; bound: |a - b| + 1 steps
                buf.clearRetainingCapacity();
                try buf.print(gpa, "{s}[{d}]", .{ t.ident, i });
                out.appendAssumeCapacity(try names.intern(gpa, buf.items));
                if (i == r[1]) break;
            }
        }
    }
    const n: u32 = @intCast(out.items.len - before);
    assert(n == w);
    return n;
}

/// Total width of `text` as a net expression, or null when it is not one.
fn width(text: []const u8) ?u64 {
    var it: Terms = .{ .text = text };
    var total: u64 = 0;
    while (it.next()) |t| total += t.width();
    if (it.bad) return null;
    assert(total > 0);
    return total;
}

const Term = struct {
    count: u32,
    ident: []const u8,
    range: ?[2]u32,

    fn width(t: Term) u64 {
        assert(t.count > 0);
        const per: u64 = if (t.range) |r| @as(u64, @max(r[0], r[1]) - @min(r[0], r[1])) + 1 else 1;
        return @as(u64, t.count) * per;
    }
};

/// Iterates the terms of a net expression; `bad` is set when the text leaves the grammar.
const Terms = struct {
    text: []const u8,
    i: usize = 0,
    done: bool = false,
    bad: bool = false,

    fn next(it: *Terms) ?Term {
        if (it.done) return null;
        const t = it.term() orelse {
            it.bad = true;
            it.done = true;
            return null;
        };
        assert(it.i <= it.text.len);
        if (it.i == it.text.len) {
            it.done = true;
        } else if (it.text[it.i] == ',') {
            it.i += 1;
        } else {
            it.bad = true;
            it.done = true;
            return null;
        }
        return t;
    }

    fn term(it: *Terms) ?Term {
        const b = it.text;
        var i = it.i;
        var count: u32 = 1;
        var digits: usize = 0;
        while (i + digits < b.len and std.ascii.isDigit(b[i + digits])) digits += 1;
        if (digits > 0 and i + digits < b.len and b[i + digits] == '*') {
            count = int(b[i .. i + digits]) orelse return null;
            if (count == 0) return null;
            i += digits + 1;
        }
        const start = i;
        if (i < b.len and b[i] == '0' and !(i + 1 < b.len and identChar(b[i + 1]))) {
            i += 1;
        } else {
            if (i < b.len and b[i] == '~') i += 1;
            if (!(i < b.len and (std.ascii.isAlphabetic(b[i]) or b[i] == '_'))) return null;
            while (i < b.len and identChar(b[i])) i += 1;
            if (i < b.len and b[i] == '!') i += 1;
        }
        assert(i > start);
        const ident = b[start..i];
        var range: ?[2]u32 = null;
        if (i < b.len and b[i] == '[') {
            const close = i + (std.mem.indexOfScalar(u8, b[i..], ']') orelse return null);
            const inner = b[i + 1 .. close];
            if (std.mem.indexOfScalar(u8, inner, ':')) |c| {
                range = .{ int(inner[0..c]) orelse return null, int(inner[c + 1 ..]) orelse
                    return null };
            } else {
                const v = int(inner) orelse return null;
                range = .{ v, v };
            }
            i = close + 1;
        }
        it.i = i;
        assert(count >= 1);
        return .{ .count = count, .ident = ident, .range = range };
    }
};

fn identChar(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '$' or c == '.';
}

fn int(s: []const u8) ?u32 {
    if (s.len == 0) return null;
    for (s) |c| if (!std.ascii.isDigit(c)) return null;
    return std.fmt.parseInt(u32, s, 10) catch null;
}

const testing = std.testing;

fn expectBits(text: []const u8, want: []const []const u8) !void {
    const gpa = testing.allocator;
    var names: Names = .{};
    defer names.deinit(gpa);
    var out: std.ArrayList(Name) = .empty;
    defer out.deinit(gpa);
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    const n = try expand(gpa, text, &names, &out, &buf);
    try testing.expectEqual(out.items.len, n);
    try testing.expectEqual(want.len, out.items.len);
    for (want, out.items) |w, o| try testing.expectEqualStrings(w, names.get(o));
}

test "expansion table" {
    const S = []const []const u8;
    const cases = [_]struct { []const u8, S }{
        .{ "a", &.{"a"} },
        .{ "0", &.{"0"} },
        .{ "vdd!", &.{"vdd!"} },
        .{ "d[3:0]", &.{ "d[3]", "d[2]", "d[1]", "d[0]" } },
        .{ "d[0:2]", &.{ "d[0]", "d[1]", "d[2]" } },
        .{ "d[5]", &.{"d[5]"} },
        .{ "2*a,b", &.{ "a", "a", "b" } },
        .{ "a,b[1:0],c", &.{ "a", "b[1]", "b[0]", "c" } },
        .{ "2*d[1:0]", &.{ "d[1]", "d[0]", "d[1]", "d[0]" } },
        .{ "x.y$z", &.{"x.y$z"} },
        .{ "~D[2:0]", &.{ "~D[2]", "~D[1]", "~D[0]" } },
        .{ "~a,b", &.{ "~a", "b" } },
        .{ "~D5", &.{"~D5"} },
        .{ "~0,a", &.{"~0,a"} },
        .{ "~~a,b", &.{"~~a,b"} },
        .{ "X1[3:0]", &.{ "X1[3]", "X1[2]", "X1[1]", "X1[0]" } },
        .{ "a[", &.{"a["} },
        .{ "a[x]", &.{"a[x]"} },
        .{ "1a,b", &.{"1a,b"} },
        .{ "a,,b", &.{"a,,b"} },
        .{ "0*a", &.{"0*a"} },
        .{ "a b", &.{"a b"} },
        .{ "a]", &.{"a]"} },
    };
    for (cases) |c| try expectBits(c[0], c[1]);
    try testing.expect(isGlobal("0"));
    try testing.expect(isGlobal("vdd!"));
    try testing.expect(!isGlobal("vdd"));
    try testing.expect(!isGlobal("00"));
}

test "over-wide expressions are refused" {
    const gpa = testing.allocator;
    var names: Names = .{};
    defer names.deinit(gpa);
    var out: std.ArrayList(Name) = .empty;
    defer out.deinit(gpa);
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    try testing.expectEqual(@as(u32, 65535), try expand(gpa, "d[65534:0]", &names, &out, &buf));
    out.clearRetainingCapacity();
    try testing.expectError(error.TooWide, expand(gpa, "d[65535:0]", &names, &out, &buf));
    try testing.expectError(error.TooWide, expand(gpa, "70000*a", &names, &out, &buf));
    const before = names.len();
    try testing.expectError(error.TooWide, expand(gpa, "2*d[40000:0]", &names, &out, &buf));
    try testing.expectEqual(@as(usize, 0), out.items.len);
    try testing.expectEqual(before, names.len());
}
