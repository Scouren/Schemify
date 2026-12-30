//! The editor's frame spine: one function whose step order is the contract. The plugin host's steps
//! (1: the snapshot's due flag, 10-11: its poll and delivery, 21-22: marks and snapshot) go through
//! `Editor.host` (`host_port.zig`); elab and checks (15, `elab_step`) and the sim (17, `sim_cmd`)
//! run here; the router, presenter and view run around this step in `app.zig`.
//!
//! Each frame starts by resetting the frame arena (ops of the last frame are applied).
//! Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../../entity/doc/doc.zig");
const ed = @import("editor.zig");
const dispatch = @import("dispatch.zig");
const queue = @import("queue.zig");
const apply = @import("apply.zig");
const gesture = @import("gesture.zig");
const finish = @import("finish.zig");
const saving = @import("saving.zig");
const canvas_ops = @import("canvas_ops.zig");
const scene = @import("../../entity/scene/scene.zig");
const elab_step = @import("elab_step.zig");
const layout_bridge_cmd = @import("layout_bridge_cmd.zig");
const chores = @import("chores.zig");
const sim_cmd = @import("sim_cmd.zig");
const sim_keep = @import("sim_keep.zig");
const door_job = @import("door_job.zig");
const net_cmd = @import("net_cmd.zig");
const ed_notice = @import("notice.zig");
const script_cmd = @import("script_cmd.zig");
const sim_state = @import("sim_state.zig");
const host_port = @import("host_port.zig");
const visual_cmd = @import("visual_cmd.zig");
const dialogs = @import("dialogs.zig");
const settings_cmd = @import("settings_cmd.zig");
const docs_cmd = @import("docs_cmd.zig");
const docs_plots = @import("docs_plots.zig");
const props_cmd = @import("props_cmd.zig");
const trust_cmd = @import("trust_cmd.zig");
const highlight_cmd = @import("highlight_cmd.zig");
const Editor = ed.Editor;

/// Bytes of journal hashing or compaction one idle frame does.
const IDLE_STEP_BYTES = 128 << 10;

/// One frame's input: the routed command requests, the canvas events, whether the UI
/// closed its dialog (Escape inside the view), and the scene the pointer reads.
pub const Input = struct {
    routed: []const dispatch.Request = &.{},
    canvas: []const gesture.InputEvent = &.{},
    ui_closed_dialog: bool = false,
    scene: *const finish.Scene = &.{},
};

/// What a frame did: `changed` (a view must recompose), `camera` (only the camera moved).
pub const Result = struct { changed: bool, camera: bool };

