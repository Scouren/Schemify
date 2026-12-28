//! Durable call records: an `install`, a `leaves` and an `exec` call write their intent before the
//! effect and a receipt after; a crash between them is reconciled by the next harness over the
//! project, never repeated blind.
// tidy: allow-file(missing-assertion) tests: expect* are the checks
// tidy: allow-file(allocation-in-loop, missing-reserve) test fixtures

const std = @import("std");
const t = std.testing;
const call = @import("call.zig");
const receipts = @import("receipts.zig");
const fakes = @import("../eval/fakes.zig");
const session = @import("../eval/session.zig");

const INSTALL = "{\"kind\":\"plugin\",\"name\":\"netlist-import\",\"version\":null}";

test "install, leaves and exec rows write a start and a settle; a read writes none" {
    var w: session.World = undefined;
    try w.init();
    defer w.deinit();
    const a = w.arena.allocator();
    var store: fakes.Store = .{};
    var door: fakes.Door = .{};
    var h = w.harness(.{
        .root = "",
        .unattended = .yes,
        .store = store.port(),
        .door = door.port(),
    });
    defer h.deinit();
    try t.expect((try h.call(a, "store.install", INSTALL)) == .done);
    try t.expect((try h.call(a, "ui.screenshot", "{}")) == .err); // no window
    const open = "{\"name\":\"file.image_export.png_export\",\"arg\":null}";
    try t.expect((try h.call(a, "commands.run", open)) == .done);
    try t.expect((try h.call(a, "doc.list", "{}")) == .done); // a read
    const log = w.read(receipts.FILE).?;
    var lines: usize = 0;
    var it = std.mem.splitScalar(u8, log, '\n');
    while (it.next()) |l| lines += @intFromBool(l.len > 0);
    try t.expectEqual(@as(usize, 6), lines);
    try t.expect(session.has(log, "start c1 store.install {\"kind\":\"plugin\""));
    try t.expect(session.has(log, "settle c1 done\n"));
    try t.expect(session.has(log, "settle c2 failed\n")); // ui.screenshot: no window here
    try t.expect(session.has(log, "start c3 commands.run {\"name\":\"file.image_export"));
    try t.expect(session.has(log, "settle c3 done\n"));
    try t.expect(!session.has(log, "doc.list"));
}

test "an argument with a newline stays one receipt line" {
    var w: session.World = undefined;
    try w.init();
    defer w.deinit();
    var h = w.harness(.{ .root = "", .unattended = .yes });
    defer h.deinit();
    try receipts.started(&h, 7, "tool.x", "a\nb");
    try receipts.settled(&h, 7, "done");
    try t.expectEqualStrings("start t7 tool.x a b\nsettle t7 done\n", w.read(receipts.FILE).?);
}

test "a start cut off before its tool reports nothing" {
    var w: session.World = undefined;
    try w.init();
    defer w.deinit();
    const a = w.arena.allocator();
    try w.write(receipts.FILE, "start t2");
    var h = w.harness(.{ .root = "", .unattended = .yes });
    defer h.deinit();
    const list = (try h.call(a, "task.list", "{}")).done;
    try t.expect(!session.has(list, "failed"));
    try t.expectEqualStrings("", w.read(receipts.FILE).?);
}

test "a crash between intent and receipt: reconciled as an interrupted row, never rerun" {
    var w: session.World = undefined;
    try w.init();
    defer w.deinit();
    const a = w.arena.allocator();
    try w.write(receipts.FILE, "start c7 store.install " ++
        "{\"kind\":\"plugin\",\"name\":\"netlist-import\"}\n" ++
        "start c8 web.search {}\nsettle c8 done\n");
    var store: fakes.Store = .{};
    var h = w.harness(.{ .root = "", .unattended = .yes, .store = store.port() });
    defer h.deinit();
    const list = (try h.call(a, "task.list", "{}")).done;
    try t.expect(session.has(list, "\"tool\":\"store.install\",\"state\":\"failed\""));
    try t.expect(!session.has(list, "web.search"));
    const status = (try h.call(a, "task.status", "{\"task\":\"t1\"}")).done;
    try t.expect(session.has(status, "nothing was retried"));
    try t.expect(session.has(status, "netlist-import"));
    try t.expectEqual(@as(u32, 0), store.reached);
    try t.expectEqualStrings("", w.read(receipts.FILE).?);
}
