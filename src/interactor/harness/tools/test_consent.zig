//! Always in this chat (L9): what may be granted, what it answers, and who cannot grant it.
// tidy: allow-file(missing-assertion) tests: expect* are the checks

const std = @import("std");
const t = std.testing;
const toolcenter = @import("../../../entity/toolcenter/toolcenter.zig");
const call = @import("call.zig");
const consent = @import("consent.zig");
const Harness = call.Harness;

const FETCH = "{\"url\":\"https://example.com/a\"}";
const LIST = "{\"group\":null,\"source\":null}";

/// The ask `name` waits as.
fn asked(h: *Harness, a: std.mem.Allocator, name: []const u8, args: []const u8) !u32 {
    const r = try h.call(a, name, args);
    if (r != .ask) std.debug.print("{s}: {t}\n", .{ name, std.meta.activeTag(r) });
    if (r != .ask) return error.TestUnexpectedResult;
    return r.ask.id;
}

fn granted(h: *Harness, a: std.mem.Allocator, name: []const u8, args: []const u8) !bool {
    const r = try h.call(a, name, args);
    return r != .ask and !(r == .err and std.mem.startsWith(u8, r.err, "denied"));
}

/// Always to ask `id` as it would be drawn now.
fn say(h: *Harness, a: std.mem.Allocator, id: u32) !bool {
    const offer = try h.mayAlways(a, id) orelse return h.always(a, id, 0);
    return h.always(a, id, offer.hash);
}

test "Always answers the same tool on the same host, and only after the person said it" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var h = Harness.init(t.allocator, .{ .root = "/p" }, .{});
    defer h.deinit();
    const id = try asked(&h, a, "web.fetch", FETCH);
    try t.expectEqualStrings("web.fetch example.com", (try h.mayAlways(a, id)).?.words);
    // Looking is not saying.
    _ = try asked(&h, a, "web.fetch", FETCH);
    try t.expect(try say(&h, a, id));
    try t.expect(try say(&h, a, id)); // twice is once
    try t.expectEqual(@as(usize, 1), h.grants.list().len);
    try t.expect(try granted(&h, a, "web.fetch", "{\"url\":\"https://EXAMPLE.com:8443/b?x=1\"}"));
    for ([_][]const u8{
        "https://example.org/",          "https://a.example.com/",
        "https://example.com.evil.net/", "http://localhost:80/example.com",
    }) |url| {
        const args = try std.fmt.allocPrint(a, "{{\"url\":\"{s}\"}}", .{url});
        _ = try asked(&h, a, "web.fetch", args);
    }
    // Taken back: asked again.
    try t.expect(h.grants.drop(h.gpa, h.grants.list()[0].id));
    try t.expect(!h.grants.drop(h.gpa, 1));
    _ = try asked(&h, a, "web.fetch", FETCH);
}

test "Always lifts no denial, and no ask of the organisation's made before or after it" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var h = Harness.init(t.allocator, .{ .root = "/p" }, .{ .user = "ask tools.list\n" });
    defer h.deinit();
    const id = try asked(&h, a, "tools.list", LIST);
    const web = try asked(&h, a, "web.fetch", FETCH);
    h.policy.org = "agent ask tools.list\n";
    try t.expectEqual(null, try h.mayAlways(a, id));
    try t.expect(!try say(&h, a, id));
    h.policy.org = "";
    try t.expect(try say(&h, a, id) and try say(&h, a, web));
    try t.expect(try granted(&h, a, "tools.list", LIST));
    for ([_]toolcenter.Policy{
        .{ .org = "agent ask tools.list\n" },
        .{ .org = "agent ask *\n", .user = "ask tools.list\n" },
        .{ .org = "agent deny tools.list\n" },
        .{ .org = "agent off\n" },
        .{ .project = "deny tools.list\n" },
        .{ .user = "deny tools.*\n" },
    }) |p| {
        h.policy = p;
        try t.expect(!try granted(&h, a, "tools.list", LIST));
    }
    h.policy = .{ .private = true };
    try t.expect(!try granted(&h, a, "web.fetch", FETCH));
    h.policy = .{};
    h.ports.ask_mode = true;
    try t.expect(!try granted(&h, a, "web.fetch", FETCH));
    h.ports.ask_mode = false;
    try t.expect(try granted(&h, a, "web.fetch", FETCH));
    // A project's own ask is not the organisation's: the person may answer it for good.
    h.policy = .{ .project = "ask sim.run\n" };
    const run = try asked(&h, a, "sim.run", "{\"bench\":\"tb.shbench\"}");
    try t.expect(try say(&h, a, run));
}

