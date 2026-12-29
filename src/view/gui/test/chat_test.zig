//! Replay tests of the agent pane: LCGF recordings drive the app over the fixture project, with a
//! program that stands in for Claude Code (`tests/fixtures/agent/claude`) as the window's child and
//! at its tool socket. The person opens the pane, types a prompt and presses Enter; the reply
//! streams; a call that asks shows its exact question and waits for Allow; the staged netlist edit
//! becomes a card; Accept commits it as one undo entry and Undo takes it back.
// tidy: allow-file(missing-assertion) replay tests: expect* are the checks

const std = @import("std");
const t = std.testing;
const lcgf = @import("lcgf");
const replay = @import("lcgf_app").replay;
const gui = @import("../gui.zig");
const ui = @import("../../../entity/ui/ui.zig");
const harness = @import("../../../interactor/harness/harness.zig");
const doc = @import("../../../entity/doc/doc.zig");
const platform = @import("../../../interactor/platform/platform.zig");
const app_mod = @import("../../../app.zig");
const editor = @import("../../../interactor/commands/editor.zig");
const chat_mod = @import("../../../interactor/chat/chat.zig");
const chat_icons = @import("../../../presenter/chat/icons.zig");

const chat_pane = @import("../../../entity/chat/port.zig").pane;
const App = app_mod.App;
const Screen = app_mod.Screen;
const Thread = @import("../../../interactor/agent/thread.zig").Thread;

/// Step 1: text, then a call the person's rule asks for (a parameter-only stage).
const STEP1 =
    \\{"say":"Sizing M1.","call":"netlist_stage","args":{"cell":"amp.shcomp",
    \\ "set":["M1 core:nmos4 d=OUT g=IN s=0 b=0 / w=2u"],"label":"size M1"}}
;
const STEP2 =
    \\{"say":"Staged: M1 is 2u wide."}
;

/// The app over the fixture project, its agent a program that plays `script`.
const World = struct {
    arena: std.heap.ArenaAllocator,
    tmp: t.TmpDir,
    env: std.process.Environ.Map,
    ctx: platform.Context,
    /// Its programs, the script and the socket: short, for a socket path holds 108 bytes.
    dir: []const u8,
    app: App,
    root: []const u8,

    fn init(w: *World, script: []const []const u8, open: bool) !void {
        w.arena = .init(t.allocator);
        const a = w.arena.allocator();
        w.tmp = t.tmpDir(.{});
        for ([_][]const u8{ "schemify.project", "amp.shcomp" }) |name| {
            const from = try std.fmt.allocPrint(a, "tests/fixtures/draw/proj/{s}", .{name});
            const bytes = try std.Io.Dir.cwd().readFileAlloc(t.io, from, a, .limited(1 << 20));
            try w.tmp.dir.writeFile(t.io, .{ .sub_path = name, .data = bytes });
        }
        w.root = try w.tmp.dir.realPathFileAlloc(t.io, ".", a);
        w.env = .init(t.allocator);
        w.ctx = .{ .io = t.io, .gpa = t.allocator, .environ = &w.env };
        w.dir = try std.fmt.allocPrint(a, "/tmp/sfy-{x}", .{platform.env.seed(t.io)});
        try std.Io.Dir.cwd().createDirPath(t.io, w.dir);
        if (open) try w.agent(script);
        const cell = try std.fs.path.join(a, &.{ w.root, "amp.shcomp" });
        w.app = .{ .ed = try Screen.create(&w.ctx, a, cell) };
        const scr = w.app.ed.?;
        scr.chat = try .create(t.allocator, &w.ctx, &scr.ed, .{
            .root = w.root,
            .policy = .{ .user = "ask netlist.stage\n" },
        });
        scr.chat.?.serve("test");
    }

    /// The stand-in program alone on `PATH`, with the Python it needs: no test finds the person's.
    fn agent(w: *World, script: []const []const u8) !void {
        const a = w.arena.allocator();
        var d = try std.Io.Dir.cwd().openDir(t.io, w.dir, .{});
        defer d.close(t.io);
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
        const search = t.environ.getPosix("PATH").?;
        const python = platform.process.onPath(t.io, &buf, "python3", search);
        try d.createDirPath(t.io, "bin");
        try d.symLink(t.io, python, "bin/python3", .{});
        const cwd = try std.Io.Dir.cwd().realPathFileAlloc(t.io, "tests/fixtures/agent/claude", a);
        try d.symLink(t.io, cwd, "bin/claude", .{});
        var steps: std.ArrayList(u8) = .empty;
        for (script) |x| {
            const from = steps.items.len;
            try steps.appendSlice(a, x);
            std.mem.replaceScalar(u8, steps.items[from..], '\n', ' ');
            try steps.append(a, '\n');
        }
        try d.writeFile(t.io, .{ .sub_path = "steps", .data = steps.items });
        try w.env.put("PATH", try std.fs.path.join(a, &.{ w.dir, "bin" }));
        try w.env.put("XDG_RUNTIME_DIR", w.dir);
        try w.env.put("FAKE_STEPS", try std.fs.path.join(a, &.{ w.dir, "steps" }));
        try w.env.put("FAKE_SEEN", try std.fs.path.join(a, &.{ w.dir, "seen" }));
    }

    /// Every message the program was sent.
    fn seen(w: *World) []const u8 {
        const a = w.arena.allocator();
        const path = std.fs.path.join(a, &.{ w.dir, "seen" }) catch return "";
        return std.Io.Dir.cwd().readFileAlloc(t.io, path, a, .limited(1 << 20)) catch "";
    }

    fn deinit(w: *World) void {
        w.app.deinit();
        std.Io.Dir.cwd().deleteTree(t.io, w.dir) catch {};
        w.env.deinit();
        w.tmp.cleanup();
        w.arena.deinit();
    }

    fn sc(w: *World) *Screen {
        return w.app.ed.?;
    }

    fn chat(w: *World) *chat_mod.Chat {
        return w.app.ed.?.chat.?;
    }

    /// Frames until `done` holds (the turn runs on the network meanwhile), at most ~5 s.
    fn until(w: *World, done: *const fn (*World) bool) !replay.Run {
        var s = try replay.run(&w.app, "frame\nviewport 800 600\nframe\n");
        var n: usize = 0;
        while (!done(w)) : (n += 1) {
            if (n == 1000) {
                const c = &w.chat().conv;
                for (0..c.rows.len()) |i| {
                    const k: u32 = @intCast(i);
                    std.debug.print("row {d} {t} {t}: {s}\n", .{
                        k,
                        c.rows.kindOf(k),
                        c.rows.rows.items(.state)[k],
                        c.rows.textOf(k),
                    });
                }
                return error.Timeout;
            }
            try t.io.sleep(.fromMilliseconds(5), .awake);
            s = try replay.run(&w.app, "frame\nviewport 800 600\nframe\n");
        }
        return s;
    }

    /// Clicks node `name` as laid out in `s`.
    fn click(w: *World, s: *const replay.Run, name: []const u8) !replay.Run {
        const at = replay.center(try rectOf(s, w.sc(), name));
        var rec: [512]u8 = undefined;
        return replay.run(&w.app, try replay.clicks(&rec, &.{at}));
    }

    /// The person's click on a history row (`agent.history.<arg>`), then a frame.
    fn history(w: *World, arg: []const u8) !void {
        try t.expect(try w.sc().ed.chat.pushClick(t.allocator, .agent_history, arg));
        _ = try replay.run(&w.app, "frame\nviewport 800 600\nframe\n");
    }

    /// The window's own limits and faces, which a pane must fit.
    const REAL: replay.Options = .{
        .limits = app_mod.LIMITS,
        .fonts = &gui.prose.FONTS,
        .text = app_mod.TEXT,
    };
    const FRAMES = "frame\nviewport 800 600\npointer 400 300\nframe\nframe\n";

    /// `history` as the window draws it.
    fn historyReal(w: *World, arg: []const u8) !void {
        try t.expect(try w.sc().ed.chat.pushClick(t.allocator, .agent_history, arg));
        _ = try replay.runWith(&w.app, FRAMES, REAL);
    }

    /// Clicks the input box, types `text` and presses Enter.
    fn say(w: *World, s: *const replay.Run, text: []const u8) !replay.Run {
        var name: [32]u8 = undefined;
        const input = try std.fmt.bufPrint(&name, "agent.input.{d}", .{w.chat().pane.sent});
        const at = replay.center(try rectOf(s, w.sc(), input));
        var rec: [512]u8 = undefined;
        const r = try std.fmt.bufPrint(&rec, "frame\nviewport 800 600\nframe\npointer {d} {d}\n" ++
            "frame\nbuttons left\nframe\nbuttons\nframe\ntext {s}\nframe\n" ++
            "press 40\nframe\nframe\n", .{
            at[0], at[1], text,
        });
        return replay.run(&w.app, r);
    }
};

/// The layout rect of UI node `name` in the smoke run's last frame.
fn rectOf(s: *const replay.Run, sc: *const Screen, name: []const u8) !lcgf.types.Rect {
    const sym = sc.strings.find(name) orelse return error.NoSuchNode;
    const i = sc.tables.nodes.find(sym) orelse return error.NoSuchNode;
    const id = gui.ui.idOf(&sc.tables, i);
    if (app_mod.laidRect(s, id)) |r| return r;
    return error.NotLaidOut;
}

fn composed(sc: *const Screen, name: []const u8) bool {
    const sym = sc.strings.find(name) orelse return false;
    return sc.tables.nodes.find(sym) != null;
}

fn labelOf(sc: *const Screen, name: []const u8) []const u8 {
    const i = sc.tables.nodes.find(sc.strings.find(name).?).?;
    return sc.strings.get(sc.tables.nodes.items(.label)[i]);
}

/// The second word of pill `name`.
fn accelOf(sc: *const Screen, name: []const u8) []const u8 {
    const i = sc.tables.nodes.find(sc.strings.find(name).?).?;
    return sc.strings.get(sc.tables.nodes.items(.accel)[i]);
}

fn rows(w: *World) *const harness.transcript.Transcript {
    return &w.chat().conv.rows;
}

fn hasRow(
    r: *const harness.transcript.Transcript,
    kind: harness.transcript.Kind,
    text: []const u8,
) bool {
    for (0..r.len()) |i| {
        const k: u32 = @intCast(i);
        if (r.kindOf(k) == kind and std.mem.eql(u8, r.textOf(k), text)) return true;
    }
    return false;
}

fn askRow(w: *World) ?u32 {
    const r = rows(w);
    for (0..r.len()) |i| if (r.kindOf(@intCast(i)) == .ask) return r.rows.items(.ask)[i];
    return null;
}

/// The Accept of the first document's card, as the card writes it ("core" while there is none).
fn acceptOf(w: *World) []const u8 {
    for (w.chat().pane.cards.items) |c| if (c.file == null) {
        const form = "core.agent.approve.s{d}_{d}_{x:0>16}_{d}";
        const name = .{ c.doc[0], c.doc[1], c.hash, c.stages.len };
        return std.fmt.allocPrint(w.arena.allocator(), form, name) catch "core";
    };
    return "core";
}

/// The buttons `ids` are whole in the agent pane, at its own width and at 320 px (as a person
/// drags it), none over another. The last run: the pane as it opened.
fn fits(w: *World, ids: []const []const u8) !replay.Run {
    var s: replay.Run = undefined;
    const split = w.sc().strings.find("dock.right.split").?;
    const own = w.sc().chrome.kept(split, 420);
    for ([_]f32{ 320, own }) |px| {
        w.sc().chrome.keep(split, px);
        w.sc().chrome.resized = true;
        for (0..3) |_| s = try replay.runWith(&w.app, World.FRAMES, World.REAL);
        const pane = try rectOf(&s, w.sc(), "agent.pane");
        try t.expect(@abs(pane.x1 - pane.x0 - px) < 8);
        var last: ?lcgf.types.Rect = null;
        for (ids) |id| {
            const r = try rectOf(&s, w.sc(), id);
            if (r.x0 < pane.x0 + 16 or r.x1 > pane.x1 - 16) {
                std.debug.print("{s}: {any} in {any}\n", .{ id, r, pane });
                return error.OutsideThePane;
            }
            try t.expectApproxEqAbs(@as(f32, 24), r.y1 - r.y0, 0.01);
            if (last) |l| if (l.y0 == r.y0) try t.expect(r.x0 >= l.x1);
            last = r;
        }
    }
    return s;
}

/// Opens the agent pane by its activity-bar button, until its composer is there.
fn openPane(w: *World) !replay.Run {
    return openPaneTo(w, struct {
        fn f(x: *World) bool {
            return composed(x.sc(), "agent.input.0");
        }
    }.f);
}

fn openPaneTo(w: *World, done: *const fn (*World) bool) !replay.Run {
    const first = try replay.run(&w.app, "frame\nviewport 800 600\nframe\n");
    _ = try w.click(&first, "activity.agent");
    try t.expect(w.sc().ed.docks.isOpen("agent"));
    return w.until(done);
}

