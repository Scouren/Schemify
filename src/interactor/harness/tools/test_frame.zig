//! What the agent's reads cost the frame they run on, measured: the
//! eval fixtures' project and one of 200 cells, the calls that search. `SCHEMIFY_BUDGET=1`, in
//! ReleaseFast; a line says the fastest of many calls, in ms, and the budget is 8.
// tidy: allow-file(missing-assertion) tests: expect* are the checks
// tidy: allow-file(allocation-in-loop, missing-reserve) test fixtures

const std = @import("std");
const t = std.testing;
const Allocator = std.mem.Allocator;
const platform = @import("../../platform/platform.zig");
const call = @import("call.zig");
const draws = @import("test_draw_plugin.zig");
const staged = @import("test_staged.zig");
const session = @import("../eval/session.zig");

const EVALS = "tests/fixtures/harness/evals/fixtures/proj";

/// The time of the fastest and the slowest of `n` calls, in ms.
fn times(h: *call.Harness, a: Allocator, n: u32, tool: []const u8, args: []const u8) ![2]f64 {
    var out: [2]f64 = .{ std.math.inf(f64), 0 };
    for (0..n) |_| {
        var arena: std.heap.ArenaAllocator = .init(a);
        defer arena.deinit();
        const t0 = std.Io.Timestamp.now(t.io, .awake);
        const r = try h.call(arena.allocator(), tool, args);
        std.mem.doNotOptimizeAway(r);
        const took = ms(t0);
        if (r != .done) std.debug.print("{s}: {s}\n", .{ tool, if (r == .err) r.err else "ask" });
        try t.expect(r == .done);
        out = .{ @min(out[0], took), @max(out[1], took) };
    }
    return out;
}

/// A project of `n` cells of six devices each, and a deck of 4 KiB beside each.
fn project(w: *session.World, n: u32) !void {
    const a = w.arena.allocator();
    for ([_][2][]const u8{ .{ "nmos", "n" }, .{ "pmos", "p" } }) |k| {
        const text = try std.fmt.allocPrint(a, "schemify 1 shprim\n\npin d inout 0 0\npin g " ++
            "in 0 20\npin s inout 0 40\npin b inout 0 60\n\nparam W 1\n\nimpl spice spice\n" ++
            "  format spice \"M{{name}} {{d}} {{g}} {{s}} {{b}} {s}ch w={{W}}u l=1u\"\n", .{k[1]});
        try w.write(try std.fmt.allocPrint(a, "{s}.shprim", .{k[0]}), text);
    }
    const line = "R1 a b 1k ; a line of a deck nobody includes, as long as decks have them\n";
    var deck: [4096]u8 = undefined;
    for (&deck, 0..) |*c, i| c.* = line[i % line.len];
    for (0..n) |i| {
        try w.write(try std.fmt.allocPrint(a, "c{d:0>3}.shcomp", .{i}), staged.OTA);
        try w.write(try std.fmt.allocPrint(a, "sim/c{d:0>3}.sp", .{i}), &deck);
    }
}

fn measure(name: []const u8, w: *session.World, cell: []const u8) !void {
    if (t.environ.getPosix("SCHEMIFY_BUDGET") == null) return;
    const a = w.arena.allocator();
    var env = try t.environ.createMap(a);
    w.ctx.environ = &env;
    var plug = try draws.Draw.start(t.allocator, a, t.io, w.root, &env);
    defer if (plug) |*p| p.deinit();
    // The app's allocator in a release, not the checked one of the tests.
    const gpa = std.heap.smp_allocator;
    w.ctx.gpa = gpa;
    var h: call.Harness = .init(gpa, .{
        .root = w.root,
        .ctx = &w.ctx,
        .draw_program = t.environ.getPosix("CKTIMG_JSON") orelse "",
        .plugin = if (plug) |*p| p.door() else null,
        .dyn = if (plug) |*p| &p.dyn else null,
    }, .{});
    defer h.deinit();
    const find = "{\"query\":\"M5\"}";
    const drawn = try std.fmt.allocPrint(a, "{{\"name\":\"netlist.draw\",\"args\":{{\"cell\":" ++
        "\"{s}\"}}}}", .{cell});
    for ([_][]const u8{ "file.search", "doc.find" }) |tool| {
        const d = try sliced(&h, tool, find);
        std.debug.print("budget {s}: {s}'s slowest frame {d:.1} ms of 20 calls, {d:.0} frames " ++
            "more a call\n", .{ name, tool, d[0], d[1] });
    }
    if (plug == null) return;
    const p = try times(&h, gpa, 5, "tools.call", drawn);
    std.debug.print("budget {s}: netlist.draw {d:.1} ms ({d:.1})\n", .{ name, p[0], p[1] });
}

