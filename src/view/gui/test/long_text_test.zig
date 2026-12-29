//! Long texts edited in the window come back whole: a model's body in the cell settings, a cell's
//! file in Edit file, a project script. (The rule for every field: `field_test.zig`.)
// tidy: allow-file(missing-assertion) replay tests: expect* are the checks

const std = @import("std");
const t = std.testing;
const replay = @import("lcgf_app").replay;
const gui = @import("../gui.zig");
const platform = @import("../../../interactor/platform/platform.zig");
const editor = @import("../../../interactor/commands/editor.zig");
const ui = @import("../../../entity/ui/ui.zig");
const app_mod = @import("../../../app.zig");

const App = app_mod.App;
const Screen = app_mod.Screen;
/// The window's own limits: what does not fit a frame fails the replay.
const WINDOW: replay.Options = .{ .size = .{ 1200, 1000 }, .limits = app_mod.LIMITS };
const START = "frame\nviewport 1200 1000\nframe\nframe\n";
const BACKSPACE = "press 42\nframe\nrelease 42\nframe\nframe\n";

const Rig = struct {
    tmp: t.TmpDir,
    env: std.process.Environ.Map,
    arena: std.heap.ArenaAllocator,
    ctx: platform.Context = undefined,
    app: App = undefined,

    /// A cell whose Verilog-A body is `text`, and a script of the same text, open in the window.
    fn init(r: *Rig, text: []const u8) !void {
        r.* = .{ .tmp = t.tmpDir(.{}), .env = .init(t.allocator), .arena = .init(t.allocator) };
        r.ctx = .{ .io = t.io, .gpa = t.allocator, .environ = &r.env };
        const a = r.arena.allocator();
        var cell: std.Io.Writer.Allocating = .init(a);
        try cell.writer.writeAll("schemify 1 shprim\n\npin p inout 0 0\n\n" ++
            "impl va veriloga\n  model m\n\nbody va\n");
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |l| try cell.writer.print("  | {s}\n", .{l});
        for ([_][2][]const u8{
            .{ "schemify.project", "schemify 1 project\n" },
            .{ "m.shprim", cell.written() },
            .{ "run.py", text },
        }) |f| try r.tmp.dir.writeFile(t.io, .{ .sub_path = f[0], .data = f[1] });
        const path = try r.tmp.dir.realPathFileAlloc(t.io, "m.shprim", a);
        r.app = .{ .ed = try Screen.create(&r.ctx, a, path) };
        _ = try replay.runWith(&r.app, START, WINDOW);
    }

    fn deinit(r: *Rig) void {
        r.app.deinit();
        r.arena.deinit();
        r.env.deinit();
        r.tmp.cleanup();
    }

    fn ed(r: *Rig) *editor.Editor {
        return &r.app.ed.?.ed;
    }

    fn run(r: *Rig, name: []const u8, arg: []const u8) !void {
        var reqs: editor.apply.Reqs = .empty;
        defer reqs.deinit(t.allocator);
        _ = try editor.dispatch.dispatch(r.ed(), &reqs, name, arg, "", .user);
        _ = try replay.runWith(&r.app, START, WINDOW);
    }

    /// Clicks node `first`, plays `keys`, clicks `then`.
    fn play(r: *Rig, first: []const u8, keys: []const u8, then: []const u8) !void {
        var rec: std.Io.Writer.Allocating = .init(r.arena.allocator());
        try rec.writer.writeAll(START);
        for ([_][]const u8{ first, then }, 0..) |name, i| {
            if (i == 1) try rec.writer.writeAll(keys);
            if (name.len == 0) continue;
            const s = try replay.runWith(&r.app, START, WINDOW);
            const sc = r.app.ed.?;
            const node = sc.tables.nodes.find(sc.strings.find(name).?).?;
            const id = gui.ui.idOf(&sc.tables, node);
            const at = replay.center(app_mod.laidRect(&s, id) orelse return error.NotLaidOut);
            try rec.writer.print("pointer {d} {d}\nframe\nbuttons left\nframe\nbuttons\nframe\n" ++
                "frame\n", .{ at[0], at[1] });
        }
        _ = try replay.runWith(&r.app, rec.written(), WINDOW);
    }

    fn body(r: *Rig) ![]const u8 {
        const d = r.ed().project.doc(r.ed().active().?[0]).?;
        return editor.cell_ops.bodyText(r.arena.allocator(), d, "va");
    }
};