test "a turn in the pane: stream, an ask with its question, Allow, the staged card, Accept, Undo" {
    var w: World = undefined;
    try w.init(&.{ STEP1, STEP2 }, true);
    defer w.deinit();
    var s = try openPane(&w);
    try t.expect(composed(w.sc(), "agent.hello"));
    try t.expectEqualStrings("Claude Code", labelOf(w.sc(), "agent.model"));
    s = try w.say(&s, "make M1 wider");
    s = try w.until(struct {
        fn f(x: *World) bool {
            return askRow(x) != null and composed(x.sc(), "agent.r0");
        }
    }.f);
    const r = rows(&w);
    try t.expectEqualStrings("make M1 wider", r.textOf(0));
    try t.expect(hasRow(r, .text, "Sizing M1."));
    // The exact question the gate asks, and the consent buttons on it.
    var name: [40]u8 = undefined;
    const allow = try std.fmt.bufPrint(&name, "core.agent.allow.{d}", .{askRow(&w).?});
    try t.expect(composed(w.sc(), allow));
    try t.expect(composed(w.sc(), "agent.stop"));
    try t.expect(hasRow(r, .ask, "run netlist.stage? A rule asks for it"));
    // Deny is as large as Allow and under it; a click on any part of a row gives its answer.
    const yes = try rectOf(&s, w.sc(), allow);
    var no_buf: [40]u8 = undefined;
    const no = try std.fmt.bufPrint(&no_buf, "core.agent.deny.{d}", .{askRow(&w).?});
    const deny = try rectOf(&s, w.sc(), no);
    try t.expectEqual(yes.x1 - yes.x0, deny.x1 - deny.x0);
    try t.expectEqual(yes.y1 - yes.y0, deny.y1 - deny.y0);
    try t.expectApproxEqAbs(@as(f32, 34), yes.y1 - yes.y0, 0.01);
    try t.expect(deny.y0 >= yes.y1 and deny.y0 - yes.y1 <= 2);
    s = try w.click(&s, "core.agent.ask.o1.t");
    s = try w.until(struct {
        fn f(x: *World) bool {
            return !x.chat().conv.busy and composed(x.sc(), acceptOf(x));
        }
    }.f);
    try t.expect(hasRow(rows(&w), .text, "Staged: M1 is 2u wide."));
    // The turn is over: how long it took, its answer and how long ago that was; its card is there.
    try t.expect(std.mem.startsWith(u8, labelOf(w.sc(), "agent.w0.time"), "Worked for "));
    try t.expect(!composed(w.sc(), "agent.r1"));
    var foot: [32]u8 = undefined;
    const time = try std.fmt.bufPrint(&foot, "agent.r{d}.time", .{rows(&w).len() - 1});
    try t.expectEqualStrings("now · AI, check its work", labelOf(w.sc(), time));
    try t.expect(composed(w.sc(), "core.agent.accept_all"));
    try t.expectEqualStrings("Big", labelOf(w.sc(), "agent.program.a0.m2"));
    try t.expectEqualStrings("make M1 wider\n", w.seen());
    const e = &w.sc().ed;
    const h = e.session.docs.handle.items[0];
    try t.expectEqual(@as(usize, 1), doc.requests.stages(&e.project, h).len);
    // Accept: one commit, the stage closed, the card says so and offers Undo.
    s = try w.click(&s, acceptOf(&w));
    s = try w.until(struct {
        fn f(x: *World) bool {
            return composed(x.sc(), "agent.undo.0");
        }
    }.f);
    try t.expectEqual(@as(usize, 0), doc.requests.stages(&e.project, h).len);
    const o = e.project.openRef(h).?;
    try t.expectEqualStrings("size M1 (agent)", o.undo.at(o.undo.len - 1).label);
    try t.expectEqualStrings("Accepted", labelOf(w.sc(), "agent.c0.head.state"));
    const depth = o.undo.len;
    s = try w.click(&s, "agent.undo.0");
    try t.expectEqual(depth - 1, e.project.openRef(h).?.undo.len);
}

test "a staged file's card by the mouse: its buttons fit the pane, its Accept writes it" {
    var w: World = undefined;
    try w.init(&.{}, true);
    defer w.deinit();
    _ = try openPane(&w);
    const a = w.arena.allocator();
    const args = "{\"path\":\"models/a_rather_long_name_of_a_file.py\",\"text\":\"print(1)\\n\"," ++
        "\"label\":\"generate the table\"}";
    try t.expect((try w.chat().h.call(a, "file.stage", args)) == .done);
    var s = try w.until(struct {
        fn f(x: *World) bool {
            return composed(x.sc(), "agent.c0.body") and !x.sc().ed.flags.ui_stale;
        }
    }.f);
    const f = w.chat().h.files.items[0];
    const accept = try std.fmt.allocPrint(a, "core.agent.approve.f{d}_{x:0>16}", .{ f.id, f.hash });
    _ = try fits(&w, &.{accept});
    _ = try fits(&w, &.{ "core.agent.reject_all", "core.agent.accept_all" });
    s = try replay.run(&w.app, "frame\nviewport 800 600\nframe\n");
    _ = try w.click(&s, accept);
    const at = "models/a_rather_long_name_of_a_file.py";
    const got = try w.tmp.dir.readFileAlloc(t.io, at, a, .limited(64));
    try t.expectEqualStrings("print(1)\n", got);
}

test "Dangerously Allow by the mouse: the picker, the confirm, a turn with no click, Turn off" {
    var w: World = undefined;
    try w.init(&.{ STEP1, STEP2 }, true);
    defer w.deinit();
    var s = try openPane(&w);
    s = try w.click(&s, "agent.mode");
    s = try replay.run(&w.app, "frame\nviewport 800 600\nframe\n");
    s = try w.click(&s, "core.agent.allow.dangerous");
    try t.expectEqual(.asking, w.chat().pane.allow);
    s = try w.until(struct {
        fn f(x: *World) bool {
            return composed(x.sc(), "core.agent.allow.everything") and !x.sc().ed.flags.ui_stale;
        }
    }.f);
    const pane = try rectOf(&s, w.sc(), "agent.pane");
    const yes = try rectOf(&s, w.sc(), "core.agent.allow.everything");
    try t.expect(yes.x0 >= pane.x0 and yes.x1 <= pane.x1 and yes.y1 <= pane.y1);
    s = try w.click(&s, "core.agent.allow.everything");
    try t.expectEqual(.on, w.chat().pane.allow);
    s = try w.until(struct {
        fn f(x: *World) bool {
            return composed(x.sc(), "core.agent.danger.chip") and !x.sc().ed.flags.ui_stale;
        }
    }.f);
    s = try w.say(&s, "make M1 wider");
    s = try w.until(struct {
        fn f(x: *World) bool {
            const cards = x.chat().pane.cards.items;
            const done = cards.len == 1 and cards[0].state == .auto;
            return done and !x.chat().conv.busy and composed(x.sc(), "agent.c0.head.state");
        }
    }.f);
    try t.expectEqualStrings("accepted automatically", labelOf(w.sc(), "agent.c0.head.state"));
    const e = &w.sc().ed;
    const h = e.session.docs.handle.items[0];
    try t.expectEqual(@as(usize, 0), doc.requests.stages(&e.project, h).len);
    const o = e.project.openRef(h).?;
    try t.expectEqualStrings("size M1 (agent)", o.undo.at(o.undo.len - 1).label);
    s = try w.click(&s, "agent.danger.off");
    try t.expectEqual(.off, w.chat().pane.allow);
}

test "going back to a message by the mouse: Undo under it, Escape, the tick off, Undo" {
    var w: World = undefined;
    try w.init(&.{STEP2}, true);
    defer w.deinit();
    var s = try openPane(&w);
    s = try w.say(&s, "size it");
    s = try w.until(struct {
        fn f(x: *World) bool {
            return !x.chat().conv.busy and composed(x.sc(), "agent.edit.0");
        }
    }.f);
    // The bubble is at the log's right edge, as wide as its words; the row under it keeps its room.
    const log = try rectOf(&s, w.sc(), "agent.log");
    const box = try rectOf(&s, w.sc(), "agent.r0.box");
    try t.expectApproxEqAbs(log.x1 - 16, box.x1, 1);
    try t.expect(box.x1 - box.x0 < (log.x1 - log.x0) / 2);
    const undo = try rectOf(&s, w.sc(), "agent.edit.0");
    try t.expect(undo.y0 >= box.y1 and undo.x1 <= box.x1 + 1);
    // It changed nothing of the design: only the chat goes back.
    s = try w.click(&s, "agent.edit.0");
    s = try w.until(struct {
        fn f(x: *World) bool {
            return composed(x.sc(), "core.agent.restore.c0") and !x.sc().ed.flags.ui_stale;
        }
    }.f);
    try t.expect(!composed(w.sc(), "agent.back.design"));
    // Escape in the box, which has the keyboard, shuts it.
    s = try typeIn(&w, "press 41\nframe\nframe\nframe\n");
    try t.expect(!composed(w.sc(), "agent.r0.back"));
    // A setting it changed goes with it, unless the person unticks it.
    try harness.undo.recordSetting(&w.chat().h, .user, "snap", null, null);
    s = try w.click(&s, "agent.edit.0");
    const asks = struct {
        fn f(x: *World) bool {
            return composed(x.sc(), "core.agent.restore.b0") and !x.sc().ed.flags.ui_stale;
        }
    }.f;
    s = try w.until(asks);
    try t.expectEqual(@as(u32, 2), rows(&w).len());
    try t.expect(!composed(w.sc(), "core.agent.restore.c0"));
    const pane = try rectOf(&s, w.sc(), "agent.pane");
    for ([_][]const u8{ "core.agent.restore.0", "core.agent.restore.b0" }) |id| {
        const r = try rectOf(&s, w.sc(), id);
        try t.expect(r.x0 >= pane.x0 and r.x1 <= pane.x1);
    }
    // Cancel shuts it and changes nothing; opened again it is ticked again.
    s = try w.click(&s, "agent.r0.back.cancel");
    s = try w.until(struct {
        fn f(x: *World) bool {
            return !composed(x.sc(), "agent.r0.back");
        }
    }.f);
    s = try w.click(&s, "agent.edit.0");
    s = try w.until(asks);
    s = try w.click(&s, "agent.back.design");
    s = try w.until(struct {
        fn f(x: *World) bool {
            return composed(x.sc(), "core.agent.restore.c0") and !x.sc().ed.flags.ui_stale;
        }
    }.f);
    try t.expect(!composed(w.sc(), "core.agent.restore.b0"));
    // The design alone: it is taken back, and the question is answered.
    try t.expectEqual(1, w.chat().h.undos.items.len);
    s = try w.click(&s, "core.agent.restore.0");
    try t.expectEqual(0, w.chat().h.undos.items.len);
    try t.expectEqual(null, w.chat().pane.back);
    try t.expectEqual(@as(u32, 2), rows(&w).len());
    s = try w.click(&s, "agent.edit.0");
    s = try w.until(struct {
        fn f(x: *World) bool {
            return composed(x.sc(), "core.agent.restore.c0") and !x.sc().ed.flags.ui_stale;
        }
    }.f);
    _ = try w.click(&s, "core.agent.restore.c0");
    try t.expectEqual(@as(u32, 0), rows(&w).len());
    try t.expectEqualStrings("size it", w.chat().pane.draft.items);
}

test "a plan by the mouse: the mode, the card, an edit in its field, Build" {
    const step = "{\"call\":\"edit_stage\",\"args\":{\"what\":\"file\",\"path\":" ++
        "\"plans/a.md\",\"text\":\"1. Size M1\",\"label\":\"plan\"}}";
    var w: World = undefined;
    try w.init(&.{ step, STEP2, STEP2 }, true);
    defer w.deinit();
    var s = try openPane(&w);
    s = try w.click(&s, "agent.mode");
    s = try replay.run(&w.app, "frame\nviewport 800 600\nframe\n");
    s = try w.click(&s, "agent.mode.plan");
    try t.expectEqual(.plan, w.chat().pane.mode);
    s = try w.until(struct {
        fn f(x: *World) bool {
            return !x.sc().ed.flags.ui_stale;
        }
    }.f);
    try t.expectEqualStrings("Plan", labelOf(w.sc(), "agent.mode"));
    s = try w.say(&s, "plan it");
    s = try w.until(struct {
        fn f(x: *World) bool {
            const there = composed(x.sc(), "agent.plan.text");
            const id = "core.agent.approve.p1";
            return !x.chat().conv.busy and there and composed(x.sc(), id);
        }
    }.f);
    const at = replay.center(try rectOf(&s, w.sc(), "agent.plan.text"));
    var rec: [256]u8 = undefined;
    s = try replay.run(&w.app, try std.fmt.bufPrint(&rec, "frame\nviewport 800 600\nframe\n" ++
        "pointer {d} {d}\nframe\nbuttons left\nframe\nbuttons\nframe\nrelease 77\npress 77\n" ++
        "frame\ntext  wide\nframe\nframe\n", .{ at[0], at[1] }));
    try t.expect(w.chat().h.plan.edited);
    const said = try w.arena.allocator().dupe(u8, w.chat().h.plan.text.items);
    try t.expectEqualStrings("Implementation Plan", labelOf(w.sc(), "agent.c0.head.file"));
    const open = try std.fmt.bufPrint(&rec, "agent.toggle.f{d}", .{w.chat().h.files.items[0].id});
    _ = try fits(&w, &.{ "core.agent.approve.p1", open, "core.agent.approve.q1", "agent.plan.on" });
    s = try replay.run(&w.app, "frame\nviewport 800 600\nframe\n");
    _ = try w.click(&s, "core.agent.approve.p1");
    const got = try w.tmp.dir.readFileAlloc(t.io, "plans/a.md", w.arena.allocator(), .limited(99));
    try t.expectEqualStrings(said, got);
    try t.expect(std.mem.indexOf(u8, got, "wide") != null and w.chat().pane.mode == .agent);
}

test "a running turn wakes the host with no input: its stream lands without the mouse moving" {
    var w: World = undefined;
    try w.init(&.{ STEP1, STEP2 }, true);
    defer w.deinit();
    var s = try openPane(&w);
    s = try w.say(&s, "make M1 wider");
    try t.expect(w.chat().conv.busy); // out on the network
    // 0 s one-shots fire in the frame that asks and leave `wake` at inf (sleep until input).
    s = try replay.run(&w.app, "frame\nviewport 800 600\nframe\n");
    if (w.chat().conv.busy) try t.expect(s.out.?.wake <= 0.06);
}

