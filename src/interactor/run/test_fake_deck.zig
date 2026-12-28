//! A deck step with no Python, for the runner tests that fake SPRack: the door the runner asks
//! (`deck.Door`) runs `sh deck.py` in the job directory when started and has the answer ready
//! at the first poll, in the plugin's shape (`{"exit": N, "why": last output line}`).
// tidy: allow-file(missing-assertion) test helper: the callers' expect* calls are the checks
// tidy: allow-file(allocation-in-loop, missing-reserve) test setup

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const json = @import("../../entity/json/json.zig");
const platform = @import("../platform/platform.zig");
const deck = @import("deck.zig");

const SLOTS = 64;
var answers: [SLOTS][400]u8 = undefined;
var lens: [SLOTS]u16 = @splat(0);
var next: u32 = 0;
var token: u8 = 0;

/// The door: `sh deck.py` for every request.
pub const door: deck.Door = .{ .ctx = &token, .start = start, .poll = poll };

fn start(_: *anyopaque, a: Allocator, cap: []const u8, args: []const u8) Allocator.Error!platform.Res(u32) {
    assert(std.mem.eql(u8, cap, deck.CAPABILITY));
    const v = std.json.parseFromSliceLeaky(std.json.Value, a, args, .{}) catch
        return .{ .err = "bad request" };
    const dir = v.object.get("dir").?.string;
    var env = std.testing.environ.createMap(a) catch return error.OutOfMemory;
    const ctx: platform.Context = .{ .io = std.testing.io, .gpa = std.testing.allocator, .environ = &env };
    var out = try platform.process.spawn(&ctx, dir, &.{ "sh", "deck.py" }, "", &.{});
    defer out.deinit(ctx.gpa);
    const trimmed = std.mem.trim(u8, out.bytes, " \r\n");
    const at = if (std.mem.lastIndexOfScalar(u8, trimmed, '\n')) |i| i + 1 else 0;
    var text: std.ArrayList(u8) = .empty;
    try text.print(a, "{{\"exit\":{d},\"why\":", .{out.status});
    try json.writeStr(trimmed[at..@min(trimmed.len, at + 300)], a, &text);
    try text.append(a, '}');
    const ticket = next;
    next += 1;
    @memcpy(answers[ticket % SLOTS][0..text.items.len], text.items);
    lens[ticket % SLOTS] = @intCast(text.items.len);
    return .{ .ok = ticket };
}

fn poll(_: *anyopaque, a: Allocator, _: []const u8, ticket: u32) Allocator.Error!?platform.Res([]const u8) {
    return .{ .ok = try a.dupe(u8, answers[ticket % SLOTS][0..lens[ticket % SLOTS]]) };
}
