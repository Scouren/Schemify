//! The host-written netlist tools: `netlist.translate` and `netlist.to_script` are core rows that
//! ask the plugin providing the capability of the same name (the netlist engine, SPRack:
//! `netlist.translate`, `netlist.to_script` of `toolcenter.row.CAPABILITIES`) through the plugin
//! door, never a Python of their own. The input is data only: the project file is resolved through
//! `reads.resolve` and its absolute path sent; the plugin reads it and answers with the deck or
//! script and SPRack's report. Same trust as netlisting (effect `read`): no ask, no `agent_python`.
//!
//! The rows are `long`: the call answers `{task, state: running}` and the plugin's job runs as a
//! `jobs_plugin` job (never blocking the frame); the task's answer is the plugin's result JSON. An
//! `Unsupported` that SPRack raises is the task's error and names the construct it cannot write;
//! nothing of a child's raw text is pasted as a deck.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const toolcenter = @import("../../../entity/toolcenter/toolcenter.zig");
const json = @import("../../../entity/json/json.zig");
const platform = @import("../../platform/platform.zig");
const call_mod = @import("call.zig");
const jobs_plugin = @import("jobs_plugin.zig");
const provider = @import("provider.zig");
const reads = @import("reads.zig");
const Harness = call_mod.Harness;
const Reply = call_mod.Reply;
const Tool = toolcenter.Tool;
const Args = toolcenter.Args;

/// Starts the job of core row `t` when it is one of the netlist tools; null for any other row.
pub fn start(h: *Harness, a: Allocator, t: *const Tool, args: Args) Allocator.Error!?Reply {
    const translate = std.mem.eql(u8, t.name, "netlist.translate");
    if (!translate and !std.mem.eql(u8, t.name, "netlist.to_script")) return null;
    const found = provider.find(h, t.name) orelse return .{ .err = try std.fmt.allocPrint(
        a,
        "{s}: no plugin provides {s} (the person turns the netlist engine on in the Store)",
        .{ t.name, t.name },
    ) };
    const door = h.ports.plugin orelse return .{ .err = try std.fmt.allocPrint(
        a,
        "{s}: the plugin host is not running",
        .{t.name},
    ) };
    if (door.start == null or door.poll == null) return .{ .err = "the plugin door cannot start jobs" };
    const rel = args.str("path");
    const abs = switch (try reads.resolve(h, a, rel)) {
        .ok => |p| p,
        .err => |e| return .{ .err = e },
    };
    if (!platform.fs.exists(h.ports.ctx.?.io, abs)) {
        return .{ .err = try std.fmt.allocPrint(a, "{s}: no such file", .{rel}) };
    }
    var body: std.ArrayList(u8) = .empty;
    try body.appendSlice(a, "{\"path\":");
    try json.writeStr(abs, a, &body);
    try body.appendSlice(a, ",\"from\":");
    try json.writeStr(args.str("from"), a, &body);
    if (translate) {
        try body.appendSlice(a, ",\"to\":");
        try json.writeStr(args.str("to"), a, &body);
        try body.appendSlice(a, ",\"strict\":");
        if (args.optStr("strict")) |s| try json.writeStr(s, a, &body) else try body.appendSlice(a, "null");
    }
    try body.append(a, '}');
    return try jobs_plugin.start(h, a, &found.tool, door, found.package, body.items);
}
