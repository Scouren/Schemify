//! When the children of packages start (`packs.zig`, `process/starts.zig`): none with the window;
//! one asked for (`lazy = false`) after the first frame, one that waits for an event at that event,
//! the app's own that takes a moment once the window is left alone, any other at its first use.
//! Children of `sh`; skips elsewhere than on Linux.
// tidy: allow-file(missing-assertion) tests: the expect* calls are the checks

const std = @import("std");
const t = std.testing;
const packages = @import("../../packages/packages.zig");
const platform = @import("../../platform/platform.zig");
const hosts = @import("test_host.zig");
const bridge = @import("bridge.zig");
const snapshot = @import("snapshot.zig");

const gpa = t.allocator;
const World = hosts.World;

/// The spec of a package `name` under `base`, `more` in its manifest, whose child says hello and
/// writes down what else it is sent.
fn package(
    a: std.mem.Allocator,
    tmp: *t.TmpDir,
    base: []const u8,
    name: []const u8,
    more: []const u8,
) !packages.PackSpec {
    try tmp.dir.createDirPath(t.io, name);
    const sh = try std.fmt.allocPrint(a, "read h\necho '{{\"abi\":1,\"prefix\":\"{s}\"," ++
        "\"functions\":[],\"events\":[\"saved\"]}}'\ncat >> seen.log\n", .{name});
    const manifest = try std.fmt.allocPrint(a, "schemify 1 project\n\nplugin {s} " ++
        "path pyshim.wasm\n  child /bin/sh plugin.sh\n  prefix {s}\n{s}  grant spawn:sh\n", .{
        name, name, more,
    });
    for ([_][2][]const u8{ .{ "plugin.sh", sh }, .{ "schemify.project", manifest } }) |f| {
        const path = try std.fs.path.join(a, &.{ name, f[0] });
        try tmp.dir.writeFile(t.io, .{ .sub_path = path, .data = f[1] });
    }
    return .{
        .name = name,
        .source = .{ .path = try std.fs.path.join(a, &.{ base, name }) },
        .grant = &.{"spawn:sh"},
    };
}

test "no child starts with the window: each has its moment" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    var env = try t.environ.createMap(a);
    const ctx: platform.Context = .{ .io = t.io, .gpa = gpa, .environ = &env };
    var w: World = undefined;
    try w.initWith(.{ .load = false, .root = base });
    defer w.deinit();
    w.b.io.ctx = &ctx;
    const use = 0;
    const eager = 1;
    const spec_event = 2;
    const own_event = 3;
    var specs = [_]packages.PackSpec{
        try package(a, &tmp, base, "use", ""),
        try package(a, &tmp, base, "eager", ""),
        try package(a, &tmp, base, "spec", ""),
        try package(a, &tmp, base, "own", "  event saved\n"),
    };
    specs[eager].eager = true;
    specs[spec_event].lazy_event = &.{.saved};
    const paths: packages.Paths = .{ .pack = "/none", .lock = "/none", .git = "git" };
    var notes: std.ArrayList([]const u8) = .empty;
    const src: bridge.Bridge.Sources = .{ .specs = &specs, .paths = &paths, .notes = &notes };
    try t.expectEqual(4, try w.b.enableProcesses(&ctx, a, base, src));
    const h = w.b.procs.?;
    const runs = struct {
        fn f(host: *@TypeOf(h.*), i: usize) bool {
            return host.plugins.items[i].worker.alive();
        }
    }.f;
    // The app's own that takes a moment (the netlist engine).
    w.b.packs.items[use].pkg.start = .idle;
    w.b.packs.items[use].due = true;

    try w.frame(5000);
    for (0..4) |i| try t.expect(!runs(h, i));
    try t.expectEqual(0, w.b.wake(5000).timer_ms.?); // the next frame is due at once
    try w.frame(5001);
    try t.expect(runs(h, eager));
    for ([_]usize{ use, spec_event, own_event }) |i| try t.expect(!runs(h, i));
    while (h.starting()) { // looked at soon, until it has said hello
        try t.expectEqual(10, w.b.wake(5001).timer_ms.?);
        try w.frame(5001);
        t.io.sleep(.fromMilliseconds(2), .awake) catch {};
    }
    try t.expectEqual(999, w.b.wake(5001).timer_ms.?);
    // The person does something: the moment moves.
    w.e.touched_ms = 5900;
    try w.frame(6100);
    try t.expect(!runs(h, use));
    try t.expectEqual(800, w.b.wake(6100).timer_ms.?);
    try w.frame(6900);
    try t.expect(runs(h, use));
    try t.expect(!runs(h, spec_event) and !runs(h, own_event));

    // The event they wait for starts them, and is what they hear first.
    try w.b.events.push(gpa, null, &.{ .saved = .{ .doc = snapshot.idOf(w.h) } });
    try w.frame(6901);
    try t.expect(runs(h, spec_event) and runs(h, own_event));
    for ([_][]const u8{ "spec", "own" }) |name| {
        const log = try std.fs.path.join(a, &.{ ".schemify/plugins", name, "seen.log" });
        const seen = for (0..2000) |i| {
            try w.frame(6902 + i);
            const text = tmp.dir.readFileAlloc(t.io, log, a, .limited(4096)) catch "";
            if (std.mem.endsWith(u8, text, "\n")) break text;
            t.io.sleep(.fromMilliseconds(2), .awake) catch {};
        } else return error.NotHeard;
        try t.expect(std.mem.startsWith(u8, seen, "{\"event\":\"saved\""));
    }
    while (h.starting()) {
        try w.frame(9998);
        t.io.sleep(.fromMilliseconds(2), .awake) catch {};
    }
    try t.expectEqual(null, w.b.wake(9998).timer_ms); // nothing left to wait for
}