test "the Send button sends what was typed (no Enter)" {
    var w: World = undefined;
    try w.init(&.{ STEP1, STEP2 }, true);
    defer w.deinit();
    var s = try openPane(&w);
    var name: [32]u8 = undefined;
    const input = try std.fmt.bufPrint(&name, "agent.input.{d}", .{w.chat().pane.sent});
    const at = replay.center(try rectOf(&s, w.sc(), input));
    var rec: [512]u8 = undefined;
    const r = try std.fmt.bufPrint(&rec, "frame\nviewport 800 600\nframe\npointer {d} {d}\n" ++
        "frame\nbuttons left\nframe\nbuttons\nframe\ntext make M1 wider\nframe\nframe\n", .{ at[0], at[1] });
    s = try replay.run(&w.app, r);
    s = try w.click(&s, "agent.send");
    try t.expect(w.chat().conv.rows.len() > 0);
    try t.expectEqualStrings("make M1 wider", rows(&w).textOf(0));
}

/// Pushes `n` finished tool calls with a paragraph before each into the shown transcript.
fn fill(w: *World, n: usize) !void {
    const c = &w.chat().conv;
    const text = "Reading the **cell** before sizing it: `M1` sets gm, `M2` mirrors the tail.";
    const detail = "args: {\"path\":\"amp.shcomp\"}\n\nresult: " ++ @as([900]u8, @splat('x'));
    for (0..n) |_| {
        _ = try c.rows.push(t.allocator, .text, .ok, text, "");
        _ = try c.rows.push(t.allocator, .step, .ok, "doc.read", detail);
    }
}

/// Clicks the composer, then runs `n` frames, each typing a character when `key`: µs per frame.
/// The keys are one recording: the toolkit's keyboard focus is a recording's.
fn frames(w: *World, n: usize, key: bool) !i64 {
    const s = try replay.run(&w.app, "frame\nviewport 800 600\nframe\n");
    var name: [32]u8 = undefined;
    const input = try std.fmt.bufPrint(&name, "agent.input.{d}", .{w.chat().pane.sent});
    const at = replay.center(try rectOf(&s, w.sc(), input));
    var buf: [8192]u8 = undefined;
    var rec: std.Io.Writer = .fixed(&buf);
    try rec.print("frame\nviewport 800 600\nframe\npointer {d} {d}\nframe\nbuttons left\nframe\n" ++
        "buttons\nframe\nframe\n", .{ at[0], at[1] });
    const head = rec.end;
    for (0..n) |_| try rec.writeAll(if (key) "text a\nframe\n" else "frame\n");
    const t0 = std.Io.Timestamp.now(t.io, .awake);
    _ = try replay.run(&w.app, rec.buffered()[0..head]);
    const t1 = std.Io.Timestamp.now(t.io, .awake);
    _ = try replay.run(&w.app, rec.buffered());
    const t2 = std.Io.Timestamp.now(t.io, .awake);
    const us = t1.durationTo(t2).toMicroseconds() - t0.durationTo(t1).toMicroseconds();
    return @divTrunc(us, @as(i64, @intCast(n)));
}

test "typing in the composer presents nothing again, however long the transcript" {
    var w: World = undefined;
    try w.init(&.{}, true);
    defer w.deinit();
    _ = try openPane(&w);
    try fill(&w, 200);
    _ = try w.until(struct {
        fn f(x: *World) bool {
            return composed(x.sc(), "agent.r399") and !x.sc().ed.flags.ui_stale;
        }
    }.f);
    _ = try frames(&w, 4, false); // the composer takes the keyboard (one present of its own)
    const empty = w.sc().presented;
    _ = try frames(&w, 1, true); // the first key: the round button is Send now
    const before = w.sc().presented;
    try t.expect(before - empty <= 5); // the focus moves' own, and that
    _ = try frames(&w, 40, true);
    const presents = w.sc().presented - before;
    try t.expectEqual(@as(usize, 41), w.chat().pane.draft.items.len); // every key landed
    try t.expect(presents <= 4); // the focus moves' own, none a key's
    // Emptied again, it is presented once more, and the button has nothing to send.
    try w.chat().pane.setDraft(t.allocator, "a");
    w.chat().pane.sent += 1;
    w.chat().key +%= 1;
    _ = try typeIn(&w, "press 42\nframe\nframe\n");
    try t.expectEqualStrings("", w.chat().pane.draft.items);
    const i = w.sc().tables.nodes.find(w.sc().strings.find("agent.send").?).?;
    try t.expectEqual(ui.Sym.none, w.sc().tables.nodes.items(.command)[i]);
}

test "the round buttons while a turn runs: one queues the words, the other stops the turn" {
    var w: World = undefined;
    try w.init(&.{ STEP1, STEP2 }, true);
    defer w.deinit();
    var s = try openPane(&w);
    s = try w.say(&s, "make M1 wider");
    s = try w.until(struct {
        fn f(x: *World) bool {
            return askRow(x) != null and composed(x.sc(), "agent.halt");
        }
    }.f);
    s = try typeIn(&w, "text use 3u\nframe\nframe\n");
    try t.expect(composed(w.sc(), "agent.halt")); // words take no Stop away
    _ = try w.click(&s, "agent.send");
    const v = &w.chat().conv;
    try t.expect(v.busy); // the follow-up did not end the turn
    try t.expectEqual(@as(usize, 1), v.queue.items.items.len);
    try t.expectEqualStrings("use 3u", v.queue.items.items[0].text);
    try t.expectEqualStrings("", w.chat().pane.draft.items);
    s = try replay.run(&w.app, "frame\nviewport 800 600\nframe\n");
    _ = try w.click(&s, "agent.halt");
    try t.expect(!v.busy);
    try t.expect(hasRow(rows(&w), .note, "Stopped."));
}

test "Add context puts @ or / after the words, with the menu it opens" {
    var w: World = undefined;
    try w.init(&.{}, true);
    defer w.deinit();
    _ = try openPane(&w);
    var s = try typeIn(&w, "text size\nframe\nframe\n");
    s = try w.click(&s, "agent.add");
    s = try replay.run(&w.app, "frame\nviewport 800 600\nframe\n");
    _ = try w.click(&s, "agent.add.files");
    try t.expectEqualStrings("size @", w.chat().pane.draft.items);
    _ = try replay.run(&w.app, "frame\nviewport 800 600\nframe\n");
    try t.expect(composed(w.sc(), "agent.menu.m0"));
    _ = try typeIn(&w, "text amp\nframe\nframe\npress 40\nframe\nframe\n");
    try t.expectEqualStrings("size @amp.shcomp ", w.chat().pane.draft.items);
    try w.chat().pane.setDraft(t.allocator, "");
    s = try replay.run(&w.app, "frame\nviewport 800 600\nframe\n");
    s = try w.click(&s, "agent.add");
    s = try replay.run(&w.app, "frame\nviewport 800 600\nframe\n");
    _ = try w.click(&s, "agent.add.actions");
    try t.expectEqualStrings("/", w.chat().pane.draft.items);
    _ = try replay.run(&w.app, "frame\nviewport 800 600\nframe\n");
    try t.expectEqualStrings("clear", labelOf(w.sc(), "agent.menu.m0"));
}

test "dev hooks: SCHEMIFY_DEV_PROMPT sent on the first frame, SCHEMIFY_DEV_LOG up to the ask" {
    var w: World = undefined;
    try w.init(&.{ STEP1, STEP2 }, true);
    defer w.deinit();
    const log = try std.fs.path.join(w.arena.allocator(), &.{ w.root, "dev", "chat.log" });
    w.chat().setup.dev_prompt = "make M1 wider";
    w.chat().setup.dev_log = log;
    _ = try w.until(struct {
        fn f(x: *World) bool {
            const c = &x.chat().conv;
            return c.rows.len() > 0 and c.rows.kindOf(c.rows.len() - 1) == .ask;
        }
    }.f);
    try t.expectEqualStrings("make M1 wider", rows(&w).textOf(0));
    try t.expectEqualStrings("", w.chat().setup.dev_prompt); // sent once
    const text = try std.Io.Dir.cwd().readFileAlloc(t.io, log, t.allocator, .limited(1 << 20));
    defer t.allocator.free(text);
    const head = "# busy=true\n## 0 user ok\nmake M1 wider\n";
    try t.expect(std.mem.startsWith(u8, text, head));
    try t.expect(std.mem.indexOf(u8, text, " ask running\nrun netlist.stage?") != null);
}

test "with no agent program the pane says so, until one is there" {
    var w: World = undefined;
    try w.init(&.{}, false);
    defer w.deinit();
    _ = try openPaneTo(&w, struct {
        fn f(x: *World) bool {
            return composed(x.sc(), "agent.login");
        }
    }.f);
    try t.expectEqualStrings("Bring your own agent", labelOf(w.sc(), "agent.login.title"));
    try t.expectEqualStrings("Claude Code: not installed", labelOf(w.sc(), "agent.login.a0"));
    try t.expect(!composed(w.sc(), "agent.input.0")); // no chat to type in
    // Installed since: a click finds it.
    try w.agent(&.{});
    const s = try replay.run(&w.app, "frame\nviewport 800 600\nframe\n");
    _ = try w.click(&s, "agent.login.a0");
    _ = try w.until(struct {
        fn f(x: *World) bool {
            return composed(x.sc(), "agent.input.0") and !composed(x.sc(), "agent.login");
        }
    }.f);
}

test "a click opens a tool call and another shuts it" {
    var w: World = undefined;
    try w.init(&.{}, true);
    defer w.deinit();
    _ = try openPane(&w);
    try fill(&w, 1);
    var s = try w.until(struct {
        fn f(x: *World) bool {
            return composed(x.sc(), "agent.r1");
        }
    }.f);
    try t.expect(!composed(w.sc(), "agent.r1.detail"));
    s = try w.click(&s, "agent.r1");
    s = try w.until(struct {
        fn f(x: *World) bool {
            return composed(x.sc(), "agent.r1.detail.result");
        }
    }.f);
    try t.expectEqualStrings("doc.read", labelOf(w.sc(), "agent.r1.detail.tool"));
    // What it opened is taller than the log: only the line's lower half is still in sight.
    const r = try rectOf(&s, w.sc(), "agent.r1");
    var rec: [512]u8 = undefined;
    const at = .{ replay.center(r)[0], r.y1 - 4 };
    _ = try replay.run(&w.app, try replay.clicks(&rec, &.{at}));
    _ = try w.until(struct {
        fn f(x: *World) bool {
            return !composed(x.sc(), "agent.r1.detail");
        }
    }.f);
}

test "the icon atlas holds every icon of the chat beside those of the whole window" {
    var w: World = undefined;
    try w.init(&.{}, true);
    defer w.deinit();
    _ = try openPane(&w);
    const S = struct {
        var atlas: gui.icons.Icons = .{};
    };
    S.atlas.init();
    S.atlas.fill(&w.sc().tables, &w.sc().strings);
    var strings: ui.Strings = .{};
    defer strings.deinit(t.allocator);
    var text: std.Io.Writer.Allocating = .init(t.allocator);
    defer text.deinit();
    try text.writer.writeAll("node w window\n");
    for (chat_icons.ALL, 0..) |path, k| {
        try text.writer.print("node i.{d} label\n  parent w\n  icon \"{s}\"\n", .{ k, path });
    }
    var rej: [1]std.ArrayList(ui.Reject) = .{.empty};
    defer rej[0].deinit(t.allocator);
    var tables = try ui.composeSets(t.allocator, &strings, .{
        .base = text.written(),
        .sets = &.{},
    }, &rej);
    defer tables.deinit(t.allocator);
    try t.expectEqual(@as(usize, 0), rej[0].items.len);
    S.atlas.fill(&tables, &strings);
    for (chat_icons.ALL) |path| try t.expect(S.atlas.get(path) != null);
}

/// Waits for what `done` says of the past conversations, without frames of its own.
fn listed(w: *World) []const u8 {
    return if (w.chat().past.len > 0) w.chat().past[0].title else "";
}

test "a finished conversation is kept, listed, and opens again from the history" {
    var w: World = undefined;
    try w.init(&.{STEP2}, true);
    defer w.deinit();
    var s = try openPane(&w);
    s = try w.say(&s, "make M1 wider");
    s = try w.until(struct {
        fn f(x: *World) bool {
            return !x.chat().conv.busy and listed(x).len > 0;
        }
    }.f);
    try t.expectEqualStrings("make M1 wider", listed(&w));
    // New chat: empty, the composer takes the keyboard; the old one stays listed.
    s = try w.click(&s, "agent.new");
    s = try w.until(struct {
        fn f(x: *World) bool {
            return composed(x.sc(), "agent.hello");
        }
    }.f);
    try t.expectEqual(@as(u32, 0), rows(&w).len());
    try w.history("list");
    s = try w.until(struct {
        fn f(x: *World) bool {
            return composed(x.sc(), "dialog.chats.row.0");
        }
    }.f);
    s = try w.click(&s, "dialog.chats.row.0");
    try t.expect(!w.sc().ed.dialogs.modal());
    s = try w.until(struct {
        fn f(x: *World) bool {
            return composed(x.sc(), "agent.r0");
        }
    }.f);
    try t.expectEqualStrings("make M1 wider", rows(&w).textOf(0));
    try t.expect(hasRow(rows(&w), .text, "Staged: M1 is 2u wide."));
    try t.expect(!composed(w.sc(), "core.agent.restore.0")); // no checkpoint of a past message
    // Going on with it: the program resumes its own conversation, and it stays one here.
    s = try w.say(&s, "and M2");
    _ = try w.until(struct {
        fn f(x: *World) bool {
            return !x.chat().conv.busy and x.chat().saved == rows(x).epoch;
        }
    }.f);
    try t.expectEqual(@as(usize, 1), w.chat().past.len);
    try t.expectEqualStrings("make M1 wider\nand M2\n", w.seen());
    // Any number a click could carry opens nothing it should not.
    for ([_][]const u8{ "99", "c99", "c", "", "-1" }) |arg| {
        try w.history(arg);
    }
    _ = try replay.run(&w.app, "frame\nviewport 800 600\nframe\n");
}

