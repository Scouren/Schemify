//! End-to-end through wasmi with hand-written WAT modules: load-time failures, the table's
//! capacity, host work charged as fuel, quarantine. Each test also compares its transcript with the
//! golden.
const std = @import("std");
const testing = std.testing;
const abi = @import("../../abi/abi.zig");
const plugin = @import("plugin.zig");
const world = @import("world.zig");
const World = world.World;

fn wat(gpa: std.mem.Allocator, name: []const u8) ![]u8 {
    const rel = try std.fmt.allocPrint(gpa, "tests/fixtures/plugin/wat/{s}.wasm", .{name});
    defer gpa.free(rel);
    return world.fixture(gpa, rel);
}

fn guest(gpa: std.mem.Allocator, name: []const u8) ![]u8 {
    const rel = try std.fmt.allocPrint(gpa, "tests/fixtures/plugin/{s}.wasm", .{name});
    defer gpa.free(rel);
    return world.fixture(gpa, rel);
}

test "load failures are declared" {
    const gpa = testing.allocator;
    var w = try World.init(gpa);
    defer w.deinit();
    const Case = struct { wasm: []const u8, grants: []const []const u8, code: abi.Code };
    const names = [_][]const u8{
        "minimal_abi2", "abi_only",     "abi_i64", "env_import", "big_memory", "start_loop",
        "start_trap",   "minimal_abi1",
    };
    var bytes: [names.len][]u8 = undefined;
    for (&bytes, names) |*b, n| b.* = try wat(gpa, n);
    defer for (bytes) |b| gpa.free(b);
    const cases = [_]Case{
        .{ .wasm = "not wasm", .grants = &.{}, .code = .module },
        .{ .wasm = bytes[0], .grants = &.{}, .code = .version },
        .{ .wasm = bytes[1], .grants = &.{}, .code = .module },
        .{ .wasm = bytes[2], .grants = &.{}, .code = .module },
        .{ .wasm = bytes[3], .grants = &.{}, .code = .module },
        .{ .wasm = bytes[4], .grants = &.{}, .code = .module },
        .{ .wasm = bytes[5], .grants = &.{}, .code = .fuel },
        .{ .wasm = bytes[6], .grants = &.{}, .code = .trap },
        .{ .wasm = bytes[7], .grants = &.{"root"}, .code = .parse },
    };
    for (cases, 0..) |c, i| {
        try testing.expectEqual(@as(?u32, null), try w.tryLoad("x", c.wasm, c.grants, 1_000_000));
        try testing.expectEqual(c.code, w.plugins.health().get(i).code);
    }
    try testing.expectEqual(@as(usize, 0), w.plugins.ids().len);
    // Imports called from a start function are denied, never a host panic.
    const start = try wat(gpa, "start_imports");
    defer gpa.free(start);
    try testing.expect(try w.tryLoad("start", start, &.{"read_project"}, 1_000_000) != null);
    try w.expectTranscript("modules__load_failures_are_declared");
}

test "plugin table is bounded" {
    const gpa = testing.allocator;
    var w = try World.init(gpa);
    defer w.deinit();
    const tiny = try wat(gpa, "minimal_abi1");
    defer gpa.free(tiny);
    for (0..plugin.plugins_max) |_| _ = (try w.tryLoad("tiny", tiny, &.{}, 1_000)).?;
    try testing.expectEqual(@as(?u32, null), try w.tryLoad("one-too-many", tiny, &.{}, 1_000));
    try w.frame();
    try testing.expectEqual(plugin.plugins_max, w.plugins.ids().len);
    for (try w.faults()) |f| try testing.expectEqual(abi.Code.space, f.code);
    try w.expectTranscript("modules__plugin_table_is_bounded");
}

test "host work is charged as fuel" {
    // One 400 KB read costs 50k fuel: on a 20k budget the guest dies at its next fuel check.
    const gpa = testing.allocator;
    const reader = try wat(gpa, "host_work");
    defer gpa.free(reader);
    var all: std.ArrayList(u8) = .empty;
    defer all.deinit(gpa);
    const ones = try gpa.alloc(u32, 100_000);
    defer gpa.free(ones);
    @memset(ones, 1);
    const cases = [_]struct { fuel: u64, fuel_faults: usize, logs: usize }{
        .{ .fuel = 20_000, .fuel_faults = 1, .logs = 0 },
        .{ .fuel = 1_000_000, .fuel_faults = 0, .logs = 1 },
    };
    for (cases) |c| {
        var w: World = .initWith(gpa, try world.netSnapshots(gpa, ones));
        defer w.deinit();
        _ = try w.load("reader", reader, &.{}, c.fuel);
        const fs = try w.faults();
        try testing.expectEqual(c.fuel_faults, fs.len);
        for (fs) |f| try testing.expectEqual(abi.Code.fuel, f.code);
        try testing.expectEqual(c.logs, w.queues.logs.items.len);
        try all.appendSlice(gpa, w.out.items);
    }
    var check = try World.init(gpa);
    defer check.deinit();
    try check.out.appendSlice(gpa, all.items);
    try check.expectTranscript("modules__host_work_is_charged_as_fuel");
}

test "a plugin that keeps aborting is quarantined" {
    const gpa = testing.allocator;
    var w = try World.init(gpa);
    defer w.deinit();
    const bad_wasm = try guest(gpa, "bad_actor");
    defer gpa.free(bad_wasm);
    const trap_wasm = try wat(gpa, "trap_on_event");
    defer gpa.free(trap_wasm);
    const bad = try w.load("bad", bad_wasm, &.{}, abi.fuel_default);
    const trapper = try w.load("trap", trap_wasm, &.{}, abi.fuel_default); // `load` aborts: 1
    const timer: abi.Event = .{ .timer = .{ .id = 1 } };
    for (2..plugin.quarantine_after) |_| try w.send(trapper, timer);
    try testing.expectEqualSlices(u32, &.{ bad, trapper }, w.plugins.ids());
    try w.send(trapper, timer);
    try testing.expectEqualSlices(u32, &.{bad}, w.plugins.ids());
    var last = w.plugins.health().last().?;
    try testing.expectEqual(trapper, last.plugin);
    try testing.expectEqual(abi.Code.gone, last.code);
    try testing.expect(std.mem.indexOf(u8, last.detail, "quarantined") != null);
    try w.send(trapper, timer);
    last = w.plugins.health().last().?;
    try testing.expectEqual(trapper, last.plugin);
    try testing.expectEqual(abi.Code.gone, last.code);
    for (0..2) |_| {
        for (1..plugin.quarantine_after) |_| {
            try testing.expectEqualSlices(
                abi.Code,
                &.{.trap},
                try w.codes(try w.command(bad, "bad.recurse")),
            );
        }
        try testing.expectEqual(@as(usize, 0), (try w.command(bad, "bad.grow")).len);
    }
    try testing.expectEqualSlices(u32, &.{bad}, w.plugins.ids());
    try w.expectTranscript("modules__a_plugin_that_keeps_aborting_is_quarantined");
}
