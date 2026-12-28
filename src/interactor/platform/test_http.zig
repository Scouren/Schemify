//! The config golden (`http_config.expected`), a `file://` fetch (curl's `(37)` for a missing file)
//! and a streamed POST read back from a `file://` URL (lines kept and trimmed, status 0: no HTTP
//! answer).

const std = @import("std");
const testing = std.testing;
const platform = @import("platform.zig");
const http = platform.http;
const t = @import("test_platform.zig");

const io = testing.io;
const gpa = testing.allocator;

test "the config quotes the body and keeps the token off the command line" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const c = try http.config(
        a,
        "http://127.0.0.1:1/v1/turn",
        "ab12",
        "{\"user\":\"a \\\"b\\\" c\\\\d\"}",
    );
    try testing.expect(
        std.mem.indexOf(
            u8,
            c,
            "data-binary = \"{\\\"user\\\":\\\"a \\\\\\\"b\\\\\\\" c\\\\\\\\d\\\"}\"",
        ) != null,
    );
    try testing.expect(std.mem.indexOf(u8, c, "header = \"Authorization: Bearer ab12\"") != null);
    try testing.expect(
        std.mem.indexOf(u8, c, "write-out = \"\\n@@schemify-status %{http_code}\\n\"") != null,
    );
    try testing.expectEqual(11, std.mem.count(u8, c, "\n"));
    const none = try http.config(a, "http://h/x", null, "{}");
    try testing.expect(std.mem.indexOf(u8, none, "Authorization") == null);
    var q: std.ArrayList(u8) = .empty;
    try http.quote(a, &q, "a\nb\tc");
    try testing.expectEqualStrings("\"a\\nb\\tc\"", q.items);
}

test "golden: configs equal the golden" {
    const want = try std.Io.Dir.cwd().readFileAlloc(
        io,
        "tests/fixtures/cli/http_config.expected",
        gpa,
        .limited(1 << 16),
    );
    defer gpa.free(want);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_]struct { []const u8, ?[]const u8, []const u8 }{
        .{ "http://127.0.0.1:1/v1/turn", "ab12", "{\"user\":\"a \\\"b\\\" c\\\\d\"}" },
        .{ "http://h/x", null, "{}" },
        .{ "https://x/y?q=\"1\"", "t\nx", "a\r\nb\tc \u{e9} \u{1f600} \x01" },
        .{ "u", "", "" },
    };
    var lines = std.mem.tokenizeScalar(u8, want, '\n');
    for (cases) |c| {
        const text = try http.config(a, c[0], c[1], c[2]);
        var e: std.ArrayList(u8) = .empty;
        for (text) |ch| switch (ch) {
            '\\' => try e.appendSlice(a, "\\\\"),
            '\n' => try e.appendSlice(a, "\\n"),
            '\r' => try e.appendSlice(a, "\\r"),
            '\t' => try e.appendSlice(a, "\\t"),
            0x20...0x5b, 0x5d...0x7e => try e.append(a, ch),
            else => try e.print(a, "\\x{x:0>2}", .{ch}),
        };
        try testing.expectEqualStrings(lines.next().?, e.items);
    }
}

test "a post to nothing is an error, not a hang" {
    var map = std.process.Environ.Map.init(gpa);
    defer map.deinit();
    const ctx = t.context(&map);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const r = try http.post(&ctx, arena.allocator(), "http://127.0.0.1:9/x", null, "{}", 20);
    try testing.expect(r == .err);
}

test "get: a file:// body, and curl (37) for a missing file" {
    var tmp = t.Tmp.init();
    defer tmp.t.cleanup();
    var map = std.process.Environ.Map.init(gpa);
    defer map.deinit();
    const ctx = t.context(&map);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    try tmp.t.dir.writeFile(io, .{ .sub_path = "body", .data = "hello\n" });
    const abs = try std.Io.Dir.cwd().realPathFileAlloc(io, try tmp.root(a), a);
    const url = try std.fmt.allocPrint(a, "file://{s}/body", .{abs});
    try testing.expectEqualStrings("hello\n", (try http.get(&ctx, a, url, null)).ok);
    const dest = try tmp.join(a, "copy");
    try testing.expectEqualStrings("", (try http.get(&ctx, a, url, dest)).ok);
    try testing.expectEqualStrings("hello\n", (try platform.fs.read(io, a, dest)).ok);
    const missing = try std.fmt.allocPrint(a, "file://{s}/nope", .{abs});
    const e = (try http.get(&ctx, a, missing, null)).err;
    try testing.expect(std.mem.startsWith(u8, e, "curl: curl: (37)"));
}

