//! End-to-end through wasmi with Rust test guests (tests/fixtures/plugin/*.wasm): contributions,
//! every import, fuel, faults, rejections, capabilities, pure calls, composition order and worker
//! events. Each test also compares its transcript with the golden.
const std = @import("std");
const testing = std.testing;
const abi = @import("../../abi/abi.zig");
const plugin = @import("plugin.zig");
const world = @import("world.zig");
const World = world.World;
const Code = abi.Code;

fn guest(name: []const u8) ![]u8 {
    const rel = try std.fmt.allocPrint(
        testing.allocator,
        "tests/fixtures/plugin/{s}.wasm",
        .{name},
    );
    defer testing.allocator.free(rel);
    return world.fixture(testing.allocator, rel);
}

fn cmd(name: []const u8, args: []const u8) abi.Event {
    return .{ .command = .{ .name = name, .args = args } };
}

test "hello annotates an object and compares a document" {
    const hello_wasm = try guest("hello");
    defer testing.allocator.free(hello_wasm);
    var w = try World.init(testing.allocator);
    defer w.deinit();
    const hello = try w.load("hello", hello_wasm, &.{}, abi.fuel_default);
    try w.send(hello, cmd("hello.annotate", "m00001"));
    const marks = w.plugins.composed().of(.annotations);
    try testing.expectEqual(@as(usize, 1), marks.len);
    try testing.expectEqualStrings("blame", marks[0].scope);
    try testing.expectEqualStrings("mark m00001", marks[0].key);
    try testing.expect(std.mem.indexOf(u8, marks[0].text, "  badge alice") != null);
    try testing.expect(std.mem.indexOf(u8, marks[0].text, "  color 4c8dff") != null);
    try w.send(hello, cmd("hello.compare", ""));
    const c = w.queues.compares.items;
    try testing.expectEqual(@as(usize, 1), c.len);
    try testing.expectEqual(hello, c[0].plugin);
    try testing.expectEqual(@as(u32, 1), c[0].doc);
    try testing.expectEqualStrings("empty", c[0].label);
    try testing.expect(std.mem.startsWith(u8, c[0].old, "schemify 1 shcomp\n"));
    try testing.expect(std.mem.indexOf(u8, c[0].old, "impl sch") != null);
    try w.expectTranscript("guests__hello_annotates_an_object_and_compares_a_document");
}

test "hello contributes and counts nets" {
    const gpa = testing.allocator;
    const hello_wasm = try guest("hello");
    defer gpa.free(hello_wasm);
    var w = try World.init(gpa);
    defer w.deinit();
    const hello = (try w.tryLoad("hello", hello_wasm, &.{}, abi.fuel_default)).?;
    try testing.expect(w.plugins.hasPending());
    try testing.expectEqual(@as(usize, 0), w.plugins.composed().records.len);
    try w.frame();
    try testing.expect(!w.plugins.hasPending());
    const ui = w.plugins.composed().of(.ui);
    try testing.expectEqual(@as(usize, 1), ui.len);
    try testing.expectEqualStrings("node tools.count_nets", ui[0].key);
    try testing.expectEqual(hello, ui[0].owner);
    try testing.expect(std.mem.indexOf(u8, ui[0].text, "label \"Count nets (4)\"") != null);
    const run = w.plugins.composed().find(.commands, "command count_nets.run").?;
    try testing.expectEqual(hello, run.owner);
    try w.send(run.owner, cmd("count_nets.run", ""));
    try testing.expectEqual(@as(usize, 1), w.queues.logs.items.len);
    const log = w.queues.logs.items[0];
    try testing.expectEqual(hello, log.plugin);
    try testing.expectEqual(abi.Level.info, log.level);
    try testing.expectEqualStrings("2 single-connection nets", log.text);
    // Immediate mode: a changed document re-declares the set and the label follows.
    const epoch = w.plugins.composedEpoch();
    w.setSnapshots(try world.netSnapshots(gpa, &.{ 1, 1 }));
    try w.send(null, .{ .doc_changed = .{ .doc = 1, .epoch = 2 } });
    try testing.expect(w.plugins.composedEpoch() != epoch);
    const relabelled = w.plugins.composed().of(.ui)[0].text;
    try testing.expect(std.mem.indexOf(u8, relabelled, "(2)") != null);
    // Re-declaring an identical set is not a change.
    const epoch2 = w.plugins.composedEpoch();
    try w.send(null, .{ .doc_changed = .{ .doc = 1, .epoch = 3 } });
    try testing.expectEqual(epoch2, w.plugins.composedEpoch());
    try testing.expectEqual(@as(usize, 0), w.plugins.health().len());
    try testing.expectEqual(@as(usize, 0), w.plugins.composed().overrides.len);
    try w.expectTranscript("guests__hello_contributes_and_counts_nets");
}

