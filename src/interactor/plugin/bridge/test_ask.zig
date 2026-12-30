//! A module calls its own warm child (the empty-argv `spawn`): a Zig guest (tests/fixtures/
//! plugins/zig-child) asks its Python child and shows the answer. It reaches no other package's
//! child, whatever it names; a child that refuses, dies, hangs or writes too much answers with an
//! error, and the module, the next call and the app go on. Skips without `python3`.
// tidy: allow-file(missing-assertion) tests: the expect* calls are the checks

const std = @import("std");
const t = std.testing;
const packages = @import("../../packages/packages.zig");
const platform = @import("../../platform/platform.zig");
const editor = @import("../../commands/editor.zig");
const abi = @import("../../../abi/abi.zig");
const bridge = @import("bridge.zig");
const World = @import("test_host.zig").World;

const gpa = t.allocator;
const cwd = std.Io.Dir.cwd();
const WASM = @embedFile("zig_child.wasm");
const FIX = "tests/fixtures/plugins/zig-child/";

/// The fixture package as `<base>/<name>`, its prefix that name; `other` has the shim for module.
fn package(a: std.mem.Allocator, base: []const u8, name: []const u8) ![]const u8 {
    const dir = try std.fs.path.join(a, &.{ base, name });
    try cwd.createDirPath(t.io, dir);
    const read = struct {
        fn f(al: std.mem.Allocator, file: []const u8) ![]const u8 {
            return cwd.readFileAlloc(t.io, file, al, .limited(1 << 16));
        }
    }.f;
    const ours = try read(a, FIX ++ "schemify.project");
    const manifest = if (std.mem.eql(u8, name, "zc")) ours else m: {
        const shim = try std.mem.replaceOwned(u8, a, ours, "zc.wasm", "pyshim.wasm");
        break :m try std.mem.replaceOwned(u8, a, shim, "zc", name);
    };
    for ([_][2][]const u8{
        .{ "schemify.project", manifest },
        .{ "plugin.py", try read(a, FIX ++ "plugin.py") },
        .{ "zc.wasm", WASM },
    }) |f| try cwd.writeFile(t.io, .{
        .sub_path = try std.fs.path.join(a, &.{ dir, f[0] }),
        .data = f[1],
    });
    return dir;
}

const Fix = struct {
    arena: std.heap.ArenaAllocator,
    tmp: t.TmpDir,
    env: std.process.Environ.Map,
    ctx: platform.Context,
    w: World,
    now: u64 = 1,

    /// Packages `zc` and `other`, both the fixture, with their children running.
    fn init(f: *Fix) !void {
        f.arena = .init(gpa);
        const a = f.arena.allocator();
        f.tmp = t.tmpDir(.{});
        f.env = try t.environ.createMap(a);
        f.ctx = .{ .io = t.io, .gpa = gpa, .environ = &f.env };
        f.now = 1;
        const base = try f.tmp.dir.realPathFileAlloc(t.io, ".", a);
        try f.w.initWith(.{ .load = false });
        f.w.b.io.ctx = &f.ctx;
        const grant: []const []const u8 = &.{"spawn:python3"};
        const second = try package(a, base, "other");
        const specs = [_]packages.PackSpec{
            .{ .name = "zc", .source = .{ .path = try package(a, base, "zc") }, .grant = grant },
            .{ .name = "other", .source = .{ .path = second }, .grant = grant },
        };
        const paths: packages.Paths = .{ .pack = "/none", .lock = "/none", .git = "git" };
        var notes: std.ArrayList([]const u8) = .empty;
        const src: bridge.Bridge.Sources = .{ .specs = &specs, .paths = &paths, .notes = &notes };
        if (try f.w.b.enableProcesses(&f.ctx, a, base, src) == 2) return;
        for (notes.items) |n| if (std.mem.indexOf(u8, n, "cannot start") == null) {
            std.debug.print("{s}\n", .{n});
        };
        f.deinit();
        return error.SkipZigTest;
    }

    fn deinit(f: *Fix) void {
        f.w.deinit();
        f.tmp.cleanup();
        f.arena.deinit();
    }

    /// Frames until the status line has `text`, at most ~20 s.
    fn until(f: *Fix, text: []const u8) !void {
        for (0..2000) |_| {
            f.now += 1;
            try f.w.frame(f.now);
            if (std.mem.indexOf(u8, f.w.e.status(), text) != null) return;
            try t.io.sleep(.fromMilliseconds(10), .awake);
        }
        std.debug.print("wanted `{s}`, status: {s}\n", .{ text, f.w.e.status() });
        return error.NoAnswer;
    }

    fn press(f: *Fix, word: []const u8) !void {
        var reqs: editor.apply.Reqs = .empty;
        defer reqs.deinit(gpa);
        const name = try std.fmt.allocPrint(f.arena.allocator(), "zc.ask.{s}", .{word});
        _ = try editor.dispatch.dispatch(&f.w.e, &reqs, name, "", "", .user);
    }
};