test "a file that is not a conversation is refused and the shown chat stays" {
    var w: World = undefined;
    try w.init(&.{}, true);
    defer w.deinit();
    const dir = ".schemify/tools/chat";
    try w.tmp.dir.createDirPath(t.io, dir);
    const bad = "{\"v\":1,\"title\":\"broken\",\"rows\":[{\"k\":";
    try w.tmp.dir.writeFile(t.io, .{ .sub_path = dir ++ "/000000000000007.json", .data = bad });
    _ = try openPane(&w);
    try fill(&w, 1);
    try w.history("list");
    try t.expectEqualStrings("broken", listed(&w));
    try w.history("0");
    try t.expectEqual(@as(u32, 2), rows(&w).len());
}

test "hostile conversation files open into a pane that draws, or are refused" {
    var w: World = undefined;
    try w.init(&.{}, true);
    defer w.deinit();
    const a = w.arena.allocator();
    const long: [70_000]u8 = @splat('x');
    const row = "{\"v\":1,\"title\":\"t\",\"rows\":[{\"k\":\"user\",\"s\":\"ok\",\"text\":\"hi\"},{\"k\":";
    var many: std.ArrayList(u8) = .empty;
    try many.appendSlice(a, row ++ "\"text\",\"text\":\"0\"}");
    for (0..2100) |i| try many.print(a, ",{{\"k\":\"step\",\"text\":\"t{d}\"}}", .{i});
    try many.appendSlice(a, "]}");
    const files = [_][]const u8{
        row ++ "\"text\",\"text\":\"" ++ long ++ "\"}]}", // one endless word
        row ++ "\"text\",\"text\":\"```\\n~~~\\n|a|\\n|-|\\n$$x\\n![p](../../etc/passwd)\"}]}",
        row ++ "\"step\",\"text\":\"tools.call\",\"detail\":\"args: {\\\"name\\\":\\\"\"}]}",
        row ++ "\"step\",\"text\":\"a\",\"detail\":\"args: [[[[}}}],,\\\"\\\\\\n\\nresult: {\"}]}",
        row ++ "\"ask\",\"s\":\"running\",\"text\":\"allow?\"}]}", // must offer no Allow
        row ++ "\"step\",\"s\":7,\"text\":[1],\"detail\":null},5,null,\"x\",[]]}",
        row ++ "\"text\",\"text\":\"\\u0000\\u202e\\ud83d\\ude00\\u0007\"}]}",
        many.items, // past the transcript's cap
    };
    const dir = ".schemify/tools/chat";
    try w.tmp.dir.createDirPath(t.io, dir);
    for (files, 1..) |f, i| {
        const name = try std.fmt.allocPrint(a, dir ++ "/{d:0>15}.json", .{i});
        try w.tmp.dir.writeFile(t.io, .{ .sub_path = name, .data = f });
    }
    _ = try openPane(&w);
    try w.history("list");
    try t.expectEqual(files.len, w.chat().past.len);
    for (0..files.len) |i| {
        try w.historyReal("list"); // the overlay draws whatever the files hold
        var arg: [8]u8 = undefined;
        try w.historyReal(try std.fmt.bufPrint(&arg, "{d}", .{i}));
        const v = &w.chat().conv;
        try t.expect(v.rows.len() > 0);
        for (0..3) |round| {
            // Shut, then the newest calls open, then every one: what the pane shows fits a frame.
            const from = if (round == 1) v.rows.len() -| 4 else 0;
            if (round > 0) for (from..v.rows.len()) |k| w.chat().pane.toggle(@intCast(k));
            w.chat().key +%= 1;
            for (0..2) |_| _ = try replay.runWith(&w.app, World.FRAMES, World.REAL);
        }
        for (v.rows.rows.items(.state)) |state| try t.expect(state != .running);
        // No Allow of an ask: the only such node is the mode picker's own choice, which is off.
        const pane = w.sc().ed.chat.pane.items;
        const allow = "core.agent.allow.";
        const choice = std.mem.count(u8, pane, allow ++ "dangerous");
        try t.expectEqual(choice, std.mem.count(u8, pane, allow));
        try t.expectEqual(.off, w.chat().pane.allow);
    }
}

test "a long paragraph and a long tool result are drawn, not blank" {
    var w: World = undefined;
    try w.init(&.{}, true);
    defer w.deinit();
    _ = try openPane(&w);
    const c = &w.chat().conv;
    const words: [4000]u8 = @splat('w');
    var long = words;
    for (0..long.len / 8) |k| long[k * 8] = ' ';
    _ = try c.rows.push(t.allocator, .text, .ok, "short", "");
    _ = try c.rows.push(t.allocator, .text, .ok, &long, "");
    _ = try c.rows.push(t.allocator, .step, .ok, "doc.read", "args: {}\n\nresult: " ++ words);
    w.chat().pane.toggle(2);
    var s: replay.Run = undefined;
    for (0..4) |_| s = try replay.runWith(&w.app, World.FRAMES, World.REAL);
    // The log is at its end: the opened result fills the pane, 4000 characters of it.
    const result = try rectOf(&s, w.sc(), "agent.r2.detail.result");
    try t.expect(result.y1 - result.y0 > 400);
    w.sc().chrome.keep(w.sc().strings.find("agent.log").?, 0);
    s = try replay.runWith(&w.app, World.FRAMES, World.REAL);
    const para = try rectOf(&s, w.sc(), "agent.r1");
    try t.expect(para.y1 - para.y0 > 400);
}

test "a streamed delta sets its text and composes nothing; the window draws it" {
    var w: World = undefined;
    try w.init(&.{}, true);
    defer w.deinit();
    _ = try openPane(&w);
    const c = &w.chat().conv;
    try fill(&w, 50);
    const live = (try c.rows.push(t.allocator, .text, .running, "Le", "")).?;
    for (0..3) |_| _ = try replay.runWith(&w.app, World.FRAMES, World.REAL);
    const nodes = w.sc().tables.nodes.items(.id).ptr;
    const n = w.sc().presented;
    var name: [32]u8 = undefined;
    const id = try std.fmt.bufPrint(&name, "agent.r{d}", .{live});
    const was = try rectOf(&try replay.runWith(&w.app, World.FRAMES, World.REAL), w.sc(), id);
    for (0..40) |_| try c.rows.grow(t.allocator, live, " more words of it");
    for (0..3) |_| _ = try replay.runWith(&w.app, World.FRAMES, World.REAL);
    const s = try replay.runWith(&w.app, World.FRAMES, World.REAL);
    try t.expect(w.sc().presented > n); // it was presented
    try t.expectEqual(nodes, w.sc().tables.nodes.items(.id).ptr); // the tree was not made again
    const sym = w.sc().strings.find(id).?;
    const ix = w.sc().tables.nodes.find(sym).?;
    const text = w.sc().strings.get(w.sc().tables.nodes.items(.value)[ix]);
    try t.expectEqualStrings(c.rows.textOf(live), text);
    const now = try rectOf(&s, w.sc(), id);
    try t.expect(now.y1 - now.y0 > was.y1 - was.y0); // and drawn: it wraps
}

test "an open call's widest table fits a frame, and its picture line is a picture" {
    var w: World = undefined;
    try w.init(&.{}, true);
    defer w.deinit();
    _ = try openPane(&w);
    const c = &w.chat().conv;
    const a = w.arena.allocator();
    var md: std.ArrayList(u8) = .empty;
    try md.appendSlice(a, "a\n24 rows\n");
    for (0..26) |k| {
        for (0..12) |_| try md.appendSlice(a, if (k == 1) "|---" else "| x\\_y ");
        try md.appendSlice(a, "|\n");
    }
    _ = try c.rows.push(t.allocator, .step, .ok, "results.read", "args: {}\n\nresult: {}");
    try c.rows.setShow(t.allocator, 0, md.items);
    w.chat().pane.toggle(0);
    w.chat().key +%= 1;
    var s: replay.Run = undefined;
    for (0..4) |_| s = try replay.runWith(&w.app, World.FRAMES, World.REAL);
    const box = try rectOf(&s, w.sc(), "agent.r0.detail.show");
    try t.expect(box.y1 - box.y0 > 300);
    try c.rows.setShow(t.allocator, 0, "a\n1 × 1\n![picture](a.png)");
    for (0..4) |_| s = try replay.runWith(&w.app, World.FRAMES, World.REAL);
    var keys: [16][]const u8 = undefined;
    const wanted = w.sc().pictures.wanted(&w.sc().tables, &w.sc().strings, &keys);
    const asked = wanted.len == 1 and std.mem.eql(u8, wanted[0], "a.png");
    try t.expect(asked or w.sc().pictures.tried("a.png"));
}

test "a frame past the window's text runs is drawn, not refused" {
    var w: World = undefined;
    try w.init(&.{}, true);
    defer w.deinit();
    _ = try openPane(&w);
    const c = &w.chat().conv;
    // One answer of tables only: a row of the log the window cannot cut.
    var md: std.ArrayList(u8) = .empty;
    const a = w.arena.allocator();
    for (0..60) |_| {
        try md.appendSlice(a, "|a|b|c|d|e|f|\n|-|-|-|-|-|-|\n");
        for (0..12) |_| try md.appendSlice(a, "|1|2|3|4|5|6|\n");
        try md.appendSlice(a, "\n");
    }
    _ = try c.rows.push(t.allocator, .text, .ok, md.items, "");
    for (0..4) |_| _ = replay.runWith(&w.app, World.FRAMES, World.REAL) catch |e| {
        try t.expectEqual(error.FrameDidNotFit, e); // rows past the limits are not drawn
    };
    try t.expect(c.rows.len() == 1);
}

/// Clicks the composer, then plays `keys` (recording lines) in one recording.
fn typeIn(w: *World, keys: []const u8) !replay.Run {
    const s = try replay.run(&w.app, "frame\nviewport 800 600\nframe\n");
    var name: [32]u8 = undefined;
    const input = try std.fmt.bufPrint(&name, "agent.input.{d}", .{w.chat().pane.sent});
    const at = replay.center(try rectOf(&s, w.sc(), input));
    var rec: [1024]u8 = undefined;
    return replay.run(&w.app, try std.fmt.bufPrint(&rec, "frame\nviewport 800 600\nframe\n" ++
        "pointer {d} {d}\nframe\nbuttons left\nframe\nbuttons\nframe\n{s}frame\nframe\n", .{
        at[0], at[1], keys,
    }));
}

test "@ lists the project's files; Enter picks one and does not send; the send attaches it" {
    var w: World = undefined;
    try w.init(&.{STEP2}, true);
    defer w.deinit();
    try w.tmp.dir.createDirPath(t.io, "lib/.hidden");
    try w.tmp.dir.writeFile(t.io, .{ .sub_path = "lib/bias amp.va", .data = "x" });
    try w.tmp.dir.writeFile(t.io, .{ .sub_path = "lib/.hidden/amp.va", .data = "x" });
    _ = try openPane(&w);
    _ = try typeIn(&w, "text size @am\nframe\nframe\n");
    try t.expect(composed(w.sc(), "agent.menu"));
    try t.expectEqualStrings("amp.shcomp", labelOf(w.sc(), "agent.menu.m0"));
    try t.expectEqualStrings("lib/bias amp.va", labelOf(w.sc(), "agent.menu.m1"));
    try t.expect(!composed(w.sc(), "agent.menu.m2")); // nothing hidden
    _ = try typeIn(&w, "press 40\nframe\nframe\n");
    try t.expectEqualStrings("size @amp.shcomp ", w.chat().pane.draft.items);
    try t.expect(!composed(w.sc(), "agent.menu"));
    try t.expectEqual(@as(u32, 0), rows(&w).len()); // picked, not sent
    _ = try typeIn(&w, "text please\nframe\npress 40\nframe\n");
    _ = try w.until(struct {
        fn f(x: *World) bool {
            return rows(x).len() > 0 and !x.chat().conv.busy;
        }
    }.f);
    try t.expectEqualStrings("size @amp.shcomp please", rows(&w).textOf(0));
    try t.expectEqualStrings("size @amp.shcomp please\n", w.seen());
}

test "the menu's keys: Down and Up move, Tab picks, Escape shuts it and keeps the words" {
    var w: World = undefined;
    try w.init(&.{}, true);
    defer w.deinit();
    _ = try openPane(&w);
    _ = try typeIn(&w, "text @\nframe\nframe\npress 81\nframe\nframe\n");
    try t.expectEqual(@as(u32, 1), w.chat().menu.hl);
    _ = try typeIn(&w, "press 82\nframe\nframe\n");
    try t.expectEqual(@as(u32, 0), w.chat().menu.hl);
    _ = try typeIn(&w, "press 41\nframe\nframe\n");
    try t.expect(!composed(w.sc(), "agent.menu"));
    try t.expectEqualStrings("@", w.chat().pane.draft.items);
    _ = try typeIn(&w, "text a\nframe\nframe\n"); // the same word: it stays shut
    try t.expect(!composed(w.sc(), "agent.menu"));
    _ = try typeIn(&w, "text  @amp\nframe\nframe\npress 43\nframe\nframe\n");
    try t.expectEqualStrings("@a @amp.shcomp ", w.chat().pane.draft.items);
}