test "hello inspect exercises every read import" {
    const gpa = testing.allocator;
    const hello_wasm = try guest("hello");
    defer gpa.free(hello_wasm);
    var w = try World.init(gpa);
    defer w.deinit();
    const hello = try w.load("hello", hello_wasm, &.{"read_project"}, abi.fuel_default);
    try w.send(hello, cmd("hello.inspect", ""));
    const names = "Ok([\"" ++ world.long_name ++ "\", \"n1\", \"n2\", \"n3\"])";
    const expected = [_][]const u8{
        "names=" ++ names ++ " wrong_type=Err(Column) past_end=Err(Range)",
        "eval=Ok(1) eval_gone=Err(Gone)",
        "fs_read=Ok(2)",
    };
    const logs = w.queues.logs.items;
    // The import log is staged during the call, so it lands before the output records.
    try testing.expectEqual(abi.Level.debug, logs[0].level);
    try testing.expectEqualStrings("inspected", logs[0].text);
    try testing.expectEqual(expected.len, logs.len - 1);
    for (expected, logs[1..]) |want, got| try testing.expectEqualStrings(want, got.text);
    const evals = w.queues.evals.items;
    try testing.expectEqual(@as(usize, 1), evals.len);
    try testing.expectEqual(@as(u32, 1), evals[0].handle);
    try testing.expectEqual(@as(u32, 1), evals[0].doc);
    try testing.expectEqualStrings("w*2", evals[0].expr);
    const io = w.queues.io.items;
    try testing.expectEqual(@as(usize, 1), io.len);
    try testing.expectEqual(@as(u32, 2), io[0].handle);
    try testing.expectEqual(plugin.IoOp.fs_read, io[0].op);
    try testing.expectEqualStrings("lib/r.shprim", io[0].args[0]);
    try testing.expectEqual(@as(usize, 0), io[0].data.len);
    w.clearQueues();
    try w.send(hello, .{ .io_done = .{ .handle = 2, .status = 0, .bytes = "contents" } });
    try testing.expectEqualStrings("io_done 2 0 contents", w.queues.logs.items[0].text);
    try testing.expectEqual(@as(usize, 0), w.plugins.health().len());
    try w.expectTranscript("guests__hello_inspect_exercises_every_read_import");
}

test "identical runs are byte identical" {
    const gpa = testing.allocator;
    const hello_wasm = try guest("hello");
    defer gpa.free(hello_wasm);
    var runs: [2]std.ArrayList(u8) = .{ .empty, .empty };
    defer for (&runs) |*r| r.deinit(gpa);
    for (&runs) |*r| {
        var w = try World.init(gpa);
        defer w.deinit();
        const hello = try w.load("hello", hello_wasm, &.{"read_project"}, abi.fuel_default);
        try w.send(hello, cmd("hello.inspect", ""));
        try w.send(hello, cmd("count_nets.run", ""));
        try r.appendSlice(gpa, w.out.items);
        if (r == &runs[0]) try w.expectTranscript("guests__identical_runs_are_byte_identical");
    }
    // The transcript holds the composition and every queue row, so equal transcripts mean
    // equal outputs.
    try testing.expectEqualStrings(runs[0].items, runs[1].items);
}

test "fuel is configurable and exhaustion discards everything" {
    const gpa = testing.allocator;
    const hello_wasm = try guest("hello");
    defer gpa.free(hello_wasm);
    const bad_wasm = try guest("bad_actor");
    defer gpa.free(bad_wasm);
    var w = try World.init(gpa);
    defer w.deinit();
    const starved = (try w.tryLoad("starved", hello_wasm, &.{}, 2_000)).?;
    try w.frame();
    try testing.expectEqualSlices(Code, &.{.fuel}, try w.codes(try w.faults()));
    try testing.expectEqual(@as(usize, 0), w.plugins.contributions().len());
    try testing.expectEqual(starved, w.plugins.health().get(0).plugin);
    const bad = try w.load("bad", bad_wasm, &.{"read_project"}, 1_000_000);
    try testing.expectEqualStrings(
        "command bad.spin \"Spin\"",
        w.plugins.contributions().get(bad, .commands, "").?,
    );
    const before = try w.plugins.contributions().clone(gpa);
    var b = before;
    defer b.deinit(gpa);
    const recorded = w.plugins.health().recorded();
    const fs = try w.command(bad, "bad.spin");
    try testing.expectEqualSlices(Code, &.{.fuel}, try w.codes(fs));
    try testing.expectEqualStrings(
        "bad: command bad.spin: out of fuel (budget 1000000), outputs discarded",
        fs[0].detail,
    );
    try testing.expectEqual(recorded + 1, w.plugins.health().recorded());
    const counts = w.plugins.eventCounts(bad).?;
    try testing.expect(counts.given >= 2);
    try testing.expectEqual(counts.given, counts.finished);
    try testing.expectEqual(
        @as(?@import("host.zig").Counts, null),
        w.plugins.eventCounts(std.math.maxInt(u32) - 1),
    );
    try testing.expectEqual(@as(usize, 0), w.queues.total());
    try testing.expectEqual(b.len(), w.plugins.contributions().len());
    try testing.expectEqual(b.epoch(), w.plugins.contributions().epoch());
    try testing.expectEqual(@as(usize, 0), (try w.command(bad, "bad.grow")).len);
    try testing.expectEqualStrings("grow -1 true", w.queues.logs.items[0].text);
    try w.expectTranscript("guests__fuel_is_configurable_and_exhaustion_discards_everything");
}