test "a streamed post yields trimmed lines, then the end once" {
    var tmp = t.Tmp.init();
    defer tmp.t.cleanup();
    var map = std.process.Environ.Map.init(gpa);
    defer map.deinit();
    const ctx = t.context(&map);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    try tmp.t.dir.writeFile(io, .{ .sub_path = "answer", .data = "one  \n\n two\u{a0}\r\n\xff\n" });
    const abs = try std.Io.Dir.cwd().realPathFileAlloc(io, try tmp.root(a), a);
    const url = try std.fmt.allocPrint(a, "file://{s}/answer", .{abs});
    var s = (try http.Stream.post(&ctx, url, "tok", "{}")).ok;
    defer s.deinit();
    var got: std.ArrayList(u8) = .empty;
    var ends: u32 = 0;
    var tries: u32 = 0;
    while (ends == 0 and tries < 1000) : (tries += 1) {
        for (try s.poll(a)) |g| switch (g) {
            .line => |l| try got.print(a, "{s}|", .{l}),
            .end => |e| {
                ends += 1;
                try testing.expectEqual(0, e.status);
            },
        };
        io.sleep(.fromMilliseconds(5), .awake) catch {};
    }
    try testing.expectEqual(1, ends);
    try testing.expectEqualStrings("one| two|\u{fffd}|", got.items);
    try testing.expectEqual(0, (try s.poll(a)).len);
}

/// A loopback server that accepts connections (the kernel's backlog) and never answers.
fn silentServer(a: std.mem.Allocator) !struct { server: std.Io.net.Server, url: []const u8 } {
    const addr: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    const server = try addr.listen(io, .{});
    const url = try std.fmt.allocPrint(a, "http://127.0.0.1:{d}/x", .{server.socket.address.getPort()});
    return .{ .server = server, .url = url };
}

test "fetch: a server that never answers ends at curl's limit, and at the process's if curl hangs" {
    var map = std.process.Environ.Map.init(gpa);
    defer map.deinit();
    const ctx = t.context(&map);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var s = try silentServer(a);
    defer s.server.deinit(io);
    const clock = std.Io.Timestamp.now(io, .awake);
    // curl gives up first: its own timeout error.
    const curl_cut = try http.fetchWithin(&ctx, a, s.url, .{ .curl_s = 1, .run_s = 20 });
    try testing.expect(std.mem.indexOf(u8, curl_cut.err, "timed out") != null);
    // curl would wait 30 s: the process wait ends it and kills it.
    const run_cut = try http.fetchWithin(&ctx, a, s.url, .{ .curl_s = 30, .run_s = 1 });
    try testing.expectEqualStrings("no answer in time", run_cut.err);
    const took = clock.durationTo(std.Io.Timestamp.now(io, .awake)).toSeconds();
    try testing.expect(took < 10);
}

/// Answers one connection with a redirect to `to`.
fn redirectOnce(server: *std.Io.net.Server, to: []const u8) void {
    const conn = server.accept(io) catch return;
    defer conn.close(io);
    var rbuf: [4096]u8 = undefined;
    var r = conn.reader(io, &rbuf);
    // Bounded by the request: its head ends with a blank line.
    while (true) {
        const line = r.interface.takeDelimiterInclusive('\n') catch return;
        if (line.len <= 2) break;
    }
    var wbuf: [512]u8 = undefined;
    var w = conn.writer(io, &wbuf);
    w.interface.print("HTTP/1.1 302 Found\r\nLocation: {s}\r\nContent-Length: 0\r\n" ++
        "Connection: close\r\n\r\n", .{to}) catch return;
    w.interface.flush() catch return;
}

const Alloc = std.mem.Allocator;

fn refuseHop(a: Alloc, from: []const u8, to: []const u8) Alloc.Error!?[]const u8 {
    return try std.fmt.allocPrint(a, "{s} -> {s}", .{ from, to });
}

test "fetch: a redirect is judged before anything follows it, and never leaves https" {
    var map = std.process.Environ.Map.init(gpa);
    defer map.deinit();
    const ctx = t.context(&map);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][2][]const u8{
        .{ "http://127.0.0.1:9/x", "the server redirects to a url that is not https" },
        .{ "https://127.0.0.2/x", "-> https://127.0.0.2/x" },
    }) |c| {
        var s = try silentServer(a);
        defer s.server.deinit(io);
        var task = try io.concurrent(redirectOnce, .{ &s.server, c[0] });
        defer task.cancel(io);
        const r = try http.fetch(&ctx, a, s.url, refuseHop);
        try testing.expect(std.mem.endsWith(u8, r.err, c[1]));
    }
}
