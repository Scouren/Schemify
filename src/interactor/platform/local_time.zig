//! The machine's wall clock: Unix seconds as the date and time a person here reads. The zone is
//! `TZ` (a zone's name, a file, or a POSIX rule), else `/etc/localtime`; one that does not read is
//! UTC. No libc: the zone file is read with `std.tz`, and the rule at its end (`EST5EDT,M3.2.0,
//! M11.1.0`) says what comes after its last change.
// ponytail: a rule's changes are `Mm.w.d`, as every zone of today has them; a Julian day (`J60`)
// reads as no daylight time.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const epoch = std.time.epoch;

const HOUR = 3600;
const DAY = 24 * HOUR;
/// Larger than any zone file.
const FILE_MAX = 1 << 20;

/// The zone of this machine, read once (`read`); its lists are the caller's arena's.
pub const Zone = struct {
    tz: ?std.tz.Tz = null,
    /// What holds after the last change `tz` lists.
    rule: Rule = .{},

    /// The zone `environ` and the system name, in `a`.
    pub fn read(io: std.Io, a: Allocator, environ: *const std.process.Environ.Map) Zone {
        const named = if (environ.get("TZ")) |v| std.mem.trimStart(u8, v, ":") else null;
        const name = named orelse return file(io, a, "/etc/localtime") orelse .{};
        if (std.fs.path.isAbsolute(name)) return file(io, a, name) orelse .{};
        const dirs = [_][]const u8{
            environ.get("TZDIR") orelse "/usr/share/zoneinfo", "/etc/zoneinfo",
        };
        for (dirs) |dir| {
            if (name.len == 0) break;
            const path = std.fs.path.join(a, &.{ dir, name }) catch return .{};
            if (file(io, a, path)) |z| return z;
        }
        return .{ .rule = Rule.parse(name) orelse .{} };
    }

    fn file(io: std.Io, a: Allocator, path: []const u8) ?Zone {
        const cwd = std.Io.Dir.cwd();
        const bytes = cwd.readFileAlloc(io, path, a, .limited(FILE_MAX)) catch return null;
        var r: std.Io.Reader = .fixed(bytes);
        const tz = std.tz.Tz.parse(a, &r) catch return null;
        return .{ .tz = tz, .rule = Rule.parse(tz.footer orelse "") orelse .{} };
    }

    /// Seconds this zone is ahead of UTC at Unix time `t`.
    fn offset(z: *const Zone, t: i64) i64 {
        const tz = z.tz orelse return z.rule.offset(t);
        const all = tz.transitions;
        if (all.len == 0 or t >= all[all.len - 1].ts) {
            if (tz.footer != null) return z.rule.offset(t);
            return if (all.len > 0) all[all.len - 1].timetype.offset else tz.timetypes[0].offset;
        }
        var i = all.len;
        while (i > 0) : (i -= 1) if (all[i - 1].ts <= t) return all[i - 1].timetype.offset;
        return tz.timetypes[0].offset;
    }

    /// `YYYY-MM-DD HH:MM` of Unix seconds `t` here, in `a`.
    pub fn stamp(z: *const Zone, a: Allocator, t: u64) Allocator.Error![]const u8 {
        const here = @as(i64, @intCast(@min(t, 1 << 40))) + z.offset(@intCast(@min(t, 1 << 40)));
        const secs: epoch.EpochSeconds = .{ .secs = @intCast(@max(here, 0)) };
        const day = secs.getEpochDay().calculateYearDay();
        const md = day.calculateMonthDay();
        const at = secs.getDaySeconds();
        return std.fmt.allocPrint(a, "{d}-{d:0>2}-{d:0>2} {d:0>2}:{d:0>2}", .{
            day.year,             md.month.numeric(),      md.day_index + 1,
            at.getHoursIntoDay(), at.getMinutesIntoHour(),
        });
    }
};

