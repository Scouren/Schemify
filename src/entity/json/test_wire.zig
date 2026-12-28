//! The goldens: every `json.cases` line through `decode` (`wire.expected`), and `result`,
//! `notification`, `failure` over every decoded value (`envelopes.expected`).

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;
const json = @import("json.zig");
const wire = json.wire;
const u = @import("test_util.zig");

const gpa = testing.allocator;

/// Decodes `line`; on a refusal checks the reply and returns its code and id text.
fn refused(line: []const u8, id_text: *std.ArrayList(u8)) !i32 {
    assert(line.len < 1 << 26);
    assert(id_text.items.len <= id_text.capacity);
    var t: json.Tree = .empty;
    defer t.deinit(gpa);
    var reply: std.ArrayList(u8) = .empty;
    defer reply.deinit(gpa);
    try testing.expectEqual(null, try wire.decode(&t, gpa, line, &reply));
    try testing.expect(std.mem.endsWith(u8, reply.items, "}\n"));
    var back: json.Tree = .empty;
    defer back.deinit(gpa);
    const v = (try json.parse(&back, gpa, reply.items[0 .. reply.items.len - 1])).ok;
    const code = back.asNum(back.get(back.get(v, "error").?, "code").?).?;
    id_text.clearRetainingCapacity();
    try json.write(&back, back.get(v, "id").?, gpa, id_text);
    return @intFromFloat(code);
}

test "decode requests and invalid ones" {
    var t: json.Tree = .empty;
    defer t.deinit(gpa);
    var reply: std.ArrayList(u8) = .empty;
    defer reply.deinit(gpa);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    const line = "{\"jsonrpc\":\"2.0\",\"id\":\"x\",\"method\":\"fmt\",\"params\":[\"a\"]}";
    const req = (try wire.decode(&t, gpa, line, &reply)).?;
    try testing.expectEqualStrings("x", t.asStr(req.id.?).?);
    try testing.expectEqualStrings("fmt", req.method);
    try json.write(&t, req.params, gpa, &out);
    try testing.expectEqualStrings("[\"a\"]", out.items);
    const undo = "{\"jsonrpc\":\"2.0\",\"method\":\"edit.undo\"}";
    const note = (try wire.decode(&t, gpa, undo, &reply)).?;
    try testing.expectEqual(null, note.id);
    try testing.expectEqual(0, t.items(note.params).len);
    try testing.expectEqual(json.Tag.arr, t.tagOf(note.params));
    try testing.expectEqual(0, reply.items.len);
    const cases = [_]struct { []const u8, i32, []const u8 }{
        .{ "\xff", wire.PARSE_ERROR, "null" },
        .{ "{", wire.PARSE_ERROR, "null" },
        .{ "[]", wire.INVALID_REQUEST, "null" },
        .{ "{\"id\":3,\"method\":\"x\"}", wire.INVALID_REQUEST, "3" },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":[1],\"method\":\"x\"}", wire.INVALID_REQUEST, "null" },
        .{ "{\"jsonrpc\":\"2.0\",\"id\":4,\"method\":7}", wire.INVALID_REQUEST, "4" },
        .{
            "{\"jsonrpc\":\"2.0\",\"id\":5,\"method\":\"x\",\"params\":1}",
            wire.INVALID_REQUEST,
            "5",
        },
    };
    for (cases) |c| {
        try testing.expectEqual(c[1], try refused(c[0], &out));
        try testing.expectEqualStrings(c[2], out.items);
    }
}

test "malformed lines are declared errors" {
    var r: u.Rng = .{ .s = 77 };
    var t: json.Tree = .empty;
    defer t.deinit(gpa);
    var reply: std.ArrayList(u8) = .empty;
    defer reply.deinit(gpa);
    var id: std.ArrayList(u8) = .empty;
    defer id.deinit(gpa);
    var buf: [96]u8 = undefined;
    for (0..3000) |_| {
        const n = r.below(97);
        for (buf[0..n]) |*c| c.* = @intCast(r.below(256));
        t.reset();
        reply.clearRetainingCapacity();
        if (try wire.decode(&t, gpa, buf[0..n], &reply) == null) {
            const code = try refused(buf[0..n], &id);
            try testing.expect(code == wire.PARSE_ERROR or code == wire.INVALID_REQUEST);
        }
    }
}