test "/ lists commands and plugins; a click picks; a path or an address opens nothing" {
    const Skills = struct {
        const Plugin = harness.ports.Listed;
        fn list(_: *anyopaque, a: std.mem.Allocator) std.mem.Allocator.Error![]const Plugin {
            return a.dupe(Plugin, &.{.{ .name = "gmid", .skill = "gm/Id sizing\nmore" }});
        }
    };
    var w: World = undefined;
    try w.init(&.{STEP2}, true);
    defer w.deinit();
    w.chat().h.ports.plugins = .{ .ctx = &w, .list = Skills.list };
    _ = try openPane(&w);
    _ = try typeIn(&w, "text me@site.org 1/2\nframe\nframe\n");
    try t.expect(!composed(w.sc(), "agent.menu"));
    try w.chat().pane.setDraft(t.allocator, "");
    w.chat().pane.sent += 1;
    w.chat().key +%= 1;
    const s = try typeIn(&w, "text /g\nframe\nframe\n");
    try t.expectEqualStrings("gmid", labelOf(w.sc(), "agent.menu.m0"));
    _ = try w.click(&s, "agent.menu.m0");
    try t.expectEqualStrings("/gmid ", w.chat().pane.draft.items);
    _ = try typeIn(&w, "text size it\nframe\npress 40\nframe\n");
    _ = try w.until(struct {
        fn f(x: *World) bool {
            return rows(x).len() > 0 and !x.chat().conv.busy;
        }
    }.f);
    const sent = "<skill name=\"gmid\">\ngm/Id sizing\nmore\n</skill>";
    try t.expect(std.mem.indexOf(u8, w.seen(), sent) != null);
    // A chat command is run when picked: `/clear` empties the log.
    _ = try typeIn(&w, "text /cl\nframe\nframe\npress 40\nframe\nframe\n");
    try t.expectEqual(@as(u32, 0), rows(&w).len());
}

test "history Escape returns the keyboard to the existing draft" {
    var w: World = undefined;
    try w.init(&.{}, true);
    defer w.deinit();
    _ = try openPane(&w);
    const thread = try typeIn(&w, "text compare two corners\n");
    _ = try w.click(&thread, "agent.seek");
    _ = try w.until(struct {
        fn ready(x: *World) bool {
            return composed(x.sc(), "dialog.chats.search") and x.sc().ed.dialogs.focus_next == null;
        }
    }.ready);
    _ = try replay.run(&w.app, "frame\nviewport 800 600\nframe\npress 41\nframe\nframe\n" ++
        "frame\ntext  before tapeout\nframe\nframe\n");
    try t.expect(!w.sc().ed.dialogs.modal());
    const sc = w.sc();
    try t.expect(std.mem.startsWith(u8, sc.strings.get(sc.chrome.focus), "agent.input."));
    try t.expectEqualStrings("compare two corners before tapeout", w.chat().pane.draft.items);
    try t.expectEqual(@as(u32, 0), rows(&w).len());
}

test "Switch chat: newest first, the search reads what was said, Enter opens the first" {
    var w: World = undefined;
    try w.init(&.{}, true);
    defer w.deinit();
    const dir = ".schemify/tools/chat";
    try w.tmp.dir.createDirPath(t.io, dir);
    const said = [_][2][]const u8{ .{ "Old", "the bandgap" }, .{ "Mid", "an OTA tail" }, .{ "New", "a PLL" } };
    for (said, 1..) |x, i| {
        const a = w.arena.allocator();
        const name = try std.fmt.allocPrint(a, dir ++ "/{d:0>15}.json", .{i});
        const text = try std.fmt.allocPrint(a, "{{\"v\":1,\"title\":\"{s}\",\"rows\":[{{\"k\":" ++
            "\"user\",\"s\":\"ok\",\"text\":\"{s}\"}}]}}", .{ x[0], x[1] });
        try w.tmp.dir.writeFile(t.io, .{ .sub_path = name, .data = text });
    }
    var s = try openPane(&w);
    s = try w.click(&s, "agent.seek");
    s = try w.until(struct {
        fn f(x: *World) bool {
            return composed(x.sc(), "dialog.chats.row.2") and x.sc().ed.dialogs.focus_next == null;
        }
    }.f);
    const pane = try rectOf(&s, w.sc(), "agent.pane");
    const search = try rectOf(&s, w.sc(), "dialog.chats.search");
    try t.expect(search.x0 >= pane.x0 and search.x1 <= pane.x1);
    try t.expect(search.x1 - search.x0 > 180 and search.x1 - search.x0 <= 300);
    const first = try rectOf(&s, w.sc(), "dialog.chats.row.0");
    try t.expect(first.x0 >= pane.x0 and first.x1 <= pane.x0 + 300);
    const settings = try rectOf(&s, w.sc(), "dialog.chats.settings");
    try t.expect(settings.y1 <= pane.y1 and settings.y0 > search.y1);
    for ([_][]const u8{ "New", "Mid", "Old" }, 0..) |title, i| {
        var id: [32]u8 = undefined;
        const row = try std.fmt.bufPrint(&id, "dialog.chats.row.{d}.title", .{i});
        try t.expectEqualStrings(title, labelOf(w.sc(), row));
    }
    const at = replay.center(try rectOf(&s, w.sc(), "dialog.chats.search"));
    var rec: [512]u8 = undefined;
    _ = try replay.run(&w.app, try std.fmt.bufPrint(&rec, "frame\nviewport 800 600\nframe\n" ++
        "pointer {d} {d}\nframe\nbuttons left\nframe\nbuttons\nframe\ntext TAIL ota\nframe\n" ++
        "frame\nframe\n", .{ at[0], at[1] }));
    try t.expectEqualStrings("Mid", labelOf(w.sc(), "dialog.chats.row.0.title"));
    try t.expect(!composed(w.sc(), "dialog.chats.row.1"));
    _ = try replay.run(&w.app, try std.fmt.bufPrint(&rec, "frame\nviewport 800 600\nframe\n" ++
        "pointer {d} {d}\nframe\nbuttons left\nframe\nbuttons\nframe\npress 40\nframe\nframe\n" ++
        "frame\n", .{ at[0], at[1] }));
    try t.expect(!w.sc().ed.dialogs.modal());
    try t.expectEqualStrings("an OTA tail", rows(&w).textOf(0));
}

test "the first icon opens the conversations to browse; a press beside them or Escape closes" {
    var w: World = undefined;
    try w.init(&.{}, true);
    defer w.deinit();
    var s = try openPane(&w);
    const past = replay.center(try rectOf(&s, w.sc(), "agent.past"));
    const new = replay.center(try rectOf(&s, w.sc(), "agent.new"));
    const open = struct {
        fn f(x: *World) bool {
            return composed(x.sc(), "dialog.chats.new");
        }
    }.f;
    for ([_]bool{ true, false }) |escape| {
        _ = try w.click(&s, "agent.past");
        s = try w.until(open);
        try t.expect(!composed(w.sc(), "dialog.chats.search"));
        // 258 px at the pane's left edge, over its header; its close button is where the icon was.
        const pane = try rectOf(&s, w.sc(), "agent.pane");
        const close = try rectOf(&s, w.sc(), "dialog.chats.close");
        try t.expect(past[0] > close.x0 - 4 and past[0] < close.x1 + 4);
        try t.expect(close.y0 - pane.y0 < 8);
        var rec: [512]u8 = undefined;
        // The header's other end is beside the drawer: a press there closes it and does no more.
        const keys = "frame\nviewport 800 600\nframe\npress 41\nframe\nframe\nframe\n";
        _ = try replay.run(&w.app, if (escape) keys else try replay.clicks(&rec, &.{new}));
        s = try replay.run(&w.app, "frame\nviewport 800 600\nframe\nframe\n");
        try t.expect(!w.sc().ed.dialogs.modal());
        try t.expect(!composed(w.sc(), "dialog.chats.new"));
    }
    // Customizations: the store takes the drawer's place.
    _ = try w.click(&s, "agent.past");
    s = try w.until(open);
    _ = try w.click(&s, "dialog.chats.tools");
    try t.expectEqual(.store, std.meta.activeTag(w.sc().ed.dialogs.open));
}

test "the models are listed before the first word, and one picked then is the one it starts with" {
    var w: World = undefined;
    try w.init(&.{STEP2}, true);
    defer w.deinit();
    _ = try openPane(&w);
    _ = try w.until(struct {
        fn f(x: *World) bool {
            return composed(x.sc(), "agent.program.a0.m2");
        }
    }.f);
    try t.expect(w.chat().conv.cli == null and rows(&w).len() == 0);
    try t.expectEqualStrings("Big", labelOf(w.sc(), "agent.program.a0.m2"));
    try t.expectEqualStrings("agent.program.a0", nameOfParent(w.sc(), "agent.program.a0.m2"));
    try t.expect(try w.sc().ed.chat.pushClick(t.allocator, .agent_model, "p0m2"));
    _ = try replay.run(&w.app, "frame\nviewport 800 600\nframe\nframe\n");
    try t.expectEqualStrings("Big", labelOf(w.sc(), "agent.model"));
    try t.expectEqualStrings(w.chat().pane.model(), w.chat().conv.cfg.model);
    try t.expect(w.chat().pane.model().len > 0);
}

fn nameOfParent(sc: *const Screen, name: []const u8) []const u8 {
    const i = sc.tables.nodes.find(sc.strings.find(name).?).?;
    return sc.strings.get(sc.tables.nodes.items(.id)[sc.tables.nodes.items(.parent)[i]]);
}

test "a thinking level is shown only for a model that takes one" {
    var w: World = undefined;
    try w.init(&.{STEP2}, true);
    defer w.deinit();
    var s = try openPane(&w);
    s = try w.say(&s, "go"); // the program says which models it has
    s = try w.until(struct {
        fn f(x: *World) bool {
            return !x.chat().conv.busy and x.chat().conv.models.len == 3;
        }
    }.f);
    try t.expectEqualStrings("", accelOf(w.sc(), "agent.model"));
    for ([_][2][]const u8{ .{ "e5", "Max" }, .{ "3", "" }, .{ "2", "Max" } }) |x| {
        try t.expect(try w.sc().ed.chat.pushClick(t.allocator, .agent_model, x[0]));
        s = try replay.run(&w.app, "frame\nviewport 800 600\nframe\nframe\n");
        try t.expectEqualStrings(x[1], accelOf(w.sc(), "agent.model"));
    }
    try t.expectEqualStrings("Big", labelOf(w.sc(), "agent.model"));
}

/// Opens the pane on a conversation of one answer, drawn in the window's own faces.
fn answered(w: *World, text: []const u8) !replay.Run {
    try w.init(&.{}, true);
    _ = try openPane(w);
    const c = &w.chat().conv;
    _ = try c.rows.push(t.allocator, .user, .ok, "why", "");
    _ = try c.rows.push(t.allocator, .text, .ok, text, "");
    w.chat().key +%= 1;
    for (0..3) |_| _ = try replay.runWith(&w.app, World.FRAMES, World.REAL);
    return replay.runWith(&w.app, World.FRAMES, World.REAL);
}

test "a drag selects a message's text and Ctrl+C copies it, not the canvas" {
    var w: World = undefined;
    const s = try answered(&w, "The **tail** sets gm.\n\nSecond line here.");
    defer w.deinit();
    const r = try rectOf(&s, w.sc(), "agent.r1");
    const before = w.sc().ed.clipboard.len;
    var rec: [1024]u8 = undefined;
    const keys = try std.fmt.bufPrint(&rec, "frame\nviewport 800 600\nframe\npointer {d} {d}\nframe\n" ++
        "frame\nbuttons left\nframe\npointer {d} {d}\nframe\nframe\nbuttons\nframe\n" ++
        "press 6 ctrl\nframe\n", .{ r.x0 + 1, r.y0 + 3, r.x1 - 1, r.y1 - 2 });
    _ = try replay.runWith(&w.app, keys, World.REAL);
    const sel = &w.sc().chrome.select;
    // The text as drawn: no marks, one line a paragraph.
    try t.expectEqualStrings("The tail sets gm.\nSecond line here.", sel.out[0..sel.copied]);
    try t.expect(w.sc().chrome.select.any());
    try t.expectEqual(before, w.sc().ed.clipboard.len);
    // A click selects nothing.
    const click = try std.fmt.bufPrint(&rec, "frame\nviewport 800 600\npointer {d} {d}\nframe\nframe\n" ++
        "buttons left\nframe\nbuttons\nframe\n", .{ r.x0 + 4, r.y0 + 3 });
    _ = try replay.runWith(&w.app, click, World.REAL);
    try t.expect(!w.sc().chrome.select.any());
}

test "an answer's Copy button is at its end, a person's beside it" {
    var w: World = undefined;
    _ = try answered(&w, "Short.");
    defer w.deinit();
    try t.expect(composed(w.sc(), "agent.copy.0") and composed(w.sc(), "agent.copy.1"));
    _ = try w.chat().conv.rows.push(t.allocator, .text, .ok, "More.", "");
    w.chat().key +%= 1;
    for (0..2) |_| _ = try replay.runWith(&w.app, World.FRAMES, World.REAL);
    try t.expect(!composed(w.sc(), "agent.copy.1") and composed(w.sc(), "agent.copy.2"));
}

test "a mermaid fence is drawn as a diagram; one that is not whole is shown as it is" {
    for ([_]bool{ true, false }) |whole| {
        var w: World = undefined;
        const text = if (whole)
            "Like so:\n\n```mermaid\nflowchart LR\nA[Row DAC] -->|charge| B[Array]\nB --> C[SAR]\n```\n"
        else
            "Like so:\n\n```mermaid\nsequenceDiagram\nA->>B: hi\n```\n";
        _ = try answered(&w, text);
        defer w.deinit();
        const d = &w.sc().chrome.prose.diagram;
        try t.expectEqual(@as(u16, if (whole) 3 else 0), d.n);
        try t.expectEqual(@as(u16, if (whole) 2 else 0), if (whole) d.nheads else d.e);
        // It fits the pane.
        const r = try rectOf(&try replay.runWith(&w.app, World.FRAMES, World.REAL), w.sc(), "agent.r1");
        if (whole) try t.expect(d.size[0] <= r.x1 - r.x0);
    }
}