/// Twenty calls of a tool that answers in slices: the slowest frame, and the frames a call took.
fn sliced(h: *call.Harness, tool: []const u8, args: []const u8) ![2]f64 {
    var arena: std.heap.ArenaAllocator = .init(std.heap.smp_allocator);
    defer arena.deinit();
    var slowest: f64 = 0;
    var frames: f64 = 0;
    for (0..20) |_| {
        _ = arena.reset(.retain_capacity);
        const t0 = std.Io.Timestamp.now(t.io, .awake);
        _ = try h.call(arena.allocator(), tool, args);
        slowest = @max(slowest, ms(t0));
        while (h.jobs.items.len > 0) {
            const t1 = std.Io.Timestamp.now(t.io, .awake);
            try h.tick();
            slowest = @max(slowest, ms(t1));
            frames += 1;
        }
    }
    return .{ slowest, frames / 20 };
}

fn ms(t0: std.Io.Timestamp) f64 {
    const ns = t0.durationTo(std.Io.Timestamp.now(t.io, .awake)).toNanoseconds();
    return @as(f64, @floatFromInt(ns)) / 1e6;
}

test "a project too large for one frame is searched in slices, to the answer of one that is not" {
    var w: session.World = undefined;
    try w.init();
    defer w.deinit();
    const a = w.arena.allocator();
    try project(&w, 40);
    const deck = try a.alloc(u8, 64 << 10);
    @memset(deck, '\n');
    for (0..10) |i| try w.write(try std.fmt.allocPrint(a, "big{d}.sp", .{i}), deck);
    var h = w.harness(.{ .root = "" });
    defer h.deinit();
    const args = "{\"query\":\"M5\",\"limit\":40}";
    for ([_][]const u8{ "doc.find", "file.search" }) |tool| {
        const id = h.tasks.next;
        const first = try h.call(a, tool, args);
        try t.expect(std.mem.indexOf(u8, first.done, "\"state\":\"running\"") != null);
        var frames: usize = 0;
        while (h.jobs.items.len > 0) : (frames += 1) try h.tick();
        try t.expect(frames >= 1);
        try t.expect(h.tasks.find(id).?.state == .done);
        const got = try a.dupe(u8, h.tasks.find(id).?.out);
        // All the jobs' slots taken, it is done at once: the same bytes.
        while (h.jobs.items.len < 8) _ = try h.call(a, tool, args);
        const whole = try h.call(a, tool, args);
        try t.expectEqualStrings(whole.done, got);
        try t.expect(std.mem.indexOf(u8, got, "\"total\":40") != null);
        // A cancelled one frees what it held.
        for (h.tasks.rows.items) |*r| r.cancel = r.state == .running;
        try h.tick();
        try t.expectEqual(@as(usize, 0), h.jobs.items.len);
    }
}

test "what the kit scrub wrote is found, and a file without the words is not scrubbed for it" {
    var w: session.World = undefined;
    try w.init();
    defer w.deinit();
    try w.write(".schemify/pdks/fake/1/m.lib", ".param vth_offset_of_the_kit = 0.4321\n");
    try w.write("a.sp", ".lib .schemify/pdks/fake/1/m.lib tt\nR1 a b 1k\n");
    const a = w.arena.allocator();
    var h = w.harness(.{ .root = "" });
    defer h.deinit();
    for ([_][]const u8{ "<kit>", "kit", "it>", "R1 a" }) |q| {
        const args = try std.fmt.allocPrint(a, "{{\"query\":\"{s}\"}}", .{q});
        const r = try h.call(a, "file.search", args);
        try t.expect(std.mem.indexOf(u8, r.done, "\"total\":1") != null);
    }
    const none = try h.call(a, "file.search", "{\"query\":\"pdks/fake\"}");
    try t.expect(std.mem.indexOf(u8, none.done, "\"total\":0") != null);
}

test "budgets (SCHEMIFY_BUDGET=1, ReleaseFast): the reads that search, 1 cell and 200" {
    if (t.environ.getPosix("SCHEMIFY_BUDGET") == null) return error.SkipZigTest;
    {
        var w: session.World = undefined;
        try w.init();
        defer w.deinit();
        try w.copyFixture(EVALS);
        try measure("eval project", &w, "amp.shcomp");
    }
    var w: session.World = undefined;
    try w.init();
    defer w.deinit();
    try project(&w, 200);
    try measure("200 cells", &w, "c000.shcomp");
}
