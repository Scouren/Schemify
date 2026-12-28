//! The properties form in the window: a project with one device, the mouse and the keyboard as the
//! person uses them (LCGF recordings at 800 x 600 over the whole app).
// tidy: allow-file(missing-assertion) replay tests: expect* are the checks

const std = @import("std");
const t = std.testing;
const replay = @import("lcgf_app").replay;
const platform = @import("../../../interactor/platform/platform.zig");
const editor = @import("../../../interactor/commands/editor.zig");
const app_mod = @import("../../../app.zig");
const view = @import("../gui.zig").ui;

const App = app_mod.App;
const Screen = app_mod.Screen;

const DEV =
    \\schemify 1 shprim
    \\  prefix M
    \\
    \\pin d inout 0 -20
    \\pin s inout 0 20
    \\
    \\param w 1u
    \\  unit m
    \\param nf 1
    \\
    \\impl spice spice
    \\  format spice "X{name} {d} {s} dev w={w} nf={nf}"
    \\
    \\line -20 -20 20 20
    \\
;
const TOP =
    \\schemify 1 shcomp
    \\
    \\impl sch schematic
    \\
    \\inst a00001 ./dev
    \\  at 0 0 R0
    \\  name M1
    \\  w 4u
    \\
;
const START = "frame\nviewport 800 600\nframe\npointer 400 300\nframe\nframe\n";
const TAB = 0x2b;
const ENTER = 0x28;
const ESCAPE = 0x29;
const SPACE = 0x2c;

const Rig = struct {
    tmp: t.TmpDir,
    env: std.process.Environ.Map,
    arena: std.heap.ArenaAllocator,
    ctx: platform.Context,
    app: App,
    /// The device's middle in the window.
    at: [2]f32,

    fn init(r: *Rig) !void {
        try r.initTop(TOP);
    }

    fn initTop(r: *Rig, top: []const u8) !void {
        r.tmp = t.tmpDir(.{});
        r.env = .init(t.allocator);
        r.arena = .init(t.allocator);
        r.ctx = .{ .io = t.io, .gpa = t.allocator, .environ = &r.env };
        for ([_][2][]const u8{
            .{ "schemify.project", "schemify 1 project\n" },
            .{ "dev.shprim", DEV },
            .{ "top.shcomp", top },
        }) |f| try r.tmp.dir.writeFile(t.io, .{ .sub_path = f[0], .data = f[1] });
        const path = try r.tmp.dir.realPathFileAlloc(t.io, "top.shcomp", r.arena.allocator());
        r.app = .{
            .ed = try Screen.create(&r.ctx, r.arena.allocator(), path),
        };
        _ = try replay.run(&r.app, START);
        const e = &r.app.ed.?.ed;
        const p = e.camera().toScreen(e.canvas, 0, 0);
        r.at = .{ @floatCast(p[0]), @floatCast(p[1]) };
    }

    fn deinit(r: *Rig) void {
        r.app.deinit();
        r.arena.deinit();
        r.env.deinit();
        r.tmp.cleanup();
    }

    /// Double clicks the device, then plays `list`, each in frames of its own: a code presses a
    /// key, anything past a byte is typed text.
    fn play(r: *Rig, list: []const Key) !void {
        var rec: std.Io.Writer.Allocating = .init(r.arena.allocator());
        const w = &rec.writer;
        try w.writeAll(START);
        try w.print("frame\npointer {d} {d}\n", .{ r.at[0], r.at[1] });
        for (0..2) |_| try w.writeAll("frame\nbuttons left\nframe\nbuttons\n");
        try w.writeAll("frame\nframe\nframe\n");
        try r.typed(&rec, list);
    }

    /// Plays `list` alone.
    fn keys(r: *Rig, list: []const Key) !void {
        var rec: std.Io.Writer.Allocating = .init(r.arena.allocator());
        try rec.writer.writeAll(START ++ "frame\n");
        try r.typed(&rec, list);
    }

    fn typed(r: *Rig, rec: *std.Io.Writer.Allocating, list: []const Key) !void {
        const w = &rec.writer;
        for (list) |k| {
            switch (k) {
                .key => |c| try w.print("frame\npress {d}\nframe\nrelease {d}\n", .{ c, c }),
                .text => |s| try w.print("frame\ntext {s}\n", .{s}),
            }
            try w.writeAll("frame\nframe\n");
        }
        _ = try replay.run(&r.app, rec.written());
    }

    fn focus(r: *const Rig) []const u8 {
        const sc = r.app.ed.?;
        return if (sc.chrome.focus == .none) "" else sc.strings.get(sc.chrome.focus);
    }

    fn width(r: *const Rig) ![]const u8 {
        const e = &r.app.ed.?.ed;
        const d = e.project.doc(e.active().?[0]).?;
        const rec = try d.record(r.arenaOf(), .{ .table = .instances, .row = 0 });
        return if (rec.findAttr("w")) |a| a.values[0] else "";
    }

    fn arenaOf(r: *const Rig) std.mem.Allocator {
        return @constCast(&r.arena).allocator();
    }
};

const Key = union(enum) { key: u8, text: []const u8 };

test "a double click opens it, typing replaces the first parameter, Enter applies and closes" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    const f = &r.app.ed.?.ed.form;
    try r.play(&.{ .{ .text = "5u" }, .{ .key = ENTER } });
    try t.expectEqual(.closed, f.state);
    try t.expectEqualStrings("5u", try r.width());
    try r.play(&.{});
    try t.expectEqual(.shown, f.state);
    try t.expectEqualStrings("props.form.val.3", r.focus());
}

