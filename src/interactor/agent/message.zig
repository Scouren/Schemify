//! What a conversation's message to the program is made of: a command of the program's own as the
//! person typed it, or their words with the skills they name and the pane's mode; and the question
//! how much of their plan is used. Allocation failure is the only error.

const std = @import("std");
const Allocator = std.mem.Allocator;
const agents = @import("../../entity/agent/agents.zig");
const harness = @import("../harness/harness.zig");
const Thread = @import("thread.zig").Thread;

/// Whether `text` begins with a command of the program's that is none of Schemify's own, of a
/// skill's or of a plugin's.
pub fn isTheirs(c: *Thread, text: []const u8) Allocator.Error!bool {
    const x = commandOf(c, text) orelse return false;
    if (harness.compose.parse(text) != .plain) return false;
    var arena: std.heap.ArenaAllocator = .init(c.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    if (try harness.skills.find(c.h, a, x.name) != null) return false;
    const plugins = if (c.h.ports.plugins) |p| try p.list(p.ctx, a) else &.{};
    for (plugins) |p| if (std.mem.eql(u8, p.name, x.name)) return false;
    return true;
}

/// The program's command that `text` begins with.
pub fn commandOf(c: *const Thread, text: []const u8) ?agents.Command {
    const word = harness.compose.token(text, 0) orelse return null;
    if (word.sort != .slash) return null;
    const all = if (c.commands.len > 0) c.commands else c.lent;
    for (all) |x| if (std.mem.eql(u8, x.name, word.word)) return x;
    return null;
}

/// Asks the program how much of the plan is used: after a turn, which used some.
pub fn askUsage(c: *Thread) Allocator.Error!void {
    const x = c.cli orelse return;
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(c.gpa);
    try c.driver.usage(c.gpa, &out);
    if (out.items.len > 0) try x.send(out.items);
}

/// What a message says besides the person's words: the skills they name, and the pane's mode.
pub fn framing(c: *Thread, text: []const u8) Allocator.Error!void {
    var arena: std.heap.ArenaAllocator = .init(c.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const plugins = if (c.h.ports.plugins) |p| try p.list(p.ctx, a) else &.{};
    var at: usize = 0;
    while (at < text.len) {
        const word = harness.compose.token(text, at) orelse {
            at += 1;
            continue;
        };
        at = word.end;
        if (word.sort != .slash) continue;
        const name = std.mem.trimEnd(u8, word.word, ".,;:!?)");
        if (try harness.skills.find(c.h, a, name)) |s| if (s.called()) {
            var said: std.ArrayList(u8) = .empty;
            try harness.skills.block(a, &said, s, harness.skills.argsOf(text, s.name));
            try c.sent.print(c.gpa, "\n\n{s}", .{said.items});
            continue;
        };
        for (plugins) |p| if (p.skill.len > 0 and std.mem.eql(u8, p.name, name)) {
            const words = try harness.skills.scrubbed(c.h, a, p.skill);
            var said: std.ArrayList(u8) = .empty;
            try harness.skills.block(a, &said, .{
                .name = name,
                .source = .plugin,
                .text = words,
            }, "");
            try c.sent.print(c.gpa, "\n\n{s}", .{said.items});
        };
    }
    var more: std.ArrayList(u8) = .empty;
    try harness.plan.framing(c.h, a, &more);
    if (more.items.len > 0) try c.sent.print(c.gpa, "\n\n[{s}]", .{more.items});
    if (c.h.ports.ask_mode) try c.sent.appendSlice(c.gpa, "\n\n[Mode: Ask. Answer from " ++
        "reads only: the app refuses any tool that is not a read.]");
}
