//! The visual diff the canvas shows: the active document's staged edit under review, else a
//! plugin's older version of it (a `compare` request), as a `DocDiff` plus the documents the scene
//! draws in each view (Before, After, Diff); and the commands that act on it: `view.diff.<view>`,
//! `diff.list`, `diff.jump.<i>`, `edit.accept_change` / `edit.reject_change` (one object of a
//! stage, or the selected ones), `edit.show_staged`, and `edit.accept_staged` /
//! `edit.reject_staged` on the stage under review.
//!
//! `track` (a frame step) keeps `Editor.visual` in step with the active document, O(stage)
//! for a stage and O(document) for a comparison, once per change of either. `sceneFor`
//! (called by `canvas_ops.refresh`) draws the document of the picked view into `Editor.scene`
//! and, in the Diff view, the overlay of `visual_draw.zig`; ending the diff puts the active
//! document back. The bar under the canvas is the presenter's (`presenter/editor/visual_diff`).
//!
//! What changed since the last commit is a plugin's comparison too, but the person goes on drawing
//! in it: until they ask for its bar it is `quiet`, the document is drawn as ever, and `overlay`
//! puts the colours over that. `view.changes` turns them off and on.
//!
//! Memory: the diff and the two documents are `gpa`-owned and replaced whole. A stage no
//! longer applying, or an old text that does not read, is the bar's label, not an error.
//! Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const commands = @import("../../entity/commands/cmd.zig");
const doc = @import("../../entity/doc/doc.zig");
const scene = @import("../../entity/scene/scene.zig");
const canvas = @import("../../entity/canvas/canvas.zig");
const ed = @import("editor.zig");
const apply = @import("apply.zig");
const canvas_ops = @import("canvas_ops.zig");
const opening = @import("opening.zig");
const stage_port = @import("stage_port.zig");
const draw = @import("visual_draw.zig");
const theme_cmd = @import("theme_cmd.zig");
const OWN = @import("visual_compare.zig").OWN;
/// The diff rows as words (the bar and the tooltips read them).
pub const text = @import("visual_text.zig");

const Editor = ed.Editor;
const Cmd = commands.Cmd;
const Document = doc.Document;
const DocDiff = doc.docdiff.DocDiff;
const DocHandle = doc.open.DocHandle;

/// Rows the changes list shows (the rest is counted).
pub const LIST_MAX = 100;
/// Objects past which a drawing is compared anew only once the person has paused: an edit would
/// wait for it (4096 parts: 40 ms), and one of a drawing with this many takes 7.
const BIG = 1500;
/// Plugin comparisons kept at once (the oldest goes first).
const COMPARES_MAX = 64;

const state = @import("visual_state.zig");
pub const View = state.View;
pub const Key = state.Key;
pub const State = state.State;
const Compare = state.Compare;

// ---- following the active document ----

/// Keeps the visual diff in step with the active document (frame step): its stage under
/// review, else the newest plugin comparison of it. A different stage or document shows the
/// Diff view again.
pub fn track(e: *Editor) Allocator.Error!void {
    const v = &e.visual;
    const h, _ = e.active() orelse {
        if (v.key != null) try setKey(e, null);
        return;
    };
    const stages = doc.requests.stages(&e.project, h);
    v.stage_pick = @min(v.stage_pick, stages.len -| 1);
    assert(stages.len <= doc.requests.STAGES_MAX);
    const epoch = e.generation;
    var want: ?Key = null;
    if (v.review_saved != null and v.review_saved.?.eql(h)) {
        const open = e.project.openRef(h).?;
        want = .{ .saved = .{ .doc = h, .epoch = epoch, .disk_epoch = open.disk_epoch } };
    } else if (v.stage_pick < stages.len) {
        want = .{ .stage = .{ .doc = h, .id = stages[v.stage_pick].id, .epoch = epoch } };
    } else {
        var i = v.compares.items.len;
        while (i > 0) : (i -= 1) {
            const c = v.compares.items[i - 1];
            if (!c.doc.eql(h) or (c.plugin != OWN and !e.opts.show_changes)) continue;
            want = .{ .compare = .{ .doc = h, .seq = c.seq, .epoch = epoch } };
            break;
        }
    }
    if (Key.same(want, v.key)) return;
    if (v.quiet() and Key.sameTarget(want, v.key) and big(e, h)) {
        if (v.late == null or v.late.?[0] != epoch) v.late = .{ epoch, e.now_ms };
        if (v.left(e.now_ms).? > 0) return;
    }
    try setKey(e, want);
}

