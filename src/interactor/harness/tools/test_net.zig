//! The `runs net` rows through the tool door: `web.fetch` against a local HTTP server (no
//! internet), its url rules, paging, errors and consent; `web.search` against a scripted gateway's
//! `/v1/search`; `store.outdated` through a store door.
// tidy: allow-file(missing-assertion) tests: expect* are the checks
// tidy: allow-file(allocation-in-loop, missing-reserve) test fixtures

const std = @import("std");
const t = std.testing;
const platform = @import("../../platform/platform.zig");
const call = @import("call.zig");
const page = @import("net_page.zig");
const net = @import("net.zig");
const ports = @import("ports.zig");
const Gateway = @import("fake_web.zig").Gateway;
const Row = @import("../../../entity/harness/harness.zig").tasks.Task;

/// The settled row of the job reply `r` started: ticks until its worker is in.
fn settled(h: *call.Harness, r: call.Reply) !Row {
    const d = r.done;
    const at = std.mem.indexOf(u8, d, "\"task\":\"").? + 8;
    const id = d[at .. at + std.mem.indexOfScalar(u8, d[at..], '"').?];
    for (0..6000) |_| {
        try h.tick();
        const row = h.tasks.named(id).?;
        if (row.state != .running) return row.*;
        t.io.sleep(.fromMilliseconds(2), .awake) catch {};
    }
    return error.NeverEnded;
}

const Fx = struct {
    arena: std.heap.ArenaAllocator,
    tmp: std.testing.TmpDir,
    root: []const u8,
    env: std.process.Environ.Map,
    ctx: platform.Context,

    fn init(f: *Fx) void {
        f.arena = .init(t.allocator);
        f.tmp = t.tmpDir(.{});
        f.root = f.tmp.dir.realPathFileAlloc(t.io, ".", f.arena.allocator()) catch unreachable;
        f.env = .init(f.arena.allocator());
        f.ctx = .{ .io = t.io, .gpa = t.allocator, .environ = &f.env };
    }

    fn deinit(f: *Fx) void {
        f.tmp.cleanup();
        f.arena.deinit();
    }

    /// A door over this context; its asks wait for `answer`.
    fn door(f: *Fx, policy: @import("../../../entity/toolcenter/toolcenter.zig").Policy) call.Harness {
        return call.Harness.init(t.allocator, .{
            .root = f.root,
            .ctx = &f.ctx,
        }, policy);
    }
};

fn fetchArgs(a: std.mem.Allocator, base: []const u8, offset: ?u32) ![]const u8 {
    const off = if (offset) |o| try std.fmt.allocPrint(a, "{d}", .{o}) else "null";
    return std.fmt.allocPrint(a, "{{\"url\":\"{s}/p\",\"offset\":{s}}}", .{ base, off });
}

test "urls: https only, one plain word, a host a rule can match" {
    try t.expect(page.check("https://example.org/a?b=1#c") == null);
    try t.expect(page.check("HTTPS://Example.org:8443/") == null);
    try t.expect(page.check("http://127.0.0.1:8080/x") == null);
    try t.expect(page.check("http://localhost/x") == null);
    const bad = [_][]const u8{
        "",                         "ftp://example.org/",     "file:///etc/passwd",           "http://example.org/",
        "https://",                 "https://user@evil.org/", "https://good.org\\@evil.org/", "https://a b.org/",
        "https://example.org:80a/", "https://[::1]/",         "https://exa\x01mple.org/",
        "https://exämple.org/",
        "javascript:alert(1)",
    };
    for (bad) |u| try t.expect(page.check(u) != null);
    const private = [_][]const u8{
        "https://0x7f.1/",               "https://2130706433/",
        "https://10.0.0.1/",             "https://127.0.0.2/",
        "https://127.0.0.1../",          "https://a.localhost/",
        "https://localhost.localdomain", "https://nas.local./",
        "https://router/",
    };
    for (private) |u| try t.expect(page.check(u) != null);
    var buf: [page.HOST_MAX]u8 = undefined;
    try t.expectEqualStrings("example.org", page.hostOf("https://EXAMPLE.org:8443/x", &buf).?);
    try t.expect(page.hostOf("https://user@evil.org/", &buf) == null);
    try t.expectEqualStrings("example.org", page.hostOf("https://example.org./x", &buf).?);
    try t.expectEqualStrings("localhost", page.hostOf("http://LOCALHOST.:80/x", &buf).?);
}

