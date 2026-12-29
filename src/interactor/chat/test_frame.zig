//! What keeping and searching the conversations costs the frame,
//! measured in ReleaseFast with `SCHEMIFY_BUDGET=1`: a full transcript, a usual one, and 50 past
//! ones read for the search.
// tidy: allow-file(missing-assertion) tests: expect* are the checks
// tidy: allow-file(allocation-in-loop, missing-reserve) test fixtures

const std = @import("std");
const t = std.testing;
const harness = @import("../harness/harness.zig");
const history = @import("history.zig");
const picks = @import("picks.zig");
const Transcript = harness.transcript.Transcript;

fn ms(t0: std.Io.Timestamp) f64 {
    const ns = t0.durationTo(std.Io.Timestamp.now(t.io, .awake)).toNanoseconds();
    return @as(f64, @floatFromInt(ns)) / 1e6;
}

const RESULT = "args: {}\n\nresult: ";

/// A transcript of `n` rows: a question, an answer, and calls with 4 KiB of result.
fn fill(r: *Transcript, n: u32) !void {
    const words: [4096]u8 = @splat('w');
    for (0..n) |i| switch (i % 8) {
        0 => _ = try r.push(t.allocator, .user, .ok, "size the tail of the mirror", ""),
        7 => _ = try r.push(t.allocator, .text, .ok, words[0..600], ""),
        else => _ = try r.push(t.allocator, .step, .ok, "doc.read", RESULT ++ words),
    };
}

test "budgets (SCHEMIFY_BUDGET=1, ReleaseFast): keeping and searching the conversations" {
    if (t.environ.getPosix("SCHEMIFY_BUDGET") == null) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(std.heap.smp_allocator);
    defer arena.deinit();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(root);
    for ([_]u32{ 80, 400, 2048 }) |n| {
        var r: Transcript = .{};
        defer r.deinit(t.allocator);
        try fill(&r, n);
        var enc: f64 = std.math.inf(f64);
        var save: f64 = std.math.inf(f64);
        var size: usize = 0;
        for (0..10) |_| {
            _ = arena.reset(.retain_capacity);
            const a = arena.allocator();
            const t0 = std.Io.Timestamp.now(t.io, .awake);
            const bytes = try history.encode(a, &r);
            enc = @min(enc, ms(t0));
            size = bytes.len;
            const t1 = std.Io.Timestamp.now(t.io, .awake);
            try t.expect(try history.save(t.io, a, root, 1, &r) == null);
            save = @min(save, ms(t1));
        }
        // A step of it: what the frame does now; the writer's thread does the rest.
        var e: history.Enc = .{};
        defer e.deinit(std.heap.smp_allocator);
        _ = try e.update(std.heap.smp_allocator, &r, "A chat");
        var made: f64 = std.math.inf(f64);
        for (0..10) |_| {
            _ = arena.reset(.retain_capacity);
            try r.patch(t.allocator, r.len() - 1, .ok, null, null);
            const t0 = std.Io.Timestamp.now(t.io, .awake);
            const rows = try e.update(std.heap.smp_allocator, &r, "A chat");
            const a = arena.allocator();
            std.mem.doNotOptimizeAway(try picks.write(a, .{}, rows));
            made = @min(made, ms(t0));
        }
        std.debug.print("budget {d} rows, {d} KiB: encode whole {d:.2} ms, save {d:.2} ms; a " ++
            "step's frame {d:.2} ms\n", .{ n, size >> 10, enc, save, made });
    }
    var r: Transcript = .{};
    defer r.deinit(t.allocator);
    try fill(&r, 100);
    for (2..history.LISTED + 2) |k| {
        _ = arena.reset(.retain_capacity);
        try t.expect(try history.save(t.io, arena.allocator(), root, k, &r) == null);
    }
    var list: f64 = std.math.inf(f64);
    var words: f64 = std.math.inf(f64);
    for (0..10) |_| {
        _ = arena.reset(.retain_capacity);
        const a = arena.allocator();
        const t0 = std.Io.Timestamp.now(t.io, .awake);
        const past = try history.list(t.io, a, root);
        list = @min(list, ms(t0));
        const t1 = std.Io.Timestamp.now(t.io, .awake);
        for (past) |p| std.mem.doNotOptimizeAway(try history.words(t.io, a, root, p));
        words = @min(words, ms(t1));
    }
    std.debug.print("budget 50 chats of 100 rows: list {d:.2} ms, words {d:.2} ms\n", .{
        list, words,
    });
}
