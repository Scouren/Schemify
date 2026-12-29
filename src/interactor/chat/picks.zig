//! What a conversation runs with, as its file ends (`history.zig` wrote the rows before it) and
//! as `<state>/agent` holds it for the next one: the program, its model, how hard it thinks, and
//! the program's id of the conversation to go on with, and what was written and not sent. A chat's
//! file lies in the project, so it is input: a name too long for the picker, or a word that is
//! none, picks nothing. Pure.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const json = @import("../../entity/json/json.zig");
const chat = @import("../../entity/chat/port.zig");
const agents = @import("../../entity/agent/agents.zig");

pub const Pick = struct {
    which: agents.Which = .claude,
    model: []const u8 = "",
    effort: u3 = 0,
    session: []const u8 = "",
    /// What the person wrote and did not send.
    draft: []const u8 = "",
};

/// `p` as JSON behind `rows`, an unfinished chat file (`history.Enc`), or alone when that is "".
/// In `a`, as one piece.
pub fn write(a: Allocator, p: Pick, rows: []const u8) Allocator.Error![]u8 {
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    try out.ensureTotalCapacity(a, rows.len + 256 + 6 * p.model.len + p.session.len);
    try out.appendSlice(a, rows);
    try out.appendSlice(a, if (rows.len > 0) "]," else "{");
    try out.print(a, "\"agent\":\"{t}\",\"model\":", .{p.which});
    try json.writeStr(p.model, a, &out);
    try out.print(a, ",\"effort\":{d}", .{p.effort});
    if (p.session.len > 0) {
        assert(agents.sessionId(p.session));
        try out.print(a, ",\"session\":\"{s}\"", .{p.session});
    }
    if (p.draft.len > 0) {
        try out.appendSlice(a, ",\"draft\":");
        try json.writeStr(p.draft, a, &out);
    }
    try out.appendSlice(a, "}\n");
    return out.toOwnedSlice(a);
}

/// What `bytes` says was picked, in `a`; what it does not say is as in an empty one.
pub fn of(a: Allocator, bytes: []const u8) Allocator.Error!Pick {
    var tree: json.Tree = .empty;
    const top = switch (try json.parse(&tree, a, bytes)) {
        .ok => |n| n,
        .err => return .{},
    };
    if (tree.tagOf(top) != .obj) return .{};
    const which = std.meta.stringToEnum(agents.Which, str(&tree, top, "agent")) orelse return .{};
    const model = str(&tree, top, "model");
    const effort = if (tree.get(top, "effort")) |n| tree.asNum(n) orelse 0 else 0;
    const session = str(&tree, top, "session");
    const known = effort > 0 and effort < @as(f64, @floatFromInt(agents.of(which).efforts.len));
    return .{
        .which = which,
        .model = if (model.len > chat.pane.MODEL_MAX or std.mem.startsWith(u8, model, "-")) "" else model,
        .effort = if (known) @intFromFloat(effort) else 0,
        .session = if (agents.sessionId(session)) session else "",
        .draft = str(&tree, top, "draft"),
    };
}

fn str(t: *const json.Tree, n: json.Node, key: []const u8) []const u8 {
    return t.asStr(t.get(n, key) orelse return "") orelse "";
}

test "a pick reads back as written; a file that says something else picks nothing" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var p: Pick = .{ .model = "big \"one\"", .effort = 5, .session = "8c9b-1" };
    p.draft = "a\n\"b\"";
    for ([_][]const u8{ "", "{\"v\":1,\"rows\":[" }) |rows| {
        const got = try of(a, try write(a, p, rows));
        try t.expectEqualDeep(p, got);
    }
    const long: [chat.pane.MODEL_MAX + 1]u8 = @splat('x');
    for ([_][]const u8{
        "",
        "[]",
        "{}",
        "{\"agent\":\"claude\",\"model\":7,\"effort\":[],\"session\":\"--bare\"}",
        "{\"agent\":\"claude\",\"model\":\"--bare\",\"effort\":99}",
        "{\"agent\":\"claude\",\"model\":\"" ++ long ++ "\",\"effort\":-1}",
        "{\"agent\":\"other\",\"model\":\"x\"}",
    }) |x| try t.expectEqualDeep(Pick{}, try of(a, x));
}