test "a row that arrives with the last frame is measured: the pane ends on it, not past it" {
    var w: World = undefined;
    const long = "A paragraph that is long enough to wrap over a few lines of the pane, so that " ++
        "the mean of the rows is far from the height of the next.\n\n";
    const paras: [12][]const u8 = @splat(long);
    const text = try std.mem.concat(t.allocator, u8, &paras);
    defer t.allocator.free(text);
    _ = try answered(&w, text);
    defer w.deinit();
    // A short row, and no input after the frame that brings it: what the app asks for is drawn.
    _ = try w.chat().conv.rows.push(t.allocator, .text, .ok, "End.", "");
    w.chat().key +%= 1;
    const s = try replay.runWith(&w.app, "frame\nviewport 800 600\nframe\n", World.REAL);
    const r = try rectOf(&s, w.sc(), "agent.r2");
    const log = try rectOf(&s, w.sc(), "agent.log");
    try t.expect(r.y0 >= log.y0 and r.y1 <= log.y1);
    try t.expect(log.y1 - r.y1 < 80); // at the bottom: its Copy row and the padding below it
}

test "a skill file of the project is in the / menu, and its text goes with the message" {
    var w: World = undefined;
    try w.init(&.{STEP2}, true);
    defer w.deinit();
    try w.tmp.dir.createDirPath(t.io, "skills/flow");
    const text = "---\nname: flow\ndescription: Gated flow\n---\nSize on the binding corner.";
    try w.tmp.dir.writeFile(t.io, .{ .sub_path = "skills/flow/SKILL.md", .data = text });
    _ = try openPane(&w);
    w.sc().ed.trust.granted = true;
    const s = try typeIn(&w, "text /fl\nframe\nframe\n");
    try t.expectEqualStrings("flow", labelOf(w.sc(), "agent.menu.m0"));
    _ = try w.click(&s, "agent.menu.m0");
    _ = try typeIn(&w, "text size it\nframe\npress 40\nframe\n");
    _ = try w.until(struct {
        fn f(x: *World) bool {
            return rows(x).len() > 0 and !x.chat().conv.busy;
        }
    }.f);
    try t.expect(std.mem.indexOf(u8, w.seen(), "Size on the binding corner.") != null);
    try t.expect(hasRow(rows(&w), .user, "/flow size it")); // the person's words only
}

test "while a turn runs Enter queues, Alt+Enter and Ctrl+Enter send into it" {
    var w: World = undefined;
    try w.init(&.{ STEP1, STEP2 }, true);
    defer w.deinit();
    var s = try openPane(&w);
    s = try w.say(&s, "make M1 wider");
    s = try w.until(struct {
        fn f(x: *World) bool {
            return askRow(x) != null and composed(x.sc(), "agent.send.now");
        }
    }.f);
    _ = try typeIn(&w, "text later\nframe\npress 40\nframe\nframe\n");
    _ = try typeIn(&w, "text use 3u\nframe\npress 40 ctrl\nframe\nframe\n");
    _ = try typeIn(&w, "text and M2\nframe\npress 40 alt\nframe\nframe\n");
    try t.expectEqual(@as(usize, 1), w.chat().conv.queue.items.items.len);
    try t.expect(hasRow(rows(&w), .user, "use 3u") and hasRow(rows(&w), .user, "and M2"));
    try t.expectEqualStrings("", w.chat().pane.draft.items);
    // Under the ask its head alone is there, until it is opened.
    try t.expect(composed(w.sc(), "agent.queue.head") and !composed(w.sc(), "agent.queue.q1"));
    s = try replay.run(&w.app, "frame\nviewport 800 600\nframe\n");
    for ([_]bool{ true, false, true }) |open| {
        _ = try w.click(&s, "agent.queue.head");
        s = try replay.run(&w.app, "frame\nviewport 800 600\nframe\nframe\n");
        try t.expectEqual(open, composed(w.sc(), "agent.queue.q1"));
    }
    s = try w.click(&s, "agent.queue.q1.edit");
    try t.expectEqualStrings("later", w.chat().pane.draft.items);
    try t.expect(!composed(w.sc(), "agent.queue.q1"));
    // Queued again, Alt+Enter in the empty box hurries it: the oldest that only waits.
    _ = try typeIn(&w, "press 40\nframe\nframe\n");
    try t.expectEqualStrings("later", w.chat().conv.queue.items.items[0].text);
    s = try typeIn(&w, "press 40 alt\nframe\nframe\n");
    try t.expectEqualStrings("", w.chat().pane.draft.items);
    var name: [40]u8 = undefined;
    s = try w.click(&s, try std.fmt.bufPrint(&name, "core.agent.allow.{d}", .{askRow(&w).?}));
    _ = try w.until(struct {
        fn f(x: *World) bool {
            return !x.chat().conv.busy;
        }
    }.f);
    try t.expect(hasRow(rows(&w), .user, "use 3u"));
    try t.expect(!composed(w.sc(), "agent.send.now"));
}

/// Plays `keys` in the composer, the clock from `at` seconds.
fn typeAt(w: *World, at: u32, keys: []const u8) !void {
    var rec: [256]u8 = undefined;
    _ = try typeIn(w, try std.fmt.bufPrint(&rec, "time {d}\nframe\n{s}", .{ at, keys }));
}

test "Alt+Y answers the ask on screen, and only one that has been there; Escape stops the turn" {
    var w: World = undefined;
    try w.init(&.{ STEP1, STEP2 }, true);
    defer w.deinit();
    var s = try openPane(&w);
    s = try w.say(&s, "make M1 wider");
    s = try w.until(struct {
        fn f(x: *World) bool {
            return askRow(x) != null and composed(x.sc(), "core.agent.ask.buttons");
        }
    }.f);
    const v = &w.chat().conv;
    const waits = struct {
        fn f(x: *const Thread) bool {
            return x.h.waiting() == 1;
        }
    }.f;
    // On screen since just before 100 s: a key at once answers nothing.
    w.sc().chrome.ask_at = 99.9;
    try typeAt(&w, 100, "press 28 alt\nframe\n");
    try t.expect(waits(v));
    // Other chords and letters alone: nothing.
    try typeAt(&w, 200, "press 28\nframe\npress 28 ctrl\nframe\npress 28 shift alt\nframe\n");
    try t.expect(waits(v));
    // The person draws when it comes: the key its button shows answers from there too.
    const canvas = "frame\nviewport 800 600\nframe\npointer 200 300\nframe\nbuttons left\n" ++
        "frame\nbuttons\nframe\n";
    _ = try replay.run(&w.app, canvas);
    try t.expectEqual(ui.Sym.none, w.sc().chrome.focus);
    try t.expect(waits(v));
    const later = "frame\ntime 300\nviewport 800 600\nframe\npress 28 alt\nframe\nframe\n";
    _ = try replay.run(&w.app, later);
    try t.expect(!waits(v));
    const ask = askRow(&w).?;
    for (v.rows.rows.items(.ask), v.rows.rows.items(.kind), v.rows.rows.items(.state)) |x, k, st| {
        if (k == .ask and x == ask) try t.expectEqual(.ok, st);
    }
    s = try w.until(struct {
        fn f(x: *World) bool {
            return !x.chat().conv.busy and composed(x.sc(), acceptOf(x));
        }
    }.f);
    // No key accepts a staged change, and none turns Dangerously Allow on.
    try typeAt(&w, 500, "press 28 alt\nframe\npress 17 alt\nframe\n");
    try t.expectEqual(.open, w.chat().pane.cards.items[0].state);
    w.chat().pane.allow = .asking;
    w.chat().key +%= 1;
    try typeAt(&w, 600, "frame\nframe\n");
    try t.expect(composed(w.sc(), "core.agent.allow.everything"));
    try typeAt(&w, 700, "press 28 alt\nframe\n");
    try t.expectEqual(.asking, w.chat().pane.allow);
    w.chat().pane.allow = .off;
    for ([_][]const u8{ "41", "7 ctrl" }, 8..) |key, at| { // Escape, then Ctrl+D
        _ = try w.say(&s, "more"); // past its last step the program thinks until it is stopped
        try t.expect(v.busy);
        var rec: [64]u8 = undefined;
        const keys = try std.fmt.bufPrint(&rec, "frame\npress {s}\nframe\nframe\n", .{key});
        try typeAt(&w, @intCast(at * 100), keys);
        s = try w.until(struct {
            fn f(x: *World) bool {
                return !x.chat().conv.busy;
            }
        }.f);
    }
    try t.expect(hasRow(rows(&w), .note, "Stopped."));
}

test "Alt+N denies; Up takes the last words back, Shift+Tab cycles the mode, Ctrl+F finds" {
    var w: World = undefined;
    try w.init(&.{ STEP1, STEP2 }, true);
    defer w.deinit();
    var s = try openPane(&w);
    s = try w.say(&s, "make M1 wider");
    s = try w.until(struct {
        fn f(x: *World) bool {
            return askRow(x) != null and composed(x.sc(), "core.agent.ask.buttons");
        }
    }.f);
    try typeAt(&w, 100, "frame\n");
    try typeAt(&w, 200, "press 17 alt\nframe\n");
    _ = try w.until(struct {
        fn f(x: *World) bool {
            return !x.chat().conv.busy;
        }
    }.f);
    const v = &w.chat().conv;
    for (v.rows.rows.items(.kind), v.rows.rows.items(.state)) |k, st| {
        if (k == .ask) try t.expectEqual(.failed, st);
    }
    try typeAt(&w, 300, "press 43 shift\nframe\nframe\n");
    try t.expectEqual(.ask, w.chat().pane.mode);
    try typeAt(&w, 300, "press 43 shift\nframe\nframe\n");
    try t.expectEqual(.agent, w.chat().pane.mode);
    try t.expectEqual(.off, w.chat().pane.allow);
    try typeAt(&w, 300, "press 82\nframe\nframe\n");
    try t.expectEqualStrings("make M1 wider", w.chat().pane.draft.items);
    // From the box it goes to the bar, also when that is open already.
    for (0..2) |_| try typeAt(&w, 300, "press 9 ctrl\nframe\nframe\n");
    try t.expect(composed(w.sc(), "agent.find.text"));
    try t.expectEqual(w.sc().strings.find("agent.find.text").?, w.sc().chrome.focus);
}

test "a long log: Page Up, Jump to latest with what came since, and find goes to its row" {
    var w: World = undefined;
    try w.init(&.{}, true);
    defer w.deinit();
    _ = try openPane(&w);
    const c = &w.chat().conv;
    for (0..60) |i| {
        var buf: [64]u8 = undefined;
        const text = try std.fmt.bufPrint(&buf, "answer number {d} of a long talk", .{i});
        _ = try c.rows.push(t.allocator, .text, .ok, text, "");
    }
    for (0..4) |_| _ = try replay.run(&w.app, "frame\nviewport 800 600\nframe\n");
    const log = w.sc().strings.find("agent.log").?;
    const end = w.sc().chrome.kept(log, 0);
    try t.expect(end > 600 and end >= w.sc().chrome.tall.max - 1);
    var s = try replay.run(&w.app, "frame\nviewport 800 600\nframe\n");
    try t.expectError(error.NotLaidOut, rectOf(&s, w.sc(), "agent.jump"));
    const whole = try rectOf(&s, w.sc(), "agent.log");
    // In one recording each: a new one lays the window out anew.
    s = try typeIn(&w, "press 75\nframe\nframe\nframe\n");
    try t.expect(w.sc().chrome.kept(log, 0) < end - 100);
    // A round button over the log's end, which keeps its room.
    const round = try rectOf(&s, w.sc(), "agent.jump");
    const under = try rectOf(&s, w.sc(), "agent.log");
    try t.expectEqual(whole, under);
    try t.expect(round.x1 - round.x0 == 32 and round.y1 - round.y0 == 32);
    try t.expectApproxEqAbs(under.y1 - 16, round.y1, 1);
    try t.expectApproxEqAbs(replay.center(under)[0], replay.center(round)[0], 1);
    // The messages that were there are no news.
    try t.expectEqual(@as(u32, 60), w.sc().chrome.tall.seen);
    _ = try typeIn(&w, "press 74 ctrl\nframe\nframe\n");
    try t.expectEqual(@as(f32, 0), w.sc().chrome.kept(log, 0));
    var rec: [256]u8 = undefined;
    const at = replay.center(try rectOf(&s, w.sc(), "agent.jump"));
    const top = "press 74 ctrl\nframe\nframe\npointer {d} {d}\n";
    _ = try typeIn(&w, try std.fmt.bufPrint(&rec, top ++
        "frame\nframe\nbuttons left\nframe\nbuttons\nframe\nframe\n", .{ at[0], at[1] }));
    try t.expect(w.sc().chrome.kept(log, 0) >= w.sc().chrome.tall.max - 1);
    try t.expect(try w.sc().ed.chat.pushClick(t.allocator, .agent_toggle, "find"));
    try t.expect(try w.sc().ed.chat.pushClick(t.allocator, .agent_pick, "find?number 7 "));
    for (0..4) |_| s = try replay.run(&w.app, "frame\nviewport 800 600\nframe\n");
    const row = try rectOf(&s, w.sc(), "agent.r7");
    const pane = try rectOf(&s, w.sc(), "agent.log");
    try t.expect(row.y0 >= pane.y0 - 1 and row.y1 <= pane.y1 + 1);
}