test "bad buffers traps and memory are declared errors" {
    const gpa = testing.allocator;
    const bad_wasm = try guest("bad_actor");
    defer gpa.free(bad_wasm);
    var w = try World.init(gpa);
    defer w.deinit();
    const bad = try w.load("bad", bad_wasm, &.{}, abi.fuel_default);
    const cases = [_]struct { name: []const u8, code: ?Code }{
        .{ .name = "bad.garbage_ptr", .code = .range },
        .{ .name = "bad.null_ptr", .code = .range },
        .{ .name = "bad.huge_output", .code = .space },
        .{ .name = "bad.oom", .code = .trap },
        .{ .name = "bad.recurse", .code = .trap },
        .{ .name = "bad.lie_alloc", .code = null },
        .{ .name = "bad.anything", .code = .range }, // alloc lied
    };
    for (cases) |c| {
        const got = try w.codes(try w.command(bad, c.name));
        if (c.code) |code| try testing.expectEqualSlices(
            Code,
            &.{code},
            got,
        ) else try testing.expectEqual(
            @as(usize, 0),
            got.len,
        );
    }
    try testing.expectEqual(@as(usize, 0), w.queues.total());
    try testing.expectEqual(@as(usize, 0), (try w.command(bad, "bad.grow")).len);
    try w.expectTranscript("guests__bad_buffers_traps_and_memory_are_declared_errors");
}

test "malformed records are rejected one by one and echoed once" {
    const gpa = testing.allocator;
    const bad_wasm = try guest("bad_actor");
    defer gpa.free(bad_wasm);
    var w = try World.init(gpa);
    defer w.deinit();
    const bad = try w.load("bad", bad_wasm, &.{}, abi.fuel_default);
    try testing.expectEqualSlices(
        Code,
        &.{ .parse, .parse },
        try w.codes(try w.command(bad, "bad.garbage_bytes")),
    );
    try w.frame(); // deliver those two echoes
    const got = try w.codes(try w.command(bad, "bad.mixed"));
    try testing.expectEqualSlices(
        Code,
        &.{ .parse, .gone, .parse, .parse, .range, .parse, .parse, .parse },
        got,
    );
    try testing.expectEqual(@as(usize, 2), w.queues.logs.items.len);
    try testing.expectEqualStrings("ok", w.queues.logs.items[0].text);
    try testing.expectEqualStrings("also ok", w.queues.logs.items[1].text);
    try testing.expectEqual(@as(usize, 0), w.queues.edits.items.len + w.queues.timers.items.len);
    try testing.expect(w.plugins.hasPending());
    // The plugin answers each `rejected` with garbage: recorded, never echoed again.
    const before = w.plugins.health().len();
    try w.frame();
    try testing.expectEqual(@as(usize, 8), w.plugins.health().len() - before);
    try testing.expect(!w.plugins.hasPending());
    try w.frame();
    try testing.expectEqual(@as(usize, 8), w.plugins.health().len() - before);
    try w.expectTranscript("guests__malformed_records_are_rejected_one_by_one_and_echoed_once");
}

