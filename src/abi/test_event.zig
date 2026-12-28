//! Tests of `event.zig`: its proptests as seeded loops, and the `event_parse.txt` golden.

const std = @import("std");
const testing = std.testing;
const assert = std.debug.assert;
const Event = @import("event.zig").Event;
const text = @import("text.zig");
const golden = @import("golden.zig");

fn roundTrip(e: Event) !void {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(testing.allocator);
    try e.encode(&buf, testing.allocator);
    try testing.expectEqualDeep(e, try Event.parse(buf.items));
}

fn wire(e: Event, want: []const u8) !void {
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(testing.allocator);
    try e.encode(&buf, testing.allocator);
    try testing.expectEqualSlices(u8, want, buf.items);
}

test "every kind round trips" {
    const events = [_]Event{
        .load,
        .unload,
        .selection_changed,
        .{ .command = .{ .name = "count_nets.run", .args = "" } },
        .{ .command = .{ .name = "x", .args = "1 \"two words\" lib:cell" } },
        .{ .doc_opened = .{ .doc = 3 } },
        .{ .doc_closed = .{ .doc = std.math.maxInt(u32) } },
        .{ .doc_changed = .{ .doc = 1, .epoch = 9 } },
        .{ .netlist_request = .{ .dialect = "spectre", .bench = "lib:tb" } },
        .{ .run_job = .{ .job = 4, .lang = "python" } },
        .{ .run_done = .{ .job = 0 } },
        .{ .io_done = .{ .handle = 7, .status = -3, .bytes = "\x00\xff raw\n" } },
        .{ .timer = .{ .id = 2 } },
        .{ .saved = .{ .doc = 5 } },
        .state_changed,
        .{ .pointer = .{ .phase = "down", .button = "left", .x = -2500, .y = 10_000, .mods = 3 } },
        .{ .rejected = .{ .code = .gone, .record = "edit 9 commit x" } },
    };
    for (events) |e| try roundTrip(e);
}

test "malformed events are parse errors" {
    try wire(.{ .timer = .{ .id = 1 } }, "event timer 1\n");
    const bad = [_][]const u8{
        "event",                          "event nope",               "evnt load",
        "event load 1",                   "event timer",              "event timer x",
        "event timer -1",                 "event state_changed 1",    "event pointer down left 1 2",
        "event pointer down left 1 2 -1", "event load\x00payload",    "event io_done 1 0",
        "event rejected E_NOPE\x00",      "event command \"esc\\n\"", "event load\nevent load",
        "\xffevent load",
    };
    for (bad) |b| try testing.expectError(error.Parse, Event.parse(b));
    var sink: std.ArrayList(u8) = .empty;
    defer sink.deinit(testing.allocator);
    const gpa = testing.allocator;
    const e1: Event = .{ .command = .{ .name = "a b", .args = "" } };
    try testing.expectError(error.Parse, e1.encode(&sink, gpa));
    const e2: Event = .{ .command = .{ .name = "a", .args = "\"open" } };
    try testing.expectError(error.Parse, e2.encode(&sink, gpa));
    const e3: Event = .{ .command = .{ .name = "a", .args = "x\ny" } };
    try testing.expectError(error.Parse, e3.encode(&sink, gpa));
    try testing.expectEqual(0, sink.items.len);
    const ok: Event = .{ .timer = .{ .id = 1 } };
    try ok.encode(&sink, gpa);
    const e4: Event = .{ .netlist_request = .{ .dialect = "spectre", .bench = "has space" } };
    try testing.expectError(error.Parse, e4.encode(&sink, gpa));
    try testing.expectEqualStrings("event timer 1\n", sink.items);
}

