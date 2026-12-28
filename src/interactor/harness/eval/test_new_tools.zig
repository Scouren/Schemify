//! One eval task for each essential tool the tool center added to the 47. A scripted model calls
//! each over the fixture project through the real loop; every call must reach its executor (no "not
//! available in this build yet", no "no tool named"), and the task's grades say what it must
//! answer. A new essential row with no task fails the coverage test, so the suite grows with the
//! catalogue. `SCHEMIFY_EVAL_DUMP=1` prints every reply (for writing a grade).
// tidy: allow-file(missing-assertion) tests: expect* are the checks
// tidy: allow-file(allocation-in-loop, missing-reserve) test fixtures

const std = @import("std");
const t = std.testing;
const toolcenter = @import("../../../entity/toolcenter/toolcenter.zig");
const fakes = @import("fakes.zig");
const session = @import("session.zig");
const tasks = @import("tasks.zig");

const RECORDS = "tests/fixtures/harness/evals/essential.records";
const PROJECT = "tests/fixtures/harness/evals/fixtures/proj";
/// What a call that never reached its executor answers.
const MISSING = [_][]const u8{ "not available in this build yet", "no tool named" };

fn dump() bool {
    return t.environ.getPosix("SCHEMIFY_EVAL_DUMP") != null;
}

test "eval: every new essential tool dispatches and answers its task's grades" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = try std.Io.Dir.cwd().readFileAlloc(t.io, RECORDS, a, .limited(1 << 20));
    const all = try tasks.parse(a, text);
    var calls: std.ArrayList(session.Call) = .empty;
    for (all) |task| try calls.appendSlice(a, task.calls.items);
    var w: session.World = undefined;
    try w.init();
    defer w.deinit();
    try w.copyFixture(PROJECT);
    var stage: fakes.Stage = .{};
    var store: fakes.Store = .{};
    var h = w.harness(.{
        .root = "",
        .unattended = .no,
        .stage = stage.port(),
        .store = store.port(),
    });
    defer h.deinit();
    const run = try w.play(&h, calls.items);
    for (run.calls, run.results) |c, r| {
        const head = r.content[0..@min(r.content.len, 300)];
        if (dump()) std.debug.print("{s} {s}: {} {s}\n", .{ c.name, c.args, r.failed, head });
        for (MISSING) |m| if (session.has(r.content, m)) {
            std.debug.print("{s}: never reached its executor: {s}\n", .{ c.name, r.content });
            return error.NotLanded;
        };
    }
    for (all) |task| for (task.grades.items) |g| {
        if (tasks.grade(.{ .world = &w }, run, g)) |why| {
            std.debug.print("{s}: grade {s} {s}: {s}\n", .{ task.id, g[0], g[1], why });
            return error.EvalFailed;
        }
    };
    try t.expect(session.has(stage.last(), "set_attr"));
}

fn find(all: []const tasks.Task, id: []const u8) ?tasks.Task {
    for (all) |task| if (std.mem.eql(u8, task.id, id)) return task;
    return null;
}

test "eval: each task here plays its own essential tool" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = try std.Io.Dir.cwd().readFileAlloc(t.io, RECORDS, a, .limited(1 << 20));
    const all = try tasks.parse(a, text);
    var n: usize = 0;
    for (toolcenter.table.CORE) |row| {
        if (row.tier != .essential) continue;
        const id = try std.fmt.allocPrint(a, "new-{s}", .{row.name});
        // The older tools are played by the design tasks (`test_tasks.zig`).
        const found = find(all, id) orelse continue;
        n += 1;
        const one = found.calls.items;
        try t.expect(one.len == 1 and std.mem.eql(u8, one[0].name, row.name));
    }
    try t.expectEqual(all.len, n); // each task is of an essential tool there is
}
