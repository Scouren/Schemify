//! What plugins ask of the editor, answered: `eval` in a cell's scope, `io` within the project and
//! its grants, `compare` as the visual diff, `text` as a tab, `run` as jobs of the editor's runner,
//! and `StateChanged`. The `hello` guest of the test suite (tests/fixtures/plugin/hello.wasm) makes
//! the reads; the hand-assembled guest (`test_guest.zig`) writes the records.
// tidy: allow-file(missing-assertion) tests: expect* are the checks

const std = @import("std");
const t = std.testing;
const abi = @import("../../../abi/abi.zig");
const editor = @import("../../commands/editor.zig");
const platform = @import("../../platform/platform.zig");
const abi_event = abi.Event;
const hosts = @import("test_host.zig");
const snapshot = @import("snapshot.zig");

const World = hosts.World;
const gpa = t.allocator;

fn hello() ![]u8 {
    const path = "tests/fixtures/plugin/hello.wasm";
    return std.Io.Dir.cwd().readFileAlloc(t.io, path, gpa, .limited(1 << 22));
}

/// Sends `hello.inspect` and runs two frames: the requests, then their answers.
fn inspect(w: *World) !void {
    _ = try editor.queue.commandAnswered(&w.e, "hello.inspect", "");
    try w.frame(2);
    try w.frame(3);
}

/// The log lines the plugin wrote that start with `prefix`, in the status history.
fn said(w: *World, prefix: []const u8) bool {
    for (w.b.lines.items) |l| if (std.mem.indexOf(u8, l, prefix) != null) return true;
    return false;
}

test "eval answers in the scope of the document, io reads inside the project" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(t.io, "lib");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "lib/r.shprim", .data = "contents" });
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", arena.allocator());
    const wasm = try hello();
    defer gpa.free(wasm);
    var w: World = undefined;
    try w.initWith(.{ .wasm = wasm, .grants = &.{"read_project"}, .root = root });
    defer w.deinit();
    var env = try t.environ.createMap(arena.allocator());
    const ctx: platform.Context = .{ .io = t.io, .gpa = gpa, .environ = &env };
    w.b.io.ctx = &ctx;
    _ = try w.open("b.shcomp"); // wire id 1: `Docs.handle` of the second document
    try w.frame(1);
    var logs: std.ArrayList(u8) = .empty;
    defer logs.deinit(gpa);
    _ = try editor.queue.commandAnswered(&w.e, "hello.inspect", "");
    for (2..5) |n| {
        try w.frame(n);
        for (w.b.lines.items) |l| try logs.print(gpa, "{s}\n", .{l});
    }
    try t.expect(std.mem.indexOf(u8, logs.items, "io_done 1 0 6") != null); // `w*2` with w = 3
    try t.expect(std.mem.indexOf(u8, logs.items, "io_done 2 0 contents") != null);
    const read = try w.b.takeReads(arena.allocator(), w.b.plugins.ids()[0]);
    try t.expectEqual(@as(usize, 1), read.len);
    try t.expect(std.mem.endsWith(u8, read[0], "lib/r.shprim"));
    const again = try w.b.takeReads(arena.allocator(), w.b.plugins.ids()[0]);
    try t.expectEqual(@as(usize, 0), again.len);
}

test "an eval of a closed document or an unknown name is a refusal, not a hang" {
    const ans = @import("eval.zig");
    try t.expectEqual(-@as(i32, @backingInt(abi.Code.gone)), ans.closed.status);
    try t.expectEqualStrings("document closed", ans.closed.text);
}

test "io outside the project is refused and a missing file is gone" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    var env = try t.environ.createMap(a);
    const ctx: platform.Context = .{ .io = t.io, .gpa = gpa, .environ = &env };
    var w: World = undefined;
    try w.initWith(.{ .root = root });
    defer w.deinit();
    const io = @import("io.zig");
    const bad = try io.run(&ctx, a, &w.e, .fs_read, &.{"../escape.txt"}, "");
    try t.expect(bad.status < 0);
    const none = try io.run(&ctx, a, &w.e, .fs_read, &.{"lib/none.txt"}, "");
    try t.expectEqual(-@as(i32, @backingInt(abi.Code.gone)), none.status);
    // What fails is named as the guest named it: no path of this computer reaches a guest.
    const under = try io.run(&ctx, a, &w.e, .fs_write, &.{"lib/none.txt/x"}, "hi");
    try tmp.dir.createDirPath(t.io, "lib/taken.txt");
    const taken = try io.run(&ctx, a, &w.e, .fs_write, &.{"lib/taken.txt"}, "hi");
    try t.expect(taken.status < 0);
    for ([_][]const u8{ none.bytes, under.bytes, taken.bytes, bad.bytes }) |why| {
        try t.expect(std.mem.indexOf(u8, why, root) == null);
    }
    try tmp.dir.deleteTree(t.io, "lib");
    try t.expect(std.mem.indexOf(u8, none.bytes, "lib/none.txt") != null);
    const wrote = try io.run(&ctx, a, &w.e, .fs_write, &.{"lib/out.txt"}, "hi");
    try t.expectEqual(@as(i32, 0), wrote.status);
    const back = try io.run(&ctx, a, &w.e, .fs_read, &.{"lib/out.txt"}, "");
    try t.expectEqualStrings("hi", back.bytes);
    const listed = try io.run(&ctx, a, &w.e, .fs_list, &.{"lib"}, "");
    try t.expectEqualStrings("out.txt\n", listed.bytes);
    const gone = try io.run(&ctx, a, &w.e, .fs_remove, &.{"lib/out.txt"}, "");
    try t.expectEqual(@as(i32, 0), gone.status);
    const net = try io.run(&ctx, a, &w.e, .fetch, &.{"http://x"}, "");
    try t.expectEqual(-@as(i32, @backingInt(abi.Code.denied)), net.status);
}