test "a redirect stays on its host; another host is its own call" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const from = "https://example.org/a";
    try t.expectEqual(null, try page.hop(a, from, "https://example.org./b"));
    const other = (try page.hop(a, from, "https://evil.org/x")).?;
    const want = "it redirects to another host: call web.fetch with https://evil.org/x";
    try t.expectEqualStrings(want, other);
    try t.expect((try page.hop(a, from, "https://10.0.0.1/")) != null);
}

test "text: an HTML page is its words; any other page is its bytes" {
    const a = t.allocator;
    const html = "<!DOCTYPE html><html><head><title>Sky130</title><style>p{x:y}</style></head>" ++
        "<body><!-- no --><h1>nfet &amp; pfet</h1><p>gm/Id &lt; 20 &#x2014; &#8364;</p>" ++
        "<script>if (a < b) { steal() }</script><ul><li>one</li><li>two</li></ul>" ++
        "<p>a   b\n\n\n  c</p></body></html>";
    const got = try page.text(a, html);
    defer a.free(got);
    for ([_][]const u8{ "Sky130", "nfet & pfet", "gm/Id < 20 \u{2014} \u{20ac}", "one\ntwo", "a b\n\nc" }) |want| {
        try t.expect(std.mem.indexOf(u8, got, want) != null);
    }
    for ([_][]const u8{ "steal", "x:y", "no ", "DOCTYPE", "&amp;", "  " }) |hide| {
        try t.expect(std.mem.indexOf(u8, got, hide) == null);
    }
    const plain = try page.text(a, "a < b\n<not html>\n\xff\xfe end");
    defer a.free(plain);
    try t.expectEqualStrings("a < b\n<not html>\n\u{fffd}\u{fffd} end", plain);
}

test "web.fetch: text of the page, wrapped as untrusted data, paged by offset" {
    var f: Fx = undefined;
    f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    const words = try a.alloc(u8, 5 * 6000);
    for (0..6000) |i| @memcpy(words[i * 5 ..][0..5], "word ");
    const long = try std.fmt.allocPrint(a, "<html><body>{s}</body></html>", .{words});
    var g: Gateway = .{ .io = t.io, .server = undefined, .script = &.{ "<html><body><p>Hello</p>" ++
        "<script>x()</script></body></html>", long } };
    try g.start();
    defer g.deinit();
    defer g.seen.deinit(t.allocator);
    var h = f.door(.{});
    defer h.deinit();
    const r = try h.call(a, "web.fetch", try fetchArgs(a, g.url(), null));
    try t.expect(r == .ask);
    const started = try h.answer(a, h.asks.items[0].id, true);
    try t.expect(std.mem.indexOf(u8, started.done, "\"state\":\"running\"") != null);
    const done = try settled(&h, started);
    try t.expect(done.state == .done);
    try t.expect(std.mem.startsWith(u8, done.out, "{\"untrusted\":true,\"note\":\""));
    try t.expect(std.mem.indexOf(u8, done.out, "\"text\":\"Hello\\n\"") != null);
    try t.expect(std.mem.indexOf(u8, done.out, "x()") == null);
    try t.expect(std.mem.indexOf(u8, done.out, "\"next_offset\":null") != null);
    // A long page comes in pieces of `PAGE_BYTES`; the next piece starts where it ended.
    const first = try settled(&h, try h.answer(a, (try askOf(&h, a, try fetchArgs(a, g.url(), null))), true));
    try t.expect(std.mem.indexOf(u8, first.out, "\"next_offset\":12288") != null);
    const second = try settled(&h, try h.answer(a, (try askOf(&h, a, try fetchArgs(a, g.url(), 12288))), true));
    try t.expect(std.mem.indexOf(u8, second.out, "\"offset\":12288") != null);
    try t.expect(second.out.len < ports.CONTENT_MAX);
}

fn askOf(h: *call.Harness, a: std.mem.Allocator, args: []const u8) !u32 {
    const r = try h.call(a, "web.fetch", args);
    try t.expect(r == .ask);
    return r.ask.id;
}

