//! `agent-stats <chat>`: what a chat cost, from the telemetry file beside it (harness-plan E2;
//! `interactor/harness/telemetry.zig` writes it): per tool its calls, errors and times, per turn
//! its steps, tokens and cache-read share. Reads one file, sends nothing.
//!
//! The file lies in the project, so it is input: a line that is no telemetry row (a write cut
//! short leaves one) is counted and skipped, and numbers are clamped.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const json = @import("../../entity/json/json.zig");
const platform = @import("../../interactor/platform/platform.zig");
const cli = @import("cli.zig");

const Cli = cli.Cli;
const Map = std.StringArrayHashMapUnmanaged;

/// One tool's calls, each call's time (ms), and how many ended in each class but `ok`.
const Tool = struct { ms: std.ArrayList(f64) = .empty, errors: Map(u32) = .empty };

/// One turn's steps. `sent` is every token that could have come from the cache.
const Turn = struct {
    steps: u32 = 0,
    tokens: u64 = 0,
    read: u64 = 0,
    sent: u64 = 0,
    retries: u64 = 0,

    /// Both together.
    fn plus(x: Turn, y: Turn) Turn {
        assert(x.read <= x.sent);
        assert(y.read <= y.sent);
        return .{
            .steps = x.steps + y.steps,
            .tokens = x.tokens + y.tokens,
            .read = x.read + y.read,
            .sent = x.sent + y.sent,
            .retries = x.retries + y.retries,
        };
    }

    fn print(x: *const Turn, w: *std.Io.Writer) !void {
        assert(x.read <= x.sent);
        try w.print(" {d:>6} {d:>9} ", .{ x.steps, x.tokens });
        if (x.sent == 0) try w.print("{s:>8}", .{"-"}) else try w.print("{d:>8.1}", .{
            100 * @as(f64, @floatFromInt(x.read)) / @as(f64, @floatFromInt(x.sent)),
        });
        try w.print(" {d:>8}\n", .{x.retries});
    }
};

/// A file's numbers.
const Totals = struct {
    tools: Map(Tool) = .empty,
    turns: Map(Turn) = .empty,
    /// How often a step ended for each reason.
    stops: Map(u32) = .empty,
    bad: u32 = 0,
};

/// The verb. `words`: the chat's `.json` file, or its `.stats.jsonl`.
pub fn run(c: *const Cli, words: []const []const u8) !u8 {
    assert(c.cwd.len > 0);
    if (words.len != 1) return c.usageError();
    const given = try platform.paths.absolute(c.a, c.cwd, words[0]);
    const path = if (std.mem.endsWith(u8, given, ".json"))
        try std.mem.concat(c.a, u8, &.{ given[0 .. given.len - 5], ".stats.jsonl" })
    else
        given;
    assert(std.fs.path.isAbsolute(path));
    const text = switch (try platform.fs.read(c.ctx.io, c.a, path)) {
        .ok => |b| b,
        .err => |e| {
            try c.err.print("agent-stats: {s}\n", .{e});
            return cli.USAGE_ERROR;
        },
    };
    var tot: Totals = .{};
    try add(c.a, &tot, text);
    try print(c.a, &tot, c.out);
    return cli.OK;
}

/// Adds the rows of `text`; everything kept lives in `a`.
fn add(a: Allocator, tot: *Totals, text: []const u8) Allocator.Error!void {
    var tree: json.Tree = .empty;
    defer tree.deinit(a);
    var bad: u32 = 0;
    var lines = std.mem.tokenizeScalar(u8, text, '\n');
    while (lines.next()) |line| {
        tree.reset();
        const n = switch (try json.parse(&tree, a, line)) {
            .ok => |n| n,
            .err => {
                bad += 1;
                continue;
            },
        };
        const row: Row = .{ .tree = &tree, .n = n };
        const kind = row.str("t");
        if (std.mem.eql(u8, kind, "step")) {
            const x = try at(Turn, a, &tot.turns, row.str("turn"));
            const read = row.count("cache_read");
            x.* = x.plus(.{
                .steps = 1,
                .tokens = row.count("tokens"),
                .read = read,
                .sent = read + row.count("cache_write") + row.count("input"),
                .retries = row.count("retries"),
            });
            (try at(u32, a, &tot.stops, row.str("stop"))).* += 1;
        } else if (std.mem.eql(u8, kind, "call")) {
            const x = try at(Tool, a, &tot.tools, row.str("tool"));
            try x.ms.append(a, row.num("ms"));
            const class = row.str("class");
            if (!std.mem.eql(u8, class, "ok")) (try at(u32, a, &x.errors, class)).* += 1;
        } else bad += 1;
    }
    tot.bad += bad;
    assert(tot.turns.count() <= text.len);
}

/// The value of `key`, made when it is new.
fn at(comptime V: type, a: Allocator, map: *Map(V), name: []const u8) Allocator.Error!*V {
    // A name goes to the terminal: one that could hold an escape sequence is not shown.
    const plain = for (name) |c| {
        if (!std.ascii.isPrint(c)) break false;
    } else name.len <= 64;
    const key = if (plain) name else "?";
    const got = try map.getOrPut(a, key);
    if (!got.found_existing) {
        got.key_ptr.* = try a.dupe(u8, key); // the tree's bytes go with the line
        got.value_ptr.* = if (V == u32) 0 else .{};
    }
    assert(got.key_ptr.len <= 64);
    return got.value_ptr;
}

