//! What the person's agent program says while it works, the same for each of them: `claude.zig`,
//! `codex.zig` and `acp.zig` read their program's lines into these. Slices live as long as the
//! line's tree and the arena it was read with.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const json = @import("../json/json.zig");

/// How a turn ended.
pub const How = enum { done, stopped, failed };

/// A model the program offers: `id` is what it is asked for by.
pub const Model = struct {
    id: []const u8,
    name: []const u8,
    note: []const u8 = "",
    /// It can be told how hard to think.
    thinks: bool = false,
};

/// Something the program itself does when a message is `/name`: a skill it has, an action.
pub const Command = struct {
    name: []const u8,
    note: []const u8 = "",
    /// Where the skill is, for a program that is told ("" the name is enough).
    path: []const u8 = "",
};

/// A limit of the person's plan: what it is over ("5 hours", "Week"), how much of it is used
/// (percent, 0 to 100), and when it starts anew (Unix s, 0: not said).
pub const Limit = struct { name: []const u8, used: u8, until: i64 = 0 };

/// It asks whether one of its own tools may run. `yes`, `no` and `always` are the answers as
/// lines to write to it; `always`, for calls like this one until the conversation ends, is "" when
/// it can be no such answer, and `grants` is what it allows, for the person to read.
pub const Ask = struct {
    id: []const u8,
    tool: []const u8,
    args: []const u8,
    yes: []const u8,
    no: []const u8,
    always: []const u8 = "",
    grants: []const u8 = "",
};

/// The person's answer to an ask; `always`: calls like it may run in this conversation.
pub const Say = enum { no, yes, always };

pub const Event = union(enum) {
    /// It is there: the conversation can be opened.
    opens,
    /// The conversation it was to go on with is not there any more.
    lost,
    /// The conversation's id at the program: what goes on with it later.
    session: []const u8,
    /// One of the models it offers (the first one empties the list).
    model: struct { first: bool, it: Model },
    /// All the commands it has.
    commands: []const Command,
    /// All the limits of the person's plan; none for an API key, which has none.
    usage: []const Limit,
    /// The next piece of its answer.
    text: []const u8,
    /// The piece of answer that streamed is whole; what comes next is another.
    said,
    /// It thinks, and does not say what.
    thinks,
    /// It calls a tool of its own or one of ours. A second one with the same id adds to it.
    call: struct { id: []const u8, name: []const u8, args: []const u8 },
    result: struct { id: []const u8, ok: bool, text: []const u8 },
    /// It asks whether one of its own tools may run; `id` is what the answer names (JSON).
    ask: Ask,
    /// Its plan, as the arguments of a `todo.write` row: `{"items":["[x] done","[ ] next"]}`.
    plan: []const u8,
    /// It no longer waits for the answer to ask `id`.
    unasked: []const u8,
    /// Something for the person to read.
    note: []const u8,
    /// The person has to sign in at the program; why, as it says it ("" it does not).
    signed_out: []const u8,
    /// The plan's limit: until when it holds (Unix s, 0: not said).
    limit: i64,
    /// A message for the program that needs nobody: written to it as it is.
    reply: []const u8,
    end: struct { how: How, why: []const u8 = "" },
};

/// A short text a driver keeps between lines; a longer one is kept as "".
pub fn Kept(comptime N: usize) type {
    return struct {
        buf: [N]u8 = undefined,
        len: u8 = 0,

        pub fn set(k: *@This(), text: []const u8) void {
            comptime assert(N <= std.math.maxInt(u8));
            k.len = 0;
            if (text.len > N) return;
            @memcpy(k.buf[0..text.len], text);
            k.len = @intCast(text.len);
        }

        pub fn get(k: *const @This()) []const u8 {
            return k.buf[0..k.len];
        }
    };
}

/// Member `key` of `n` when it is a string, else "".
pub fn str(t: *const json.Tree, n: json.Node, key: []const u8) []const u8 {
    return t.asStr(member(t, n, key) orelse return "") orelse "";
}

