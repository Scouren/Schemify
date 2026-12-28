//! Sweep points: `values` kept verbatim, `lin` and `log` expanded to canonical number text. `log`
//! points use expr's `^` so they are bit-identical on every target. Texts live in the caller's
//! arena.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const expr = @import("../expr/expr.zig");
const limits = @import("limits.zig");
const num = @import("num.zig");

const Res = num.Res;

/// Expands one sweep's `[values, lin, log]` attribute values (exactly one present).
pub fn points(
    a: Allocator,
    shapes: [3]?[]const []const u8,
) Allocator.Error!Res([]const []const u8) {
    var present: u8 = 0;
    for (shapes) |s| present += @intFromBool(s != null);
    if (present != 1) return .{ .err = "needs exactly one of `values`, `lin`, `log`" };
    if (shapes[0]) |values| {
        for (values) |v| switch (try num.compile(a, v, .scalar)) {
            .ok => {},
            .err => |e| return .{ .err = try std.fmt.allocPrint(a, "values: {s}", .{e}) },
        };
        assert(values.len > 0);
        return .{ .ok = values };
    }
    const out = if (shapes[1]) |g| try grid(a, g, false) else try grid(a, shapes[2].?, true);
    if (out == .ok) assert(out.ok.len > 0);
    if (out == .ok) assert(out.ok.len <= limits.SWEEP_POINTS_MAX);
    return out;
}

/// `lin|log <from> <to> <n>`: `n` points, both ends included (`n = 1` is `from`).
fn grid(a: Allocator, g: []const []const u8, log: bool) Allocator.Error!Res([]const []const u8) {
    assert(g.len == 3);
    const from = switch (try num.constValue(a, g[0])) {
        .ok => |x| x,
        .err => |e| return .{ .err = e },
    };
    const to = switch (try num.constValue(a, g[1])) {
        .ok => |x| x,
        .err => |e| return .{ .err = e },
    };
    const n = switch (try num.parseCount(a, g[2], limits.SWEEP_POINTS_MAX)) {
        .ok => |x| x,
        .err => |e| return .{ .err = e },
    };
    if (log and (from == 0 or to == 0 or (from < 0) != (to < 0))) return .{
        .err = try std.fmt.allocPrint(a, "log {s} {s}: bounds must be nonzero with one sign", .{
            try num.display(a, from),
            try num.display(a, to),
        }),
    };
    const geo = (try num.compile(a, "a * (b / a) ^ t", .scalar)).ok;
    var s = expr.Scratch.init(a);
    defer s.deinit();
    const out = try a.alloc([]const u8, n);
    for (out, 0..) |*o, k| {
        const t: f64 = if (n == 1) 0 else @as(f64, @floatFromInt(k)) / @as(
            f64,
            @floatFromInt(n - 1),
        );
        const x: f64 = if (k + 1 == n and n > 1)
            to
        else if (!log)
            from + (to - from) * t
        else blk: {
            var d = expr.Diag.init(a);
            const inputs = [_]expr.Value{ .{ .num = from }, .{ .num = to }, .{ .num = t } };
            const v = geo.eval(&inputs, &s, &d) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Expr => return .{ .err = try std.fmt.allocPrint(
                    a,
                    "log point {d}: {f}",
                    .{ k, d },
                ) },
            };
            break :blk v.num;
        };
        if (!std.math.isFinite(x)) return .{ .err = try std.fmt.allocPrint(
            a,
            "lin {s} {s}: point {d} is past the f64 range",
            .{ try num.display(a, from), try num.display(a, to), k },
        ) };
        o.* = try num.numText(a, x);
    }
    assert(out.len == n);
    return .{ .ok = out };
}

fn p(a: Allocator, shape: usize, v: []const []const u8) !Res([]const []const u8) {
    var s: [3]?[]const []const u8 = .{ null, null, null };
    s[shape] = v;
    return points(a, s);
}

fn expectPoints(want: []const []const u8, got: Res([]const []const u8)) !void {
    try std.testing.expectEqual(want.len, got.ok.len);
    for (want, got.ok) |w, g| try std.testing.expectEqualStrings(w, g);
}

test "lin log values" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try expectPoints(&.{ "1000", "2000", "3000" }, try p(a, 1, &.{ "1k", "3k", "3" }));
    try expectPoints(&.{ "1", "10", "100" }, try p(a, 2, &.{ "1", "100", "3" }));
    try expectPoints(&.{"5"}, try p(a, 1, &.{ "5", "9", "1" }));
    try expectPoints(&.{ "1k", "2*R" }, try p(a, 0, &.{ "1k", "2*R" }));
}

test "rejects bad shapes" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expect(try p(a, 2, &.{ "0", "10", "3" }) == .err);
    try std.testing.expect(try p(a, 2, &.{ "-1", "10", "3" }) == .err);
    try std.testing.expect(try p(a, 1, &.{ "1", "2", "0" }) == .err);
    try std.testing.expect(try p(a, 1, &.{ "1", "R", "3" }) == .err);
    try std.testing.expect(try p(a, 0, &.{"1 +"}) == .err);
    try std.testing.expect(try points(a, .{ null, null, null }) == .err);
    try std.testing.expect(try points(a, .{ &.{"1"}, &.{ "1", "2", "2" }, null }) == .err);
}

test "lin points past the f64 range are refused" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const e = (try p(arena.allocator(), 1, &.{ "-1e308", "1e308", "3" })).err;
    try std.testing.expect(std.mem.indexOf(u8, e, "past the f64 range") != null);
}