/// Runs one frame of the spine at `now` (ms).
pub fn step(e: *Editor, in: Input, now: u64) Allocator.Error!Result {
    assert(in.routed.len < 1 << 16);
    _ = e.frame.reset(.retain_capacity);
    e.now_ms = now;
    if (in.routed.len + in.canvas.len > 0) e.touched_ms = now;
    // 1. the plugin snapshot's due flag is the host's own (taken inside its delivery, step
    // 11); the store reopens (store spec).
    // 2. the UI closed its dialog: ours goes too (settings cancel: settings spec).
    if (in.ui_closed_dialog) {
        if (e.dialogs.open == .settings) try settings_cmd.cancel(e) else try dialogs.dismiss(e);
    }
    // 3. store preview (store spec).
    var reqs: apply.Reqs = .empty;
    defer reqs.deinit(e.gpa);
    // 5. dispatch the routed requests as the person's. 6. web clipboard (platform).
    var changed = try dispatch.dispatchAll(e, &reqs, in.routed);
    // 7. the command stream.
    try chores.afterSaves(e); // a close or quit that waited for saves runs again
    changed = try queue.dispatchQueued(e, &reqs) or changed;
    // 8. landed saves. 9. gestures; a camera-only event is no change.
    changed = try saving.landed(e) or changed;
    var camera = false;
    var moved = false;
    // The pointer's scene view costs O(objects): only presses, releases and a held press read it,
    // so a wheel, pan or hover frame stays O(1).
    const view = if (in.scene.keys.len == 0 and readsScene(e, in.canvas))
        &try finish.Scene.of(e.frame.allocator(), &e.scene)
    else
        in.scene;
    // The canvas is the person's hands, and what a gesture leaves to do after (join/trim) too.
    e.who = .user;
    defer e.who = null;
    for (in.canvas) |c| {
        const cam_only = c == .wheel or (c == .move and e.g.pan != null);
        const tool = std.meta.activeTag(e.g.tool);
        if (try gesture.gesture(e, &reqs, view, c, now)) {
            // A move that keeps its tool changes the canvas and the pointer's coordinates.
            const same_tool = std.meta.activeTag(e.g.tool) == tool;
            const only_moved = c == .move and same_tool;
            if (cam_only) camera = true else if (only_moved) moved = true else changed = true;
        }
    }
    e.who = null; // a plugin's delivery is nobody's that is known
    // 10. host poll, 11. deliver (plugin host) then apply, at most two rounds.
    if (e.host) |h| changed = try h.deliver(h.ctx, e, &reqs, now) or changed;
    if (reqs.items.len > 0) changed = try apply.applyReqs(e, &reqs) or changed;
    assert(reqs.items.len == 0);
    // 12. auto join/trim (its own transaction: trim reads the applied tables).
    if (e.g.trim_after) |th| {
        e.who = .user;
        e.g.trim_after = null;
        var ids = canvas_ops.ids(e);
        const a = e.frame.allocator();
        const ops = try scene.join.joinTrim(a, &e.project, th, &ids);
        try apply.commit(e, &reqs, th, "join/trim wires", ops);
        if (reqs.items.len > 0) changed = try apply.applyReqs(e, &reqs) or changed;
        e.who = null;
    }
    // 13. created files: saved once accepted, closed once rejected.
    changed = try saving.settleCreated(e) or changed;
    // 14. symbols, worker polls and prompts: the recovery prompt.
    changed = promptRecovery(e) or changed;
    changed = try trust_cmd.prompt(e) or changed;
    changed = try trust_cmd.poll(e) or changed;
    // 15. elab, with post_checks: the active document's state and findings (`elab_step`).
    changed = try elab_step.step(e) or changed;
    // 16. the docs page follows the active document (its journal amend waits for the host's
    // function hash: `docs_cmd.zig`). 17. the sim drives the run in flight (`sim_cmd`).
    docs_cmd.follow(e);
    try props_cmd.follow(e); // the properties form follows the document and the selection
    const door = try doorStep(e);
    changed = (door and !e.sim.running) or changed; // a run in flight reports its own
    changed = try sim_cmd.step(e) or changed;
    if (changed) try net_cmd.followProcesses(e);
    try docs_plots.step(e);
    changed = try layout_bridge_cmd.step(e) or changed;
    // 19. compose is the presenter's (`ui_stale`); 20. the scene; 21–22 marks, snapshot (the
    // host's).
    try visual_cmd.track(e);
    try canvas_ops.refresh(e);
    try highlight_cmd.refreshMarks(e);
    if (e.host) |h| changed = try h.sync(h.ctx, e) or changed;
    changed = ageStatus(e, changed and acted(in)) or changed;
    changed = ed_notice.age(e) or changed;
    // 23. an input-free frame steps idle journal work.
    const quiet = in.routed.len == 0 and in.canvas.len == 0;
    if (quiet and e.q.queued.items.len == 0) try idle(e); // the config's Lua may have queued
    e.flags.ui_stale = e.flags.ui_stale or changed;
    e.flags.status_stale = e.flags.status_stale or moved;
    changed = changed or moved;
    return .{ .changed = changed or camera, .camera = camera and !changed };
}

/// How long the status line says something, ms: time to read it, no longer.
const STATUS_MS = 10_000;

/// Empties the status line of what was said before: after `STATUS_MS`, or once the person `did`
/// something else that says nothing itself. What tells of work that goes on stays. Returns whether
/// it did.
fn ageStatus(e: *Editor, did: bool) bool {
    const t = &e.session.tabs;
    if (t.said != e.heard.said) {
        e.heard = .{ .said = t.said, .ms = e.now_ms };
        e.flags.ui_stale = true;
        return false;
    }
    if (t.status.items.len == 0 or working(e)) return false;
    if (!did and e.now_ms -| e.heard.ms < STATUS_MS) return false;
    t.status.clearRetainingCapacity();
    t.refused = false;
    assert(e.status().len == 0);
    return true;
}

/// Whether the person did something this frame: a command, or a press on the canvas.
fn acted(in: Input) bool {
    assert(in.canvas.len < 1 << 16);
    for (in.canvas) |c| if (c == .down) return true;
    return in.routed.len > 0;
}

