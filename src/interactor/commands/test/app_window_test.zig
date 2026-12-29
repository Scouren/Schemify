//! What a window makes of a project: the tabs and panes it had come back, a file that cannot be
//! read or is damaged costs the others nothing and is marked, and a project file with a mistake in
//! it opens all the same and is asked about.
// tidy: allow-file(missing-assertion) tests: expect* are the checks

const std = @import("std");
const t = std.testing;
const replay = @import("lcgf_app").replay;
const platform = @import("../../platform/platform.zig");
const editor = @import("../editor.zig");
const app_mod = @import("../../../app.zig");

const App = app_mod.App;
const Screen = app_mod.Screen;
const SEED = "schemify 1 shcomp\n  doc seed\n\nimpl sch schematic\n\nwire aaaaaa 0 0 10 0\n";

/// A window over the folder `p` of a temporary directory, its state in `state`.
pub const World = struct {
    tmp: t.TmpDir,
    arena: std.heap.ArenaAllocator,
    env: std.process.Environ.Map,
    ctx: platform.Context,
    root: []const u8,
    app: App,

    pub fn init(w: *World, files: []const [2][]const u8) !void {
        w.tmp = t.tmpDir(.{});
        w.arena = .init(t.allocator);
        w.env = .init(t.allocator);
        w.ctx = .{ .io = t.io, .gpa = t.allocator, .environ = &w.env };
        const top = try w.tmp.dir.realPathFileAlloc(t.io, ".", w.arena.allocator());
        w.root = try std.fs.path.join(w.arena.allocator(), &.{ top, "p" });
        const state = try std.fs.path.join(w.arena.allocator(), &.{ top, "state" });
        try w.env.put("XDG_STATE_HOME", state);
        try w.env.put("HOME", try std.fs.path.join(w.arena.allocator(), &.{ top, "home" }));
        try w.tmp.dir.createDirPath(t.io, "p");
        for (files) |f| try w.write(f[0], f[1]);
    }

    pub fn deinit(w: *World) void {
        w.app.deinit();
        w.env.deinit();
        w.arena.deinit();
        w.tmp.cleanup();
    }

    pub fn write(w: *World, rel: []const u8, text: []const u8) !void {
        const a = w.arena.allocator();
        const path = try std.fs.path.join(a, &.{ w.root, rel });
        const why = try platform.fs.writeAtomic(t.io, a, path, text);
        if (why) |m| std.debug.print("{s}\n", .{m});
        try t.expect(why == null);
    }

    /// The window opened on the folder, or on its file `rel`.
    pub fn start(w: *World, rel: []const u8) !void {
        const a = w.arena.allocator();
        w.app = .{ .ed = try Screen.create(&w.ctx, a, try std.fs.path.join(a, &.{ w.root, rel })) };
        w.ed().sim.ctx = &w.ctx;
    }

    pub fn ed(w: *World) *editor.Editor {
        return &w.app.ed.?.ed;
    }

    /// Runs `command` ("" none) and frames until nothing waits.
    pub fn run(w: *World, command: []const u8, arg: []const u8) !void {
        if (command.len > 0) try editor.queue.command(w.ed(), command, arg);
        for (0..1000) |n| {
            _ = try replay.run(&w.app, "frame\nviewport 800 600\nframe\n");
            if (n > 1 and !w.ed().saves.busy()) return;
            try t.io.sleep(.fromMilliseconds(5), .awake);
        }
        return error.Timeout;
    }

    pub fn says(w: *World, part: []const u8) !void {
        if (std.mem.indexOf(u8, w.ed().status(), part) != null) return;
        std.debug.print("`{s}` is not in `{s}`\n", .{ part, w.ed().status() });
        return error.NotSaid;
    }

    pub fn has(w: *World, stem: []const u8) bool {
        const p = &w.ed().project;
        for (p.cells.rows.items(.stem)) |s| {
            if (std.mem.eql(u8, p.strings.get(s), stem)) return true;
        }
        return false;
    }
};