test "an expression that uses a plugin's function starts it, and is evaluated again once it is up" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    var env = try t.environ.createMap(a);
    const ctx: platform.Context = .{ .io = t.io, .gpa = gpa, .environ = &env };
    var w: World = undefined;
    try w.initWith(.{ .load = false, .root = base });
    defer w.deinit();
    w.b.io.ctx = &ctx;
    const spec = try package(a, &tmp, base, "sz", "");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "sz/plugin.sh", .data = "read h\nsleep 0.2\n" ++
        "echo '{\"abi\":1,\"prefix\":\"sz\",\"functions\":[{\"name\":\"f\",\"arity\":[1,1]}]}'\n" ++
        "read r\necho '{\"id\":1,\"ok\":7}'\ncat > /dev/null\n" });
    const paths: packages.Paths = .{ .pack = "/none", .lock = "/none", .git = "git" };
    var notes: std.ArrayList([]const u8) = .empty;
    const src: bridge.Bridge.Sources = .{ .specs = &.{spec}, .paths = &paths, .notes = &notes };
    try t.expectEqual(1, try w.b.enableProcesses(&ctx, a, base, src));
    const cell = "schemify 1 shcomp\n\npin P inout 0 0\n\nimpl sch schematic\n\n" ++
        "var W \"sz.f(1)\"\n";
    const o = try w.e.project.open(gpa, "", "w.shcomp", cell, null, &w.diags);
    gpa.free(o.diags);
    try w.e.session.docs.add(gpa, o.handle, "/p/w.shcomp", "/p/jw");
    try w.e.session.tabs.openTab(gpa, &w.e.sel, o.handle, .schematic, false);
    try w.frame(1);
    const first = &w.e.elab.cell.?.graph;
    try t.expect(first.vals.items[first.params].isErr());
    try t.expect(w.b.procs.?.starting());
    for (2..2000) |now| {
        try w.frame(now);
        const g = &w.e.elab.cell.?.graph;
        if (!g.vals.items[g.params].isErr()) return t.expectEqual(7, g.vals.items[g.params].num);
        t.io.sleep(.fromMilliseconds(2), .awake) catch {};
    }
    return error.NotEvaluatedAgain;
}
