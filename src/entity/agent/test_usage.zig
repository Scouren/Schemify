//! How much of the plan is used and which commands a program has, read from lines the programs
//! wrote (Claude Code 2.1.332, Codex 0.172.0; names and ids taken out).
// tidy: allow-file(missing-assertion) tests: expect* are the checks

const std = @import("std");
const t = std.testing;
const json = @import("../json/json.zig");
const agents = @import("agents.zig");

fn read(a: std.mem.Allocator, d: *agents.Driver, line: []const u8) ![]const agents.Event {
    const tree = try a.create(json.Tree);
    tree.* = .empty;
    var out: std.ArrayList(agents.Event) = .empty;
    try d.read(a, tree, line, &out);
    return out.items;
}

test "Claude Code: the plan's limits, none with an API key, and the commands it has" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d: agents.Driver = .init(.claude);
    const of = "{\"type\":\"control_response\",\"response\":{\"subtype\":\"success\"," ++
        "\"request_id\":";
    const plan = try read(a, &d, of ++
        \\"usage","response":{"subscription_type":"max","rate_limits_available":true,
        \\"rate_limits":{"seven_day":{"utilization":89},"limits":[
        \\{"kind":"session","group":"session","percent":12.4,"resets_at":"2026-12-30T21:00:00Z"},
        \\{"kind":"weekly_all","group":"weekly","percent":89,
        \\ "resets_at":"2026-12-31T02:00:00+00:00","scope":null},
        \\{"kind":"weekly_scoped","group":"weekly","percent":0,"resets_at":null,
        \\ "scope":{"model":{"display_name":"Opus","id":null}}}]}}}}
    );
    try t.expectEqualDeep(@as([]const agents.Limit, &.{
        .{ .name = "5 hours", .used = 12, .until = 1798664400 },
        .{ .name = "Week", .used = 89, .until = 1798682400 },
        .{ .name = "Week, Opus", .used = 0 },
    }), plan[0].usage);
    const older = try read(a, &d, of ++
        \\"usage","response":{"rate_limits":{"five_hour":null,"seven_day":{"utilization":40}}}}}
    );
    const week = [_]agents.Limit{.{ .name = "Week", .used = 40 }};
    try t.expectEqualDeep(@as([]const agents.Limit, &week), older[0].usage);
    const key = try read(a, &d, of ++
        \\"usage","response":{"rate_limits_available":false,"rate_limits":null}}}
    );
    try t.expectEqual(0, key[0].usage.len);
    const hello = try read(a, &d, of ++
        \\"hello","response":{"commands":[{"name":"dataviz","description":"Charts"},
        \\{"name":"__remote","description":"x"},{"name":"agents","description":"(removed) Ask"}],
        \\"models":[{"value":"default","displayName":"Default"}]}}}
    );
    try t.expectEqualDeep(@as([]const agents.Command, &.{
        .{ .name = "dataviz", .note = "Charts" },
    }), hello[0].commands);
    try t.expectEqualStrings("Default", hello[1].model.it.name);
    // It is asked with the greeting, and as a question of its own.
    var out: std.ArrayList(u8) = .empty;
    try d.hello(a, &out);
    try t.expect(std.mem.endsWith(u8, out.items, "{\"subtype\":\"get_usage\"}}\n"));
}

test "Codex: the plan's limits, none with an API key, and a skill sent with the words" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var d: agents.Driver = .init(.codex);
    const plan = try read(a, &d,
        \\{"id":7,"result":{"rateLimits":{"primary":{"usedPercent":7,"windowDurationMins":300,
        \\"resetsAt":1798682400},"secondary":{"usedPercent":31,"windowDurationMins":10080,
        \\"resetsAt":null},"planType":"plus"}}}
    );
    try t.expectEqualDeep(@as([]const agents.Limit, &.{
        .{ .name = "5 hours", .used = 7, .until = 1798682400 },
        .{ .name = "Week", .used = 31 },
    }), plan[0].usage);
    const key = try read(a, &d, "{\"id\":7,\"error\":{\"code\":-32600,\"message\":\"no plan\"}}");
    try t.expectEqual(0, key[0].usage.len);
    const again = try read(a, &d, "{\"method\":\"account/rateLimits/updated\",\"params\":{}}");
    try t.expect(std.mem.indexOf(u8, again[0].reply, "account/rateLimits/read") != null);
    const skills = try read(a, &d,
        \\{"id":8,"result":{"data":[{"cwd":"/x","errors":[],"skills":[
        \\{"name":"pdf","description":"Fill in a form","path":"/s/pdf/SKILL.md","enabled":true},
        \\{"name":"off","description":"","path":"/s/off/SKILL.md","enabled":false}]}]}}
    );
    const pdf: agents.Command = .{
        .name = "pdf",
        .note = "Fill in a form",
        .path = "/s/pdf/SKILL.md",
    };
    try t.expectEqualDeep(@as([]const agents.Command, &.{pdf}), skills[0].commands);
    _ = try read(a, &d, "{\"id\":4,\"result\":{\"thread\":{\"id\":\"th\"}}}");
    var out: std.ArrayList(u8) = .empty;
    try d.say(a, &out, "/pdf this one", pdf);
    const input = "\"input\":[{\"type\":\"skill\",\"name\":\"pdf\"," ++
        "\"path\":\"/s/pdf/SKILL.md\"},{\"type\":\"text\",\"text\":\"/pdf this one\"}]";
    try t.expect(std.mem.indexOf(u8, out.items, input) != null);
}
