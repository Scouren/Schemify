//! The deck step through a package's warm child: the runner never
//! starts Python. It asks whatever plugin provides capability `netlist.emit` to run a job's
//! `deck.py` (SPRack's script of the netlist) and write `netlist.cir` beside it; the plugin
//! keeps SPRack imported between jobs. A `Door` is the two calls the runner needs, a ticket
//! out and a poll each frame, so Simulate never blocks. The app's door is the plugin bridge
//! (`app.zig`, by `Dynamic.provider`); `Headless` is a plugin host of its own for the CLI and
//! the tests, which have no bridge: it finds the provider among the shipped built-ins under
//! the Python directories, by the capability, not by name.
//!
//! Failure: allocation failure is the only error; a missing or dead plugin is a refusal text.
// tidy: allow-file(allocation-in-loop, missing-reserve) cold: a handful of plugin directories

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const json = @import("../../entity/json/json.zig");
const platform = @import("../platform/platform.zig");
const process = @import("../plugin/process/process.zig");
const toolcenter = @import("../../entity/toolcenter/toolcenter.zig");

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

/// A plugin host of the run's own, where there is no bridge (the CLI, the tests): the built-in
/// plugin that provides `CAPABILITY`, found under the Python directories and started once.
pub const Headless = struct {
    gpa: Allocator,
    host: *process.Host,
    /// The provider's tool name (in `names`).
    tool: []const u8,
    names: std.heap.ArenaAllocator,

    /// Starts the provider found under `python_path` for the project at `root`, its sandbox
    /// also reading `ro` (a user simulator's `.spgrammar`); the refusal text when there is
    /// none or it does not start.
    pub fn start(
        ctx: *const platform.Context,
        root: []const u8,
        python_path: []const []const u8,
        ro: []const []const u8,
    ) Allocator.Error!platform.Res(*Headless) {
        assert(root.len > 0);
        const gpa = ctx.gpa;
        var scratch: std.heap.ArenaAllocator = .init(gpa);
        defer scratch.deinit();
        const found = (try find(ctx, scratch.allocator(), python_path)) orelse return .{
            .err = "no plugin provides `netlist.emit` (the deck step runs in a plugin: " ++
                "`zig build python` installs the built-in one)",
        };
        const h = try gpa.create(Headless);
        errdefer gpa.destroy(h);
        h.* = .{
            .gpa = gpa,
            .host = try process.Host.create(gpa, ctx.io, root, ctx.environ),
            .tool = "",
            .names = .init(gpa),
        };
        errdefer h.deinit();
        const names = h.names.allocator();
        h.tool = try names.dupe(u8, found.tool);
        var add = found.add;
        const paths = try names.alloc([]const u8, ro.len);
        for (paths, ro) |*o, r| o.* = try names.dupe(u8, r);
        add.ro = paths;
        if (try h.host.add(add)) |why| {
            const text = try std.fmt.allocPrint(gpa, "the deck plugin does not start: {s}", .{why});
            h.deinit();
            return .{ .err = text };
        }
        return .{ .ok = h };
    }

    /// Stops the plugin and frees the host.
    pub fn deinit(h: *Headless) void {
        h.host.destroy();
        h.names.deinit();
        h.gpa.destroy(h);
    }

    /// The door over this host.
    pub fn door(h: *Headless) Door {
        return .{ .ctx = h, .start = begin, .poll = poll };
    }

    fn begin(ctx: *anyopaque, a: Allocator, cap: []const u8, args: []const u8) Allocator.Error!platform.Res(u32) {
        const h: *Headless = @ptrCast(@alignCast(ctx));
        _ = a;
        assert(std.mem.eql(u8, cap, CAPABILITY)); // the one capability this host was made for
        return h.host.startTool(0, h.tool, args);
    }

    fn poll(ctx: *anyopaque, a: Allocator, cap: []const u8, ticket: u32) Allocator.Error!?platform.Res([]const u8) {
        const h: *Headless = @ptrCast(@alignCast(ctx));
        assert(std.mem.eql(u8, cap, CAPABILITY));
        return h.host.pollTool(a, 0, ticket);
    }
};