test "web.fetch: refusals say why" {
    var f: Fx = undefined;
    f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    var g: Gateway = .{
        .io = t.io,
        .server = undefined,
        .script = &.{ "gone", "a\x00b" },
        .statuses = &.{ 404, 200 },
    };
    try g.start();
    defer g.deinit();
    defer g.seen.deinit(t.allocator);
    var h = f.door(.{});
    defer h.deinit();
    const args = try fetchArgs(a, g.url(), null);
    const not_found = try settled(&h, try h.answer(a, try askOf(&h, a, args), true));
    try t.expect(not_found.state == .failed);
    try t.expect(std.mem.indexOf(u8, not_found.out, "HTTP 404") != null);
    const binary = try settled(&h, try h.answer(a, try askOf(&h, a, args), true));
    try t.expect(std.mem.indexOf(u8, binary.out, "not a text page") != null);
    // A url the rules refuse asks nothing and fetches nothing.
    const plain = try h.call(a, "web.fetch", "{\"url\":\"http://example.org/\",\"offset\":null}");
    try t.expect(plain == .ask);
    const refused = try h.answer(a, plain.ask.id, true);
    try t.expect(std.mem.indexOf(u8, refused.err, "only https") != null);
    try t.expectEqual(@as(usize, 2), std.mem.count(u8, g.seen.items, "/p "));
}

test "web.fetch: asks, a host rule allows, a private project and a deny rule refuse" {
    var f: Fx = undefined;
    f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    var g: Gateway = .{ .io = t.io, .server = undefined, .script = &.{"ok"} };
    try g.start();
    defer g.deinit();
    defer g.seen.deinit(t.allocator);
    const args = try fetchArgs(a, g.url(), null);
    var ask = call.Harness.init(t.allocator, .{ .root = f.root, .ctx = &f.ctx }, .{});
    defer ask.deinit();
    try t.expect((try ask.call(a, "web.fetch", args)) == .ask);
    try t.expectEqual(@as(usize, 0), g.n);
    var allow = f.door(.{ .user = "allow web.fetch:127.0.0.1\n" });
    defer allow.deinit();
    const ran = try allow.call(a, "web.fetch", args);
    try t.expect((try settled(&allow, ran)).state == .done);
    try t.expectEqual(@as(usize, 1), g.n);
    var deny = f.door(.{ .user = "allow web.fetch\ndeny web.fetch:127.0.0.1\n" });
    defer deny.deinit();
    try t.expect(std.mem.indexOf(u8, (try deny.call(a, "web.fetch", args)).err, "denied") != null);
    var priv = f.door(.{ .private = true });
    defer priv.deinit();
    try t.expect(std.mem.indexOf(u8, (try priv.call(a, "web.fetch", args)).err, "denied") != null);
    try t.expectEqual(@as(usize, 1), g.n);
}

const Outdated = struct {
    fn port(o: *Outdated) ports.Store {
        return .{ .ctx = o, .run = run, .outdated = outdated };
    }

    fn run(_: *anyopaque, _: std.mem.Allocator, _: ports.Store.Verb, _: []const u8, _: []const u8, _: []const u8) std.mem.Allocator.Error!platform.Res([]const u8) {
        return .{ .err = "unused" };
    }

    fn outdated(_: *anyopaque, _: std.mem.Allocator) std.mem.Allocator.Error!platform.Res([]const u8) {
        return .{ .ok = "{\"outdated\":[{\"kind\":\"theme\",\"name\":\"dusk\",\"version\":\"1.0.0\",\"latest\":\"1.1.0\"}]}" };
    }
};

test "store.outdated: the store door's local comparison; no door says so" {
    var f: Fx = undefined;
    f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    var o: Outdated = .{};
    var h = f.door(.{});
    defer h.deinit();
    h.ports.store = o.port();
    const r = try h.call(a, "store.outdated", "{}");
    // A local comparison reaches nothing: no ask.
    try t.expect(std.mem.indexOf(u8, r.done, "\"latest\":\"1.1.0\"") != null);
    h.ports.store = null;
    const none = try h.call(a, "store.outdated", "{}");
    try t.expect(std.mem.indexOf(u8, none.err, "not reachable") != null);
}