/// A POSIX `TZ` rule: standard time, and daylight time between two changes a year.
const Rule = struct {
    std: i64 = 0,
    dst: i64 = 0,
    /// The changes to and from daylight time; null: none.
    changes: ?[2]Change = null,

    /// Weekday `day` (0 Sunday) of week `week` (5: the last) of `month`, `at` seconds into it.
    const Change = struct { month: u8, week: u8, day: u8, at: i64 };

    fn parse(text: []const u8) ?Rule {
        var s = text;
        if (!word(&s)) return null;
        var out: Rule = .{ .std = -(clock(&s) orelse return null) };
        out.dst = out.std + HOUR;
        if (!word(&s)) return out;
        if (s.len > 0 and s[0] != ',') out.dst = -(clock(&s) orelse return null);
        var both: [2]Change = undefined;
        for (&both) |*c| c.* = change(&s) orelse return .{ .std = out.std };
        out.changes = both;
        return out;
    }

    /// Takes a zone's abbreviation (`EST`, `<+03>`) off `s`.
    fn word(s: *[]const u8) bool {
        var n: usize = 0;
        if (s.len > 0 and s.*[0] == '<') {
            n = (std.mem.indexOfScalar(u8, s.*, '>') orelse return false) + 1;
        } else while (n < s.len and std.ascii.isAlphabetic(s.*[n])) n += 1;
        s.* = s.*[n..];
        return n >= 3;
    }

    /// Takes `[+-]h[h[h]][:mm[:ss]]` off `s`, in seconds.
    fn clock(s: *[]const u8) ?i64 {
        var sign: i64 = 1;
        if (s.len > 0 and (s.*[0] == '-' or s.*[0] == '+')) {
            if (s.*[0] == '-') sign = -1;
            s.* = s.*[1..];
        }
        var out: i64 = 0;
        for ([_]i64{ HOUR, 60, 1 }, 0..) |unit, i| {
            if (i > 0) {
                if (s.len == 0 or s.*[0] != ':') break;
                s.* = s.*[1..];
            }
            out += unit * (number(s) orelse return null);
        }
        return sign * out;
    }

    fn number(s: *[]const u8) ?i64 {
        var n: usize = 0;
        while (n < s.len and n < 3 and std.ascii.isDigit(s.*[n])) n += 1;
        const v = std.fmt.parseInt(i64, s.*[0..n], 10) catch return null;
        s.* = s.*[n..];
        return v;
    }

    /// Takes `,Mm.w.d[/time]` off `s`.
    fn change(s: *[]const u8) ?Change {
        if (!std.mem.startsWith(u8, s.*, ",M")) return null;
        var v: [3]u8 = undefined;
        for (&v, [_][2]i64{ .{ 1, 12 }, .{ 1, 5 }, .{ 0, 6 } }, 0..) |*x, in, i| {
            if (i > 0 and (s.len == 0 or s.*[0] != '.')) return null;
            s.* = s.*[if (i == 0) 2 else 1..];
            const n = number(s) orelse return null;
            if (n < in[0] or n > in[1]) return null;
            x.* = @intCast(n);
        }
        var at: i64 = 2 * HOUR;
        if (s.len > 0 and s.*[0] == '/') {
            s.* = s.*[1..];
            at = clock(s) orelse return null;
        }
        return .{ .month = v[0], .week = v[1], .day = v[2], .at = at };
    }

    fn offset(r: *const Rule, t: i64) i64 {
        const c = r.changes orelse return r.std;
        const here: epoch.EpochSeconds = .{ .secs = @intCast(@max(t + r.std, 0)) };
        const year = here.getEpochDay().calculateYearDay().year;
        const on = when(year, c[0]) - r.std;
        const off = when(year, c[1]) - r.dst;
        // South of the equator the daylight time spans the new year.
        const summer = if (on < off) t >= on and t < off else t >= on or t < off;
        return if (summer) r.dst else r.std;
    }

    /// When `c` is in `year`, in seconds of the local clock.
    fn when(year: epoch.Year, c: Change) i64 {
        var days: i64 = 0;
        for (epoch.epoch_year..year) |y| days += epoch.getDaysInYear(@intCast(y));
        for (1..c.month) |m| days += epoch.getDaysInMonth(year, @fromBackingInt(@intCast(m)));
        const long: i64 = epoch.getDaysInMonth(year, @fromBackingInt(@intCast(c.month)));
        const first = @mod(days + 4, 7); // the month's first weekday: 1970 began on a Thursday
        var day = @mod(c.day - first, 7) + 7 * (@as(i64, c.week) - 1);
        while (day >= long) day -= 7;
        assert(day >= 0);
        return (days + day) * DAY + c.at;
    }
};

const testing = std.testing;

fn expect(tz: []const u8, t: u64, want: []const u8) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const z: Zone = .{ .rule = Rule.parse(tz) orelse .{} };
    try testing.expectEqualStrings(want, try z.stamp(arena.allocator(), t));
}

test "a rule gives the wall clock on both sides of its changes" {
    const toronto = "EST5EDT,M3.2.0,M11.1.0";
    try expect(toronto, 1_798_565_280, "2026-12-29 12:28");
    try expect(toronto, 1_772_953_199, "2026-03-08 01:59"); // the second Sunday of March
    try expect(toronto, 1_772_953_200, "2026-03-08 03:00");
    try expect(toronto, 1_793_512_800, "2026-11-01 01:00"); // the first of November, 1 h back
    try expect("NZST-12NZDT,M9.5.0,M4.1.0/3", 1_798_565_280, "2026-12-30 06:28");
    try expect("<+0530>-5:30", 1_798_565_280, "2026-12-29 22:58");
    try expect("nonsense", 1_700_000_000, "2023-11-14 22:13"); // none that reads: UTC
}