fn big(e: *const Editor, h: DocHandle) bool {
    const d = e.project.doc(h) orelse return false;
    return d.instances.len + d.wires.len + d.labels.len > BIG;
}

/// Queues an older version of open document `h` to show as a visual diff (a plugin's
/// `compare` request): the newest per (plugin, document) is kept, an empty `old` drops it.
pub fn takeCompare(
    e: *Editor,
    plugin: u32,
    h: DocHandle,
    label: []const u8,
    old: []const u8,
) Allocator.Error!void {
    const v = &e.visual;
    var i: usize = 0;
    while (i < v.compares.items.len) {
        const c = v.compares.items[i];
        if (c.plugin == plugin and c.doc.eql(h)) {
            state.freeCompare(e.gpa, v.compares.orderedRemove(i));
        } else i += 1;
    }
    e.flags.ui_stale = true;
    if (old.len == 0) return;
    v.compare_seq +%= 1;
    const l = try e.gpa.dupe(u8, label);
    errdefer e.gpa.free(l);
    const o = try e.gpa.dupe(u8, old);
    errdefer e.gpa.free(o);
    const seq = v.compare_seq;
    const row: Compare = .{ .plugin = plugin, .doc = h, .label = l, .old = o, .seq = seq };
    try v.compares.append(e.gpa, row);
    if (v.compares.items.len > COMPARES_MAX) state.freeCompare(e.gpa, v.compares.orderedRemove(0));
    assert(v.compares.items.len <= COMPARES_MAX);
}

/// Rebuilds the diff for `key` (or clears it).
fn setKey(e: *Editor, key: ?Key) Allocator.Error!void {
    const v = &e.visual;
    const gpa = e.gpa;
    const new_target = !Key.sameTarget(v.key, key);
    if (new_target) v.view = .diff;
    // An edit changes the new side only: the old one is read once.
    const old = if (!new_target and key != null and key.? == .compare) v.old else null;
    if (old != null) v.old = null;
    v.source_page = 0;
    v.key = key;
    v.late = null;
    v.generation +%= 1;
    v.objs_for = null;
    v.diff.deinit(gpa);
    v.diff = .{};
    if (v.old) |*d| d.deinit(gpa);
    if (v.new) |*d| d.deinit(gpa);
    v.old = null;
    v.new = null;
    e.flags.ui_stale = true;
    assert(v.diff.len() == 0);
    assert(v.new == null);
    if (old) |d| {
        v.old = d;
        const now = e.project.doc(key.?.compare.doc) orelse return;
        v.diff = try DocDiff.of(gpa, &v.old.?, now);
        return;
    }
    v.label.clearRetainingCapacity();
    const k = key orelse return;
    switch (k) {
        .stage => |s| try buildStage(e, s.doc, s.id),
        .compare => |c| try buildCompare(e, c.doc, c.seq),
        .saved => |s| try buildSaved(e, s.doc),
    }
    if (new_target and (k == .saved or (k == .stage and v.diff.source_hunks.len != 0))) {
        v.list_open = true;
    }
}

fn buildStage(e: *Editor, h: DocHandle, id: u16) Allocator.Error!void {
    const v = &e.visual;
    assert(v.label.items.len == 0);
    const stages = doc.requests.stages(&e.project, h);
    const st = for (stages) |s| {
        if (s.id == id) break s;
    } else return;
    if (stages.len == 1) {
        try v.label.appendSlice(e.gpa, st.label);
    } else try v.label.print(e.gpa, "({d}/{d}) {s}", .{ v.stage_pick + 1, stages.len, st.label });
    switch (try e.project.previewDiff(e.gpa, e.frame.allocator(), h, id)) {
        .ok => |x| {
            v.new = x.doc;
            v.diff = x.diff;
        },
        .err => |errs| {
            try v.label.print(e.gpa, ": no longer applies: {s}", .{errs[0].code.asStr()});
        },
    }
}

fn buildCompare(e: *Editor, h: DocHandle, seq: u32) Allocator.Error!void {
    const v = &e.visual;
    assert(v.label.items.len == 0);
    const c = for (v.compares.items) |c| {
        if (c.seq == seq) break c;
    } else return;
    try v.label.appendSlice(e.gpa, c.label);
    const now = e.project.doc(h) orelse return;
    try compareBytes(e, now, c.old);
}

