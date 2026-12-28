//! What the plugins asked for, drained once per delivery round. Logs become the status line
//! (`<plugin>: <text>`); timers are armed against the frame's clock; commands run as the plugin's
//! (`Caller.plugin`, so core names and consent commands are refused by the dispatcher); edits
//! become edit requests the caller applies; `eval` is answered in the same delivery (`eval.zig`)
//! and `io` by `io.zig`. Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const abi = @import("../../../abi/abi.zig");
const plugin = @import("../plugin.zig");
const doc = @import("../../../entity/doc/doc.zig");
const elab = @import("../../../entity/elab/elab.zig");
const editor = @import("../../commands/editor.zig");
const snapshot = @import("snapshot.zig");
const eval = @import("eval.zig");
const packs = @import("packs.zig");
const Bridge = @import("bridge.zig").Bridge;
const project_file = @import("../../spines/project_file.zig");
const net_cmd = editor.net_cmd;

const Editor = editor.Editor;

/// A plugin's `state` projection: ui records over the session-state tables, `gpa`-owned.
pub const StateProj = struct { plugin: u32, body: []u8 };

/// A timer a plugin armed.
pub const Timer = struct { plugin: u32, id: u32, due: u64 };

/// Timers waiting at once.
pub const TIMERS_MAX = 256;

/// Drains every queue of the bridge. Returns whether the editor's tables may have changed.
pub fn run(
    b: *Bridge,
    e: *Editor,
    reqs: *editor.apply.Reqs,
    now_ms: u64,
) Allocator.Error!bool {
    const q = &b.queues;
    assert(q.total() <= 10 * plugin.logs_max);
    var changed = false;
    for (q.logs.items) |l| {
        const who = b.plugins.name(l.plugin) orelse "plugin";
        const arena = b.lines_arena.allocator();
        const line = try std.fmt.allocPrint(arena, "{s}: {s}", .{ who, l.text });
        try b.lines.append(b.gpa, line);
        try e.say(line);
        if (l.level == .@"error") b.failed = true;
        changed = true;
    }
    for (q.timers.items) |t| try arm(b, e, t, now_ms);
    for (q.states.items) |p| changed = try project(b, e, p) or changed;
    for (q.edits.items) |r| try edit(b, e, reqs, r);
    for (q.commands.items) |c| {
        _ = try editor.dispatch.dispatch(e, reqs, c.name, c.arg, "", .{ .plugin = c.plugin });
        changed = true;
    }
    for (q.runs.items) |r| try b.runs.add(b.gpa, e, r);
    changed = try b.runs.serve(b.gpa, e) or changed;
    for (q.compares.items) |c| {
        try compare(b, e, c);
        changed = true;
    }
    for (q.texts.items) |t| try textTab(b, e, t);
    for (q.evals.items) |v| try evalOne(b, e, v);
    var reloaded = false;
    for (q.io.items) |r| {
        if (r.child != .none) { // its own warm child: the one it was loaded beside, by no name
            const a = e.frame.allocator();
            const own = packs.ofModule(b, r.plugin);
            if (r.child == .attach) {
                try b.io.attach(b.gpa, a, &b.events, r, if (own) |p| p.name else "");
            } else {
                try b.io.ask(b.gpa, a, &b.events, r, if (own) |p| p.tools else null, &b.dynamic);
            }
            changed = true;
            continue;
        }
        const status = try b.io.request(b.gpa, e.frame.allocator(), e, &b.events, r) orelse
            continue;
        changed = true;
        // pdk: a plugin that rewrote the manifest or lockfile gets the project reloaded (once per
        // delivery) before its `IoDone` arrives.
        const manifest = r.args.len > 0 and (project_file.isName(r.args[0]) or
            std.mem.eql(u8, r.args[0], "schemify.lock"));
        if (r.op == .fs_write and status == 0 and manifest and !reloaded) {
            reloaded = true;
            _ = try editor.dispatch.dispatch(e, reqs, "project.reload", "", "", .stream);
        }
    }
    return changed;
}

fn arm(
    b: *Bridge,
    e: *Editor,
    t: plugin.requests.TimerRequest,
    now_ms: u64,
) Allocator.Error!void {
    assert(t.ms <= plugin.timer_ms_max);
    if (b.timers.items.len >= TIMERS_MAX) {
        const who = b.plugins.name(t.plugin) orelse "plugin";
        return e.sayf("{s}: too many timers", .{who});
    }
    try b.timers.append(b.gpa, .{ .plugin = t.plugin, .id = t.id, .due = now_ms + t.ms });
}

