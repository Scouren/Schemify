//! The `runs packages` executors: `store.install`, `store.update`, `store.remove`,
//! `packages.enable`. The gate has already asked the person (effect `install` asks, and never
//! becomes allow); the call then goes through the app's store (`Ports.store`), whose own dialog
//! asks for a plugin's grants or a wrapper's consent (`run_python`, `run_tools`) before anything
//! installs, exactly as the person's click would. The harness never writes a grant. A door with
//! `start` (the app's) answers over frames: the reply is a task (`jobs.startStore`) and
//! `task.status` carries the outcome.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const json = @import("../../../entity/json/json.zig");
const toolcenter = @import("../../../entity/toolcenter/toolcenter.zig");
const call_mod = @import("call.zig");
const ports = @import("ports.zig");
const jobs = @import("jobs.zig");
const reads_store = @import("reads_store.zig");
const Harness = call_mod.Harness;
const Reply = call_mod.Reply;
const Tool = toolcenter.Tool;
const Args = toolcenter.Args;

/// Runs a store row after the person's yes; the store's dialog asks for grants next.
pub fn run(h: *Harness, a: Allocator, t: *const Tool, args: Args) Allocator.Error!Reply {
    assert(t.runs == .packages);
    assert(t.effect == .install);
    const store = h.ports.store orelse return reads_store.unwired(a, t.name);
    const verb: ports.Store.Verb = if (eql(t.name, "store.install"))
        .install
    else if (eql(t.name, "store.update"))
        .update
    else if (eql(t.name, "store.remove")) .remove else .enable;
    const kind = if (verb == .enable) "" else args.str("kind");
    const arg = switch (verb) {
        .install => args.optStr("version") orelse "",
        .enable => args.str("on"),
        .update, .remove, .list, .info => "",
    };
    const name = args.str("name");
    if (store.start != null) {
        return jobs.startStore(h, a, .{
            .tool = t.name,
            .verb = verb,
            .kind = kind,
            .name = name,
            .arg = arg,
        });
    }
    const said = switch (try store.run(store.ctx, a, verb, kind, name, arg)) {
        .ok => |s| s,
        .err => |e| return .{ .err = try std.fmt.allocPrint(a, "{s}: {s}", .{ t.name, e }) },
    };
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "{\"name\":");
    try json.writeStr(name, a, &out);
    try out.appendSlice(a, ",\"status\":");
    try json.writeStr(said, a, &out);
    try out.append(a, '}');
    return .{ .done = out.items };
}

fn eql(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
}
