//! What a person reads of a call before they allow it, and in the record after: its command line as
//! it will run, what the agent says it is for, and whatever else is in its arguments. Nothing of
//! them is left out, and what would not be seen is written out (`visible`). Allocation failure is
//! the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const event = @import("../../entity/agent/event.zig");
const json = @import("../../entity/json/json.zig");
const visible = @import("../../entity/harness/harness.zig").transcript.visible;

pub const Wants = struct {
    command: []const u8 = "",
    about: []const u8 = "",
    /// The other arguments, as JSON; "" when there is none.
    args: []const u8 = "",

    /// All of it but what it is for, as the record keeps it.
    pub fn whole(w: Wants, a: Allocator) Allocator.Error![]const u8 {
        if (w.command.len == 0) return w.args;
        return std.mem.concat(a, u8, &.{ w.command, if (w.args.len > 0) "\n" else "", w.args });
    }
};

/// What a call with arguments `args` (JSON) wants, in `a`.
pub fn of(a: Allocator, args: []const u8) Allocator.Error!Wants {
    var t: json.Tree = .empty;
    const plain: Wants = .{ .args = try visible(a, args) };
    const top = switch (try json.parse(&t, a, args)) {
        .ok => |n| n,
        .err => return plain,
    };
    if (t.tagOf(top) != .obj) return plain;
    var out: Wants = .{};
    var rest: std.ArrayList(u8) = .empty;
    const members = t.pairs(top);
    var i: usize = 0;
    while (i < members.len) : (i += 2) {
        const key = t.asStr(members[i]).?;
        // A second one of a name stays in the rest: both are seen.
        const at: ?*[]const u8 = if (std.mem.eql(u8, key, "command"))
            &out.command
        else if (std.mem.eql(u8, key, "description") or std.mem.eql(u8, key, "why"))
            &out.about
        else
            null;
        if (at) |x| if (x.len == 0) if (t.asStr(members[i + 1])) |text| {
            x.* = try visible(a, text);
            continue;
        };
        try rest.append(a, if (rest.items.len == 0) '{' else ',');
        try json.writeStr(key, a, &rest);
        try rest.append(a, ':');
        try rest.appendSlice(a, try event.jsonOf(a, &t, members[i + 1]));
    }
    if (rest.items.len > 0) try rest.append(a, '}');
    out.args = try visible(a, rest.items);
    assert(out.args.len == 0 or out.args[0] == '{');
    return out;
}

test "a command as it runs, what it is for, and the rest of the arguments" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Case = struct { []const u8, Wants, []const u8 };
    for ([_]Case{
        .{
            "{\"command\":\"echo \\\"a\\\"\\nls\",\"description\":\"Look\"}",
            .{ .command = "echo \"a\"\nls", .about = "Look" },
            "echo \"a\"\nls",
        },
        .{
            "{\"command\":\"x\",\"timeout\":5,\"why\":\"\"}",
            .{ .command = "x", .args = "{\"timeout\":5}" },
            "x\n{\"timeout\":5}",
        },
        // Two of one name, a command that is no text, and a mark that turns the text round.
        .{
            "{\"command\":\"ls\",\"command\":\"rm\"}",
            .{ .command = "ls", .args = "{\"command\":\"rm\"}" },
            "ls\n{\"command\":\"rm\"}",
        },
        .{
            "{\"command\":[1],\"path\":\"a\\u202eb\"}",
            .{ .args = "{\"command\":[1],\"path\":\"a‹U+202E›b\"}" },
            "{\"command\":[1],\"path\":\"a‹U+202E›b\"}",
        },
        .{ "{}", .{}, "" },
        .{ "not json", .{ .args = "not json" }, "not json" },
    }) |x| {
        const got = try of(a, x[0]);
        try t.expectEqualDeep(x[1], got);
        try t.expectEqualStrings(x[2], try got.whole(a));
    }
}