fn buildSaved(e: *Editor, h: DocHandle) Allocator.Error!void {
    const o = e.project.openRef(h) orelse return;
    const v = &e.visual;
    if (o.disk.len > 0) {
        try v.label.appendSlice(e.gpa, "Changes since last save");
        return compareBytes(e, &o.doc, o.disk);
    }
    try v.label.appendSlice(e.gpa, "New cell");
    var empty: Document = .init(o.doc.kind, e.project.origins.take());
    errdefer empty.deinit(e.gpa);
    v.diff = try DocDiff.of(e.gpa, &empty, &o.doc);
    v.old = empty;
}

fn compareBytes(e: *Editor, now: *const Document, baseline: []const u8) Allocator.Error!void {
    const v = &e.visual;
    assert(v.old == null);
    var body: std.ArrayList(u8) = .empty;
    defer body.deinit(e.gpa);
    try body.appendSlice(e.gpa, baseline);
    if (!std.mem.endsWith(u8, baseline, "\n")) try body.append(e.gpa, '\n');
    var why: std.ArrayList(u8) = .empty;
    defer why.deinit(e.gpa);
    const origin = e.project.origins.take();
    var old = doc.load.fromText(e.gpa, body.items, origin, &why) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Invalid => return v.label.print(e.gpa, ": {s}", .{why.items}),
    };
    if (old.kind != now.kind) {
        defer old.deinit(e.gpa);
        const kinds = .{ @tagName(old.kind), @tagName(now.kind) };
        return v.label.print(e.gpa, ": a {s} file, not {s}", kinds);
    }
    if (now.readOnly()) {
        defer old.deinit(e.gpa);
        return v.label.appendSlice(e.gpa, ": this document is read-only");
    }
    errdefer old.deinit(e.gpa);
    v.diff = try DocDiff.of(e.gpa, &old, now);
    v.old = old;
}

// ---- the scene ----

/// Draws the diff's scene into `e.scene` for the active document (`canvas_ops.refresh`):
/// the document of the picked view, and in the Diff view the overlay. Returns true when it
/// did (the caller draws nothing); false with no diff or a quiet one, after putting the active
/// document back when a diff just ended.
pub fn sceneFor(e: *Editor, src: scene.Src, view: scene.View) Allocator.Error!bool {
    const v = &e.visual;
    assert(src.project == &e.project);
    if (v.key == null or v.quiet()) {
        if (v.drawn == null) return false;
        v.drawn = null;
        v.clearTint(e.gpa);
        e.scene.built = null; // the next refresh builds the document itself
        return false;
    }
    const want = v.sceneKey();
    if (v.drawn == want and e.scene.built != null) return true;
    const open = e.project.doc(src.h) orelse return false;
    const shown = shownDoc(v, open);
    if (view == .schematic) for ([_]*const Document{ shown, if (v.old) |*o| o else open }) |d| {
        try e.syms.refreshOf(e.gpa, e.frame.allocator(), &e.project, src.h, d);
    };
    v.clearTint(e.gpa);
    v.over = null;
    var of = src;
    if (shown != open) of.values = null; // the elab state is the open version's
    try scene.buildOf(&e.scene, e.gpa, of, shown, view);
    if (v.view == .diff and v.diff.len() > 0) try decorate(e, src, view, shown, open);
    v.drawn = want;
    assert(e.scene.built != null);
    return true;
}

/// Draws the colours of a quiet diff over the active document's scene, just built whole for `src`
/// (`canvas_ops.refresh`), or takes those of the last one away.
pub fn overlay(e: *Editor, src: scene.Src, view: scene.View) Allocator.Error!void {
    const v = &e.visual;
    assert(v.drawn == null);
    const want = v.wanted();
    if (want == null and v.over == null) return;
    v.over = want;
    v.clearTint(e.gpa);
    if (want == null) return;
    const open = e.project.doc(src.h) orelse return;
    try decorate(e, src, view, open, open);
}

fn decorate(
    e: *Editor,
    src: scene.Src,
    view: scene.View,
    new: *const Document,
    open: *const Document,
) Allocator.Error!void {
    const v = &e.visual;
    assert(v.diff.len() > 0);
    try draw.decorate(.{
        .gpa = e.gpa,
        .sc = &e.scene,
        .diff = &v.diff,
        .objs = try objects(e),
        .new = new,
        .old = if (v.old) |*o| o else open,
        .src = src,
        .view = view,
        .tint = &v.tint,
        .colors = v.tint_colors,
    });
}

