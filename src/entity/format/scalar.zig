//! File-level numbers, coordinates and orientation: text <-> i32 milli-units and `Orient`. Owns
//! nothing. A coordinate is `-?digits(.digits)?` with at most three significant fractional digits
//! inside `[-2^31, 2^31 - 1]` milli-units; failure is a `CoordError`, never a panic. Formatting
//! writes the shortest decimal, which parses back.

const std = @import("std");
const assert = std.debug.assert;

/// Why `parseCoord` rejected its input: `NotNumber` (E029) is checked over the whole text
/// before `NotRepresentable` (E022: a fourth significant fractional digit, or out of range).
pub const CoordError = error{ NotNumber, NotRepresentable };

/// Longest coordinate text, `-2147483.648`.
const COORD_TEXT_MAX = 12;

/// Milli-units per unit: `12.5` is stored as `12500`.
const MILLI_PER_UNIT: i64 = 1000;
/// Largest integer part a representable coordinate can have (2^31 / 1000, rounded up);
/// accumulation saturates one past it, so the i64 never overflows.
const COORD_WHOLE_MAX: i64 = 2_147_484;

/// Symbol placement: an optional mirror, then a clockwise quarter-turn rotation. The
/// discriminant is `quarter_turns + 4 * mirrored`; the tag names are the file words.
pub const Orient = enum(u8) {
    R0,
    R90,
    R180,
    R270,
    MR0,
    MR90,
    MR180,
    MR270,

    /// Returns the file word.
    pub fn asStr(o: Orient) []const u8 {
        assert(@backingInt(o) < 8);
        const word = @tagName(o);
        assert(word.len >= 2);
        return word;
    }

    /// Parses a file word, case-sensitively (`r90` is `error.UnknownWord`).
    pub fn parse(word: []const u8) error{UnknownWord}!Orient {
        assert(word.len < 1 << 30);
        inline for (@typeInfo(Orient).@"enum".field_names, 0..) |name, i| {
            if (std.mem.eql(u8, word, name)) {
                const o: Orient = @fromBackingInt(@intCast(i));
                assert(std.mem.eql(u8, o.asStr(), word));
                return o;
            }
        }
        return error.UnknownWord;
    }

    /// Returns whether x is negated before rotating.
    pub fn mirrored(o: Orient) bool {
        assert(@backingInt(o) < 8);
        const m = @backingInt(o) >= 4;
        assert(m == (o.asStr()[0] == 'M'));
        return m;
    }

    /// Returns the clockwise rotation in quarter turns, `0..=3`.
    pub fn quarterTurns(o: Orient) u8 {
        assert(@backingInt(o) < 8);
        const q = @backingInt(o) % 4;
        assert(q <= 3);
        return q;
    }
};

/// Returns whether `s` is a number literal `-?digits(.digits)?` of any digit count
/// (no exponent, no `+`, no suffix).
pub fn isNumber(s: []const u8) bool {
    _ = parseCoord(s) catch |e| return e != error.NotNumber;
    assert(s.len > 0);
    assert(std.ascii.isDigit(s[s.len - 1]));
    return true;
}

/// Parses a coordinate into exact milli-units in one pass. Fractional digits past the
/// third are accepted only when zero (`1.5000` is exact, `0.0005` is not).
pub fn parseCoord(s: []const u8) CoordError!i32 {
    const negative = s.len > 0 and s[0] == '-';
    const body = s[@intFromBool(negative)..];
    var whole_len: usize = 0;
    while (whole_len < body.len and std.ascii.isDigit(body[whole_len])) whole_len += 1;
    if (whole_len == 0) return error.NotNumber;
    var whole: i64 = 0;
    for (body[0..whole_len]) |d| whole = @min(whole * 10 + (d - '0'), COORD_WHOLE_MAX + 1);
    var frac: i64 = 0;
    var exact = true;
    const rest = body[whole_len..];
    if (rest.len > 0) {
        const digits = rest[1..];
        if (rest[0] != '.' or digits.len == 0) return error.NotNumber;
        for (digits) |d| if (!std.ascii.isDigit(d)) return error.NotNumber;
        const scales = [_]i64{ 100, 10, 1 };
        for (digits, 0..) |d, i| {
            if (i < scales.len) frac += (d - '0') * scales[i] else exact = exact and d == '0';
        }
    }
    if (!exact or whole > COORD_WHOLE_MAX) return error.NotRepresentable;
    assert(frac < MILLI_PER_UNIT);
    const milli = whole * MILLI_PER_UNIT + frac;
    const value = if (negative) -milli else milli;
    assert(@abs(value) <= (COORD_WHOLE_MAX + 1) * MILLI_PER_UNIT);
    return std.math.cast(i32, value) orelse error.NotRepresentable;
}