test "ungranted capabilities are denied and recorded" {
    const gpa = testing.allocator;
    const bad_wasm = try guest("bad_actor");
    defer gpa.free(bad_wasm);
    var w = try World.init(gpa);
    defer w.deinit();
    const bad = try w.load(
        "bad",
        bad_wasm,
        &.{ "read_project", "spawn:ngspice" },
        abi.fuel_default,
    );
    const fs = try w.command(bad, "bad.deny");
    try testing.expectEqualSlices(Code, &.{ .denied, .denied, .denied, .denied }, try w.codes(fs));
    try testing.expect(std.mem.indexOf(u8, fs[0].detail, "Spawn") != null);
    try testing.expect(std.mem.indexOf(u8, fs[3].detail, "../secret") != null);
    try testing.expectEqualStrings(
        "deny [-1, -1, -1, -1, -4, -6, -3]",
        w.queues.logs.items[0].text,
    );
    try testing.expectEqual(@as(usize, 0), w.queues.io.items.len);
    try w.expectTranscript("guests__ungranted_capabilities_are_denied_and_recorded");
}

test "floods stay bounded" {
    const gpa = testing.allocator;
    const bad_wasm = try guest("bad_actor");
    defer gpa.free(bad_wasm);
    var w = try World.init(gpa);
    defer w.deinit();
    const bad = try w.load("bad", bad_wasm, &.{}, abi.fuel_default);
    const fs = try w.command(bad, "bad.flood");
    try testing.expectEqual(plugin.logs_max, w.queues.logs.items.len);
    for (fs) |f| try testing.expectEqual(Code.space, f.code);
    try testing.expectEqual(plugin.faults_max, w.plugins.health().len());
    try testing.expect(w.plugins.health().dropped() > 0);
    try w.frame();
    // Only `pending_max` rejections were echoed; each got one garbage answer.
    var parse: usize = 0;
    for (try w.faults()) |f| parse += @intFromBool(f.code == .parse);
    try testing.expectEqual(plugin.pending_max, parse);
    try testing.expect(!w.plugins.hasPending());
    try w.expectTranscript("guests__floods_stay_bounded");
}

test "pure calls deny imports and route through the registry" {
    const gpa = testing.allocator;
    const bad_wasm = try guest("bad_actor");
    defer gpa.free(bad_wasm);
    const gmid_wasm = try guest("gmid_stub");
    defer gpa.free(gmid_wasm);
    const hello_wasm = try guest("hello");
    defer gpa.free(hello_wasm);
    var w = try World.init(gpa);
    defer w.deinit();
    const bad = try w.load("bad", bad_wasm, &.{}, abi.fuel_default);
    const gmid = try w.load("gmid", gmid_wasm, &.{}, abi.fuel_default);
    const hello = try w.load("hello", hello_wasm, &.{}, abi.fuel_default);
    try testing.expectEqualStrings("-1", (try w.call(bad, 0, "")).ok); // table_len denied
    const f = &w.plugins.composed().functions;
    const r = f.find("gmid.width").?;
    try testing.expectEqual(gmid, f.plugin[r]);
    try testing.expectEqual(@as(u32, 0), f.fn_id[r]);
    try testing.expectEqual(@as(u8, 3), f.arity[r]);
    try testing.expectEqual(@as(?usize, null), f.find("gmid.length"));
    const answers = [_][2][]const u8{
        .{ "10 2 0.5", "25" },       .{ "3 1 1", "2.25" },
        .{ "2 0.5 0.0001", "5e-5" }, .{ "1e3 1e3 1e3", "250000000000" },
    };
    for (answers) |a| try testing.expectEqualStrings(a[1], (try w.call(gmid, 0, a[0])).ok);
    try testing.expectEqual(Code.range, (try w.call(gmid, 7, "1 1 1")).err);
    try testing.expectEqual(Code.parse, (try w.call(gmid, 0, "1 x 1")).err);
    try testing.expectEqual(Code.range, (try w.call(gmid, 0, "0 1 1")).err);
    try testing.expectEqual(Code.range, (try w.call(hello, 0, "")).err); // SDK default
    try testing.expectEqual(Code.gone, (try w.call(999, 0, "")).err);
    // Function errors are not faults.
    try testing.expectEqual(@as(usize, 0), w.plugins.health().len());
    try w.expectTranscript("guests__pure_calls_deny_imports_and_route_through_the_registry");
}