/// A model of `n` bytes, with a two-byte letter over byte 8192 and over a field's last.
fn model(a: std.mem.Allocator, n: usize) ![]const u8 {
    const v = try a.alloc(u8, n);
    for (v, 0..) |*b, i| b.* = if (i % 50 == 49) '\n' else 'a';
    for ([_]usize{ 8192, ui.FIELD_MAX }) |at| if (at + 1 < n) {
        v[at - 1 ..][0..2].* = "é".*;
    };
    v[0..2].* = "//".*;
    v[n - 1] = 'z';
    return v;
}

/// `got` is `was`, with one letter gone where a field may edit it.
fn expectEdited(was: []const u8, got: []const u8) !void {
    if (was.len > ui.FIELD_MAX) return t.expectEqualStrings(was, got);
    try t.expect(oneGone(was, got));
}

/// Whether `got` is `was` with one letter gone.
fn oneGone(was: []const u8, got: []const u8) bool {
    const at = std.mem.indexOfDiff(u8, was, got) orelse return false;
    const n = was.len - got.len;
    return (n == 1 or n == 2) and std.mem.eql(u8, was[at + n ..], got[at..]);
}

test "a model's body in the cell settings keeps its end" {
    for ([_]usize{ 8191, 8192, 8193, 13_000, ui.FIELD_MAX + 1 }) |n| {
        var r: Rig = undefined;
        const was = try model(t.allocator, n);
        defer t.allocator.free(was);
        try r.init(was);
        defer r.deinit();
        try t.expectEqualStrings(was, try r.body());
        try r.run("view.cell", "");
        // Leaving the field gives its text back.
        const next = "cell.impl.0.model";
        try r.play("cell.impl.0.body", "", next);
        try t.expectEqualStrings(was, try r.body());
        try r.play("cell.impl.0.body", BACKSPACE, next);
        try expectEdited(was, try r.body());
    }
}

test "Edit file and a script keep their end" {
    for ([_]usize{ 13_000, ui.FIELD_MAX + 1 }) |n| {
        var r: Rig = undefined;
        const was = try model(t.allocator, n);
        defer t.allocator.free(was);
        try r.init(was);
        defer r.deinit();
        const a = r.arena.allocator();
        editor.sim_cmd.attach(r.ed(), &r.ctx, .{});
        try r.run("properties.edit_file_danger", "");
        // The file's last newline, then the body's last letter.
        const keys = "press 77\nframe\nrelease 77\nframe\n" ++ BACKSPACE ++ BACKSPACE;
        try r.play("", keys, "dialog.edit_file.ok");
        try t.expect(r.ed().dialogs.open == .none);
        try expectEdited(was, try r.body());
        try r.run("script.edit", "run.py");
        try r.play("dialog.edit_file.text", BACKSPACE, "dialog.edit_file.ok");
        // The app's writer saves it from a thread of its own.
        for (0..200) |_| {
            const got = try r.tmp.dir.readFileAlloc(t.io, "run.py", a, .unlimited);
            if (n > ui.FIELD_MAX) try t.expectEqualStrings(was, got);
            if (n > ui.FIELD_MAX or oneGone(was, got)) break;
            try t.io.sleep(.fromMilliseconds(10), .awake);
            _ = try replay.runWith(&r.app, START, WINDOW);
        } else return error.NotSaved;
    }
}