const Found = struct { add: process.Add, tool: []const u8 };

/// The manifest lines of a package with a warm child that the start needs (`schemify.project`).
const Manifest = struct {
    prefix: []const u8 = "",
    tools: []const u8 = "",
    argv: []const []const u8 = &.{},
    grants: []const []const u8 = &.{},
};

fn manifest(a: Allocator, text: []const u8) Allocator.Error!?Manifest {
    var m: Manifest = .{};
    var grants: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    // Bounded by the file's lines.
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (std.mem.startsWith(u8, line, "prefix ")) m.prefix = std.mem.trim(u8, line["prefix ".len..], " ");
        if (std.mem.startsWith(u8, line, "tools ")) m.tools = std.mem.trim(u8, line["tools ".len..], " ");
        if (std.mem.startsWith(u8, line, "grant ")) {
            try grants.append(a, std.mem.trim(u8, line["grant ".len..], " "));
        }
        if (!std.mem.startsWith(u8, line, "child ")) continue;
        var words: std.ArrayList([]const u8) = .empty;
        var w = std.mem.tokenizeScalar(u8, line["child ".len..], ' ');
        while (w.next()) |x| try words.append(a, x);
        m.argv = words.items;
    }
    m.grants = grants.items;
    const whole = m.prefix.len > 0 and m.tools.len > 0 and m.argv.len > 0;
    return if (whole) m else null;
}

/// The first `<dir>/<name>_plugin` package under `python_path` that is a process plugin with a
/// tool row providing `CAPABILITY`; its start and the tool's name (texts in `a`).
fn find(ctx: *const platform.Context, a: Allocator, python_path: []const []const u8) Allocator.Error!?Found {
    for (python_path) |py| {
        for (try platform.fs.children(ctx.io, a, py)) |entry| {
            const suffix = "_plugin";
            if (!std.mem.endsWith(u8, entry, suffix)) continue;
            const dir = try std.fs.path.join(a, &.{ py, entry });
            const text = switch (try platform.fs.read(ctx.io, a, try std.fs.path.join(a, &.{ dir, "schemify.project" }))) {
                .ok => |bytes| bytes,
                .err => continue,
            };
            const m = (try manifest(a, text)) orelse continue;
            const tools = switch (try platform.fs.read(ctx.io, a, try std.fs.path.join(a, &.{ dir, m.tools }))) {
                .ok => |bytes| bytes,
                .err => continue,
            };
            var dyn: toolcenter.Dynamic = .empty;
            defer dyn.deinit(ctx.gpa);
            switch (try dyn.add(ctx.gpa, 0, tools, .read)) {
                .ok => {},
                .rejected => continue,
            }
            const row = dyn.provider(CAPABILITY) orelse continue;
            return .{
                .tool = try a.dupe(u8, row.name),
                .add = .{
                    .name = entry[0 .. entry.len - suffix.len],
                    .prefix = m.prefix,
                    .argv = m.argv,
                    .dir = dir,
                    .pydir = py,
                    .tools = tools,
                    .grants = m.grants, // its sandbox
                    .consented = true, // a built-in the app ships
                },
            };
        }
    }
    return null;
}

test "a plugin manifest gives its start" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const text = "schemify 1 project\n\nplugin x path pyshim.wasm\n  child python3 plugin.py\n" ++
        "  prefix x\n  tools tools.records\n  grant write_project\n";
    const m = (try manifest(arena.allocator(), text)).?;
    try std.testing.expectEqualStrings("x", m.prefix);
    try std.testing.expectEqual(@as(usize, 2), m.argv.len);
    try std.testing.expectEqualStrings("write_project", m.grants[0]);
    try std.testing.expect(try manifest(arena.allocator(), "plugin x path y.wasm\n") == null);
}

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