/// Whether a run, a check or a save goes on.
fn working(e: *const Editor) bool {
    // Not a journal's write, which each edit leaves behind.
    const saves = e.saves.jobs.items.len > 0 or e.saves.pending.busy();
    return e.sim.polling() or e.layout.polling() or saves or e.update.busy();
}

/// Whether any of `events` hit-tests the scene: a press, a release, or a move while a
/// press is held (it may start a drag of what it hit).
fn readsScene(e: *const Editor, events: []const gesture.InputEvent) bool {
    assert(events.len < 1 << 16);
    for (events) |c| switch (c) {
        .down, .up => return true,
        .move => if (e.g.tool == .press) return true,
        .wheel => {},
    };
    return false;
}

/// What other owners report for `wakeMs`.
// tidy: allow-fn(bool-heavy-struct) one row per frame, read once by `wakeMs`
pub const Owners = struct {
    /// The run's poll period, if one runs.
    run_ms: ?u32 = null,
    /// A worker runs (project fetch, app update, PDK, bridge, tools, store).
    workers: bool = false,
    /// The plugin host's next timer.
    host_ms: ?u32 = null,
    /// The plugin host has events queued.
    host_work: bool = false,
    /// The plugin snapshot is due.
    snapshot_due: bool = false,
    /// A save is on the writer's thread (the editor's own saves count without it).
    saving: bool = false,
    /// A pane read is in flight.
    pane_reads: bool = false,
};

/// How long the window may sleep before the next frame (ms); null sleeps until input.
pub fn wakeMs(e: *const Editor, o: Owners) ?u32 {
    const active: ?doc.open.DocHandle = if (e.active()) |a| a[0] else null;
    const polling = e.sim.polling() or e.layout.polling();
    const run_ms: ?u32 = o.run_ms orelse if (polling) sim_state.POLL_MS else null;
    const sim: ?u32 = run_ms orelse if (o.workers or e.trust.fetching()) 100 else null;
    const host: host_port.Wake = if (e.host) |h| h.wake(h.ctx, e.now_ms) else .{};
    const queued: ?u32 = if (o.host_work or host.work or e.out.events.items.len > 0) 1 else null;
    const all = [_]?u32{
        sim,
        o.host_ms orelse host.timer_ms,
        queued,
        if (o.snapshot_due) 0 else null,
        if (e.project.idlePending(active)) 0 else null,
        if (o.saving or e.saves.busy()) 4 else null,
        if (o.pane_reads) 16 else null,
        if (e.sim.rv.goesOn()) sim_keep.LOOK_MS else null,
        if (e.sim.rv.watched.items.len > 0) 100 else null,
        if (e.status().len > 0 and !working(e)) statusLeft(e) else null,
        e.notice.left(e.now_ms),
        e.visual.left(e.now_ms),
    };
    var out: ?u32 = null;
    for (all) |w| if (w) |v| {
        out = if (out) |x| @min(x, v) else v;
    };
    assert(out == null or out.? <= std.math.maxInt(u32));
    return out;
}

/// Ms until the status line is emptied.
fn statusLeft(e: *const Editor) u32 {
    const old = e.now_ms -| e.heard.ms;
    return @intCast(@max(STATUS_MS -| old, 1));
}

/// The plugin job in flight (a netlist or a script): once its answer came, the command that
/// asked finishes. Returns whether anything visible changed.
fn doorStep(e: *Editor) Allocator.Error!bool {
    const done = (try door_job.step(e)) orelse return false;
    switch (done.kind) {
        .netlist => try net_cmd.netlistDone(e, done),
        .script => try script_cmd.runDone(e, done),
    }
    e.flags.ui_stale = true;
    return true;
}

/// Shows the crash-recovery prompt for the first document the journal offers edits for,
/// when no dialog is open. Returns whether it opened.
fn promptRecovery(e: *Editor) bool {
    if (e.dialogs.modal()) return false;
    const offers = e.session.recovery.items;
    if (offers.len == 0) return false;
    assert(offers[0].records > 0);
    const first = offers[0];
    e.showDialog(.{ .recover = .{ .doc = first.doc, .records = first.records } }, "dialog.recover");
    return true;
}

fn idle(e: *Editor) Allocator.Error!void {
    const active: ?doc.open.DocHandle = if (e.active()) |a| a[0] else null;
    assert(e.q.queued.items.len == 0);
    if (!e.project.idlePending(active)) return;
    // ponytail: the journal flush after each step is the files spec's writer.
    if (try e.project.idleStep(e.gpa, active, IDLE_STEP_BYTES)) |h| {
        if (e.session.docs.row(h) != null) e.session.docs.bump(h);
    }
}