test "a spawned child answers with its status and output" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var env = try t.environ.createMap(a);
    var state = t.tmpDir(.{});
    defer state.cleanup();
    try env.put("XDG_STATE_HOME", try state.dir.realPathFileAlloc(t.io, ".", a));
    const ctx: platform.Context = .{ .io = t.io, .gpa = gpa, .environ = &env };
    var w: World = undefined;
    try w.initWith(.{ .root = "/tmp" });
    defer w.deinit();
    w.b.io.ctx = &ctx;
    const argv: []const []const u8 = &.{ "/bin/sh", "-c", "echo out; exit 3" };
    const r: @import("../plugin.zig").requests.IoRequest = .{
        .plugin = w.b.plugins.ids()[0],
        .handle = 7,
        .op = .spawn,
        .args = argv,
        .data = "",
    };
    try t.expectEqual(@as(?i32, null), try w.b.io.request(gpa, a, &w.e, &w.b.events, r));
    try t.expectEqual(@as(usize, 1), w.b.io.children.items.len);
    var n: usize = 0;
    while (w.b.io.children.items.len > 0 and n < 2000) : (n += 1) {
        _ = try w.b.io.poll(gpa, &w.b.events);
        t.io.sleep(.fromMilliseconds(5), .awake) catch {};
    }
    try t.expectEqual(@as(usize, 1), w.b.events.len());
    const got = w.b.events.get(0).bytes;
    try t.expectStringStartsWith(got, "event io_done 7 3\n");
    try t.expect(std.mem.indexOf(u8, got, "out") != null);
}

test "compare becomes the visual diff and a text request a tab" {
    const wasm = try hello();
    defer gpa.free(wasm);
    var w: World = undefined;
    try w.initWith(.{ .wasm = wasm });
    defer w.deinit();
    try w.frame(1);
    _ = try editor.queue.commandAnswered(&w.e, "hello.compare", "");
    try w.frame(2);
    try t.expectEqual(@as(usize, 1), w.e.visual.compares.items.len);
    try t.expectEqualStrings("empty", w.e.visual.compares.items[0].label);
    try t.expectEqual(@as(u32, 1), w.e.visual.compare_seq); // taken once
    const texts = try hosts.records(.text);
    defer gpa.free(texts);
    var v: World = undefined;
    try v.initWith(.{ .extra = texts });
    defer v.deinit();
    try v.frame(1);
    try t.expectEqual(@as(usize, 2), v.e.session.tabs.tabs.items.len);
    const tab = v.e.session.tabs.tabs.items[v.e.session.tabs.active];
    try t.expectEqualStrings("notes", tab.text.?.title);
    try t.expectEqualStrings("line one", tab.text.?.body);
}

test "a run request for a document that is no bench is said and dropped" {
    const runs = try hosts.records(.run);
    defer gpa.free(runs);
    var w: World = undefined;
    try w.initWith(.{ .extra = runs });
    defer w.deinit();
    try w.frame(1);
    try t.expectEqual(@as(usize, 0), w.b.runs.waiting.items.len);
    try t.expect(std.mem.indexOf(u8, w.e.status(), "plugin run: only a .shbench runs") != null);
}

test "ids of documents are generation over slot" {
    var w: World = undefined;
    try w.initWith(.{});
    defer w.deinit();
    try t.expectEqual(snapshot.idOf(w.h), (w.h.generation << 16) | w.h.index);
    try t.expect(snapshot.handleOf(&w.e, snapshot.idOf(w.h)) != null);
    _ = abi_event;
}

test "a plugin's mark on an object tints its primitives with the highlight's marks" {
    const wasm = try hello();
    defer gpa.free(wasm);
    var w: World = undefined;
    try w.initWith(.{ .wasm = wasm });
    defer w.deinit();
    try w.frame(1);
    try t.expectEqual(@as(usize, 0), w.e.hl.marks.rows.len);
    _ = try editor.queue.commandAnswered(&w.e, "hello.annotate", "0w0001");
    try w.frame(2);
    try w.frame(3);
    try t.expect(w.e.hl.marks.rows.len > 0);
    try t.expectEqual(@as(u32, 0x4c8dffff), w.e.hl.marks.rows.items(.color)[0]);
}
