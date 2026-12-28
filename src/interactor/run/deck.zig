//! The deck step: the runner asks the netlist engine (`engine.zig`) to run a job's `deck.py`
//! (SPRack's script of the netlist) and write `netlist.cir` beside it. A `Door` is the two calls
//! the runner needs, a ticket out and a poll each frame, so Simulate never blocks. The app's door
//! is the plugin bridge, where the engine runs beside the plugins (`app/doors.zig`); `Headless` is
//! an engine of its own for the CLI and the tests, which have no bridge.
//!
//! Failure: allocation failure is the only error; a missing or dead engine is a refusal text.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const json = @import("../../entity/json/json.zig");
const platform = @import("../platform/platform.zig");
const process = @import("../plugin/process/process.zig");
const engine = @import("engine.zig");

/// The capability the deck step asks for.
pub const CAPABILITY = "netlist.emit";

/// How the runner reaches the provider of `cap`: `start` sends the JSON `args` and gives a
/// ticket (or why not), `poll` gives the answer once it came.
pub const Door = struct {
    ctx: *anyopaque,
    start: *const fn (
        ctx: *anyopaque,
        a: Allocator,
        cap: []const u8,
        args: []const u8,
    ) Allocator.Error!platform.Res(u32),
    poll: *const fn (
        ctx: *anyopaque,
        a: Allocator,
        cap: []const u8,
        ticket: u32,
    ) Allocator.Error!?platform.Res([]const u8),
};

/// The request of `netlist.emit`: the job directory and the module directories put first on
/// the deck's `sys.path`.
pub fn request(a: Allocator, dir: []const u8, python_path: []const []const u8) Allocator.Error![]const u8 {
    assert(dir.len > 0);
    var o: std.ArrayList(u8) = .empty;
    try o.appendSlice(a, "{\"dir\":");
    try json.writeStr(dir, a, &o);
    try o.appendSlice(a, ",\"python_path\":[");
    for (python_path, 0..) |p, i| {
        if (i > 0) try o.append(a, ',');
        try json.writeStr(p, a, &o);
    }
    try o.appendSlice(a, "]}");
    return o.items;
}

/// What the deck did: its exit code and the last line of its output.
pub const Answer = struct { exit: i64, why: []const u8 };

/// The plugin's answer text parsed (`why` in `a`); null when it is not the shape.
pub fn answer(a: Allocator, text: []const u8) Allocator.Error!?Answer {
    const v = std.json.parseFromSliceLeaky(std.json.Value, a, text, .{}) catch return null;
    if (v != .object) return null;
    const code = v.object.get("exit") orelse return null;
    const why = v.object.get("why") orelse return null;
    if (code != .integer or why != .string) return null;
    return .{ .exit = code.integer, .why = why.string };
}

/// An engine of the run's own, where there is no bridge (the CLI, the tests), started once.
pub const Headless = struct {
    gpa: Allocator,
    host: *process.Host,
    texts: std.heap.ArenaAllocator,

    /// Starts the engine found under `python_path` for the project at `root`, its sandbox also
    /// reading `ro` (a user simulator's `.spgrammar`); the refusal text when it is not there or
    /// does not start.
    pub fn start(
        ctx: *const platform.Context,
        root: []const u8,
        python_path: []const []const u8,
        ro: []const []const u8,
    ) Allocator.Error!platform.Res(*Headless) {
        assert(root.len > 0);
        const gpa = ctx.gpa;
        const h = try gpa.create(Headless);
        h.* = .{ .gpa = gpa, .host = undefined, .texts = .init(gpa) };
        errdefer {
            h.texts.deinit();
            gpa.destroy(h);
        }
        const a = h.texts.allocator();
        const paths = try a.alloc([]const u8, ro.len);
        for (paths, ro) |*o, r| o.* = try a.dupe(u8, r);
        const add = try engine.child(ctx, a, python_path, paths) orelse {
            h.texts.deinit();
            gpa.destroy(h);
            return .{ .err = "the netlist engine is not installed (`zig build python`)" };
        };
        h.host = try process.Host.create(gpa, ctx.io, root, ctx.environ);
        errdefer h.host.destroy();
        const why = try h.host.add(add) orelse return .{ .ok = h };
        const text = try std.fmt.allocPrint(gpa, "the netlist engine does not start: {s}", .{why});
        h.deinit();
        return .{ .err = text };
    }

    /// Stops the engine and frees the host.
    pub fn deinit(h: *Headless) void {
        h.host.destroy();
        h.texts.deinit();
        h.gpa.destroy(h);
    }

    /// Starts a project script with the JSON `args` of `script.run`, as long as it takes; its
    /// ticket (`host.pollTool`).
    pub fn script(h: *Headless, args: []const u8) Allocator.Error!platform.Res(u32) {
        return h.host.startToolFor(0, engine.SCRIPT, args, std.math.maxInt(u32));
    }

    /// The door over this host.
    pub fn door(h: *Headless) Door {
        return .{ .ctx = h, .start = begin, .poll = poll };
    }

    fn begin(ctx: *anyopaque, a: Allocator, cap: []const u8, args: []const u8) Allocator.Error!platform.Res(u32) {
        const h: *Headless = @ptrCast(@alignCast(ctx));
        _ = a;
        assert(std.mem.eql(u8, cap, CAPABILITY)); // the one capability this host was made for
        return h.host.startTool(0, engine.NETLIST, args);
    }

    fn poll(ctx: *anyopaque, a: Allocator, cap: []const u8, ticket: u32) Allocator.Error!?platform.Res([]const u8) {
        const h: *Headless = @ptrCast(@alignCast(ctx));
        assert(std.mem.eql(u8, cap, CAPABILITY));
        return h.host.pollTool(a, 0, ticket);
    }
};

test "the request names the directory and the module directories" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const text = try request(a, "/p/.schemify/runs/x/0", &.{ "/w", "/s" });
    try std.testing.expectEqualStrings(
        "{\"dir\":\"/p/.schemify/runs/x/0\",\"python_path\":[\"/w\",\"/s\"]}",
        text,
    );
    const got = (try answer(a, "{\"exit\":1,\"why\":\"boom\"}")).?;
    try std.testing.expectEqual(@as(i64, 1), got.exit);
    try std.testing.expect(try answer(a, "{\"exit\":\"x\"}") == null);
}