test "the tabs and panes come back, the shown one in front; a cell that is gone does not" {
    var w: World = undefined;
    try w.init(&.{ .{ "a.shcomp", SEED }, .{ "sub/b.shcomp", SEED }, .{ "c.shcomp", SEED } });
    try w.start("");
    for ([_][]const u8{ "a", "sub/b", "c", "sub/b" }) |cell| try w.run("file.open", cell);
    try w.run("view.pane.explorer", "");
    w.app.deinit();
    try w.tmp.dir.deleteFile(t.io, "p/a.shcomp");
    try w.start("");
    defer w.deinit();
    const tabs = &w.ed().session.tabs;
    const docs = &w.ed().session.docs;
    try t.expectEqual(2, tabs.tabs.items.len); // no untitled one: there is something to show
    try t.expectEqualStrings("b.shcomp", docs.name(w.ed().active().?[0]));
    try t.expectEqualStrings("c.shcomp", docs.name(tabs.shownAt(1).doc));
    try t.expect(w.ed().docks.isOpen("explorer"));
    // A file named at the start is in front of them.
    w.app.deinit();
    try w.start("c.shcomp");
    try t.expectEqual(2, w.ed().session.tabs.tabs.items.len);
    try t.expectEqualStrings("c.shcomp", w.ed().session.docs.name(w.ed().active().?[0]));
}

test "a new cell nobody saved is no recent file, and leaves nothing in the project" {
    var w: World = undefined;
    try w.init(&.{});
    try w.start("");
    defer w.deinit();
    try w.run("", "");
    try t.expectEqual(0, w.ed().session.recent.paths.items.len);
    var dir = try w.tmp.dir.openDir(t.io, "p", .{ .iterate = true });
    defer dir.close(t.io);
    var it = dir.iterate();
    try t.expect(try it.next(t.io) == null);
}

test "one bad file costs the others nothing, and says what is wrong with it" {
    var w: World = undefined;
    const half = "schemify 1 shcomp\n<<<<<<< HEAD\n";
    const body = SEED ++ "wire\n";
    try w.init(&.{ .{ "a.shcomp", SEED }, .{ "bad.shcomp", half }, .{ "body.shcomp", body } });
    try w.tmp.dir.symLink(t.io, "/nonexistent/x.shcomp", "p/gone.shcomp", .{});
    try w.start("");
    defer w.deinit();
    try t.expect(w.has("a") and w.has("bad") and w.has("gone"));
    const s = &w.ed().session;
    const marks = "line 2 has the marks of a merge conflict: settle it in a text editor";
    try t.expectEqualStrings(marks, s.problem(0, "bad.shcomp").?);
    try t.expect(s.problem(0, "gone.shcomp") != null and s.problem(0, "a.shcomp") == null);
    try w.run("file.open", "a.shcomp");
    try w.says("opened a.shcomp");
    // The index reads a cell's symbol: the rest is found out when it is opened.
    try w.run("file.open", "body.shcomp");
    try w.says("body.shcomp cannot be opened: line 7: wrong arity");
    try t.expect(s.problem(0, "body.shcomp") != null);
    try w.write("body.shcomp", SEED);
    try w.run("file.open", "body.shcomp");
    try t.expect(s.problem(0, "body.shcomp") == null);
}

test "a mistake in the project file opens the window without its libraries, and is mended there" {
    var w: World = undefined;
    const broken = "return { libs = { { name = \"kit\", path = } } }\n";
    try w.init(&.{ .{ "a.shcomp", SEED }, .{ "schemify.lua", broken } });
    try w.start("a.shcomp");
    defer w.deinit();
    try t.expectEqualStrings("a.shcomp", w.ed().session.docs.name(w.ed().active().?[0]));
    try t.expectEqualStrings("schemify.lua has a mistake", w.ed().dialogs.open.ask.title);
    try w.run("dialog.ask.yes", "");
    try t.expectEqualStrings(broken, w.ed().dialogs.open.file);
    try w.run("dialog.edit_file.ok", "return { libs = { { name = \"kit\", path = \"k\" } } }\n");
    try t.expect(w.ed().dialogs.open == .none);
    try w.says("library kit: there is no folder k");
    try t.expect(w.ed().project.libs.find("kit") != null);
}
