//! The editor screen's save path with the real platform writer: a queued `file.save` is
//! written on the writer's thread, the frame that sees it land clears the dirty mark, and
//! `file.open` reads a cell through the screen's pump. The editor-only cases (failures,
//! Save As, recent files, reload) are `files_test.zig`.
// tidy: allow-file(missing-assertion) tests: expect* are the checks

const std = @import("std");
const t = std.testing;
const replay = @import("lcgf_app").replay;
const platform = @import("../../platform/platform.zig");
const doc = @import("../../../entity/doc/doc.zig");
const editor = @import("../editor.zig");
const app_mod = @import("../../../app.zig");

const App = app_mod.App;
const Screen = app_mod.Screen;
const SEED = "schemify 1 shcomp\n  doc seed\n\nimpl sch schematic\n";

test "file.save through the screen's pump writes the file and clears the mark" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "a.shcomp", .data = SEED });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "b.shcomp", .data = SEED });
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    var env: std.process.Environ.Map = .init(t.allocator);
    defer env.deinit();
    const ctx: platform.Context = .{ .io = t.io, .gpa = t.allocator, .environ = &env };
    const file = try std.fs.path.join(a, &.{ root, "a.shcomp" });
    var app: App = .{ .ed = try Screen.create(&ctx, a, file) };
    defer app.deinit();
    const sc = app.ed.?;
    const h, _ = sc.ed.active().?;
    var reqs: editor.apply.Reqs = .empty;
    defer reqs.deinit(t.allocator);
    const text = "insert wire - 0 0 10 0\n";
    const ops = (try doc.optext.opsFromText(a, text, .shcomp)).ok;
    try editor.apply.commit(&sc.ed, &reqs, h, "wire", ops);
    _ = try editor.apply.applyReqs(&sc.ed, &reqs);
    try t.expect(sc.ed.project.isDirty(h));
    try editor.queue.command(&sc.ed, "file.save", "");
    try frames(&app, sc, struct {
        fn done(x: *Screen) bool {
            return !x.ed.project.isDirty(x.ed.active().?[0]);
        }
    }.done);
    try t.expect(!sc.ed.project.isDirty(h));
    try t.expectEqualStrings("saved a.shcomp", sc.ed.status());
    const want = try sc.ed.project.doc(h).?.canonical(a);
    const got = try tmp.dir.readFileAlloc(t.io, "a.shcomp", a, .limited(1 << 20));
    try t.expectEqualStrings(want, got);
    // Open reads the other cell through the same pump.
    try editor.queue.command(&sc.ed, "file.open", "b.shcomp");
    try frames(&app, sc, struct {
        fn done(x: *Screen) bool {
            return std.mem.eql(u8, x.ed.status(), "opened b.shcomp");
        }
    }.done);
    try t.expectEqual(@as(usize, 2), sc.ed.session.tabs.tabs.items.len);
}

test "a cell saved as a new file is in the project index afterwards" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "a.shcomp", .data = SEED });
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    var env: std.process.Environ.Map = .init(t.allocator);
    defer env.deinit();
    const ctx: platform.Context = .{ .io = t.io, .gpa = t.allocator, .environ = &env };
    const file = try std.fs.path.join(a, &.{ root, "a.shcomp" });
    var app: App = .{ .ed = try Screen.create(&ctx, a, file) };
    defer app.deinit();
    const sc = app.ed.?;
    try t.expect(!hasCell(sc, "fresh"));
    try editor.queue.command(&sc.ed, "file.save_as", "fresh");
    try frames(&app, sc, struct {
        fn done(x: *Screen) bool {
            return hasCell(x, "fresh");
        }
    }.done);
    try t.expect(hasCell(sc, "a")); // the old rows are still there
    try t.expect(!sc.ed.saves.busy());
}

fn hasCell(sc: *const Screen, stem: []const u8) bool {
    const p = &sc.ed.project;
    for (p.cells.rows.items(.stem)) |s| if (std.mem.eql(u8, p.strings.get(s), stem)) return true;
    return false;
}

test "the open chooser's rows reach the UI tables" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "a.shcomp", .data = SEED });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "b.shcomp", .data = SEED });
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    var env: std.process.Environ.Map = .init(t.allocator);
    defer env.deinit();
    const ctx: platform.Context = .{ .io = t.io, .gpa = t.allocator, .environ = &env };
    const file = try std.fs.path.join(a, &.{ root, "a.shcomp" });
    var app: App = .{ .ed = try Screen.create(&ctx, a, file) };
    defer app.deinit();
    const sc = app.ed.?;
    try editor.queue.command(&sc.ed, "file.open", "");
    _ = try replay.run(&app, "frame\nviewport 800 600\nframe\nframe\n");
    try t.expect(sc.ed.dialogs.open == .choose);
    try t.expectEqual(sc.ed.project.cells.rows.len, sc.ed.dialogs.open.choose.labels.len);
    try t.expect(sc.strings.find("dialog.choose.row.0") != null);
}

/// Runs frames until `done`, the writer's thread getting its time between them.
fn frames(app: *App, sc: *Screen, done: *const fn (*Screen) bool) !void {
    var n: usize = 0;
    while (n < 1000) : (n += 1) {
        _ = try replay.run(app, "frame\nviewport 800 600\nframe\n");
        if (n > 0 and done(sc)) return;
        try t.io.sleep(.fromMilliseconds(5), .awake);
    }
    return error.Timeout;
}
