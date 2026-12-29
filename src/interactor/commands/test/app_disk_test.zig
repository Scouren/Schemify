//! What other programs do to the files of an open window, through the screen's own pump: a file
//! written while it is open, also under unsaved edits, one deleted, and one whose window was
//! killed.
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
const SEED = "schemify 1 shcomp\n  doc seed\n\nimpl sch schematic\n\nwire aaaaaa 0 0 10 0\n";

const World = struct {
    tmp: t.TmpDir,
    arena: std.heap.ArenaAllocator,
    env: std.process.Environ.Map,
    ctx: platform.Context,
    app: App,

    fn init(w: *World) !void {
        w.tmp = t.tmpDir(.{});
        w.arena = .init(t.allocator);
        w.env = .init(t.allocator);
        w.ctx = .{ .io = t.io, .gpa = t.allocator, .environ = &w.env };
        try w.write(SEED);
        try w.start();
    }

    fn deinit(w: *World) void {
        w.app.deinit();
        w.env.deinit();
        w.arena.deinit();
        w.tmp.cleanup();
    }

    /// The window on `sub/a.shcomp`, as a person starts it with the file's name.
    fn start(w: *World) !void {
        const path = try w.tmp.dir.realPathFileAlloc(t.io, "sub/a.shcomp", w.arena.allocator());
        w.app = .{ .ed = try Screen.create(&w.ctx, w.arena.allocator(), path) };
    }

    fn ed(w: *World) *editor.Editor {
        return &w.app.ed.?.ed;
    }

    fn write(w: *World, text: []const u8) !void {
        try w.tmp.dir.createDirPath(t.io, "sub");
        try w.tmp.dir.writeFile(t.io, .{ .sub_path = "schemify.lua", .data = "return {}\n" });
        try w.tmp.dir.writeFile(t.io, .{ .sub_path = "sub/a.shcomp", .data = text });
    }

    fn file(w: *World) ![]u8 {
        const max: std.Io.Limit = .limited(1 << 20);
        return w.tmp.dir.readFileAlloc(t.io, "sub/a.shcomp", w.arena.allocator(), max);
    }

    /// Looks at the disk as the window does by itself, a while later.
    fn look(w: *World) !void {
        w.ed().now_ms += editor.disk.LOOK_MS;
        try editor.disk.look(w.ed(), t.io);
    }

    fn edit(w: *World, text: []const u8) !void {
        const h, _ = w.ed().active().?;
        var reqs: editor.apply.Reqs = .empty;
        defer reqs.deinit(t.allocator);
        const ops = (try doc.optext.opsFromText(w.arena.allocator(), text, .shcomp)).ok;
        try editor.apply.commit(w.ed(), &reqs, h, "edit", ops);
        _ = try editor.apply.applyReqs(w.ed(), &reqs);
        try t.expect(w.ed().project.isDirty(h));
    }

    fn run(w: *World, command: []const u8) !void {
        if (command.len > 0) try editor.queue.command(w.ed(), command, "");
        for (0..1000) |n| {
            _ = try replay.run(&w.app, "frame\nviewport 800 600\nframe\n");
            if (n > 1 and !w.ed().saves.busy()) return;
            try t.io.sleep(.fromMilliseconds(5), .awake);
        }
        return error.Timeout;
    }

    fn wires(w: *World) usize {
        return w.ed().project.doc(w.ed().active().?[0]).?.wires.len;
    }

    fn says(w: *World, part: []const u8) !void {
        if (std.mem.indexOf(u8, w.ed().status(), part) != null) return;
        std.debug.print("`{s}` is not in `{s}`\n", .{ part, w.ed().status() });
        return error.NotSaid;
    }
};

test "a file another program writes is reloaded, and drawn, by itself" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    try w.look();
    const was = w.ed().generation;
    try w.look();
    try t.expectEqual(was, w.ed().generation); // the same file
    try w.write(SEED ++ "wire bbbbbb 0 50 10 50\n");
    try w.look();
    try t.expectEqual(2, w.wires());
    try t.expect(w.ed().generation != was);
    try t.expect(!w.ed().project.isDirty(w.ed().active().?[0]));
    try w.says("reloaded a.shcomp");
}