/// Writes the shortest decimal for `milli` milli-units (`-60`, `12.5`, `0.156`) into `buf`
/// and returns it. Layer 0: no allocation.
pub fn formatCoord(milli: i32, buf: *[COORD_TEXT_MAX]u8) []const u8 {
    var n: usize = 0;
    if (milli < 0) {
        buf[0] = '-';
        n = 1;
    }
    const mag: u64 = @abs(@as(i64, milli));
    var digits: [7]u8 = undefined;
    var count: usize = 0;
    var w = mag / 1000;
    while (true) { // bound: at most 7 digits, until `w == 0`
        digits[count] = @intCast(w % 10);
        count += 1;
        w /= 10;
        if (w == 0) break;
    }
    while (count > 0) {
        count -= 1;
        buf[n] = '0' + digits[count];
        n += 1;
    }
    var frac: u64 = mag % 1000;
    if (frac != 0) {
        buf[n] = '.';
        n += 1;
        var scale: u64 = 100;
        while (frac != 0) : (scale /= 10) {
            buf[n] = '0' + @as(u8, @intCast(frac / scale));
            n += 1;
            frac %= scale;
        }
    }
    assert(n > 0);
    assert(buf[n - 1] != '.');
    return buf[0..n];
}

/// Appends the shortest decimal for `milli` to `out` (layer 1 over `formatCoord`).
pub fn appendCoord(gpa: std.mem.Allocator, milli: i32, out: *std.ArrayList(u8)) !void {
    assert(out.items.len < 1 << 31);
    var buf: [COORD_TEXT_MAX]u8 = undefined;
    const text = formatCoord(milli, &buf);
    assert(text.len > 0);
    try out.appendSlice(gpa, text);
}

/// Returns whether a valid coordinate literal is already its shortest decimal: no `-0`,
/// no leading zeros, 1-3 fractional digits not ending in `0`.
pub fn isShortestCoord(t: []const u8) bool {
    assert(isNumber(t));
    const body = if (t.len > 0 and t[0] == '-') t[1..] else t;
    const dot = std.mem.indexOfScalar(u8, body, '.');
    const whole = body[0 .. dot orelse body.len];
    assert(whole.len > 0);
    const whole_ok = std.mem.eql(u8, whole, "0") or whole[0] != '0';
    const frac_ok = if (dot) |d| body.len - d - 1 <= 3 and body[body.len - 1] != '0' else true;
    return whole_ok and frac_ok and !std.mem.eql(u8, t, "-0");
}

test "coordinates parse exactly and format shortest" {
    const cases = [_]struct { []const u8, i32, []const u8 }{
        .{ "0", 0, "0" },                                          .{ "-0", 0, "0" },
        .{ "-60", -60_000, "-60" },                                .{ "12.5", 12_500, "12.5" },
        .{ "0.156", 156, "0.156" },                                .{ "1.5000", 1_500, "1.5" },
        .{ "007.010", 7_010, "7.01" },
        .{ "2147483.647", std.math.maxInt(
            i32,
        ), "2147483.647" },
        .{ "-2147483.648", std.math.minInt(i32), "-2147483.648" },
    };
    var buf: [COORD_TEXT_MAX]u8 = undefined;
    for (cases) |c| {
        try std.testing.expectEqual(c[1], try parseCoord(c[0]));
        try std.testing.expectEqualStrings(c[2], formatCoord(c[1], &buf));
        try std.testing.expectEqual(c[1], try parseCoord(c[2]));
    }
}

test "coordinates reject negative space" {
    const not_numbers = [_][]const u8{
        "",
        "-",
        "+1",
        "1.",
        ".5",
        "1e3",
        "1u",
        "0x10",
        " 1",
        "1 ",
        "--1",
        "1.2.3",
    };
    for (not_numbers) |bad| {
        try std.testing.expectError(error.NotNumber, parseCoord(bad));
        try std.testing.expect(!isNumber(bad));
    }
    const too_precise = [_][]const u8{
        "0.0005",
        "1.2345",
        "2147483.648",
        "-2147483.649",
        "99999999999999999999999",
    };
    for (too_precise) |bad| try std.testing.expectError(error.NotRepresentable, parseCoord(bad));
}

