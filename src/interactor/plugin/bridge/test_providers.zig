//! Two packages that provide one capability: both start and keep their tools, the first answers
//! until the person chooses the other, and a job is polled where it started when the choice changes
//! meanwhile. Skips without `python3`.
// tidy: allow-file(missing-assertion) tests: the expect* calls are the checks

const std = @import("std");
const packages = @import("../../packages/packages.zig");
const platform = @import("../../platform/platform.zig");
const bridge = @import("bridge.zig");

const t = std.testing;
const gpa = t.allocator;
const cwd = std.Io.Dir.cwd();

/// A package that provides `layout.check` and says its own name, after `ready` exists in its
/// operation directory.
fn package(a: std.mem.Allocator, base: []const u8, name: []const u8) ![]const u8 {
    const dir = try std.fs.path.join(a, &.{ base, name });
    try cwd.createDirPath(t.io, dir);
    const file = struct {
        fn put(al: std.mem.Allocator, d: []const u8, n: []const u8, text: []const u8) !void {
            const at = try std.fs.path.join(al, &.{ d, n });
            try cwd.writeFile(t.io, .{ .sub_path = at, .data = text });
        }
    }.put;
    try file(a, dir, "schemify.project", try std.fmt.allocPrint(a, "schemify 1 project\n\n" ++
        "plugin {s} path pyshim.wasm\n  prefix {s}\n  tools tools.records\n" ++
        "  child python3 plugin.py\n  grant spawn:python3\n", .{ name, name }));
    try file(a, dir, "tools.records", try std.fmt.allocPrint(a, "schemify 1 tools\n" ++
        "tool {s}.run\n  effect read\n  runs plugin\n  provides layout.check\n  long\n" ++
        "  doc \"d\"\n  example \"{{}}\"\ntool {s}.own\n  effect read\n  runs plugin\n" ++
        "  doc \"d\"\n  example \"{{}}\"\n", .{ name, name }));
    try file(a, dir, "plugin.py", try std.fmt.allocPrint(a,
        \\import json, os, sys, time
        \\sys.stdin.readline()
        \\def say(o):
        \\    print(json.dumps(o), flush=True)
        \\say({{"abi": 1, "prefix": "{s}", "functions": [], "tools": []}})
        \\for line in sys.stdin:
        \\    r = json.loads(line)
        \\    while r["args"].get("wait") and not os.path.exists("ready"):
        \\        time.sleep(0.01)
        \\    say({{"id": r["id"], "result": "{s}"}})
        \\
    , .{ name, name }));
    return dir;
}

fn wait(b: *bridge.Bridge, a: std.mem.Allocator, ticket: u32) ![]const u8 {
    for (0..1000) |_| {
        if (try bridge.capPoll(b, a, "layout.check", ticket)) |got| return got.ok;
        try t.io.sleep(.fromMilliseconds(10), .awake);
    }
    return error.TimedOut;
}

test "a second provider loads and is listed, and answers only when chosen" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var env = try t.environ.createMap(a);
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const py = platform.process.onPath(t.io, &buf, "python3", env.get("PATH"));
    if (std.mem.indexOfScalar(u8, py, '/') == null) return error.SkipZigTest;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const ctx: platform.Context = .{ .io = t.io, .gpa = gpa, .environ = &env };
    const b = try bridge.Bridge.create(gpa);
    defer b.destroy();
    var notes: std.ArrayList([]const u8) = .empty;
    const paths: packages.Paths = .{ .pack = "/nonexistent", .lock = "/nonexistent", .git = "git" };
    const grant: []const []const u8 = &.{"spawn:python3"};
    const specs = [_]packages.PackSpec{
        .{ .name = "one", .source = .{ .path = try package(a, base, "one") }, .grant = grant },
        .{ .name = "two", .source = .{ .path = try package(a, base, "two") }, .grant = grant },
    };
    const root = try std.fs.path.join(a, &.{ base, "proj" });
    try cwd.createDirPath(t.io, root);
    const src: bridge.Bridge.Sources = .{ .specs = &specs, .paths = &paths, .notes = &notes };
    const n = try b.enableProcesses(&ctx, a, root, src);
    for (notes.items) |note| std.debug.print("note: {s}\n", .{note});
    try t.expectEqual(@as(u32, 2), n);
    try t.expectEqual(@as(usize, 0), notes.items.len);
    for ([_][]const u8{ "one.run", "one.own", "two.run", "two.own" }) |tool| {
        try t.expect(b.dyn().find(tool) != null);
    }
    try t.expectEqualSlices(u32, &.{ 0, 1 }, try b.dyn().providers(a, "layout.check"));
    try t.expectEqualStrings("two", b.dyn().whoOf(1).name);
    const first = (try bridge.capStart(b, a, "layout.check", "{}")).ok;
    try t.expectEqualStrings("\"one\"", try wait(b, a, first));
    try t.expect(b.dynamic.choose("layout.check", "two"));
    const second = (try bridge.capStart(b, a, "layout.check", "{\"wait\":true}")).ok;
    // The default again while `two` works: the job is still its own.
    try t.expect(b.dynamic.choose("layout.check", ""));
    const third = (try bridge.capStart(b, a, "layout.check", "{}")).ok;
    try t.expectEqualStrings("\"one\"", try wait(b, a, third));
    const ready = try std.fs.path.join(a, &.{ root, ".schemify/plugins/two/ready" });
    try cwd.writeFile(t.io, .{ .sub_path = ready, .data = "" });
    try t.expectEqualStrings("\"two\"", try wait(b, a, second));
}