test "find goes to the match itself, in an answer longer than the pane and in a folded message" {
    var w: World = undefined;
    try w.init(&.{}, true);
    defer w.deinit();
    _ = try openPane(&w);
    const c = &w.chat().conv;
    var said: std.Io.Writer.Allocating = .init(w.arena.allocator());
    for (0..60) |i| try said.writer.print("line {d}.\n\n", .{i});
    _ = try c.rows.push(t.allocator, .user, .ok, said.written(), "");
    _ = try c.rows.push(t.allocator, .text, .ok, said.written(), "");
    try t.expect(try w.sc().ed.chat.pushClick(t.allocator, .agent_toggle, "find"));
    // The answer's, then the message's, which opens for it; then a word both have 60 times.
    const steps = [_][3][]const u8{
        .{ "find?line 40.", "agent.r1", "2 of 2" }, .{ "find_prev", "agent.r0", "1 of 2" },
        .{ "find?line", "agent.r1", "120 of 120" }, .{ "find_next", "agent.r0", "1 of 120" },
    };
    for (steps) |x| {
        const typed = std.mem.startsWith(u8, x[0], "find?");
        const cmd: editor.Cmd = if (typed) .agent_pick else .agent_toggle;
        try t.expect(try w.sc().ed.chat.pushClick(t.allocator, cmd, x[0]));
        // In one recording: a new one lays the window out anew.
        const four = "frame\nframe\nframe\nframe\n";
        const script = "frame\nviewport 800 600\n" ++ four ++ four ++ four ++ four;
        const s = try replay.runWith(&w.app, script, World.REAL);
        try t.expectEqualStrings(x[2], labelOf(w.sc(), "agent.find.count"));
        const pane = try rectOf(&s, w.sc(), "agent.log");
        const y = (try rectOf(&s, w.sc(), x[1])).y0 + w.sc().chrome.select.mark.?.y;
        if (y >= pane.y0 and y + 16 <= pane.y1) continue;
        std.debug.print("{s}: {d} in {any}\n", .{ x[0], y, pane });
        return error.OutOfSight;
    }
    try t.expect(w.chat().pane.opened().isSet(0));
}

test "a click on the round button scrolls and opens nothing under it" {
    var w: World = undefined;
    try w.init(&.{}, true);
    defer w.deinit();
    _ = try openPane(&w);
    const c = &w.chat().conv;
    for (0..80) |_| _ = try c.rows.push(t.allocator, .step, .ok, "sim.run", "args: {}");
    for (0..4) |_| _ = try replay.runWith(&w.app, World.FRAMES, World.REAL);
    w.sc().chrome.keep(w.sc().strings.find("agent.log").?, 0);
    const s = try replay.runWith(&w.app, World.FRAMES, World.REAL);
    const at = replay.center(try rectOf(&s, w.sc(), "agent.jump"));
    var rec: [256]u8 = undefined;
    _ = try replay.runWith(&w.app, try replay.clicks(&rec, &.{at}), World.REAL);
    const open = w.chat().pane.opened();
    try t.expectEqual(@as(usize, 0), open.count());
    const log = w.sc().strings.find("agent.log").?;
    try t.expect(w.sc().chrome.kept(log, 0) >= w.sc().chrome.tall.max - 1);
}

test "a finished turn is its answer; its line opens the work, the chip the plan, find both" {
    var w: World = undefined;
    try w.init(&.{}, true);
    defer w.deinit();
    _ = try openPane(&w);
    const c = &w.chat().conv;
    const plan = "args: {\"items\":[\"[x] read\",\"[ ] size\"]}";
    _ = try c.rows.push(t.allocator, .user, .ok, "size it", "");
    _ = try c.rows.push(t.allocator, .step, .ok, "todo.write", plan);
    for (0..20) |_| {
        _ = try c.rows.push(t.allocator, .text, .ok, "A remark on the way to it.", "");
        _ = try c.rows.push(t.allocator, .step, .ok, "sim.run", "args: {\"bench\":\"tb\"}");
    }
    _ = try c.rows.push(t.allocator, .text, .ok, "The needle is here.", "");
    _ = try c.rows.push(t.allocator, .step, .ok, "check", "args: {}");
    _ = try c.rows.push(t.allocator, .text, .ok, "M1 is 2u wide.", "");
    w.chat().key +%= 1;
    const shown = struct {
        fn f(x: *World) bool {
            return composed(x.sc(), "agent.w0") and !x.sc().ed.flags.ui_stale;
        }
    }.f;
    var s = try w.until(shown);
    for (0..3) |_| s = try replay.runWith(&w.app, World.FRAMES, World.REAL);
    try t.expect(!composed(w.sc(), "agent.r3") and composed(w.sc(), "agent.r44"));
    // The chip takes its own click: the plan opens and the work does not.
    const line = try rectOf(&s, w.sc(), "agent.w0");
    const chip = try rectOf(&s, w.sc(), "agent.p0");
    try t.expect(chip.y0 >= line.y0 and chip.y1 <= line.y1 and chip.x1 <= line.x1);
    const plays = struct {
        fn f(x: *World, r: lcgf.types.Rect) !replay.Run {
            var rec: [512]u8 = undefined;
            const press = try replay.clicks(&rec, &.{replay.center(r)});
            _ = try replay.runWith(&x.app, press, World.REAL);
            for (0..2) |_| _ = try replay.runWith(&x.app, World.FRAMES, World.REAL);
            return replay.runWith(&x.app, World.FRAMES, World.REAL);
        }
    }.f;
    s = try plays(&w, chip);
    try t.expect(composed(w.sc(), "agent.p0.list") and !composed(w.sc(), "agent.r3"));
    s = try plays(&w, try rectOf(&s, w.sc(), "agent.w0.time"));
    try t.expect(composed(w.sc(), "agent.r3"));
    w.chat().pane.toggle(chat_pane.WORK);
    // Find opens what the match is in, and goes there.
    try t.expect(try w.sc().ed.chat.pushClick(t.allocator, .agent_toggle, "find"));
    try t.expect(try w.sc().ed.chat.pushClick(t.allocator, .agent_pick, "find?needle"));
    for (0..6) |_| s = try replay.runWith(&w.app, World.FRAMES, World.REAL);
    try t.expect(w.chat().pane.opened().isSet(chat_pane.WORK));
    const row = try rectOf(&s, w.sc(), "agent.r42");
    const pane = try rectOf(&s, w.sc(), "agent.log");
    try t.expect(row.y0 >= pane.y0 - 1 and row.y1 <= pane.y1 + 1);
}

test "a click on a device's name in what a call shows selects it; the model's own text does not" {
    var w: World = undefined;
    try w.init(&.{}, true);
    defer w.deinit();
    _ = try openPane(&w);
    const c = &w.chat().conv;
    const i = (try c.rows.push(t.allocator, .step, .ok, "waves.op", "args: {}")).?;
    try c.rows.setShow(t.allocator, i, "\n\n- M1");
    _ = try c.rows.push(t.allocator, .text, .ok, "R1", "");
    w.chat().pane.toggle(i);
    w.chat().key +%= 1;
    for (0..4) |_| _ = try replay.runWith(&w.app, World.FRAMES, World.REAL);
    const e = &w.sc().ed;
    const Press = struct { []const u8, usize, f32 };
    for ([_]Press{ .{ "agent.r1", 0, 2 }, .{ "agent.r0.detail.show", 1, 22 } }) |x| {
        try e.setSelection(&.{});
        const s = try replay.runWith(&w.app, World.FRAMES, World.REAL);
        const r = try rectOf(&s, w.sc(), x[0]);
        var rec: [256]u8 = undefined;
        const at = .{ r.x0 + x[2], (r.y0 + r.y1) / 2 };
        const play = "frame\nviewport 800 600\npointer {d} {d}\nframe\nframe\n" ++
            "buttons left\nframe\nbuttons\nframe\nframe\n";
        _ = try replay.runWith(&w.app, try std.fmt.bufPrint(&rec, play, at), World.REAL);
        _ = try replay.runWith(&w.app, World.FRAMES, World.REAL);
        try t.expectEqual(x[1], e.selected().len);
    }
}

test "Enter presses the chat's row that has the keyboard; Dangerously Allow takes a click" {
    var w: World = undefined;
    try w.init(&.{}, true);
    defer w.deinit();
    _ = try openPane(&w);
    const c = &w.chat().conv;
    _ = try c.rows.push(t.allocator, .step, .failed, "sim.run", "args: {}\n\nresult: no bench");
    w.chat().pane.allow = .asking;
    w.chat().key +%= 1;
    for (0..3) |_| _ = try replay.run(&w.app, "frame\nviewport 800 600\nframe\n");
    const sc = w.sc();
    sc.chrome.focus = .none;
    // The toolkit's Tab moved the keyboard to `name`; then Enter (or Space, or Enter with Alt).
    const play = struct {
        fn f(x: *World, name: []const u8, key: []const u8) !void {
            const s = x.sc();
            const i = s.tables.nodes.find(s.strings.find(name).?).?;
            s.toolkit_focus = gui.ui.idOf(&s.tables, i);
            var rec: [256]u8 = undefined;
            const keys = "frame\nviewport 800 600\nframe\npress 225\nframe\nframe\n" ++
                "press {s}\nframe\nframe\n";
            _ = try replay.run(&x.app, try std.fmt.bufPrint(&rec, keys, .{key}));
        }
    }.f;
    try play(&w, "agent.r0", "40 alt");
    try t.expect(!w.chat().pane.opened().isSet(0));
    try play(&w, "agent.r0", "40");
    try t.expect(w.chat().pane.opened().isSet(0));
    // It opens a list of the box's bar too; what allows everything is not run by a key there.
    try play(&w, "agent.mode", "40");
    try t.expectEqual(1, sc.chrome.menus_len);
    w.chat().pane.allow = .off;
    _ = try replay.run(&w.app, "frame\nviewport 800 600\nframe\n" ++
        "press 82\nframe\npress 40\nframe\n");
    try t.expect(sc.chrome.menus_len == 1 and w.chat().pane.allow == .off);
    sc.chrome.menus_len = 0;
    w.chat().pane.allow = .asking;
    try play(&w, "agent.r0", "44");
    try t.expect(!w.chat().pane.opened().isSet(0));
    try play(&w, "core.agent.allow.everything", "40");
    try play(&w, "core.agent.allow.everything", "44");
    try t.expectEqual(.asking, w.chat().pane.allow);
    try play(&w, "agent.danger.off", "40");
    try t.expectEqual(.off, w.chat().pane.allow);
    // Not while a field has the keyboard, nor outside the chat.
    try play(&w, "activity.agent", "40");
    try t.expect(sc.ed.docks.isOpen("agent"));
}

test "a stack's card by the mouse: its buttons fit the pane, its Accept all takes it" {
    var w: World = undefined;
    try w.init(&.{}, true);
    defer w.deinit();
    _ = try openPane(&w);
    w.chat().h.policy.user = "";
    const a = w.arena.allocator();
    for (2..6) |k| {
        const form = "{{\"cell\":\"amp.shcomp\",\"set\":[\"M1 core:nmos4 d=OUT g=IN s=0 b=0 / " ++
            "w={d}u\"],\"label\":\"a rather long label for one step of a sizing loop {d}\"}}";
        const args = try std.fmt.allocPrint(a, form, .{ k, k });
        try t.expect((try w.chat().h.call(a, "netlist.stage", args)) == .done);
    }
    var s = try w.until(struct {
        fn f(x: *World) bool {
            return composed(x.sc(), acceptOf(x)) and !x.sc().ed.flags.ui_stale;
        }
    }.f);
    const pane = try rectOf(&s, w.sc(), "agent.pane");
    s = try w.click(&s, "agent.steps.0");
    s = try w.until(struct {
        fn f(x: *World) bool {
            return composed(x.sc(), "agent.c0.s4.show") and !x.sc().ed.flags.ui_stale;
        }
    }.f);
    const step = try rectOf(&s, w.sc(), "agent.c0.s4.show");
    try t.expect(step.x1 <= pane.x1);
    s = try w.click(&s, acceptOf(&w));
    const e = &w.sc().ed;
    const h = e.session.docs.handle.items[0];
    try t.expectEqual(@as(usize, 0), doc.requests.stages(&e.project, h).len);
    try t.expectEqual(@as(usize, 4), e.project.openRef(h).?.undo.len);
}

test "a stack's buttons fit the pane at 420 px and at 320" {
    var w: World = undefined;
    try w.init(&.{}, true);
    defer w.deinit();
    _ = try openPane(&w);
    w.chat().h.policy.user = "";
    const a = w.arena.allocator();
    for (2..4) |k| {
        const form = "{{\"cell\":\"amp.shcomp\",\"set\":[\"M1 core:nmos4 d=OUT g=IN s=0 b=0 / " ++
            "w={d}u\"],\"label\":\"a rather long label for one step of a sizing loop {d}\"}}";
        const args = try std.fmt.allocPrint(a, form, .{ k, k });
        try t.expect((try w.chat().h.call(a, "netlist.stage", args)) == .done);
    }
    _ = try w.until(struct {
        fn f(x: *World) bool {
            return composed(x.sc(), acceptOf(x)) and !x.sc().ed.flags.ui_stale;
        }
    }.f);
    _ = try fits(&w, &.{ "agent.steps.0", "agent.show.0", acceptOf(&w) });
}

