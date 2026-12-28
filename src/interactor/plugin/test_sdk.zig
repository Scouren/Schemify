//! The guest libraries for other languages (deps/plugin-sdk/sdk/): each library's conformance guest
//! (sdk/CONFORMANCE.md) runs in the real host, and every event it parses, value it unescapes
//! and record it writes must come out as CONFORMANCE.md says. Every library is a binding of
//! the Zig core's C ABI (sdk/zig/capi.zig). Each case also compares its transcript (with the
//! fuel it burned) with its golden.
const std = @import("std");
const testing = std.testing;
const abi = @import("../../abi/abi.zig");
const plugin = @import("plugin.zig");
const world = @import("world.zig");
const World = world.World;

const SDK = "deps/plugin-sdk/sdk/";

const libs = [_][]const u8{ "assemblyscript", "c", "go", "odin", "rust", "zig" };

test "every sdk directory has a conformance guest" {
    const gpa = testing.allocator;
    for (libs) |lib| {
        const wasm = try conformance(gpa, lib);
        gpa.free(wasm);
    }
    try testing.expect(libs.len >= 6);
}

fn conformance(gpa: std.mem.Allocator, lib: []const u8) ![]u8 {
    const rel = try std.fmt.allocPrint(gpa, SDK ++ "{s}/conformance/conformance.wasm", .{lib});
    defer gpa.free(rel);
    return world.fixture(gpa, rel);
}

const Guest = struct { w: World, id: u32 };

fn sdkWorld(gpa: std.mem.Allocator, lib: []const u8) !Guest {
    return sdkWorldFuel(gpa, lib, abi.fuel_default);
}

fn sdkWorldFuel(gpa: std.mem.Allocator, lib: []const u8, fuel: u64) !Guest {
    var snap = try abi.Snapshots.init(gpa);
    errdefer snap.deinit(gpa);
    try world.docRow(gpa, &snap);
    try snap.fillStrings(gpa, .nets, abi.col.nets.name, &.{ "a", "b c", "d", "é" });
    try snap.fill(gpa, .nets, abi.col.nets.width, u16, &.{ 1, 1, 1, 1 });
    try snap.fill(gpa, .nets, abi.col.nets.global, u8, &.{ 0, 0, 0, 0 });
    try snap.fill(gpa, .nets, abi.col.nets.pin_count, u32, &.{ 5, 4, 1, 1 });
    var w: World = .initWith(gpa, snap);
    errdefer w.deinit();
    const wasm = try conformance(gpa, lib);
    defer gpa.free(wasm);
    const id = (try w.tryLoad(lib, wasm, &.{}, fuel)).?;
    try w.frame();
    return .{ .w = w, .id = id };
}

fn transcript(w: *World, comptime case: []const u8, lib: []const u8) !void {
    var buf: [128]u8 = undefined;
    try w.expectTranscript(try std.fmt.bufPrint(&buf, "sdk__" ++ case ++ "__{s}", .{lib}));
}

fn expectInfo(w: *World, want: []const []const u8) !void {
    try testing.expectEqual(want.len, w.queues.logs.items.len);
    for (want, w.queues.logs.items) |text, l| {
        try testing.expectEqual(abi.Level.info, l.level);
        try testing.expectEqualStrings(text, l.text);
    }
}

fn cmd(name: []const u8, args: []const u8) abi.Event {
    return .{ .command = .{ .name = name, .args = args } };
}

test "events parse like the rust sdk" {
    const gpa = testing.allocator;
    for (libs) |lib| {
        var s = try sdkWorld(gpa, lib);
        defer s.w.deinit();
        const c = s.w.plugins.composed();
        for ([_][]const u8{ "command conf.echo", "command conf.out", "command conf.read" }) |key| {
            try testing.expect(c.find(.commands, key) != null);
        }
        try testing.expectEqual(@as(usize, 2), c.of(.functions).len);
        const events = [_]abi.Event{
            .{ .doc_opened = .{ .doc = 3 } },
            .{ .doc_closed = .{ .doc = 3 } },
            .{ .doc_changed = .{ .doc = 1, .epoch = 9 } },
            .{ .saved = .{ .doc = 2 } },
            .selection_changed,
            .{ .netlist_request = .{ .dialect = "spice", .bench = "lib:tb" } },
            .{ .run_job = .{ .job = 5, .lang = "python" } },
            .{ .run_done = .{ .job = 5 } },
            .{ .timer = .{ .id = 42 } },
            .{ .io_done = .{ .handle = 7, .status = -2, .bytes = "contents ü" } },
            .{ .rejected = .{ .code = .parse, .record = "bogus record" } },
            cmd("conf.echo", "a \"b c\" \"q\\\"\\\\\\n\\t\" \"\\u{e9}\" "),
            cmd("x.y", ""),
            .{ .pointer = .{ .phase = "down", .button = "left", .x = -20, .y = 30, .mods = 5 } },
            .state_changed,
            .unload,
        };
        for (&events) |*e| try s.w.events.push(gpa, s.id, e);
        try s.w.frame();
        try expectInfo(&s.w, &.{
            "load",                         "doc_opened 3",               "doc_closed 3",
            "doc_changed 1 9",              "saved 2",                    "selection_changed",
            "netlist_request spice lib:tb", "run_job 5 python",           "run_done 5",
            "timer 42",
            "io_done 7 -2 contents ü",
            "rejected 7 bogus record",
            "command conf.echo [a] [b c] [q\"\\\n\t] [é]",
            "command x.y",                  "pointer down left -20 30 5", "state_changed",
            "unload",
        });
        try testing.expectEqual(@as(usize, 0), s.w.plugins.health().len());
        try transcript(&s.w, "events_parse_like_the_rust_sdk", lib);
    }
}