/// The document the scene draws in the picked view: the old version in `.before`, the new one
/// otherwise; the open document where the diff has no copy of it.
fn shownDoc(v: *const State, open: *const Document) *const Document {
    const own = if (v.view == .before) &v.old else &v.new;
    return if (own.*) |*d| d else open;
}

/// Each diff row's object in the current scene (cached per scene and diff generation); all
/// null in `.before`, which draws the old version.
pub fn objects(e: *Editor) Allocator.Error![]const ?u32 {
    const v = &e.visual;
    const want = [2]u64{ e.scene.generation, v.generation };
    if (v.objs_for) |have| if (have[0] == want[0] and have[1] == want[1]) return v.objs.items;
    v.objs.clearRetainingCapacity();
    try v.objs.resize(e.gpa, v.diff.len());
    @memset(v.objs.items, null);
    if (v.view != .before) {
        if (e.active()) |act| {
            const open = e.project.doc(act[0]);
            const new: ?*const Document = if (v.new) |*d| d else open;
            if (new) |d| {
                const a = e.frame.allocator();
                @memcpy(v.objs.items, try draw.objects(a, &e.scene, &v.diff, d));
            }
        }
    }
    v.objs_for = want;
    assert(v.objs.items.len == v.diff.len());
    return v.objs.items;
}

// ---- commands ----

/// The visual commands (family `visual`): `view.diff.<view>`, `view.changes[.bar|.show]`,
/// `diff.list`, `diff.jump.<i>`, `edit.accept_change[.<i>]`, `edit.reject_change[.<i>]`.
pub fn run(e: *Editor, reqs: *apply.Reqs, cmd: Cmd, arg: []const u8) Allocator.Error!bool {
    assert(reqs.items.len < ed.REQUESTS_MAX);
    const v = &e.visual;
    const word = std.mem.trim(u8, arg, " \t\r\n");
    switch (cmd) {
        .diff_view => {
            const want = View.parse(word) orelse {
                try e.sayf("view.diff: no view \"{s}\"", .{word});
                return true;
            };
            if (v.view != want or v.quiet()) {
                v.bar = v.bar or v.quiet();
                v.view = want;
                v.generation +%= 1;
            }
        },
        .changes => {
            const on = &e.opts.show_changes;
            const was = on.*;
            const bar = std.mem.eql(u8, word, "bar");
            v.bar = std.mem.eql(u8, word, "show") or (bar and !(was and v.bar));
            on.* = v.bar or bar or !was;
            v.view = .diff;
            v.generation +%= 1;
            if (on.* != was) try theme_cmd.saveView(e);
        },
        .accept_change, .reject_change => try splitStage(e, reqs, cmd, word),
        .diff_list => {
            if (std.mem.eql(u8, word, "source_prev")) {
                v.source_page -|= 1;
            } else if (std.mem.eql(u8, word, "source_next")) {
                v.source_page +|= 1;
            } else v.list_open = !v.list_open;
        },
        .review_saved => {
            const h, _ = e.active() orelse return true;
            v.review_saved = if (v.review_saved != null and v.review_saved.?.eql(h)) null else h;
        },
        .diff_jump => try jump(e, word),
        else => unreachable,
    }
    e.flags.ui_stale = true;
    return true;
}

fn jump(e: *Editor, word: []const u8) Allocator.Error!void {
    const v = &e.visual;
    const i = std.fmt.parseInt(usize, word, 10) catch v.diff.len();
    if (i >= v.diff.len()) return e.sayf("diff.jump: no change \"{s}\"", .{word});
    const objs = try objects(e);
    const d = &v.diff;
    const at = if (d.change[i] == .removed) d.from[i] else d.to[i];
    const b: [4]i32 = if (objs[i]) |o| e.scene.objs.bbox(o) else .{ at[0], at[1], at[0], at[1] };
    const pad = 60 * scene.UNIT;
    canvas_ops.fit(e, .{ b[0] -| pad, b[1] -| pad, b[2] +| pad, b[3] +| pad });
    if (objs[i]) |o| try e.setSelection(&.{e.scene.objs.keys()[o]}) else try e.setSelection(&.{});
}

