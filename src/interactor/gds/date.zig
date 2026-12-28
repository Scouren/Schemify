//! GDSII dates: six `i16`s (year, month, day, hour, minute, second) per date, two dates
//! (last modification, then last access) per BGNLIB or BGNSTR record, checked as calendar
//! dates when read. Six zeros are `unknown` (Magic, some KLayout exports and many PDK cells
//! write them); any other non-date is refused. Unix time to a date is H. Hinnant's
//! `civil_from_days`. Pure: the caller reads the clock.

const std = @import("std");
const assert = std.debug.assert;

/// A proleptic Gregorian date and a time of day (no leap second), or `unknown`.
pub const DateTime = struct {
    year: i16,
    month: u8,
    day: u8,
    hour: u8,
    minute: u8,
    second: u8,

    /// "No date": six zeros on disk. `init` never returns it.
    pub const unknown: DateTime = .{
        .year = 0,
        .month = 0,
        .day = 0,
        .hour = 0,
        .minute = 0,
        .second = 0,
    };

    /// The date and time, or null when it is not a calendar date or a time of day.
    pub fn init(year: i16, month: u8, day: u8, hour: u8, minute: u8, second: u8) ?DateTime {
        const leap = @rem(year, 4) == 0 and (@rem(year, 100) != 0 or @rem(year, 400) == 0);
        const days: u8 = switch (month) {
            1, 3, 5, 7, 8, 10, 12 => 31,
            4, 6, 9, 11 => 30,
            2 => if (leap) 29 else 28,
            else => return null,
        };
        if (day < 1 or day > days) return null;
        if (hour >= 24 or minute >= 60 or second >= 60) return null;
        const d: DateTime = .{
            .year = year,
            .month = month,
            .day = day,
            .hour = hour,
            .minute = minute,
            .second = second,
        };
        assert(d.month >= 1);
        assert(d.day <= 31);
        return d;
    }

    /// The UTC date and time `secs` seconds after 1970-01-01T00:00:00; the year wraps to
    /// `i16`, as GDSII's field does. O(1).
    pub fn fromUnixSeconds(secs: i64) DateTime {
        const days = @divFloor(secs, 86_400);
        const rem = @mod(secs, 86_400);
        const z = days + 719_468;
        const era = @divFloor(z, 146_097);
        const doe = z - era * 146_097;
        const yoe = @divTrunc(doe - @divTrunc(doe, 1460) + @divTrunc(doe, 36_524) -
            @divTrunc(doe, 146_096), 365);
        const doy = doe - (365 * yoe + @divTrunc(yoe, 4) - @divTrunc(yoe, 100));
        const mp = @divTrunc(5 * doy + 2, 153);
        const day: u8 = @intCast(doy - @divTrunc(153 * mp + 2, 5) + 1);
        const month: u8 = @intCast(if (mp < 10) mp + 3 else mp - 9);
        const year = yoe + era * 400 + @intFromBool(month <= 2);
        assert(month >= 1);
        assert(month <= 12);
        assert(day >= 1);
        assert(day <= 31);
        return .{
            .year = @truncate(year),
            .month = month,
            .day = day,
            .hour = @intCast(@divTrunc(rem, 3600)),
            .minute = @intCast(@mod(@divTrunc(rem, 60), 60)),
            .second = @intCast(@mod(rem, 60)),
        };
    }

    /// Six record numbers as a date: zeros are `unknown`; null when neither that nor a date.
    pub fn decode(d: [6]i16) ?DateTime {
        if (std.mem.allEqual(i16, &d, 0)) return unknown;
        var n: [5]u8 = undefined;
        for (&n, d[1..]) |*out, v| out.* = std.math.cast(u8, v) orelse return null;
        const out = init(d[0], n[0], n[1], n[2], n[3], n[4]) orelse return null;
        assert(out.year == d[0]);
        return out;
    }

    /// The six record numbers.
    pub fn encode(d: DateTime) [6]i16 {
        const out = [6]i16{ d.year, d.month, d.day, d.hour, d.minute, d.second };
        assert(out[1] == d.month);
        return out;
    }
};

/// A BGNLIB or BGNSTR record's twelve numbers: `modified`'s six, then `accessed`'s.
pub fn encodePair(modified: DateTime, accessed: DateTime) [12]i16 {
    const out = modified.encode() ++ accessed.encode();
    assert(out[0] == modified.year);
    assert(out[6] == accessed.year);
    return out;
}

/// Which of a record's two dates is not one, if either.
pub const Bad = enum { modified, accessed };

/// Checks a BGNLIB or BGNSTR record's twelve numbers.
pub fn check(d: [12]i16) ?Bad {
    if (DateTime.decode(d[0..6].*) == null) return .modified;
    if (DateTime.decode(d[6..12].*) == null) return .accessed;
    return null;
}
