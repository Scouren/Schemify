//! The one `switch (row.runs)`: each runner's executor (the texts of a refused call are
//! `consent.zig`'s). A row whose executor has not landed answers
//! `<name>: not available in this build yet`; it is never a silent success.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const toolcenter = @import("../../../entity/toolcenter/toolcenter.zig");
const call_mod = @import("call.zig");
const reply = @import("reply.zig");
const local = @import("local.zig");
const provider = @import("provider.zig");
const command = @import("command.zig");
const reads = @import("reads.zig");
const edit = @import("edit.zig");
const jobs = @import("jobs.zig");
const packages = @import("packages.zig");
const config_tools = @import("config.zig");
const python_run = @import("python_run.zig");
const net = @import("net.zig");
const Harness = call_mod.Harness;
const Reply = call_mod.Reply;
const Tool = toolcenter.Tool;
const Args = toolcenter.Args;

/// Runs row `t`'s executor (the gate already allowed it).
pub fn run(h: *Harness, a: Allocator, t: *const Tool, args: Args) Allocator.Error!Reply {
    assert(t.name.len > 0);
    return switch (t.runs) {
        .harness => local.run(h, a, t, args),
        .command => command.run(h, a, t, args),
        .reads => reads.run(h, a, t, args),
        .edit => edit.run(h, a, t, args),
        .job => jobs.start(h, a, t, args),
        .packages => packages.run(h, a, t, args),
        .config => config_tools.run(h, a, t, args),
        .plugin => plugin(h, a, t, args),
        .python => python_run.run(h, a, t, args),
        .net => net.run(h, a, t, args),
        .cli => reply.notYet(a, t.name),
    };
}

/// A package row that runs in its plugin: the arguments go verbatim through the plugin host's door;
/// the answer comes back as the package's data.
fn plugin(h: *Harness, a: Allocator, t: *const Tool, args: Args) Allocator.Error!Reply {
    assert(t.runs == .plugin);
    if (providerRefusal(t)) |core| return .{
        .err = try std.fmt.allocPrint(a, "{s}: call {s} instead", .{ t.name, core }),
    };
    // A project script may read the kit: fingerprinted first, as python.run does, so what it
    // prints or writes of it is scrubbed from what the agent reads.
    if (t.provides.len > 0) _ = try python_run.pdkRoot(h, a);
    const door = h.ports.plugin orelse return reply.notYet(a, t.name);
    const package = switch (t.source) {
        .package => |p| p,
        else => {
            if (std.mem.eql(u8, t.name, "netlist.import")) {
                return @import("netlist_import.zig").run(h, a, args);
            }
            return reply.notYet(a, t.name); // a core row with a plugin runner: none else yet
        },
    };
    var text: std.ArrayList(u8) = .empty;
    try @import("../../../entity/json/json.zig").write(args.tree, args.node, a, &text);
    if (t.long and door.start != null) {
        return @import("jobs_plugin.zig").start(h, a, t, door, package, text.items);
    }
    return switch (try provider.call(h, a, door, package, t.name, text.items)) {
        .ok => |d| .{ .done = d },
        .err => |e| .{ .err = try std.fmt.allocPrint(a, "{s}: {s}", .{ t.name, e }) },
    };
}

/// What to call instead of provider row `t`; null when `t` is the model's to call.
pub fn providerRefusal(t: *const Tool) ?[]const u8 {
    if (t.provides.len == 0 or std.mem.eql(u8, t.provides, "script.run")) return null;
    return coreOf(t.provides);
}

/// A capability, and the core tool the model calls for it: that one checks the arguments and keeps
/// the evidence its provider does not.
const CORE = [_][2][]const u8{
    .{ "layout.check", "layout.drc, layout.lvs, layout.erc or layout.pex" },
    .{ "layout.view", "layout.open" },
    .{ "layout.compare", "Review geometry in the chat or the Layout view" },
    .{ "netlist.emit", "sim.run" },
    .{ "netlist.translate", "netlist.translate" },
    .{ "netlist.to_script", "netlist.to_script" },
    .{ "netlist.read", "netlist.import" },
    .{ "sim.catalogue", "sim.list" },
    .{ "sim.run", "sim.run" },
    .{ "draw", "netlist.draw" },
};

fn coreOf(cap: []const u8) []const u8 {
    for (CORE) |r| if (std.mem.eql(u8, r[0], cap)) return r[1];
    assert(std.mem.startsWith(u8, cap, "pdk."));
    return "a pdk tool (pdk.list, or the Store's PDKs tab with the person)";
}

/// The capability core tool `name` asks a plugin for first; null when it asks for none.
pub fn capabilityOf(name: []const u8) ?[]const u8 {
    for (CORE) |r| if (std.mem.eql(u8, r[1], name)) return r[0];
    return null;
}

/// See `provider.learn` (a long job learns when its answer comes, `jobs_plugin.zig`).
pub const learnReads = provider.learn;