test "Tab walks the fields in order; Escape in a field closes; on the canvas it closes first" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    const e = &r.app.ed.?.ed;
    try r.play(&.{.{ .key = TAB }});
    try t.expectEqualStrings("props.form.val.4", r.focus()); // nf
    e.form.close(); // in this window it stands over the device
    e.flags.ui_stale = true;
    try r.play(&.{ .{ .text = "7u" }, .{ .key = ESCAPE } });
    try t.expectEqual(.closed, e.form.state);
    try t.expectEqualStrings("4u", try r.width());
    try t.expectEqual(@as(usize, 1), e.selected().len);
    // A press beside the fields takes the keyboard from them: first the form, then the selection.
    try r.play(&.{});
    var rec: [512]u8 = undefined;
    const press = "frame\npointer {d} {d}\nframe\nbuttons left\nframe\nbuttons\nframe\n";
    const up = "frame\nrelease {d}\nframe\n";
    const esc = std.fmt.comptimePrint("press {d}\n" ++ up, .{ ESCAPE, ESCAPE });
    const one = try std.fmt.bufPrint(&rec, START ++ press ++ esc, .{ r.at[0], r.at[1] });
    e.g.last_click = null;
    _ = try replay.run(&r.app, one);
    try t.expectEqual(.closed, e.form.state);
    try t.expectEqual(@as(usize, 1), e.selected().len);
    _ = try replay.run(&r.app, START ++ "frame\n" ++ esc);
    try t.expectEqual(@as(usize, 0), e.selected().len);
}

test "Space on a section folds it, on Apply presses it" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    const tab: Key = .{ .key = TAB };
    const space: Key = .{ .key = SPACE };
    const sc = r.app.ed.?;
    // nf, Connections, OK, Apply.
    try r.play(&.{ .{ .text = "6u" }, tab, tab, space, tab, tab, space });
    try t.expect(sc.chrome.kept(sc.strings.find("props.form.nets").?, 0) != 0);
    try t.expectEqualStrings("6u", try r.width());
    try t.expectEqual(.shown, r.app.ed.?.ed.form.state);
}

test "the form's buttons keep their commands in the composed window; Next moves on a click" {
    // Two of them answer for the person (`props.apply`, `props.step`): a package's node could not
    // carry them, the app's own records do.
    var r: Rig = undefined;
    try r.initTop(TOP ++ "inst a00002 ./dev\n  at 80 0 R0\n  name M2\n  w 4u\n\n");
    defer r.deinit();
    const sc = r.app.ed.?;
    var reqs: editor.apply.Reqs = .empty;
    defer reqs.deinit(t.allocator);
    for ([_][]const u8{ "edit.select_all", "properties.edit" }) |c| {
        _ = try editor.dispatch.dispatch(&sc.ed, &reqs, c, "", "", .user);
    }
    const s = try replay.run(&r.app, START ++ "frame\nframe\n");
    const n = &sc.tables.nodes;
    for ([_][2][]const u8{
        .{ "ok", "props.apply" },       .{ "apply", "props.apply" },
        .{ "prev", "props.step.prev" }, .{ "next", "props.step.next" },
        .{ "val.3", "props.apply" },
    }) |x| {
        var buf: [32]u8 = undefined;
        const id = try std.fmt.bufPrint(&buf, "props.form.{s}", .{x[0]});
        const i = n.find(sc.strings.find(id).?).?;
        try t.expectEqualStrings(x[1], sc.strings.get(n.items(.command)[i]));
    }
    const was = sc.ed.form.at;
    const scope = sc.ed.form.scope;
    const at = s.rect(view.idOf(&sc.tables, n.find(sc.strings.find("props.form.next").?).?));
    var rec: [512]u8 = undefined;
    const press = "frame\npointer {d} {d}\nframe\nbuttons left\nframe\nbuttons\nframe\nframe\n";
    _ = try replay.run(&r.app, try std.fmt.bufPrint(&rec, START ++ press, .{
        (at.x0 + at.x1) / 2,
        (at.y0 + at.y1) / 2,
    }));
    try t.expect(sc.ed.form.at != was or sc.ed.form.scope != scope);
}

test "a click on a section's name folds it" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    const sc = r.app.ed.?;
    try r.play(&.{});
    const s = try replay.run(&r.app, START ++ "frame\nframe\n");
    const name = sc.tables.nodes.find(sc.strings.find("props.form.nets.label").?).?;
    const at = s.rect(view.idOf(&sc.tables, name));
    var rec: [512]u8 = undefined;
    const press = "frame\npointer {d} {d}\nframe\nbuttons left\nframe\nbuttons\nframe\nframe\n";
    _ = try replay.run(&r.app, try std.fmt.bufPrint(&rec, START ++ press, .{
        (at.x0 + at.x1) / 2,
        (at.y0 + at.y1) / 2,
    }));
    try t.expect(sc.chrome.kept(sc.strings.find("props.form.nets").?, 0) != 0);
}

test "Enter in a field of the Search dialog is its OK" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    const e = &r.app.ed.?.ed;
    var reqs: editor.apply.Reqs = .empty;
    defer reqs.deinit(t.allocator);
    _ = try editor.dispatch.dispatch(e, &reqs, "tools.search", "", "", .user);
    try r.keys(&.{ .{ .text = "M1" }, .{ .key = ENTER } }); // it opens on the value
    try t.expect(e.dialogs.open != .props);
    try t.expectEqualStrings("1 object(s) found", e.status());
    try t.expectEqual(@as(usize, 1), e.selected().len);
}