/// One line's object; a field that is missing or of another type is "" or 0.
const Row = struct {
    tree: *const json.Tree,
    n: json.Node,

    fn get(r: Row, key: []const u8) ?json.Node {
        assert(key.len > 0);
        return if (r.tree.tagOf(r.n) == .obj) r.tree.get(r.n, key) else null;
    }

    fn str(r: Row, key: []const u8) []const u8 {
        return r.tree.asStr(r.get(key) orelse return "") orelse "";
    }

    fn num(r: Row, key: []const u8) f64 {
        return std.math.clamp(r.tree.asNum(r.get(key) orelse return 0) orelse 0, 0, 1e12);
    }

    fn count(r: Row, key: []const u8) u64 {
        return @intFromFloat(r.num(key));
    }
};

/// The nearest-rank `p`-th percentile of `xs` (sorted in place); 0 of none.
fn percentile(xs: []f64, p: u8) f64 {
    assert(p <= 100);
    if (xs.len == 0) return 0;
    std.mem.sort(f64, xs, {}, std.sort.asc(f64));
    const rank = @max((xs.len * p + 99) / 100, 1);
    assert(rank <= xs.len);
    return xs[rank - 1];
}

fn print(a: Allocator, tot: *Totals, w: *std.Io.Writer) !void {
    var all: Tool = .{};
    try w.print("{s:<24} {s:>6} {s:>7} {s:>9} {s:>9}\n", .{
        "tool", "calls", "errors", "p50 ms", "p95 ms",
    });
    for (tot.tools.keys(), tot.tools.values()) |name, *x| {
        try toolLine(w, name, x);
        try all.ms.appendSlice(a, x.ms.items);
        for (x.errors.keys(), x.errors.values()) |k, n| (try at(u32, a, &all.errors, k)).* += n;
    }
    try toolLine(w, "all", &all);
    try w.print("\n{s:<24} {s:>6} {s:>9} {s:>8} {s:>8}\n", .{
        "turn", "steps", "tokens", "cache %", "retries",
    });
    var sum: Turn = .{};
    for (tot.turns.values(), 1..) |*x, i| {
        try w.print("{d:<24}", .{i});
        assert(x.steps > 0);
        try x.print(w);
        sum = sum.plus(x.*);
    }
    try w.print("{s:<24}", .{"all"});
    try sum.print(w);
    assert(sum.read <= sum.sent);
    assert(sum.steps >= tot.turns.count());
    try w.writeAll("\nsteps ended:");
    for (tot.stops.keys(), tot.stops.values()) |k, n| try w.print(" {s} {d}", .{ k, n });
    try w.writeAll("\n");
    if (tot.bad > 0) try w.print("{d} lines are not telemetry rows\n", .{tot.bad});
}

fn toolLine(w: *std.Io.Writer, name: []const u8, x: *Tool) !void {
    var errors: u32 = 0;
    for (x.errors.values()) |n| errors += n;
    assert(errors <= x.ms.items.len);
    try w.print("{s:<24} {d:>6} {d:>7} {d:>9.1} {d:>9.1}", .{
        name, x.ms.items.len, errors, percentile(x.ms.items, 50), percentile(x.ms.items, 95),
    });
    for (x.errors.keys(), x.errors.values()) |k, n| try w.print("  {s} {d}", .{ k, n });
    try w.writeAll("\n");
}

test "agent-stats: the numbers of a small file, a cut line counted" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tot: Totals = .{};
    try add(a, &tot,
        \\{"t":"step","turn":"a","ms":100,"tokens":50,"input":40,"cache_read":0,"stop":"tool_use"}
        \\{"t":"call","tool":"doc.read","class":"ok","ms":1.0}
        \\{"t":"call","tool":"doc.read","class":"not_found","ms":3.0}
        \\{"t":"step","turn":"a","tokens":100,"input":20,"cache_read":60,"retries":1,"stop":"end"}
        \\{"t":"step","turn":"b","tokens":-5,"stop":7}
        \\{"t":"call","tool":"\u001b[2J","class":"ok"}
        \\[1]
        \\{"t":"call","to
    );
    var out: std.Io.Writer.Allocating = .init(a);
    try print(a, &tot, &out.writer);
    try std.testing.expectEqualStrings(
        \\tool                      calls  errors    p50 ms    p95 ms
        \\doc.read                      2       1       1.0       3.0  not_found 1
        \\?                             1       0       0.0       0.0
        \\all                           3       1       1.0       3.0  not_found 1
        \\
        \\turn                      steps    tokens  cache %  retries
        \\1                             2       150     50.0        1
        \\2                             1         0        -        0
        \\all                           3       150     50.0        1
        \\
        \\steps ended: tool_use 1 end 1  1
        \\2 lines are not telemetry rows
        \\
    , out.written());
}

test "percentile is the nearest rank, at every length and end" {
    var xs: [20]f64 = undefined;
    for (1..xs.len + 1) |n| {
        for (xs[0..n], 0..) |*x, i| x.* = @floatFromInt(n - i);
        try std.testing.expectEqual(@as(f64, 1), percentile(xs[0..n], 0));
        try std.testing.expectEqual(@as(f64, @floatFromInt(n)), percentile(xs[0..n], 100));
        // The obvious version: the first value with at least half of them at or below it.
        const half: f64 = @floatFromInt((n + 1) / 2);
        try std.testing.expectEqual(half, percentile(xs[0..n], 50));
    }
    try std.testing.expectEqual(@as(f64, 0), percentile(xs[0..0], 95));
}
