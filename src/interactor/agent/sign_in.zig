//! What Claude Code's own settings say about how it signs in: a key helper, a cloud's refresh
//! commands, and the environment that holds a key or names a provider. The window starts it without
//! the person's settings, for their hooks and allowed commands are their terminal's; without these
//! few it would not sign in as it does there. They are handed on as they are: the environment to
//! the program's alone, never among its arguments. Allocation failure is the only error.

const std = @import("std");
const Allocator = std.mem.Allocator;
const agents = @import("../../entity/agent/agents.zig");
const json = @import("../../entity/json/json.zig");
const platform = @import("../platform/platform.zig");

/// The settings that are commands of the sign-in.
const KEYS = [_][]const u8{
    "apiKeyHelper", "awsAuthRefresh", "awsCredentialExport", "gcpAuthRefresh",
};

pub const SignIn = struct {
    /// Members of a JSON object, each with a comma before it.
    settings: []const u8 = "",
    env: []const [2][]const u8 = &.{},
};

/// What program `w` is given to sign in with, in `a`; nothing when it reads its own settings, or
/// has none.
pub fn of(ctx: *const platform.Context, a: Allocator, w: agents.Which) Allocator.Error!SignIn {
    if (w != .claude) return .{};
    const dir = ctx.environ.get("CLAUDE_CONFIG_DIR") orelse
        try std.fs.path.join(a, &.{ ctx.environ.get("HOME") orelse return .{}, ".claude" });
    if (!std.fs.path.isAbsolute(dir)) return .{};
    const path = try std.fs.path.join(a, &.{ dir, "settings.json" });
    return switch (try platform.fs.read(ctx.io, a, path)) {
        .ok => |text| parse(a, text),
        .err => .{},
    };
}

fn parse(a: Allocator, text: []const u8) Allocator.Error!SignIn {
    var t: json.Tree = .empty;
    const root = switch (try json.parse(&t, a, text)) {
        .ok => |n| n,
        .err => return .{},
    };
    if (t.tagOf(root) != .obj) return .{};
    var settings: std.ArrayList(u8) = .empty;
    for (KEYS) |k| {
        const v = t.asStr(t.get(root, k) orelse continue) orelse continue;
        try settings.print(a, ",\"{s}\":", .{k});
        try json.writeStr(v, a, &settings);
    }
    var env: std.ArrayList([2][]const u8) = .empty;
    const given = t.get(root, "env") orelse return .{ .settings = settings.items };
    if (t.tagOf(given) != .obj) return .{ .settings = settings.items };
    const kv = t.pairs(given);
    for (0..kv.len / 2) |i| {
        const k = t.asStr(kv[2 * i]).?;
        const v = t.asStr(kv[2 * i + 1]) orelse continue;
        const named = k.len > 0 and std.mem.indexOfAny(u8, k, "=\x00") == null;
        if (named and std.mem.indexOfScalar(u8, v, 0) == null) try env.append(a, .{ k, v });
    }
    return .{ .settings = settings.items, .env = env.items };
}

test "a key helper and the environment are handed on; hooks and rules are not" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const got = try parse(a,
        \\{"apiKeyHelper":"pass \"claude\"","env":{"CLAUDE_CODE_USE_BEDROCK":"1","N":2,"A=B":"x"},
        \\ "hooks":{"Stop":[]},"permissions":{"allow":["Bash(*)"]},"gcpAuthRefresh":7}
    );
    try t.expectEqualStrings(",\"apiKeyHelper\":\"pass \\\"claude\\\"\"", got.settings);
    try t.expectEqual(1, got.env.len);
    try t.expectEqualStrings("CLAUDE_CODE_USE_BEDROCK", got.env[0][0]);
    for ([_][]const u8{ "", "[]", "{}", "{\"env\":[]}" }) |none| {
        const x = try parse(a, none);
        try t.expect(x.settings.len == 0 and x.env.len == 0);
    }
}
