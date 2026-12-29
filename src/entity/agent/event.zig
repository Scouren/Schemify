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