test "records are written like the rust sdk" {
    const gpa = testing.allocator;
    for (libs) |lib| {
        var s = try sdkWorld(gpa, lib);
        defer s.w.deinit();
        s.w.clearQueues();
        try s.w.send(s.id, cmd("conf.out", ""));
        const marks = s.w.plugins.composed().of(.annotations);
        try testing.expectEqual(@as(usize, 1), marks.len);
        try testing.expectEqualStrings("erc pass", marks[0].scope);
        try testing.expectEqualStrings("mark R1 warn \"hi\"", marks[0].text);
        const edits = s.w.queues.edits.items;
        try testing.expectEqual(@as(usize, 2), edits.len);
        try testing.expectEqual(abi.EditMode.stage, edits[0].mode);
        try testing.expectEqualStrings("size it", edits[0].label);
        try testing.expectEqualStrings("set_attr M1 w 2u", edits[0].ops);
        try testing.expectEqual(abi.EditMode.commit, edits[1].mode);
        try testing.expectEqualStrings("set_attr R1 at 10 20\nset_attr R2 at 0 0", edits[1].ops);
        const run = s.w.queues.runs.items;
        try testing.expectEqual(@as(usize, 1), run.len);
        try testing.expectEqualStrings("lib:tb", run[0].bench);
        try testing.expectEqualStrings("tt", run[0].corner);
        try testing.expectEqualStrings("two words", run[0].vary[1].value);
        try testing.expectEqual(@as(u32, 250), s.w.queues.timers.items[0].ms);
        const logs = s.w.queues.logs.items;
        try testing.expectEqual(abi.Level.warn, logs[0].level);
        try testing.expectEqualStrings("q\"\\\tx\ny\x01", logs[0].text);
        try testing.expectEqualStrings("done", logs[1].text);
        try testing.expectEqual(@as(usize, 0), s.w.plugins.health().len());
        try transcript(&s.w, "records_are_written_like_the_rust_sdk", lib);
    }
}

test "tables read like the rust sdk" {
    const gpa = testing.allocator;
    for (libs) |lib| {
        var s = try sdkWorld(gpa, lib);
        defer s.w.deinit();
        s.w.clearQueues();
        try s.w.send(s.id, cmd("conf.read", ""));
        try expectInfo(&s.w, &.{ "nets 4: a=5 b c=4 d=1 é=1", "errors 4 5 6" });
        try transcript(&s.w, "tables_read_like_the_rust_sdk", lib);
    }
}

test "functions answer like the rust sdk" {
    const gpa = testing.allocator;
    for (libs) |lib| {
        var s = try sdkWorld(gpa, lib);
        defer s.w.deinit();
        try testing.expectEqualStrings("7", (try s.w.call(s.id, 0, "3 4")).ok);
        try testing.expectEqualStrings("-6", (try s.w.call(s.id, 0, "-10 4")).ok);
        try testing.expectEqualStrings("\"hi x y\"", (try s.w.call(s.id, 1, "\"x y\"")).ok);
        try testing.expectEqualStrings("\"hi z\"", (try s.w.call(s.id, 1, "z")).ok);
        try testing.expectEqual(abi.Code.parse, (try s.w.call(s.id, 0, "a b")).err);
        try testing.expectEqual(abi.Code.parse, (try s.w.call(s.id, 0, "1")).err);
        try testing.expectEqual(abi.Code.range, (try s.w.call(s.id, 2, "")).err);
        try transcript(&s.w, "functions_answer_like_the_rust_sdk", lib);
    }
}

test "the Rust binding takes an event over the core's 1 MiB" {
    const gpa = testing.allocator;
    var s = try sdkWorldFuel(gpa, "rust", 10 * abi.fuel_default);
    defer s.w.deinit();
    const big = try gpa.alloc(u8, 5 << 18);
    defer gpa.free(big);
    @memset(big, 'x');
    try s.w.events.push(gpa, s.id, &.{ .io_done = .{ .handle = 7, .status = 0, .bytes = big } });
    try s.w.events.push(gpa, s.id, &.{ .saved = .{ .doc = 2 } }); // and small ones still arrive
    try s.w.frame();
    try testing.expectEqual(@as(usize, 0), s.w.plugins.health().len());
    const logs = s.w.queues.logs.items;
    // The echo of the payload is over the output buffer: one error log instead, as documented.
    try testing.expectEqualStrings("output over the plugin's buffer, dropped", logs[logs.len - 2].text);
    try testing.expectEqualStrings("saved 2", logs[logs.len - 1].text);
}