test "a save does not write over another program's change: it is merged in, then saved" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    try w.edit("insert wire - 0 90 10 90\n");
    const theirs = SEED ++ "wire bbbbbb 0 50 10 50\n";
    try w.write(theirs);
    try w.run("file.save");
    try w.says("a.shcomp not saved: another program changed it");
    try t.expectEqualStrings(theirs, try w.file());
    try t.expectEqual(3, w.wires());
    try w.run("file.save");
    try w.says("saved a.shcomp");
    try t.expectEqual(3, std.mem.count(u8, try w.file(), "\nwire "));
}

test "where both changed one wire the person is asked whose stands" {
    for ([_]bool{ true, false }) |mine| {
        var w: World = undefined;
        try w.init();
        defer w.deinit();
        const h, _ = w.ed().active().?;
        try w.edit("put wire aaaaaa aaaaaa 0 0 20 0\n");
        try w.write("schemify 1 shcomp\n  doc seed\n\nimpl sch schematic\n\n" ++
            "wire aaaaaa 0 0 30 0\n");
        try w.look();
        try t.expect(w.ed().project.conflicts(h) != null);
        try w.run("");
        try t.expect(w.ed().dialogs.open == .recover);
        try w.run(if (mine) "dialog.recover.ok" else "dialog.recover.discard");
        try t.expect(w.ed().project.conflicts(h) == null);
        try w.run("file.save");
        const want = if (mine) "wire aaaaaa 0 0 20 0" else "wire aaaaaa 0 0 30 0";
        try t.expect(std.mem.indexOf(u8, try w.file(), want) != null);
    }
}

test "the document of a deleted file is unsaved, and a save writes it again" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const h, _ = w.ed().active().?;
    try w.tmp.dir.deleteFile(t.io, "sub/a.shcomp");
    try w.look();
    try w.says("a.shcomp was deleted on disk");
    try t.expect(w.ed().project.isDirty(h));
    try w.run("file.save");
    try t.expect(!w.ed().project.isDirty(h));
    try t.expectEqualStrings(SEED, try w.file());
}

test "what a killed window had not saved is offered when the file is opened by its name" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    try w.edit("insert wire - 0 90 10 90\n");
    try w.run("");
    w.app.deinit(); // no save: the journal is all there is
    try w.start();
    try t.expectEqual(1, w.wires());
    try w.run("");
    try t.expect(w.ed().dialogs.open == .recover);
    const was = w.ed().generation;
    try w.run("dialog.recover.ok");
    try t.expectEqual(2, w.wires());
    try t.expect(w.ed().generation != was); // the canvas draws it
    try t.expect(w.ed().project.isDirty(w.ed().active().?[0]));
}

test "Don't save takes a cell back to its file: it opens again as it was, and nothing is offered" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const h, _ = w.ed().active().?;
    try w.edit("insert wire - 0 90 10 90\n");
    try w.run("file.close_schematic");
    try t.expect(w.ed().dialogs.open == .ask);
    try w.run("dialog.close");
    try t.expectEqual(2, w.wires()); // Cancel: all stays
    try w.run("file.close_schematic");
    try w.run("dialog.ask.no");
    try t.expect(!w.ed().project.isDirty(h));
    try t.expectEqualStrings(SEED, try w.file());
    try w.run("file.open_most_recent");
    try t.expectEqual(1, w.wires());
    try t.expect(!w.ed().project.isDirty(w.ed().active().?[0]));
    w.app.deinit();
    try w.start();
    try w.run("");
    try t.expect(w.ed().dialogs.open == .none);
}

test "Save in the question closes the tab once the file is written, or ends the window" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    for ([_][]const u8{ "file.close_schematic", "file.quit" }) |command| {
        try w.run("file.open_most_recent");
        const n = std.mem.count(u8, try w.file(), "\nwire ");
        try w.edit(if (n == 1) "insert wire - 0 90 10 90\n" else "insert wire - 0 70 10 70\n");
        try w.run(command);
        try t.expect(w.ed().dialogs.open == .ask);
        try w.run("dialog.ask.yes");
        try t.expectEqual(n + 1, std.mem.count(u8, try w.file(), "\nwire "));
    }
    try t.expect(w.ed().flags.quit);
}