fn edit(
    b: *Bridge,
    e: *Editor,
    reqs: *editor.apply.Reqs,
    r: plugin.requests.EditRequest,
) Allocator.Error!void {
    const who = b.plugins.name(r.plugin) orelse "plugin";
    const h = snapshot.handleOf(e, r.doc) orelse
        return e.sayf("{s}: edit for a closed document", .{who});
    const kind = e.project.doc(h).?.kind;
    const ops = switch (try doc.optext.opsFromText(e.frame.allocator(), r.ops, kind)) {
        .ok => |o| o,
        .err => |errs| return e.sayf("{s}: edit rejected: op {d}: {s} ({s})", .{
            who, errs[0].op, errs[0].code.asStr(), errs[0].code.meaning(),
        }),
    };
    const mode: doc.Mode = if (r.mode == .stage) .stage else .commit;
    const tx: doc.Transaction = .{ .label = r.label, .mode = mode, .ops = ops };
    try editor.apply.pushReq(e, reqs, h, .{ .tx = tx });
}

/// Answers one `eval` in the cell scope of its document (the active one's state when it is
/// current, else one built for the request), as `IoDone{handle, status, text}`.
fn evalOne(b: *Bridge, e: *Editor, v: plugin.requests.EvalRequest) Allocator.Error!void {
    assert(v.expr.len < 1 << 20);
    const a = e.frame.allocator();
    const funcs = elab_funcs(e);
    const answer = blk: {
        const h = snapshot.handleOf(e, v.doc) orelse break :blk eval.closed;
        const d = e.project.doc(h) orelse break :blk eval.closed;
        if (d.kind != .shcomp and d.kind != .shprim and d.kind != .shbench) break :blk eval.closed;
        if (e.active()) |act| if (act[0].eql(h)) if (e.elab.current(e)) |st| {
            break :blk try eval.evalIn(b.gpa, a, st, v.expr, funcs);
        };
        var passes: elab.Passes = .{};
        var st = (try elab.CellState.build(b.gpa, .{
            .project = &e.project,
            .h = h,
            .funcs = funcs,
            .passes = &passes,
        })) orelse break :blk eval.closed;
        defer st.deinit(b.gpa);
        break :blk try eval.evalIn(b.gpa, a, &st, v.expr, funcs);
    };
    assert(answer.status <= 0);
    const ev: abi.Event = .{ .io_done = .{
        .handle = v.handle,
        .status = answer.status,
        .bytes = answer.text,
    } };
    _ = try b.events.offer(b.gpa, v.plugin, &ev); // refused: the plugin is gone; answer lost
}

fn elab_funcs(e: *const Editor) elab.Funcs {
    return if (e.host) |hp| hp.funcs else elab.no_funcs;
}

/// Takes a `state` record in: it replaces its plugin's projection and subscribes a new one.
fn project(b: *Bridge, e: *Editor, p: plugin.requests.StateRequest) Allocator.Error!bool {
    if (b.plugins.name(p.plugin) == null) return false;
    for (b.states.items) |*old| if (old.plugin == p.plugin) {
        if (std.mem.eql(u8, old.body, p.body)) return false;
        const body = try b.gpa.dupe(u8, p.body);
        b.gpa.free(old.body);
        old.body = body;
        e.flags.ui_stale = true;
        return true;
    };
    const body = try b.gpa.dupe(u8, p.body);
    errdefer b.gpa.free(body);
    try b.states.append(b.gpa, .{ .plugin = p.plugin, .body = body });
    e.flags.ui_stale = true;
    return true;
}

/// A plugin's `compare`: an older version of an open document, shown as the visual diff (an
/// empty one drops its comparison).
fn compare(b: *Bridge, e: *Editor, c: plugin.requests.CompareRequest) Allocator.Error!void {
    const who = b.plugins.name(c.plugin) orelse "plugin";
    const h = snapshot.handleOf(e, c.doc) orelse
        return e.sayf("{s}: compare for a closed document", .{who});
    try editor.visual_cmd.takeCompare(e, c.plugin, h, c.label, c.old);
}

/// A plugin's `text`: a read-only text tab keyed by (plugin, title).
fn textTab(b: *Bridge, e: *Editor, t: plugin.requests.TextRequest) Allocator.Error!void {
    const a = e.frame.allocator();
    const who = b.plugins.name(t.plugin) orelse "plugin";
    const key = try std.fmt.allocPrint(a, "{s}.{s}", .{ who, t.title });
    for (key) |*ch| if (ch.* == '/' or ch.* == '\\') {
        ch.* = '_';
    };
    try net_cmd.textTab(e, t.title, key, t.body);
}
