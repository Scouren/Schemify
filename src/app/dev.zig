//! Dev builds' frame hooks: `SCHEMIFY_DEV_IMAGES` and `SCHEMIFY_DEV_CALLS` run agent tools
//! through the chat's door on set frames of the first seconds and log the replies
//! (`SCHEMIFY_DEV_PROMPT` and `SCHEMIFY_DEV_LOG`, the chat's own hooks, are in README
//! "Following an agent session in the GUI").

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

const Screen = @import("../app.zig").Screen;

/// The drawn frame `Screen.dev_images` fires on.
pub const DEV_FRAME = 12;

/// Reads the two hooks' variables.
pub fn fromEnv(s: *Screen, env: *const std.process.Environ.Map) void {
    s.dev_images = env.get("SCHEMIFY_DEV_IMAGES") orelse "";
    s.dev_calls = env.get("SCHEMIFY_DEV_CALLS") orelse "";
}

/// Fires `dev_images` and `dev_calls` on their frames (see the fields).
pub fn devHooks(s: *Screen) void {
    if (s.dev_images.len == 0 and s.dev_calls.len == 0) return;
    if (s.dev_frames == DEV_FRAME + 21) return;
    s.dev_frames += 1;
    assert(s.dev_frames <= DEV_FRAME + 21);
    if (s.dev_images.len > 0 and s.dev_frames == DEV_FRAME) devImages(s);
    if (s.dev_calls.len > 0 and s.dev_frames == DEV_FRAME + 20) devCalls(s);
}

fn devImages(s: *Screen) void {
    var arena: std.heap.ArenaAllocator = .init(s.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const fmt = "{{\"cell\":\"{s}\"}}";
    const doc_args = std.fmt.allocPrint(a, fmt, .{s.dev_images}) catch return;
    const calls = [2][2][]const u8{ .{ "ui.screenshot", "{}" }, .{ "doc.image", doc_args } };
    agentCalls(s, a, "SCHEMIFY_DEV_IMAGES", &calls);
}

fn devCalls(s: *Screen) void {
    var arena: std.heap.ArenaAllocator = .init(s.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var calls: std.ArrayList([2][]const u8) = .empty;
    var lines = std.mem.splitScalar(u8, s.dev_calls, '\n');
    while (lines.next()) |line| {
        const sp = std.mem.indexOfScalar(u8, line, ' ') orelse continue;
        calls.append(a, .{ line[0..sp], line[sp + 1 ..] }) catch return;
    }
    agentCalls(s, a, "SCHEMIFY_DEV_CALLS", calls.items);
}

/// Runs `calls` (tool, json args) through the agent's door, every ask answered yes, and
/// logs each reply under `tag`; `a` holds the replies.
fn agentCalls(s: *Screen, a: Allocator, tag: []const u8, calls: []const [2][]const u8) void {
    assert(tag.len > 0);
    const c = s.chat orelse return;
    c.h.ports.unattended = .yes;
    defer c.h.ports.unattended = .person;
    for (calls) |call| {
        const r = c.h.call(a, call[0], call[1]) catch return;
        std.log.info("{s} {s}: {s}", .{ tag, call[0], r.content(a) catch "?" });
    }
}