/// `edit.accept_change` / `edit.reject_change`: the stage's ops on the picked rows' objects
/// are committed or dropped (`Edit.accept_part` / `reject_part`); the rest stays staged.
fn splitStage(e: *Editor, reqs: *apply.Reqs, cmd: Cmd, word: []const u8) Allocator.Error!void {
    assert(word.len < 1 << 16);
    const v = &e.visual;
    const key = v.key orelse return e.say("no staged edit under review");
    if (key != .stage) return e.say("no staged edit under review");
    const a = e.frame.allocator();
    var rows: std.ArrayList(usize) = .empty;
    if (word.len == 0) {
        const objs = try objects(e);
        for (objs, 0..) |o, i| {
            const k = e.scene.objs.keys()[o orelse continue];
            if (std.mem.indexOfScalar(@TypeOf(k), e.selected(), k) != null) try rows.append(a, i);
        }
    } else if (std.fmt.parseInt(usize, word, 10)) |i| {
        if (i < v.diff.len()) try rows.append(a, i);
    } else |_| {}
    if (rows.items.len == 0) return e.say("select a changed object, or pick a change");
    const picked = try a.alloc(doc.Target, rows.items.len);
    for (picked, rows.items) |*t, i| {
        t.* = .{ .kind = v.diff.kind[i], .key = try a.dupe(u8, v.diff.key[i]) };
    }
    const id = key.stage.id;
    try apply.pushReq(e, reqs, key.stage.doc, if (cmd == .accept_change)
        .{ .accept_part = .{ .id = id, .picked = picked } }
    else
        .{ .reject_part = .{ .id = id, .picked = picked } });
}

/// `edit.show_staged.next|prev|<k>` (the stage under review) or `.d<i>_<g>_<id>` (the chat's
/// Review: that document's tab and stage, the diff drawn).
pub fn showStaged(e: *Editor, arg: []const u8) Allocator.Error!bool {
    assert(arg.len < 1 << 16);
    const v = &e.visual;
    const word = std.mem.trim(u8, arg, " \t\r\n");
    if (stage_port.parseArg(word)) |r| {
        const h: DocHandle = .{ .index = r[0], .generation = r[1] };
        const stages = doc.requests.stages(&e.project, h);
        const k = for (stages, 0..) |s, k| {
            if (s.id == r[2]) break k;
        } else {
            try e.say("that staged edit is gone");
            return true;
        };
        if (e.active()) |act| if (!act[0].eql(h)) try opening.showOpened(e, h);
        v.stage_pick = k;
        v.review_saved = null;
        v.view = .diff;
        v.generation +%= 1;
    } else if (e.active()) |act| {
        const n = @max(doc.requests.stages(&e.project, act[0]).len, 1);
        v.stage_pick = if (std.mem.eql(u8, word, "next"))
            (v.stage_pick + 1) % n
        else if (std.mem.eql(u8, word, "prev"))
            (v.stage_pick + n - 1) % n
        else if (std.fmt.parseInt(usize, word, 10)) |k| @min(k, n - 1) else |_| v.stage_pick;
    }
    e.flags.ui_stale = true;
    return true;
}

/// `edit.accept_staged` / `edit.reject_staged` without a `d<i>_<g>_<id>` argument: the stage
/// under review, or the 0-based stage `arg` names, of the active document.
pub fn decideOwn(
    e: *Editor,
    reqs: *apply.Reqs,
    accept: bool,
    arg: []const u8,
) Allocator.Error!bool {
    const h, _ = e.active() orelse return false;
    const stages = doc.requests.stages(&e.project, h);
    assert(stages.len <= doc.requests.STAGES_MAX);
    const pick = std.fmt.parseInt(usize, std.mem.trim(u8, arg, " \t\r\n"), 10) catch
        @min(e.visual.stage_pick, stages.len -| 1);
    if (pick >= stages.len) {
        try e.say("no staged edit on this document");
        return true;
    }
    const id = stages[pick].id;
    if (doc.requests.neighbour(&e.project, h, id, accept)) |s| {
        const why = if (accept) "accept the older one first" else "reject the newer one first";
        try e.sayf("changes of the agent stand on each other: {s}: {s}", .{ why, s.label });
        return true;
    }
    try apply.pushReq(e, reqs, h, if (accept) .{ .accept = id } else .{ .reject = id });
    return true;
}

test "a view suffix names one of three views" {
    try std.testing.expectEqual(View.before, View.parse("before").?);
    try std.testing.expect(View.parse("both") == null);
    try std.testing.expect(Key.same(null, null));
}