/// Member `key` of `n`; null when `n` is no object or has none.
pub fn member(t: *const json.Tree, n: json.Node, key: []const u8) ?json.Node {
    return if (t.tagOf(n) == .obj) t.get(n, key) else null;
}

/// The items of member `key` of `n`; none when it is no list.
pub fn list(t: *const json.Tree, n: json.Node, key: []const u8) []const json.Node {
    const x = member(t, n, key) orelse return &.{};
    return if (t.tagOf(x) == .arr) t.items(x) else &.{};
}

/// A share of 100 a program says as a number, as a whole percent.
pub fn percent(t: *const json.Tree, n: json.Node, key: []const u8) ?u8 {
    const x = t.asNum(member(t, n, key) orelse return null) orelse return null;
    return if (x >= 0) @intFromFloat(@min(x, 100)) else null;
}

/// The Unix seconds of an ISO 8601 time with its zone (`2026-12-31T02:00:00+00:00`, or `Z`); 0 for
/// any other text.
pub fn unixOf(text: []const u8) i64 {
    const at = [_][2]u8{ .{ 0, 4 }, .{ 5, 7 }, .{ 8, 10 }, .{ 11, 13 }, .{ 14, 16 }, .{ 17, 19 } };
    if (text.len < 20 or text[10] != 'T') return 0;
    var n: [at.len]i64 = undefined;
    for (&n, at) |*x, r| x.* = std.fmt.parseInt(u16, text[r[0]..r[1]], 10) catch return 0;
    if (n[0] < 1970 or n[1] < 1 or n[1] > 12) return 0;
    // Days since 1970 of a year that begins in March, so that a leap day is its last.
    const early: i64 = @intFromBool(n[1] <= 2);
    const y = n[0] - early;
    const m = n[1] + 12 * early - 3;
    const days = 365 * y + @divFloor(y, 4) - @divFloor(y, 100) + @divFloor(y, 400) +
        @divFloor(153 * m + 2, 5) + n[2] - 1 - 719468;
    const utc = 86400 * days + 3600 * n[3] + 60 * n[4] + n[5];
    const zone = text[std.mem.indexOfAnyPos(u8, text, 19, "+-Z") orelse return 0 ..];
    if (zone[0] == 'Z') return utc;
    if (zone.len < 6) return 0;
    const h = std.fmt.parseInt(i64, zone[1..3], 10) catch return 0;
    const min = std.fmt.parseInt(i64, zone[4..6], 10) catch return 0;
    const ahead = 3600 * h + 60 * min;
    return if (zone[0] == '+') utc - ahead else utc + ahead;
}

test "a time with its zone, as Unix seconds" {
    const t = std.testing;
    try t.expectEqual(1798682400, unixOf("2026-12-31T02:00:00+00:00"));
    try t.expectEqual(1798682400, unixOf("2026-12-30T21:00:00.265-05:00"));
    try t.expectEqual(951782400, unixOf("2000-02-29T00:00:00Z"));
    try t.expectEqual(0, unixOf("tomorrow"));
    try t.expectEqual(0, unixOf("2026-12-31T02:00:00"));
}

/// `n` as JSON text, in `a`.
pub fn jsonOf(a: Allocator, t: *const json.Tree, n: json.Node) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try json.write(t, n, a, &out);
    return out.items;
}

/// `text` as a JSON string, in `a`.
pub fn quoted(a: Allocator, text: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try json.writeStr(text, a, &out);
    return out.items;
}

/// Appends item `text` of a plan, marked done (`x`), at work (`>`) or not begun (a blank).
pub fn step(
    a: Allocator,
    out: *std.ArrayList(u8),
    mark: u8,
    text: []const u8,
) Allocator.Error!void {
    if (out.items.len > 0) try out.append(a, ',');
    const words = try std.fmt.allocPrint(a, "[{c}] {s}", .{ mark, text });
    try json.writeStr(words, a, out);
}