/// Split-then-convert oracle for `parseCoord`, independent of the one-pass scanner.
fn oracle(s: []const u8) CoordError!i32 {
    assert(s.len <= 32);
    const body = if (s.len > 0 and s[0] == '-') s[1..] else s;
    const dot = std.mem.indexOfScalar(u8, body, '.');
    const whole = body[0 .. dot orelse body.len];
    const frac_all = if (dot) |d| body[d + 1 ..] else "";
    const digits = struct {
        fn f(t: []const u8) bool {
            if (t.len == 0) return false;
            for (t) |b| if (!std.ascii.isDigit(b)) return false;
            return true;
        }
    }.f;
    if (!digits(whole) or (dot != null and !digits(frac_all))) return error.NotNumber;
    const frac = std.mem.trimEnd(u8, frac_all, "0");
    if (frac.len > 3 or std.mem.trimStart(u8, whole, "0").len > 7) return error.NotRepresentable;
    var milli: i64 = 0;
    for (whole) |d| milli = milli * 10 + (d - '0');
    for (0..3) |i| milli = milli * 10 + if (i < frac.len) frac[i] - '0' else 0;
    const value = if (s.len > 0 and s[0] == '-') -milli else milli;
    return std.math.cast(i32, value) orelse error.NotRepresentable;
}

test "one-pass parse matches the oracle exhaustively" {
    const alphabet = "-.0159x";
    var checked: u32 = 0;
    var s: [6]u8 = undefined;
    for (0..7) |len| {
        const total = std.math.pow(usize, 7, len);
        for (0..total) |start| {
            var n = start;
            for (s[0..len]) |*c| {
                c.* = alphabet[n % 7];
                n /= 7;
            }
            try std.testing.expectEqual(oracle(s[0..len]), parseCoord(s[0..len]));
            checked += 1;
        }
    }
    const extra = [_][]const u8{
        "2147483.647",
        "-2147483.648",
        "2147483.6470",
        "0002147483.648",
        "99999999999x",
    };
    for (extra) |e| try std.testing.expectEqual(oracle(e), parseCoord(e));
    try std.testing.expectEqual(@as(u32, 137_257), checked);
}

test "coordinate format round trips on a sweep (oracle: f64 shortest)" {
    var buf: [COORD_TEXT_MAX]u8 = undefined;
    var fbuf: [64]u8 = undefined;
    var m: i64 = std.math.minInt(i32);
    const edges = [_]i32{ 0, 1, -1, 5, 50, 999, 1000, -1000, 1001, 1010, std.math.maxInt(
        i32,
    ), std.math.minInt(i32) };
    var values: [600]i32 = undefined;
    var n: usize = 0;
    while (m <= std.math.maxInt(i32)) : (m += 7_919_993) {
        values[n] = @intCast(m);
        n += 1;
    }
    for (edges) |e| {
        values[n] = e;
        n += 1;
    }
    for (values[0..n]) |v| {
        const text = formatCoord(v, &buf);
        try std.testing.expectEqual(v, try parseCoord(text));
        const f: f64 = @as(f64, @floatFromInt(v)) / 1000.0;
        try std.testing.expectEqualStrings(try std.fmt.bufPrint(&fbuf, "{d}", .{f}), text);
    }
}

test "orientations round trip" {
    inline for (@typeInfo(Orient).@"enum".field_names, 0..) |name, i| {
        const o = try Orient.parse(name);
        try std.testing.expectEqualStrings(name, o.asStr());
        try std.testing.expectEqual(i >= 4, o.mirrored());
        try std.testing.expectEqual(@as(u8, i % 4), o.quarterTurns());
    }
    try std.testing.expectError(error.UnknownWord, Orient.parse("r90"));
    try std.testing.expectError(error.UnknownWord, Orient.parse("R45"));
}

test "shortest coord predicate matches the formatter" {
    const ts = [_][]const u8{
        "0",
        "-0",
        "00",
        "1",
        "-1",
        "10",
        "010",
        "1.5",
        "1.50",
        "1.500",
        "0.125",
        "-0.125",
        "2147483.647",
        "1.0",
        "0.0",
    };
    var buf: [COORD_TEXT_MAX]u8 = undefined;
    for (ts) |t| {
        const canonical = formatCoord(try parseCoord(t), &buf);
        try std.testing.expectEqual(std.mem.eql(u8, canonical, t), isShortestCoord(t));
    }
}
