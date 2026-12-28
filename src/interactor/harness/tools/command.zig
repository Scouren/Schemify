//! The `runs command` executors: `commands.run` and the rows that name their command
//! (`sim.cancel`). The command goes through the editor's own dispatch as `Caller.agent`, so
//! dispatch's consent rules apply a second time after the harness's gate (a `needs_user` command, a
//! settings write, a user command are refused there too). The outcome is the status line the
//! command left; the substring contract makes a refusal an error the model reads.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const json = @import("../../../entity/json/json.zig");
const toolcenter = @import("../../../entity/toolcenter/toolcenter.zig");
const commands = @import("../../../entity/commands/cmd.zig");
const ports = @import("ports.zig");
const call_mod = @import("call.zig");
const jobs = @import("jobs.zig");
const python_run = @import("python_run.zig");
const Harness = call_mod.Harness;
const Reply = call_mod.Reply;
const Tool = toolcenter.Tool;
const Args = toolcenter.Args;

/// Status texts that mean the command did not run.
const REFUSED = [_][]const u8{
    "needs you",
    "not available",
    "only from",
    "runs only for you",
    "answers only",
    "needs a .shbench file",
};

pub fn run(h: *Harness, a: Allocator, t: *const Tool, args: Args) Allocator.Error!Reply {
    const door = h.ports.door orelse return .{ .err = try std.fmt.allocPrint(
        a,
        "{s}: needs the editor, which this harness run has not",
        .{t.name},
    ) };
    const is_run = std.mem.eql(u8, t.name, "commands.run");
    const name = if (is_run) args.str("name") else t.cmd().?.name();
    const arg = if (is_run or t.source == .command) args.optStr("arg") orelse "" else "";
    assert(name.len > 0);
    if (std.mem.eql(u8, name, "script.run")) _ = try python_run.pdkRoot(h, a); // as `exec.plugin`
    const status = try door.run(door.ctx, name, arg);
    // The agent's own runs are its jobs, not the editor's: Cancel means both.
    if (std.mem.eql(u8, name, "sim.cancel")) {
        const n = jobs.cancelSims(h);
        if (n > 0) return .{ .done = try std.fmt.allocPrint(
            a,
            "{{\"command\":\"sim.cancel\",\"status\":\"cancelling {d} of your runs\"}}",
            .{n},
        ) };
    }
    for (REFUSED) |r| if (std.mem.indexOf(u8, status, r) != null) {
        return .{ .err = try a.dupe(u8, status) };
    };
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "{\"command\":");
    try json.writeStr(name, a, &out);
    try out.appendSlice(a, ",\"status\":");
    try json.writeStr(if (status.len == 0) "ok" else status, a, &out);
    try out.append(a, '}');
    return .{ .done = out.items };
}

/// The command door over an editor: `editor` is `@import("../../commands/editor.zig")`, passed by
/// the caller so this module never imports it. Pinned: the door points at the value.
pub fn EditorDoor(comptime editor: type) type {
    return struct {
        e: *editor.Editor,
        reqs: *editor.apply.Reqs,

        const Self = @This();

        pub fn door(d: *Self) ports.Door {
            return .{ .ctx = d, .run = runIt, .resolve = resolveIt };
        }

        fn runIt(ctx: *anyopaque, name: []const u8, arg: []const u8) Allocator.Error![]const u8 {
            const d: *Self = @ptrCast(@alignCast(ctx));
            assert(name.len > 0);
            // A command that says nothing must not answer with the line before it.
            try d.e.say("");
            _ = try editor.dispatch.dispatch(d.e, d.reqs, name, arg, "", .agent);
            if (d.reqs.items.len > 0) _ = try editor.apply.applyReqs(d.e, d.reqs);
            return d.e.status();
        }

        fn resolveIt(ctx: *anyopaque, name: []const u8) ?commands.Cmd {
            const d: *Self = @ptrCast(@alignCast(ctx));
            return switch (d.e.commands.resolveArg(name)[0]) {
                .core => |c| c,
                else => null,
            };
        }
    };
}
