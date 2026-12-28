//! The editor screen's library set is the project's, as the CLI loads it: cells of a
//! second library, of an installed kit and of the built-in `core` open without a
//! `project.reload`, and a kit the manifest gains is there after one (what `pdk.use` queues).
// tidy: allow-file(missing-assertion) tests: expect* are the checks

const std = @import("std");
const t = std.testing;
const replay = @import("lcgf_app").replay;
const platform = @import("../../platform/platform.zig");
const editor = @import("../editor.zig");
const app_mod = @import("../../../app.zig");

const App = app_mod.App;
const Screen = app_mod.Screen;
const SEED = "schemify 1 shcomp\n  doc seed\n\nimpl sch schematic\n";
const KIT = ".schemify/pdks/sky130/v1/lib";
const MANIFEST = "schemify 1 project\n\nlib second path ./second\n";
const WITH_KIT = MANIFEST ++ "lib sky130 path " ++ KIT ++ "\n";

test "cells of other libraries open at once and a reload brings in a new kit" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(t.io, "second");
    try tmp.dir.createDirPath(t.io, "cells");
    try tmp.dir.createDirPath(t.io, KIT);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "schemify.project", .data = MANIFEST });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "cells/a.shcomp", .data = SEED });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "second/b.shcomp", .data = SEED });
    try tmp.dir.writeFile(t.io, .{ .sub_path = KIT ++ "/nm.shcomp", .data = SEED });
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    var env: std.process.Environ.Map = .init(t.allocator);
    defer env.deinit();
    const ctx: platform.Context = .{ .io = t.io, .gpa = t.allocator, .environ = &env };
    const file = try std.fs.path.join(a, &.{ root, "cells", "a.shcomp" });
    var app: App = .{ .ed = try Screen.create(&ctx, a, file) };
    defer app.deinit();
    const sc = app.ed.?;
    // The session is the project's, not the file's folder.
    try t.expectEqualStrings(root, sc.ed.session.root);
    try t.expect(sc.ed.session.libDir(libRow(sc, "second").?) != null);
    try t.expect(libRow(sc, "sky130") == null);

    try opens(&app, sc, "second", "b");
    try opens(&app, sc, "core", "res");
    // The kit joins the manifest (as `pdk.use` writes it) and the app reads it again.
    try tmp.dir.writeFile(t.io, .{ .sub_path = "schemify.project", .data = WITH_KIT });
    try editor.queue.command(&sc.ed, "project.reload", "");
    try frames(&app, sc, struct {
        fn done(x: *Screen) bool {
            return libRow(x, "sky130") != null;
        }
    }.done);
    try t.expect(sc.ed.session.libDir(libRow(sc, "sky130").?) != null);
    try opens(&app, sc, "sky130", "nm");
}

/// Opens `lib:stem` through `file.open` and waits until its document is open.
fn opens(app: *App, sc: *Screen, lib: []const u8, stem: []const u8) !void {
    var buf: [64]u8 = undefined;
    const name = try std.fmt.bufPrint(&buf, "{s}:{s}", .{ lib, stem });
    try editor.queue.command(&sc.ed, "file.open", name);
    var n: usize = 0;
    while (n < 1000) : (n += 1) {
        _ = try replay.run(app, "frame\nviewport 800 600\nframe\n");
        if (cellOpen(sc, lib, stem)) return;
        try t.io.sleep(.fromMilliseconds(5), .awake);
    }
    std.debug.print("{s}: {s}\n", .{ name, sc.ed.status() });
    return error.Timeout;
}

fn libRow(sc: *const Screen, name: []const u8) ?u8 {
    const p = &sc.ed.project;
    return p.libs.find(name) orelse null;
}

fn cellOpen(sc: *const Screen, lib: []const u8, stem: []const u8) bool {
    const p = &sc.ed.project;
    const row = libRow(sc, lib) orelse return false;
    for (p.cells.rows.items(.lib), p.cells.rows.items(.stem), 0..) |l, s, r| {
        if (l == row and std.mem.eql(u8, p.strings.get(s), stem)) {
            return p.openHandle(@intCast(r)) != null;
        }
    }
    return false;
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