test "last wins through wasm and unload restores" {
    const gpa = testing.allocator;
    const hello_wasm = try guest("hello");
    defer gpa.free(hello_wasm);
    var w = try World.init(gpa);
    defer w.deinit();
    const a = try w.load("hello-a", hello_wasm, &.{}, abi.fuel_default);
    const b = try w.load("hello-b", hello_wasm, &.{}, abi.fuel_default);
    for (w.plugins.composed().records) |rec| try testing.expectEqual(b, rec.owner);
    const overrides = w.plugins.composed().overrides;
    try testing.expectEqual(@as(usize, 6), overrides.len); // 1 ui node + 5 commands
    for (overrides) |o| {
        try testing.expectEqual(a, o.loser);
        try testing.expectEqual(b, o.winner);
    }
    try w.unload(b);
    for (w.plugins.composed().records) |rec| try testing.expectEqual(a, rec.owner);
    try testing.expectEqual(@as(usize, 0), w.plugins.composed().overrides.len);
    try testing.expectEqualSlices(u32, &.{a}, w.plugins.ids());
    try testing.expectError(error.Gone, w.unload(b));
    const before = w.plugins.health().len();
    try w.send(b, .{ .timer = .{ .id = 1 } });
    const fault = w.plugins.health().get(before);
    try testing.expectEqual(b, fault.plugin);
    try testing.expectEqual(Code.gone, fault.code);
    try w.expectTranscript("guests__last_wins_through_wasm_and_unload_restores");
}

fn script(w: *World, id: u32) !void {
    try w.send(id, cmd("count_nets.run", ""));
    try w.send(null, .{ .doc_changed = .{ .doc = 1, .epoch = 3 } });
    try w.send(id, cmd("hello.inspect", ""));
}

test "worker events match synchronous ones" {
    const gpa = testing.allocator;
    const hello_wasm = try guest("hello");
    defer gpa.free(hello_wasm);
    var sync = try World.init(gpa);
    defer sync.deinit();
    const a = try sync.load("hello", hello_wasm, &.{}, abi.fuel_default);
    try script(&sync, a);
    try sync.expectTranscript("guests__worker_events_sync");

    var bg = try World.init(gpa);
    defer bg.deinit();
    const b = try bg.plugins.load("hello", hello_wasm, &.{}, abi.fuel_default);
    try testing.expectEqual(a, b);
    try bg.plugins.setWorker(b, true);
    try plugin.deliver(&bg.plugins, &bg.events, &bg.snapshots, &bg.queues);
    try testing.expect(bg.plugins.busy(b));
    try testing.expectEqual(@as(usize, 1), bg.plugins.running());
    try testing.expectEqual(@as(usize, 0), bg.plugins.contributions().len());
    var out: std.ArrayList(u8) = .empty;
    try testing.expectError(error.Denied, bg.plugins.call(b, 0, "", &out, gpa));
    for ([_]abi.Event{ cmd("count_nets.run", ""), .{
        .doc_changed = .{ .doc = 1, .epoch = 3 },
    }, cmd("hello.inspect", "") }) |e| {
        try bg.events.push(gpa, if (e == .command) b else null, &e);
        try plugin.deliver(&bg.plugins, &bg.events, &bg.snapshots, &bg.queues);
        bg.events.clear();
    }
    for (0..10_000) |_| {
        if (bg.plugins.running() == 0 and !bg.plugins.hasPending()) break;
        std.Thread.yield() catch {};
        try plugin.deliver(&bg.plugins, &bg.events, &bg.snapshots, &bg.queues);
    } else return error.TestUnexpectedResult;
    try testing.expectEqual(@as(usize, 0), bg.plugins.running());
    try testing.expectEqual(@as(u32, 4), bg.plugins.jobsDone()); // load and three events
    try expectSameOutputs(&sync, &bg);
    try bg.send(null, .{ .doc_changed = .{ .doc = 1, .epoch = 4 } });
    try testing.expect(bg.plugins.busy(b));
    try bg.unload(b);
    try testing.expectEqual(@as(usize, 0), bg.plugins.ids().len);
    try testing.expectEqual(@as(usize, 0), bg.plugins.contributions().len());
    try testing.expectEqual(@as(usize, 0), bg.plugins.running());
}

/// Same composition, queue rows and faults (the transcript dump of each, without fuel).
fn expectSameOutputs(x: *World, y: *World) !void {
    const gpa = testing.allocator;
    var dumps: [2][]u8 = undefined;
    for ([_]*World{ x, y }, &dumps) |w, *d| {
        var fresh: World = .initWith(gpa, try w.snapshots.clone(gpa));
        defer fresh.deinit();
        // Reuse the recorder's dump of `w` by swapping its host in.
        std.mem.swap(plugin.Plugins, &fresh.plugins, &w.plugins);
        std.mem.swap(plugin.RequestQueues, &fresh.queues, &w.queues);
        defer std.mem.swap(plugin.Plugins, &fresh.plugins, &w.plugins);
        defer std.mem.swap(plugin.RequestQueues, &fresh.queues, &w.queues);
        try fresh.recordAll();
        d.* = try gpa.dupe(u8, fresh.out.items);
    }
    defer for (dumps) |d| gpa.free(d);
    try testing.expectEqualStrings(dumps[0], dumps[1]);
}