test "frames encode the response object" {
    var r: u.Rng = .{ .s = 99 };
    var t: json.Tree = .empty;
    defer t.deinit(gpa);
    var a: std.ArrayList(u8) = .empty;
    defer a.deinit(gpa);
    var b: std.ArrayList(u8) = .empty;
    defer b.deinit(gpa);
    for (0..1000) |_| {
        t.reset();
        const id = try u.value(&t, &r, 3);
        const v = try u.value(&t, &r, 3);
        const ver = try t.str(gpa, "2.0");
        const o = try t.obj(gpa, &.{
            .{ .key = "jsonrpc", .value = ver },
            .{ .key = "id", .value = id },
            .{ .key = "result", .value = v },
        });
        a.clearRetainingCapacity();
        b.clearRetainingCapacity();
        try wire.result(&t, id, v, gpa, &a);
        try json.write(&t, o, gpa, &b);
        try b.append(gpa, '\n');
        try testing.expectEqualStrings(b.items, a.items);
    }
}

fn frames(input: []const u8, got: *std.ArrayList(u8)) !void {
    assert(input.len < 1 << 26);
    assert(got.items.len <= got.capacity);
    var r: std.Io.Reader = .fixed(input);
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    got.clearRetainingCapacity();
    // Bounded by the input: each frame consumes a line.
    while (true) {
        const f = try wire.readFrame(&r, gpa, &buf);
        if (f == .end) break;
        try got.print(gpa, "{t}:{s}|", .{ f, buf.items });
    }
}

test "frames are bounded lines" {
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(gpa);
    try frames("a\r\n\nlast", &got);
    try testing.expectEqualStrings("line:a|line:|line:last|", got.items);
    const long = try gpa.alloc(u8, wire.LINE_MAX + 1 + 4);
    defer gpa.free(long);
    @memset(long[0 .. wire.LINE_MAX + 1], 'x');
    @memcpy(long[wire.LINE_MAX + 1 ..], "\n{}\n");
    var r: std.Io.Reader = .fixed(long);
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    try testing.expectEqual(wire.Frame.too_long, try wire.readFrame(&r, gpa, &buf));
    try testing.expectEqual(0, buf.items.len);
    try testing.expectEqual(wire.Frame.line, try wire.readFrame(&r, gpa, &buf));
    try testing.expectEqualStrings("{}", buf.items);
}

/// A reader that hands out `step` bytes per fill, so lines span many chunks.
fn chunked(input: []const u8, step: usize) !void {
    assert(step > 0);
    assert(step <= 7);
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    var storage: [7]u8 = undefined;
    var src: std.Io.Reader = .fixed(input);
    var lim = src.limited(.unlimited, storage[0..step]);
    try testing.expectEqual(wire.Frame.line, try wire.readFrame(&lim.interface, gpa, &buf));
    try testing.expectEqualStrings("abc", buf.items);
    try testing.expectEqual(wire.Frame.line, try wire.readFrame(&lim.interface, gpa, &buf));
    try testing.expectEqualStrings("rest", buf.items);
    try testing.expectEqual(wire.Frame.end, try wire.readFrame(&lim.interface, gpa, &buf));
}

test "line max is the last accepted length" {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(gpa);
    const at = try gpa.alloc(u8, wire.LINE_MAX + 1);
    defer gpa.free(at);
    @memset(at, 'x');
    at[wire.LINE_MAX] = '\n';
    var r: std.Io.Reader = .fixed(at);
    try testing.expectEqual(wire.Frame.line, try wire.readFrame(&r, gpa, &buf));
    try testing.expectEqual(wire.LINE_MAX, buf.items.len);
    @memset(at, 'x');
    r = .fixed(at);
    try testing.expectEqual(wire.Frame.too_long, try wire.readFrame(&r, gpa, &buf));
    try chunked("abc\r\nrest", 3);
}

