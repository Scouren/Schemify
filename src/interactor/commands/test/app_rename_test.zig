//! A cell file renamed, moved and duplicated in a whole window, over a project with a library
//! folder: the cells that place it follow, and what cannot follow stops it before anything is
//! written.
// tidy: allow-file(missing-assertion) tests: expect* are the checks

const std = @import("std");
const t = std.testing;
const replay = @import("lcgf_app").replay;
const platform = @import("../../platform/platform.zig");
const doc = @import("../../../entity/doc/doc.zig");
const editor = @import("../editor.zig");
const app_mod = @import("../../../app.zig");

const App = app_mod.App;
const HEAD = "schemify 1 shcomp\n\nimpl sch schematic\n\n";
const TOP = HEAD ++ "inst a00001 ./inv\n  at 0 0 R0\n  name X1\n" ++
    "inst a00002 parts:buf\n  at 100 0 R0\n  name X2\n";
const BUF = HEAD ++ "inst b00001 ./leaf\n  at 0 0 R0\n  name X1\n";
const BENCH = "schemify 1 shbench\n\ninst c00001 ./top\n  at 0 0 R0\n  name X1\n\n" ++
    "config one\n  cell ./top sch\n";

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
        try w.tmp.dir.createDirPath(t.io, "parts");
        for ([_][2][]const u8{
            .{ "schemify.project", "schemify 1 project\n\nlib parts path parts\n" },
            .{ "top.shcomp", TOP },
            .{ "inv.shcomp", HEAD },
            .{ "parts/buf.shcomp", BUF },
            .{ "parts/leaf.shcomp", HEAD },
            .{ "tb.shbench", BENCH },
        }) |x| try w.tmp.dir.writeFile(t.io, .{ .sub_path = x[0], .data = x[1] });
        const path = try w.tmp.dir.realPathFileAlloc(t.io, "top.shcomp", w.arena.allocator());
        w.app = .{ .ed = try app_mod.Screen.create(&w.ctx, w.arena.allocator(), path) };
        try w.frames();
    }

    fn deinit(w: *World) void {
        w.app.deinit();
        w.env.deinit();
        w.arena.deinit();
        w.tmp.cleanup();
    }

    fn ed(w: *World) *editor.Editor {
        return &w.app.ed.?.ed;
    }

    fn frames(w: *World) !void {
        for (0..4) |_| _ = try replay.run(&w.app, "frame\nviewport 800 600\nframe\n");
    }

    fn click(w: *World, command: []const u8, arg: []const u8) !void {
        var reqs: editor.apply.Reqs = .empty;
        defer reqs.deinit(t.allocator);
        _ = try editor.dispatch.dispatch(w.ed(), &reqs, command, arg, "", .user);
    }

    /// Renames `lib`'s cell `stem` to `to` as from its row in the Explorer; what was said.
    fn rename(w: *World, lib: []const u8, stem: []const u8, to: []const u8) ![]const u8 {
        const p = &w.ed().project;
        const cells = p.cells.rows.slice();
        const row = for (cells.items(.lib), cells.items(.stem), 0..) |l, s, r| {
            const same = std.mem.eql(u8, p.strings.get(s), stem);
            if (same and std.mem.eql(u8, p.libs.rows.items(.name)[l], lib)) break r;
        } else return error.NoSuchCell;
        const f = "explorer.menu.rename_{d}";
        try w.click(try std.fmt.allocPrint(w.arena.allocator(), f, .{row}), "");
        try t.expect(w.ed().dialogs.open == .text);
        try w.click("dialog.enter_text.ok", to);
        try w.frames();
        return w.ed().status();
    }

    fn has(w: *World, file: []const u8, text: []const u8) !bool {
        const a = w.arena.allocator();
        const bytes = try w.tmp.dir.readFileAlloc(t.io, file, a, .limited(1 << 20));
        return std.mem.indexOf(u8, bytes, text) != null;
    }

    fn gone(w: *World, file: []const u8) bool {
        w.tmp.dir.access(t.io, file, .{}) catch return true;
        return false;
    }
};

test "the cells that place a renamed or moved cell follow, open or not" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const h, _ = w.ed().active().?;
    const said = try w.rename("", "inv", "inv2");
    try t.expectEqualStrings(
        "inv.shcomp is now inv2.shcomp; the cell that places it follows",
        said,
    );
    try t.expect(w.gone("inv.shcomp") and !w.gone("inv2.shcomp"));
    try t.expect(try w.has("top.shcomp", "a00001 ./inv2\n"));
    const d = w.ed().project.doc(h).?; // the open one took it in
    try t.expectEqualStrings("./inv2", d.strings.get(d.instances.items(.cell)[0]));
    try t.expect(!w.ed().project.isDirty(h));
    _ = try w.ed().project.resolve(h, "./inv2"); // and the index has it

    _ = try w.rename("", "inv2", "parts/inv2");
    try t.expect(try w.has("top.shcomp", "a00001 parts:inv2\n"));
    _ = try w.ed().project.resolve(h, "parts:inv2");

    // The open cell itself: its tab and its document stay, its neighbours are named again.
    try w.click("file.rename", "parts/top");
    try w.frames();
    try t.expect(w.ed().active().?[0].eql(h));
    try t.expect(std.mem.endsWith(u8, w.ed().session.docs.pathOf(h).?, "/parts/top.shcomp"));
    try t.expect(try w.has("parts/top.shcomp", "a00002 parts:buf\n"));
    try t.expect(try w.has("tb.shbench", "c00001 parts:top\n"));
    try t.expect(try w.has("tb.shbench", "cell parts:top sch\n"));
    _ = try w.ed().project.resolve(h, "./buf");
}

test "a rename that would lose a reference or an edit writes nothing" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    // No library names the project's own folder, so nothing in `parts` could place it there.
    const lost = try w.rename("parts", "leaf", "./leaf");
    try t.expect(std.mem.startsWith(u8, lost, "buf.shcomp places leaf and would lose it"));
    try t.expect(!w.gone("parts/leaf.shcomp"));
    try t.expect(try w.has("parts/buf.shcomp", "b00001 ./leaf\n"));
    const there = try w.rename("", "inv", "top");
    try t.expectEqualStrings("top.shcomp: a cell of that name is already there", there);
    const bench = try w.rename("", "inv", "tb"); // a bench has the name
    try t.expectEqualStrings("tb.shcomp: a cell of that name is already there", bench);
    // `top` places it, and has unsaved changes.
    const h, _ = w.ed().active().?;
    var reqs: editor.apply.Reqs = .empty;
    defer reqs.deinit(t.allocator);
    const text = "insert wire - 0 0 10 0\n";
    const ops = (try doc.optext.opsFromText(w.arena.allocator(), text, .shcomp)).ok;
    try editor.apply.commit(w.ed(), &reqs, h, "wire", ops);
    _ = try editor.apply.applyReqs(w.ed(), &reqs);
    const unsaved = try w.rename("", "inv", "inv2");
    try t.expect(std.mem.startsWith(u8, unsaved, "top.shcomp has unsaved changes"));
    try t.expect(!w.gone("inv.shcomp") and w.gone("inv2.shcomp"));
    // It may itself be renamed: what is unsaved stays, and is saved to the new file.
    try w.click("file.rename", "main");
    try w.frames();
    try t.expect(w.ed().project.isDirty(h));
    try t.expect(try w.has("tb.shbench", "c00001 ./main\n"));
    try t.expect(!try w.has("main.shcomp", "wire "));
}