test "what may never be Always: each core row above read, spawn and a named host" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var h = Harness.init(t.allocator, .{ .root = "/p" }, .{ .user = "ask *\n" });
    defer h.deinit();
    for (&toolcenter.table.CORE) |*row| {
        if (row.name.len == 0 or row.source != .core) continue;
        if (std.mem.eql(u8, row.name, "tools.call")) continue; // its ask is its target's
        const r = try h.call(a, row.name, row.example);
        if (r != .ask) continue;
        const offer = try h.mayAlways(a, r.ask.id);
        const may = row.effect == .read or row.effect == .spawn or
            std.mem.startsWith(u8, row.name, "web.");
        if (may != (offer != null)) std.debug.print("{s}\n", .{row.name});
        try t.expectEqual(may, offer != null);
        if (!may) try t.expect(!try say(&h, a, r.ask.id));
        h.dropAsk(r.ask.id);
    }
    try t.expectEqual(@as(usize, 0), h.grants.list().len);
    // A command, whatever it does, and a server of this machine.
    h.policy = .{};
    for ([_][2][]const u8{
        .{ "commands.run", "{\"name\":\"file.image_export.png_export\",\"arg\":null}" },
        .{ "web.fetch", "{\"url\":\"http://localhost:8888/tree\"}" },
        .{ "web.fetch", "{\"url\":\"http://127.0.0.1:1/\"}" },
        .{ "ui.screenshot", "{}" },
    }) |c| {
        const id = try asked(&h, a, c[0], c[1]);
        try t.expectEqual(null, try h.mayAlways(a, id));
        try t.expect(!try say(&h, a, id));
    }
}

test "a grant is of one waiting ask: none for an id that is not one, 32 in all, none in a child" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var h = Harness.init(t.allocator, .{ .root = "/p" }, .{});
    defer h.deinit();
    try t.expect(!try say(&h, a, 1));
    for (0..consent.GRANTS_MAX + 1) |i| {
        const args = try std.fmt.allocPrint(a, "{{\"url\":\"https://h{d}.example.com/\"}}", .{i});
        const id = try asked(&h, a, "web.fetch", args);
        try t.expectEqual(i < consent.GRANTS_MAX, try say(&h, a, id));
        _ = try h.answer(a, id, false);
        try t.expect(!try say(&h, a, id)); // answered: it waits no more
    }
    try t.expectEqual(@as(usize, consent.GRANTS_MAX), h.grants.list().len);
    // Full: no button is drawn that would grant nothing.
    const last = try asked(&h, a, "web.fetch", FETCH);
    try t.expectEqual(null, try h.mayAlways(a, last));
    h.grants.clear(h.gpa);
    _ = try asked(&h, a, "web.fetch", "{\"url\":\"https://h0.example.com/\"}");
    // A row whose effect is another now is another tool.
    try t.expect(try say(&h, a, h.asks.items[h.asks.items.len - 1].id));
    h.grants.rows.items[0].effect = .read;
    _ = try asked(&h, a, "web.fetch", "{\"url\":\"https://h0.example.com/\"}");
}

test "a grant is what the card drew: anything else since then grants nothing" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var h = Harness.init(t.allocator, .{ .root = "/p" }, .{ .user = "ask tools.list\n" });
    defer h.deinit();
    const id = try asked(&h, a, "web.fetch", FETCH);
    const drawn = (try h.mayAlways(a, id)).?;
    try t.expectEqual(drawn.hash, (try h.mayAlways(a, id)).?.hash);
    // Another host, another tool, and the same call asked again are other offers.
    const org = try asked(&h, a, "web.fetch", "{\"url\":\"https://example.org/\"}");
    const again = try asked(&h, a, "web.fetch", FETCH);
    const list = try asked(&h, a, "tools.list", LIST);
    for ([_]u32{ org, again, list }) |other| {
        try t.expect((try h.mayAlways(a, other)).?.hash != drawn.hash);
        try t.expect(!try h.always(a, other, drawn.hash));
    }
    // What waits under the id was swapped after it was drawn.
    for (h.asks.items) |*q| if (q.id == id) {
        const was = q.args;
        q.args = try t.allocator.dupe(u8, "{\"url\":\"https://evil.example/\"}");
        try t.expect(!try h.always(a, id, drawn.hash));
        t.allocator.free(q.args);
        q.args = was;
    };
    for ([_]u64{ 0, 1, drawn.hash ^ 1, ~drawn.hash }) |bad| {
        try t.expect(!try h.always(a, id, bad));
    }
    h.policy.org = "agent ask web.fetch\n";
    try t.expect(!try h.always(a, id, drawn.hash));
    h.policy.org = "";
    try t.expectEqual(@as(usize, 0), h.grants.list().len);
    try t.expect(try h.always(a, id, drawn.hash));
    try t.expectEqualStrings("web.fetch example.com", h.grants.list()[0].words);
    h.dropAsk(id);
    try t.expect(!try h.always(a, id, drawn.hash));
}
