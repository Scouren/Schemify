//! The live evals' driver: one task played by the person's own agent program (`interactor/agent/`)
//! over the app's editor, simulator and drawing plugins, without a window. `zig build test-bin`
//! has it, and `data/evals/live.py` starts it on a fresh copy of a task.
//!
//! The person's Accept is this file's: a stage is accepted and saved as it is staged, a staged
//! file after the frame. It is test code on purpose. The app has no way to accept unasked, so
//! there is none to reach there. Every ask of Schemify's tools (a write outside the design, a
//! settings change, an install) is refused, and the program gets no tools of its own. Bounds are
//! the starter's: it ends this process at the task's time.
//!
//! `SCHEMIFY_EVAL_PROJECT` (absolute), `_PROMPT`, `_EXE` (the `schemify` the program starts for the
//! tools), `_MODEL` and `_EFFORT` (may be left out), `_ROWS` (absolute: what the pane would show).
//! Without the first the test skips. It spends the plan of whoever is signed in.
// tidy: allow-file(missing-assertion) test code: its errors fail the run
// tidy: allow-file(allocation-in-loop, missing-reserve) test code

const std = @import("std");
const t = std.testing;
const Allocator = std.mem.Allocator;
const platform = @import("../../platform/platform.zig");
const doc = @import("../../../entity/doc/doc.zig");
const format = @import("../../../entity/format/format.zig");
const session_mod = @import("../../../entity/session/session.zig");
const editor = @import("../../commands/editor.zig");
const run_mod = @import("../../run/run.zig");
const call = @import("../tools/call.zig");
const ports = @import("../tools/ports.zig");
const editor_stage = @import("../tools/editor_stage.zig");
const Draw = @import("../tools/test_draw_plugin.zig").Draw;
const Thread = @import("../../agent/thread.zig").Thread;
const Session = @import("../../agent/session.zig").Session;

/// The stage door of an unattended run: the editor's own, then the Accept and the save.
const Accepting = struct {
    e: *editor.Editor,
    reqs: editor.apply.Reqs = .empty,
    inner: editor_stage.EditorStage(editor),

    fn port(s: *Accepting) ports.Stage {
        s.inner.reqs = &s.reqs;
        return .{ .ctx = s, .run = run, .text = text };
    }

    fn run(
        ctx: *anyopaque,
        cell: []const u8,
        ops: []const u8,
        label: []const u8,
    ) Allocator.Error!?[]const u8 {
        const s: *Accepting = @ptrCast(@alignCast(ctx));
        const p = s.inner.port();
        if (try p.run(p.ctx, cell, ops, label)) |why| return why;
        const a = s.e.frame.allocator();
        const path = try std.fs.path.join(a, &.{ s.inner.root, cell });
        const h = s.e.session.docs.handleOf(&s.e.project, path).?;
        const stages = doc.requests.stages(&s.e.project, h);
        const id = stages[stages.len - 1].id;
        try editor.apply.pushReq(s.e, &s.reqs, h, .{ .accept = id });
        if (!try editor.apply.applyReqs(s.e, &s.reqs)) return try a.dupe(u8, s.e.status());
        const bytes = try s.e.project.doc(h).?.canonical(a);
        return platform.fs.writeAtomic(s.inner.io, a, path, bytes);
    }

    fn text(ctx: *anyopaque, a: Allocator, cell: []const u8) Allocator.Error!?[]const u8 {
        const s: *Accepting = @ptrCast(@alignCast(ctx));
        const p = s.inner.port();
        return p.text(p.ctx, a, cell);
    }
};

/// An editor over the project at `root` with nothing open.
pub fn openEditor(root: []const u8) !editor.Editor {
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    defer diags.deinit(t.allocator);
    var p = try doc.project.Project.init(t.allocator, null, null, 7, &diags);
    errdefer p.deinit(t.allocator);
    const s = try session_mod.Session.init(t.allocator, root, &.{root});
    return .init(t.allocator, p, s);
}

test "eval driver: the task of the environment, to the end of its turn" {
    const root = t.environ.getPosix("SCHEMIFY_EVAL_PROJECT") orelse return error.SkipZigTest;
    const prompt = t.environ.getPosix("SCHEMIFY_EVAL_PROMPT") orelse return error.NoPrompt;
    const exe = t.environ.getPosix("SCHEMIFY_EVAL_EXE") orelse return error.NoProgram;
    const sprack = t.environ.getPosix("SCHEMIFY_SPRACK") orelse return error.NoPythonBundle;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = try t.environ.createMap(a);
    const ctx: platform.Context = .{ .io = t.io, .gpa = t.allocator, .environ = &env };
    var e = try openEditor(root);
    defer e.deinit();
    var stage: Accepting = .{
        .e = &e,
        .inner = .{ .e = &e, .reqs = undefined, .root = root, .io = t.io },
    };
    defer stage.reqs.deinit(t.allocator);
    var draw = (try Draw.start(t.allocator, a, t.io, root, &env)).?;
    defer draw.deinit();
    try draw.startSprack(a, t.io, &env);
    var h = call.Harness.init(t.allocator, .{
        .root = root,
        .ctx = &ctx,
        // The trial's own (its HOME).
        .state = (try platform.env.stateDir(&ctx, a)) orelse "",
        .stage = stage.port(),
        .unattended = .no,
        .plugin = draw.door(),
        .dyn = &draw.dyn,
        .sim = .{
            .desc = run_mod.tools.builtin("ngspice").?,
            .python_path = &.{sprack},
        },
    }, .{});
    defer h.deinit();
    h.policy.all_private = true; // it gets no tools of its own
    const door = try Session.create(&ctx, &h, root, "eval") orelse return error.Served;
    defer door.destroy();
    var c: Thread = .init(&ctx, &h, .{
        .exe = exe,
        .root = root,
        .runtime_dir = env.get("XDG_RUNTIME_DIR") orelse "",
        .model = t.environ.getPosix("SCHEMIFY_EVAL_MODEL") orelse "",
        .effort = try std.fmt.parseInt(usize, t.environ.getPosix("SCHEMIFY_EVAL_EFFORT") orelse "0", 10),
    });
    defer c.deinit();
    c.door = door;
    try c.send(prompt);
    // Bounded by the starter, which ends this process at the task's wall time.
    while (c.busy) {
        try h.tick();
        try door.frame(&h);
        try c.tick();
        var frame: std.heap.ArenaAllocator = .init(t.allocator);
        defer frame.deinit();
        var said: std.ArrayList(u8) = .empty;
        try @import("../tools/test_call.zig").acceptShown(&h, frame.allocator(), &said);
        try t.io.sleep(.fromMilliseconds(10), .awake);
    }
    const path = t.environ.getPosix("SCHEMIFY_EVAL_ROWS") orelse return;
    var out: std.ArrayList(u8) = .empty;
    for (0..c.rows.len()) |i| {
        const r = c.rows.rows.get(i);
        try out.print(a, "## {t} {t}\n{s}\n{s}\n", .{
            r.kind, r.state, c.rows.at(r.text), c.rows.at(r.detail),
        });
    }
    if (try platform.fs.writeAtomic(t.io, a, path, out.items)) |why| {
        std.debug.print("{s}\n", .{why});
        return error.NotWritten;
    }
}