test "wire form is the spec bytes" {
    try wire(.load, "event load\n");
    try wire(.state_changed, "event state_changed\n");
    try wire(
        .{ .pointer = .{ .phase = "move", .button = "none", .x = -1, .y = 2, .mods = 0 } },
        "event pointer move none -1 2 0\n",
    );
    try wire(.{ .doc_changed = .{ .doc = 1, .epoch = 9 } }, "event doc_changed 1 9\n");
    try wire(
        .{ .command = .{ .name = "x.run", .args = "  1 \"a b\"  " } },
        "event command x.run 1 \"a b\"\n",
    );
    try wire(
        .{ .io_done = .{ .handle = 2, .status = -7, .bytes = "ab" } },
        "event io_done 2 -7\n\x00ab",
    );
    try wire(.{ .rejected = .{ .code = .gone, .record = "" } }, "event rejected E_GONE\n\x00");
}

const Rng = struct {
    s: u64,
    fn next(r: *Rng) u64 {
        r.s ^= r.s << 13;
        r.s ^= r.s >> 7;
        r.s ^= r.s << 17;
        return r.s;
    }
};

test "io_done round trips and parse never panics (seeded)" {
    var r: Rng = .{ .s = 0x1234_5678_9abc_def1 };
    var bytes: [128]u8 = undefined;
    for (0..10_000) |_| {
        const n = r.next() % 64;
        for (bytes[0..n]) |*b| b.* = @truncate(r.next());
        try roundTrip(.{ .io_done = .{
            .handle = @truncate(r.next()),
            .status = @bitCast(@as(u32, @truncate(r.next()))),
            .bytes = bytes[0..n],
        } });
        const m = r.next() % 128;
        const alphabet = "event \n";
        for (bytes[0..m]) |*b| {
            b.* = if (r.next() % 2 == 0) @truncate(r.next()) else alphabet[r.next() % 7];
        }
        _ = Event.parse(bytes[0..m]) catch {};
    }
}

test "command args survive (seeded)" {
    var r: Rng = .{ .s = 0x0bad_5eed_0bad_5eed };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    for (0..10_000) |_| {
        _ = arena.reset(.retain_capacity);
        const a = arena.allocator();
        var args: std.ArrayList(u8) = .empty;
        var want: std.ArrayList([]const u8) = .empty;
        for (0..r.next() % 4) |_| {
            var v: std.ArrayList(u8) = .empty;
            for (0..r.next() % 9) |_| try v.append(a, @intCast(0x20 + r.next() % 0x5f));
            try want.append(a, v.items);
            try args.append(a, ' ');
            try text.pushValue(&args, a, v.items);
        }
        var buf: std.ArrayList(u8) = .empty;
        const e: Event = .{ .command = .{ .name = "c", .args = args.items } };
        try e.encode(&buf, a);
        var it = text.values((try Event.parse(buf.items)).command.args);
        for (want.items) |w| try testing.expectEqualStrings(w, (try it.next(a)).?.bytes);
        assert(try it.next(a) == null);
    }
}

test "golden: event_parse" {
    const cases = golden.load(testing.allocator, "event_parse.txt") orelse return error.NoGolden;
    defer golden.free(testing.allocator, cases);
    for (cases.rows) |row| {
        const got = Event.parse(row.input);
        const ok = std.mem.startsWith(u8, row.output, "Ok(");
        try testing.expectEqual(ok, if (got) |_| true else |_| false);
        if (got) |e| {
            var buf: [64]u8 = undefined;
            const name = camel(&buf, @tagName(e));
            try testing.expect(std.mem.startsWith(u8, row.output[3..], name));
        } else |_| {}
    }
}

/// `doc_changed` -> `DocChanged` (the Rust variant name).
fn camel(buf: []u8, snake: []const u8) []const u8 {
    var n: usize = 0;
    var up = true;
    for (snake) |b| {
        if (b == '_') {
            up = true;
            continue;
        }
        buf[n] = if (up) std.ascii.toUpper(b) else b;
        n += 1;
        up = false;
    }
    assert(n <= snake.len);
    return buf[0..n];
}

test "the SDK core ignores an event kind it does not know and refuses a malformed one" {
    const E = @import("schemify_sdk").Event;
    try testing.expectError(error.Unknown, E.parse("event from_the_future 1 2\n"));
    try testing.expectError(error.Parse, E.parse("event saved\n"));
    try testing.expectError(error.Parse, E.parse("not an event\n"));
    try testing.expectEqual(2, (try E.parse("event saved 2\n")).saved);
}