test "golden: decode replies equal the golden" {
    const cases = try u.fixture("json.cases");
    defer gpa.free(cases);
    const want = try u.fixture("wire.expected");
    defer gpa.free(want);
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(gpa);
    var reply: std.ArrayList(u8) = .empty;
    defer reply.deinit(gpa);
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(gpa);
    var tmp: std.ArrayList(u8) = .empty;
    defer tmp.deinit(gpa);
    var t: json.Tree = .empty;
    defer t.deinit(gpa);
    var lines = std.mem.splitScalar(u8, cases[0 .. cases.len - 1], '\n');
    var wants = std.mem.tokenizeScalar(u8, want, '\n');
    while (lines.next()) |line| {
        try u.unesc(line, &src);
        t.reset();
        reply.clearRetainingCapacity();
        got.clearRetainingCapacity();
        if (try wire.decode(&t, gpa, src.items, &reply)) |req| {
            try got.appendSlice(gpa, "ok ");
            if (req.id) |id| try escWrite(&t, id, &tmp, &got) else try got.append(gpa, '-');
            try got.append(gpa, ' ');
            tmp.clearRetainingCapacity();
            try json.writeStr(req.method, gpa, &tmp);
            try u.esc(tmp.items, &got);
            try got.append(gpa, ' ');
            try escWrite(&t, req.params, &tmp, &got);
        } else {
            try got.appendSlice(gpa, "err ");
            try u.esc(reply.items, &got);
        }
        try testing.expectEqualStrings(wants.next().?, got.items);
    }
    try testing.expectEqual(null, wants.next());
}

fn escWrite(
    t: *const json.Tree,
    n: json.Node,
    tmp: *std.ArrayList(u8),
    got: *std.ArrayList(u8),
) !void {
    assert(n < t.len());
    assert(tmp.items.len <= tmp.capacity);
    tmp.clearRetainingCapacity();
    try json.write(t, n, gpa, tmp);
    try u.esc(tmp.items, got);
}

test "golden: envelopes equal the golden" {
    const cases = try u.fixture("json.cases");
    defer gpa.free(cases);
    const want = try u.fixture("envelopes.expected");
    defer gpa.free(want);
    var src: std.ArrayList(u8) = .empty;
    defer src.deinit(gpa);
    var line_out: std.ArrayList(u8) = .empty;
    defer line_out.deinit(gpa);
    var got: std.ArrayList(u8) = .empty;
    defer got.deinit(gpa);
    var t: json.Tree = .empty;
    defer t.deinit(gpa);
    var lines = std.mem.tokenizeScalar(u8, cases, '\n');
    var wants = std.mem.tokenizeScalar(u8, want, '\n');
    while (lines.next()) |line| {
        try u.unesc(line, &src);
        t.reset();
        const v = switch (try json.parse(&t, gpa, src.items)) {
            .ok => |n| n,
            .err => continue,
        };
        const seven = try t.num(gpa, 7);
        for ("RNE") |kind| {
            line_out.clearRetainingCapacity();
            switch (kind) {
                'R' => try wire.result(&t, seven, v, gpa, &line_out),
                'N' => try wire.notification(&t, "m.x", v, gpa, &line_out),
                else => try wire.failure(&t, v, -32602, "bad \"x\"\n\x01\u{e9}", gpa, &line_out),
            }
            got.clearRetainingCapacity();
            try got.print(gpa, "{c} ", .{kind});
            try u.esc(line_out.items, &got);
            try testing.expectEqualStrings(wants.next().?, got.items);
        }
    }
    try testing.expectEqual(null, wants.next());
}