test "a frame runs routed commands, the stream and gestures in order; wake times" {
    const t = std.testing;
    const gpa = t.allocator;
    const format = @import("../../entity/format/format.zig");
    const session_mod = @import("../../entity/session/session.zig");
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    defer diags.deinit(gpa);
    var p = try doc.project.Project.init(gpa, null, null, 7, &diags);
    const seed = "schemify 1 shcomp\n  doc seed\n\nimpl sch schematic\n";
    const o = try p.open(gpa, "", "a.shcomp", seed, null, &diags);
    gpa.free(o.diags);
    var e: Editor = .init(gpa, p, try session_mod.Session.init(gpa, "/p", &.{"/p"}));
    defer e.deinit();
    try e.session.docs.add(gpa, o.handle, "/p/a.shcomp", "/p/j");
    try e.session.tabs.openTab(gpa, &e.sel, o.handle, .schematic, false);
    e.canvas = .{ .x0 = 0, .y0 = 0, .x1 = 800, .y1 = 600 };
    try queue.command(&e, "options.half_snap_threshold", "");
    const r = try step(&e, .{ .routed = &.{.{ .command = "options.half_snap_threshold" }} }, 5);
    try t.expect(r.changed and !r.camera);
    try t.expectEqual(@as(i32, 2500), e.opts.snap);
    const w = try step(&e, .{ .canvas = &.{.{ .wheel = .{ .at = .{ 400, 300 }, .dy = 1 } }} }, 6);
    try t.expect(w.camera);
    const idle_ms = wakeMs(&e, .{}); // 0 while journal work waits, else none
    try t.expect(idle_ms == null or idle_ms.? == 0);
    const busy = wakeMs(&e, .{ .saving = true, .pane_reads = true });
    try t.expectEqual(@as(?u32, idle_ms orelse 4), busy);
    try t.expectEqual(@as(?u32, idle_ms orelse 100), wakeMs(&e, .{ .workers = true }));
}

test "the status line forgets a refusal at the next thing done, and anything after a while" {
    const t = std.testing;
    const dispatch_test = @import("test/dispatch_test.zig");
    const text = try dispatch_test.fixture("ota5t.shcomp");
    defer t.allocator.free(text);
    var e = try dispatch_test.open(text, "ota5t.shcomp");
    defer e.deinit();
    _ = try step(&e, .{ .routed = &.{.{ .command = "view.set_snap", .arg = "-5" }} }, 1);
    try t.expect(e.status().len > 0 and e.session.tabs.refused);
    _ = try step(&e, .{}, 5);
    try t.expect(e.status().len > 0);
    _ = try step(&e, .{ .routed = &.{.{ .command = "view.set_snap", .arg = "5" }} }, 9);
    try t.expectEqualStrings("", e.status());
    try e.say("saved a.shcomp");
    _ = try step(&e, .{}, 20);
    try t.expect(!e.session.tabs.refused);
    try t.expect(wakeMs(&e, .{}).? <= STATUS_MS);
    _ = try step(&e, .{}, 20 + STATUS_MS);
    try t.expectEqualStrings("", e.status());
}

test "wheel, pan and hover frames read no scene view; presses and held presses do" {
    const t = std.testing;
    const format = @import("../../entity/format/format.zig");
    const session_mod = @import("../../entity/session/session.zig");
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    defer diags.deinit(t.allocator);
    const p = try doc.project.Project.init(t.allocator, null, null, 7, &diags);
    const sess = try session_mod.Session.init(t.allocator, "/p", &.{"/p"});
    var e: Editor = .init(t.allocator, p, sess);
    defer e.deinit();
    const wheel: gesture.InputEvent = .{ .wheel = .{ .at = .{ 1, 2 }, .dy = 3 } };
    const move: gesture.InputEvent = .{ .move = .{ 4, 5 } };
    try t.expect(!readsScene(&e, &.{ move, wheel, wheel, move }));
    try t.expect(readsScene(&e, &.{ move, .{ .down = .{ .at = .{ 4, 5 }, .button = .left } } }));
    try t.expect(readsScene(&e, &.{.{ .up = .{ .at = .{ 4, 5 }, .button = .middle } }}));
    e.g.tool = .{ .press = .{ .at = .{ 4, 5 }, .world = .{ 0, 0 }, .hit = null } };
    try t.expect(readsScene(&e, &.{move}));
}