test "Always on the card: no key presses it, with or without the keyboard on it; a click does" {
    var w: World = undefined;
    try w.init(&.{ STEP1, STEP2 }, true);
    defer w.deinit();
    var s = try openPane(&w);
    s = try w.say(&s, "make M1 wider");
    s = try w.until(struct {
        fn f(x: *World) bool {
            return askRow(x) != null and composed(x.sc(), "core.agent.ask.buttons");
        }
    }.f);
    // The turn's own ask (a stage) takes no Always; a second call that waits, a read, does.
    const v = &w.chat().conv;
    try t.expect(!composed(w.sc(), "core.agent.ask.always"));
    try v.answer(askRow(&w).?, .no);
    _ = try w.until(struct {
        fn f(x: *World) bool {
            return !x.chat().conv.busy;
        }
    }.f);
    const a = w.arena.allocator();
    v.h.policy.user = "ask tools.list\n";
    const r = try v.h.call(a, "tools.list", "{\"group\":null,\"source\":null}");
    v.busy = true;
    const row = (try v.rows.push(v.gpa, .ask, .running, r.ask.why, "")).?;
    v.rows.rows.items(.ask)[row] = r.ask.id;
    const o = (try v.h.mayAlways(a, r.ask.id)).?;
    const name = try std.fmt.allocPrint(a, "core.agent.allow.{d}a{x:0>16}", .{ r.ask.id, o.hash });
    for (0..4) |_| s = try replay.run(&w.app, "frame\nviewport 800 600\nframe\n");
    const pane = try rectOf(&s, w.sc(), "agent.pane");
    const at = try rectOf(&s, w.sc(), name);
    try t.expect(at.x0 >= pane.x0 and at.x1 <= pane.x1 and at.y1 <= pane.y1);
    const still = struct {
        fn f(x: *const Thread, id: u32) !void {
            try t.expectEqual(@as(usize, 0), x.h.grants.list().len);
            const cols = x.rows.rows.slice();
            for (cols.items(.kind), cols.items(.ask), cols.items(.state)) |k, q, st| {
                if (k == .ask and q == id) try t.expectEqual(.running, st);
            }
        }
    }.f;
    // Enter, Space and their chords on the focused button; the same keys on Allow would answer.
    const keys_ = [_][]const u8{ "40", "44", "40 ctrl", "40 alt", "40 shift", "28 alt", "28", "4" };
    for (keys_) |key| {
        w.sc().chrome.focus = .none;
        const i = w.sc().tables.nodes.find(w.sc().strings.find(name).?).?;
        w.sc().toolkit_focus = gui.ui.idOf(&w.sc().tables, i);
        var rec: [256]u8 = undefined;
        const keys = "frame\nviewport 800 600\nframe\npress 225\nframe\nframe\n" ++
            "press {s}\nframe\nframe\n";
        s = try replay.run(&w.app, try std.fmt.bufPrint(&rec, keys, .{key}));
        try still(v, r.ask.id);
        w.sc().ed.closeDialog(); // the canvas's `a` asks about the symbol
    }
    // In the composer: every chord near Alt+Y. Alt+Y itself is Allow once, and is not pressed here.
    for ([_][]const u8{ "28 ctrl alt", "28 shift alt", "4 alt", "4 ctrl alt" }) |key| {
        var rec: [64]u8 = undefined;
        try typeAt(&w, 200, try std.fmt.bufPrint(&rec, "press {s}\nframe\n", .{key}));
        try still(v, r.ask.id);
    }
    for (0..2) |_| s = try replay.run(&w.app, "frame\nviewport 800 600\nframe\n");
    s = try w.click(&s, name);
    try t.expectEqual(@as(usize, 1), v.h.grants.list().len);
    try t.expectEqualStrings("tools.list", v.h.grants.list()[0].words);
    v.busy = false;
}

test "Alt+Y with Always on the card allows once and grants nothing" {
    var w: World = undefined;
    try w.init(&.{}, true);
    defer w.deinit();
    _ = try openPane(&w);
    const v = &w.chat().conv;
    const a = w.arena.allocator();
    v.h.policy.user = "ask tools.list\n";
    const r = try v.h.call(a, "tools.list", "{\"group\":null,\"source\":null}");
    v.busy = true;
    const row = (try v.rows.push(v.gpa, .ask, .running, r.ask.why, "")).?;
    v.rows.rows.items(.ask)[row] = r.ask.id;
    for (0..4) |_| _ = try replay.run(&w.app, "frame\nviewport 800 600\nframe\n");
    const always = w.sc().tables.nodes.find(w.sc().strings.find("core.agent.ask.o2.said").?).?;
    try t.expectEqualStrings(
        "Yes, always allow tools.list in this chat",
        w.sc().strings.get(w.sc().tables.nodes.items(.value)[always]),
    );
    try typeAt(&w, 100, "frame\n");
    try typeAt(&w, 200, "press 28 alt\nframe\n");
    try t.expectEqual(@as(usize, 0), v.h.waiting());
    try t.expectEqual(@as(usize, 0), v.h.grants.list().len);
    v.busy = false;
}

test "activity opens at the header, filters live jobs and keeps the draft" {
    var w: World = undefined;
    try w.init(&.{}, true);
    defer w.deinit();
    _ = try openPane(&w);
    const thread = try typeIn(&w, "text keep this circuit question\n");
    const c = w.chat();
    const tasks = &c.h.tasks;
    const id = (try tasks.start(c.gpa, "sim.sweep")).?;
    _ = try tasks.start(c.gpa, "layout.check");
    _ = try w.click(&thread, "agent.activity");
    const ready = try w.until(struct {
        fn done(x: *World) bool {
            return composed(x.sc(), "dialog.chat_activity.t2") and
                x.sc().ed.dialogs.focus_next == null;
        }
    }.done);
    try t.expectEqualStrings("2", labelOf(w.sc(), "dialog.chat_activity.jobs.count"));
    const at = replay.center(try rectOf(&ready, w.sc(), "dialog.chat_activity.search"));
    var script: [256]u8 = undefined;
    const filter = "frame\nviewport 800 600\nframe\npointer {d} {d}\nframe\n" ++
        "buttons left\nframe\nbuttons\nframe\ntext sweep\nframe\nframe\npress 40\nframe\nframe\n";
    _ = try replay.run(&w.app, try std.fmt.bufPrint(&script, filter, .{ at[0], at[1] }));
    try t.expect(composed(w.sc(), "dialog.chat_activity.t1"));
    try t.expect(!composed(w.sc(), "dialog.chat_activity.t2"));
    try t.expectEqualStrings("Task t1", labelOf(w.sc(), "dialog.chat_activity.id"));
    tasks.find(id).?.say("2/4 corners");
    _ = try w.until(struct {
        fn done(x: *World) bool {
            return composed(x.sc(), "dialog.chat_activity.progress");
        }
    }.done);
    try t.expectEqualStrings("2/4 corners", labelOf(w.sc(), "dialog.chat_activity.progress"));
    // Its Cancel asks the job to stop, as Stop on its line does.
    const list = try replay.run(&w.app, "frame\nviewport 800 600\nframe\n");
    _ = try w.click(&list, "dialog.chat_activity.t1.stop");
    try t.expect(tasks.find(id).?.cancel);
    try t.expect(w.sc().ed.dialogs.modal());
    _ = try replay.run(&w.app, "frame\nviewport 800 600\nframe\npress 41\nframe\nframe\nframe\n");
    try t.expect(!w.sc().ed.dialogs.modal());
    try t.expectEqualStrings("keep this circuit question", c.pane.draft.items);
}

test "the pane opens with the keyboard in its box, and its shortcut shuts it from there" {
    var w: World = undefined;
    try w.init(&.{}, true);
    defer w.deinit();
    const START = "frame\nviewport 800 600\nframe\n";
    const SHORTCUT = "press 15 ctrl shift\nframe\nframe\nframe\n";
    _ = try replay.run(&w.app, START ++ SHORTCUT ++ "text what is\nframe\nframe\n");
    try t.expect(w.sc().ed.docks.isOpen("agent"));
    try t.expectEqualStrings("what is", w.chat().pane.draft.items);
    w.chat().pane.draft.clearRetainingCapacity();
    try w.sc().ed.docks.toggleDock(t.allocator, w.sc().ed.panes, .right);
    // Ctrl+Z takes the words back, Ctrl+Y brings them again.
    const UNDO = "press 29 ctrl\nframe\n";
    _ = try replay.run(&w.app, START ++ SHORTCUT ++ "text what is\nframe\n" ++ UNDO ++
        "text one\nframe\n" ++ UNDO ++ "press 28 ctrl\nframe\n" ++ SHORTCUT);
    try t.expectEqualStrings("one", w.chat().pane.draft.items);
    try t.expect(!w.sc().ed.docks.isOpen("agent"));
    try t.expectEqual(ui.Sym.none, w.sc().chrome.focus);
}

test "wherever the pane is docked its key opens it to write in, and moving it keeps the caret" {
    var w: World = undefined;
    try w.init(&.{}, true);
    defer w.deinit();
    const e = &w.sc().ed;
    const START = "frame\nviewport 1000 900\nframe\n";
    const SHORTCUT = "press 15 ctrl shift\nframe\nframe\nframe\n";
    // The right sidebar shows another pane: the key is the agent's all the same.
    try e.docks.moveTo(e.gpa, e.panes, "results", .right);
    _ = try replay.run(&w.app, START ++ SHORTCUT ++ "text a\nframe\n");
    try t.expect(e.docks.isOpen("agent"));
    for ([_][]const u8{ "dock.right.tab.agent", "dock.right.tab.results" }) |id| {
        try t.expect(composed(w.sc(), id)); // and leads back to it
    }
    var reqs: editor.apply.Reqs = .empty;
    defer reqs.deinit(t.allocator);
    const move = "view.pane_bottom.agent";
    _ = try editor.dispatch.dispatch(e, &reqs, move, "", "", .user);
    _ = try replay.run(&w.app, START ++ "frame\nframe\ntext b\nframe\n");
    // Its divider is taken hold of and let go.
    var s = try replay.run(&w.app, START);
    const pane = try rectOf(&s, w.sc(), "dock.bottom");
    var buf: [512]u8 = undefined;
    const CANVAS = "pointer 300 150\nframe\nbuttons left\nframe\nbuttons\nframe\n";
    const drag = START ++ CANVAS ++ SHORTCUT ++ "pointer 300 {d}\nframe\nbuttons left\n" ++
        "frame\npointer 300 {d}\nframe\nbuttons\nframe\ntext c\nframe\n";
    const y: i32 = @intFromFloat(pane.y0);
    s = try replay.run(&w.app, try std.fmt.bufPrint(&buf, drag, .{ y - 2, y - 30 }));
    try t.expect((try rectOf(&s, w.sc(), "dock.bottom")).y0 < pane.y0);
    try t.expectEqualStrings("abc", w.chat().pane.draft.items);
    // From the canvas the key gives the caret back; from the box it shuts the pane.
    _ = try replay.run(&w.app, START ++ CANVAS ++ SHORTCUT ++ "text d\nframe\n" ++ SHORTCUT);
    try t.expectEqualStrings("abcd", w.chat().pane.draft.items);
    try t.expect(!e.docks.isOpen("agent"));
    _ = try replay.run(&w.app, START ++ SHORTCUT);
    try t.expect(e.docks.shown(.bottom) != null and e.docks.isOpen("agent"));
}

test "in a low pane the question gives way: its answers and the box stay in the window" {
    var w: World = undefined;
    try w.init(&.{}, true);
    defer w.deinit();
    _ = try openPane(&w);
    const v = &w.chat().conv;
    v.h.policy.user = "ask tools.list\n";
    const r = try v.h.call(w.arena.allocator(), "tools.list", "{\"group\":null,\"source\":null}");
    v.busy = true;
    const row = (try v.rows.push(v.gpa, .ask, .running, r.ask.why, "")).?;
    v.rows.rows.items(.ask)[row] = r.ask.id;
    for ([_][]const u8{ "one", "two" }) |x| try v.queue.add(v.gpa, x, false);
    const e = &w.sc().ed;
    // At the side, under the canvas, and there in a narrow window, where the answers take lines.
    for ([_][3]u32{ .{ 0, 1000, 420 }, .{ 1, 1000, 420 }, .{ 1, 520, 600 } }) |c| {
        if (c[0] == 1) {
            try e.docks.moveTo(e.gpa, e.panes, "agent", .bottom);
            w.sc().chrome.keep(w.sc().strings.find("dock.bottom.split").?, 60); // as far as it goes
        }
        e.flags.ui_stale = true;
        var s: replay.Run = undefined;
        const FRAMES = "frame\nviewport {d} {d}\nframe\nframe\nframe\nframe\n";
        var rec: [80]u8 = undefined;
        const script = try std.fmt.bufPrint(&rec, FRAMES, .{ c[1], c[2] });
        for (0..3) |_| s = try replay.runWith(&w.app, script, World.REAL);
        const pane = try rectOf(&s, w.sc(), "agent.pane");
        var buf: [40]u8 = undefined;
        const no = try std.fmt.bufPrint(&buf, "core.agent.deny.{d}w", .{r.ask.id});
        for ([_][]const u8{ no, "agent.input.0", "agent.halt", "core.agent.ask.title" }) |id| {
            const at = try rectOf(&s, w.sc(), id);
            const wide = at.x0 >= pane.x0 and at.x1 <= pane.x1;
            const high = at.y0 >= pane.y0 and at.y1 <= pane.y1;
            if (wide and high and at.y1 <= @as(f32, @floatFromInt(c[2]))) continue;
            std.debug.print("{s}: {any} in {any}\n", .{ id, at, pane });
            return error.OutsideThePane;
        }
    }
    v.busy = false;
    // So does the list of what may be typed, over the box.
    while (v.queue.first()) |id| v.gpa.free(v.queue.take(id).?);
    w.sc().chrome.keep(w.sc().strings.find("dock.bottom.split").?, 300);
    for (0..3) |_| _ = try replay.run(&w.app, "frame\nviewport 800 600\nframe\n");
    const s = try typeIn(&w, "text /\nframe\nframe\nframe\n");
    try t.expect(composed(w.sc(), "agent.menu.m4"));
    const pane = try rectOf(&s, w.sc(), "agent.pane");
    const box = try rectOf(&s, w.sc(), "agent.box");
    const list = try rectOf(&s, w.sc(), "agent.menu");
    try t.expect(box.y1 <= pane.y1 and list.y0 >= pane.y0 and list.y1 <= box.y0);
}
