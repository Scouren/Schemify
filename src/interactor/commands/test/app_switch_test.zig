//! A recent file of another project switches the editor to that project: the manifest, libraries
//! and documents are the other project's, the recent list stays, and unsaved edits or a missing
//! file keep the project as it is.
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
const EMPTY = "schemify 1 project\n";
const MANIFEST = "schemify 1 project\n\nlib second path ./second\n";

fn frames(app: *App, sc: *Screen, done: *const fn (*Screen) bool) !void {
    var n: usize = 0;
    while (n < 1000) : (n += 1) {
        _ = try replay.run(app, "frame\nviewport 800 600\nframe\n");
        if (n > 0 and done(sc)) return;
        try t.io.sleep(.fromMilliseconds(5), .awake);
    }
    return error.Timeout;
}

fn inSecond(x: *Screen) bool {
    return std.mem.endsWith(u8, x.ed.session.root, "/two");
}

fn said(x: *Screen) bool {
    return std.mem.indexOf(u8, x.ed.status(), "another project: save or undo") != null;
}

test "a recent file of another project switches the project" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(t.io, "one");
    try tmp.dir.createDirPath(t.io, "two/second");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "one/schemify.project", .data = EMPTY });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "one/a.shcomp", .data = SEED });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "two/schemify.project", .data = MANIFEST });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "two/b.shcomp", .data = SEED });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "two/second/c.shcomp", .data = SEED });
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    var env: std.process.Environ.Map = .init(t.allocator);
    defer env.deinit();
    const ctx: platform.Context = .{ .io = t.io, .gpa = t.allocator, .environ = &env };
    const first = try std.fs.path.join(a, &.{ root, "one", "a.shcomp" });
    const other = try std.fs.path.join(a, &.{ root, "two", "b.shcomp" });
    var app: App = .{ .ed = try Screen.create(&ctx, a, first) };
    defer app.deinit();
    const sc = app.ed.?;
    try t.expect(!inSecond(sc));
    try sc.ed.session.recent.push(t.allocator, other);
    try editor.queue.command(&sc.ed, "file.open_recent", "0");
    try frames(&app, sc, inSecond);
    try t.expectEqualStrings("b.shcomp", sc.ed.session.docs.name(sc.ed.active().?[0]));
    try t.expect(sc.ed.session.libDir(sc.ed.project.libs.find("second").?) != null);
    try t.expectEqual(@as(usize, 1), sc.ed.session.tabs.tabs.items.len);
    // The recent list is the person's: both files are on it, the newest first.
    try t.expectEqualStrings(other, sc.ed.session.recent.paths.items[0]);
    try t.expectEqualStrings(first, sc.ed.session.recent.paths.items[1]);
    // Back again by the same door.
    try editor.queue.command(&sc.ed, "file.open_recent", "1");
    try frames(&app, sc, struct {
        fn done(x: *Screen) bool {
            return std.mem.endsWith(u8, x.ed.session.root, "/one");
        }
    }.done);
    // A recent file that is gone leaves the list; the project stays.
    const gone = try std.fs.path.join(a, &.{ root, "three", "x.shcomp" });
    try sc.ed.session.recent.push(t.allocator, gone);
    try editor.queue.command(&sc.ed, "file.open_recent", "0");
    try frames(&app, sc, struct {
        fn done(x: *Screen) bool {
            return std.mem.indexOf(u8, x.ed.status(), "is not there any more") != null;
        }
    }.done);
    try t.expect(!inSecond(sc));
    try t.expectEqual(@as(usize, 2), sc.ed.session.recent.paths.items.len);
}

test "unsaved edits keep the project" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(t.io, "one");
    try tmp.dir.createDirPath(t.io, "two");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "one/schemify.project", .data = EMPTY });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "one/a.shcomp", .data = SEED });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "two/schemify.project", .data = EMPTY });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "two/b.shcomp", .data = SEED });
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    var env: std.process.Environ.Map = .init(t.allocator);
    defer env.deinit();
    const ctx: platform.Context = .{ .io = t.io, .gpa = t.allocator, .environ = &env };
    const first = try std.fs.path.join(a, &.{ root, "one", "a.shcomp" });
    const other = try std.fs.path.join(a, &.{ root, "two", "b.shcomp" });
    var app: App = .{ .ed = try Screen.create(&ctx, a, first) };
    defer app.deinit();
    const sc = app.ed.?;
    const h, _ = sc.ed.active().?;
    var reqs: editor.apply.Reqs = .empty;
    defer reqs.deinit(t.allocator);
    const ops = (try doc.optext.opsFromText(a, "insert wire - 0 0 10 0\n", .shcomp)).ok;
    try editor.apply.commit(&sc.ed, &reqs, h, "wire", ops);
    _ = try editor.apply.applyReqs(&sc.ed, &reqs);
    try sc.ed.session.recent.push(t.allocator, other);
    try editor.queue.command(&sc.ed, "file.open_recent", "0");
    try frames(&app, sc, said);
    try t.expect(!inSecond(sc));
    try t.expect(sc.ed.project.isDirty(h));
}