test "a module shows its child's answer, and what the child refuses" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    try f.until("zc: 0 {\"echo\":\"hi\"}");
    try f.press("nonsense");
    try f.until("no tool zc.nonsense");
    // Not a call: refused before the child sees a byte.
    try f.press("broken");
    try f.until("-7 a call of the child is");
    // `other` runs the same child, whose own `secret` answers it; this module's call goes to its
    // own child whatever it names.
    try f.press("foreign");
    try f.until("no tool other.secret here");
}

test "a child that dies, hangs or floods answers an error, and the next call works" {
    var f: Fix = undefined;
    try f.init();
    defer f.deinit();
    try f.until("zc: 0 {\"echo\":\"hi\"}");
    const gone = abi.Code.gone.neg();
    try f.press("die");
    const a = f.arena.allocator();
    try f.until(try std.fmt.allocPrint(a, "{d} the plugin process exited", .{gone}));
    try f.press("secret");
    try f.until("0 \"the secret\"");
    try f.press("flood");
    try f.until("the plugin process exited");
    f.w.b.procs.?.tool_ms = 300;
    try f.press("hang");
    try f.until("the plugin process was stopped");
    f.w.b.procs.?.tool_ms = 60_000;
    try f.press("secret");
    try f.until("0 \"the secret\"");
    try t.expect(f.w.b.plugins.ids().len == 1); // its module was not unloaded
    // Stopped while a call waits: nothing is left of it.
    try f.press("hang");
    f.now += 1;
    try f.w.frame(f.now);
    try t.expectEqual(1, f.w.b.io.asks.items.len);
    try t.expect(try f.w.b.stopProcess("zc"));
    try t.expectEqual(0, f.w.b.io.asks.items.len);
    f.now += 1;
    try f.w.frame(f.now);
}

test "a module without a child, and one without a spawn grant, is told so" {
    for ([_]struct { []const []const u8, []const u8 }{
        .{ &.{"spawn:python3"}, "this package has no child" },
        .{ &.{}, "no spawn grant" },
    }) |c| {
        var w: World = undefined;
        try w.initWith(.{ .wasm = WASM, .name = "zc", .grants = c[0] });
        defer w.deinit();
        var said = false;
        for (1..4) |n| {
            try w.frame(n);
            said = said or std.mem.indexOf(u8, w.e.status(), c[1]) != null;
        }
        try t.expect(said);
    }
}

test "a package whose child cannot run still runs its own module, and the shim's does not" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    var env = try t.environ.createMap(a);
    const ctx: platform.Context = .{ .io = t.io, .gpa = gpa, .environ = &env };
    var w: World = undefined;
    try w.initWith(.{ .load = false });
    defer w.deinit();
    w.b.io.ctx = &ctx;
    // The person did not consent to the child: it is refused before it starts.
    const specs = [_]packages.PackSpec{
        .{ .name = "zc", .source = .{ .path = try package(a, base, "zc") } },
        .{ .name = "other", .source = .{ .path = try package(a, base, "other") } },
    };
    const paths: packages.Paths = .{ .pack = "/none", .lock = "/none", .git = "git" };
    var notes: std.ArrayList([]const u8) = .empty;
    const src: bridge.Bridge.Sources = .{ .specs = &specs, .paths = &paths, .notes = &notes };
    try t.expectEqual(0, try w.b.enableProcesses(&ctx, a, base, src));
    const listed = w.b.packageList();
    try t.expectEqual(1, listed.len);
    try t.expectEqualStrings("zc", listed[0].name);
    try t.expect(listed[0].module != null and listed[0].tools == null);
    try t.expect(std.mem.indexOf(u8, listed[0].fault, "spawn:python3") != null);
    // Asked again, nothing is started twice; stopped, nothing is left.
    _ = try w.b.enableProcesses(&ctx, a, base, src);
    try t.expectEqual(1, w.b.packageList().len);
    try t.expectEqual(1, w.b.plugins.ids().len);
    try t.expect(try w.b.stopProcess("zc"));
    try t.expectEqual(0, w.b.plugins.ids().len);
}
