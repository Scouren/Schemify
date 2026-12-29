//! The properties form: `properties.edit`, `.edit_with_editor` and `.view` open it on the selected
//! object or the one under the pointer, a double click on an object opens it there. It is not
//! modal: what is typed stays in `Editor.form` until Apply or OK stores the changed fields as one
//! transaction ("edit properties"), or Cancel drops it.
//!
//! `follow` runs once a frame, after elab: it closes or moves the form once its edit is in the
//! document (a refused one leaves it as it is), reads its rows again when the document or a cell
//! changed (what is typed is kept), and goes with the selection unless something is typed.
//!
//! Rows are `props_rows.zig`'s. Texts live in the form's arena, ops in the frame's. Allocation
//! failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../../entity/doc/doc.zig");
const router = @import("../../router/dialog.zig");
const scene = @import("../../entity/scene/scene.zig");
const selection = @import("../../entity/selection/selection.zig");
const ed = @import("editor.zig");
const apply = @import("apply.zig");
const eval_text = @import("eval_text.zig");
const gesture = @import("gesture.zig");
const finish = @import("finish.zig");
const node_id = @import("node_id.zig");
const props_merge = @import("props_merge.zig");
const props_net = @import("props_net.zig");
const props_op = @import("props_op.zig");
const props_record = @import("props_record.zig");
const props_rows = @import("props_rows.zig");
const props_targets = @import("props_targets.zig");
const work_cmd = @import("work_cmd.zig");
const Editor = ed.Editor;
const Reqs = apply.Reqs;
const DocHandle = doc.open.DocHandle;
const ObjKey = selection.ObjKey;
const Form = router.form.Form;
const Row = router.form.Row;
const After = router.form.After;
const Scope = router.form.Scope;
const VAL = router.form.VAL;

/// Said of a selection the form does not take.
const TOO_MANY = "{d} objects: select " ++ std.fmt.comptimePrint("{d}", .{props_targets.MAX}) ++
    " or fewer to edit them together";

/// The objects the form is for: the selected ones, else the one under the pointer.
fn target(e: *Editor) Allocator.Error![]const ObjKey {
    if (e.selected().len > 0) return e.selected();
    const a = e.frame.allocator();
    const sc = try finish.Scene.of(a, &e.scene);
    const hit = gesture.hitAt(e, &sc, e.g.pointer) orelse return &.{};
    return a.dupe(ObjKey, &.{sc.keys[hit]});
}

/// Opens the form on the selection (or the object under the pointer), with the keyboard in its
/// first field. One that is open on other objects stores what is typed there first; if it cannot,
/// it stays.
pub fn open(e: *Editor, reqs: *Reqs, h: DocHandle) Allocator.Error!bool {
    const d = e.project.doc(h) orelse return false;
    const a = e.frame.allocator();
    const on = try props_targets.together(a, d, try target(e));
    if (on.keys.len == 0) {
        if (on.kind) |k| {
            try e.sayf("{t}: no editable properties yet", .{k});
        } else try e.say("select an object to edit its properties");
        return true;
    }
    if (on.keys.len > props_targets.MAX) {
        try e.sayf(TOO_MANY, .{on.keys.len});
        return true;
    }
    e.g.tool = .idle; // as a dialog does
    if (e.selected().len == 0) try e.setSelection(on.keys); // it shows what the form writes to
    assert(e.selected().len >= on.keys.len);
    const f = &e.form;
    if (f.state != .closed) {
        if (isShown(e) and std.mem.eql(ObjKey, f.targets, on.keys)) {
            focusFirst(e);
            return true;
        }
        if (f.typed()) return store(e, reqs, .{ .to = on.keys });
    }
    try go(e, on.keys);
    focusFirst(e);
    return true;
}

/// Whether the canvas shows what the form is on.
fn isShown(e: *const Editor) bool {
    const f = &e.form;
    assert(f.state != .closed);
    const h, const view = e.active() orelse return false;
    if (!work_cmd.onScreen(e, .canvas)) return false;
    return h.eql(f.doc) and (view == .symbol) == (f.view == .symbol);
}

/// Puts the form on objects `keys` of the view shown, with nothing typed.
fn go(e: *Editor, keys: []const ObjKey) Allocator.Error!void {
    const h, const view = e.active().?;
    assert(keys.len > 0);
    const f = &e.form;
    f.close();
    f.state = .shown;
    f.doc = h;
    f.view = if (view == .symbol) .symbol else .schematic;
    f.scope = if (keys.len > 1) .selected else .one;
    f.picked = keys;
    f.objs = keys;
    f.targets = keys;
    try turn(e);
}

/// Shows the form's new targets: their rows with nothing typed, at the side clear of them.
fn turn(e: *Editor) Allocator.Error!void {
    const f = &e.form;
    f.side = props_targets.sideFor(e, f.targets);
    f.rows = &.{};
    f.pinned = false;
    f.visit +%= 1;
    f.sel_epoch = e.sel.epoch;
    if (!try read(e)) f.close();
    e.flags.ui_stale = true;
    assert(f.state == .closed or f.rows.len > 0);
}

/// Goes to another scope of the same objects, the canvas's selection with it.
fn toScope(e: *Editor, scope: Scope) Allocator.Error!void {
    const f = &e.form;
    const a = e.frame.allocator();
    assert(f.at < f.objs.len);
    const now = f.objs[f.at];
    const d = e.project.doc(f.doc) orelse return;
    switch (scope) {
        .one => f.targets = try a.dupe(ObjKey, &.{now}),
        .selected => f.objs = f.picked,
        .alike => f.objs = try props_targets.alike(a, d, now),
    }
    if (scope != .one) {
        if (f.objs.len > props_targets.MAX) {
            try e.sayf(TOO_MANY, .{f.objs.len});
            f.objs = f.targets;
            f.at = 0;
            return;
        }
        f.targets = f.objs;
        f.at = @intCast(std.mem.indexOfScalar(ObjKey, f.objs, now) orelse 0);
    }
    f.scope = scope;
    try e.setSelection(f.targets);
    try turn(e);
}

/// Goes to one object at a time: from the one it is at, or from all of them to the first or last.
/// Returns whether there was one to go to.
fn toStep(e: *Editor, by: i8) Allocator.Error!bool {
    const f = &e.form;
    assert(f.objs.len > 0);
    const last: u32 = @intCast(f.objs.len - 1);
    const at = if (f.scope != .one)
        (if (by > 0) 0 else last)
    else if (by > 0) @min(f.at + 1, last) else f.at -| 1;
    if (f.scope == .one and at == f.at) return false;
    const a = e.frame.allocator();
    const hand = if (f.hand < f.rows.len) f.rows[f.hand].to else router.form.Slot{ .field = 0 };
    const slot: router.form.Slot = switch (hand) {
        .attr => |k| .{ .attr = try a.dupe(u8, k) },
        .field => hand,
    };
    f.at = at;
    f.scope = .one;
    f.targets = try a.dupe(ObjKey, &.{f.objs[at]});
    try e.setSelection(f.targets);
    try turn(e);
    focusFirst(e);
    for (f.rows, 0..) |*r, i| if (r.to.eql(slot) and r.control == .text) focus(e, i);
    return true;
}

/// Reads the rows of the form's targets again, keeping what is typed in those that are still
/// there. Targets that are gone are dropped; false when all are.
fn read(e: *Editor) Allocator.Error!bool {
    const f = &e.form;
    const d = e.project.doc(f.doc) orelse return false;
    const a = e.frame.allocator();
    const keys = try still(a, d, f.targets);
    if (keys.len == 0) return false;
    const recs = try a.alloc(doc.RecordBuf, keys.len);
    for (recs, keys) |*r, k| r.* = try props_targets.recordAt(a, d, scene.edit.locOf(d, k).?);
    if (!props_rows.editable(recs[0].kind)) return false;
    const kept = try typedRows(a, f, d);
    const picked, const objs = .{ try still(a, d, f.picked), try still(a, d, f.objs) };
    const at = if (f.at < f.objs.len) f.objs[f.at] else keys[0];
    _ = f.arena.reset(.retain_capacity);
    const s = f.arena.allocator();
    const got = if (recs.len == 1)
        try props_rows.read(e, s, f.doc, &recs[0])
    else
        try props_merge.read(e, s, f.doc, recs);
    try props_rows.checkAll(e, s, f.doc, &recs[0], got.rows);
    for (kept) |k| for (got.rows) |*r| {
        if (!k.to.eql(r.to) or r.control == .fixed) continue;
        r.value = try s.dupe(u8, k.value);
        r.touched = k.touched;
        try props_rows.check(e, s, f.doc, &recs[0], r);
    };
    // A default may be worth something else on each.
    if (recs.len > 1) for (got.rows) |*r| if (r.value.len == 0) {
        r.worth = "";
    };
    f.targets = try s.dupe(ObjKey, keys);
    f.picked = try s.dupe(ObjKey, picked);
    f.objs = try s.dupe(ObjKey, objs);
    f.at = @intCast(std.mem.indexOfScalar(ObjKey, f.objs, at) orelse 0);
    f.rows = got.rows;
    f.nets = if (keys.len == 1) try props_net.lines(e, s, keys[0], &recs[0]) else &.{};
    const op: props_op.Read = if (keys.len == 1 and recs[0].kind == .inst)
        try props_op.read(e, s, props_rows.nameOf(&recs[0]))
    else
        .{};
    f.op_head = op.head;
    f.op_note = op.note;
    f.op = op.lines;
    f.op_key = props_op.keyOf(e);
    f.sub = got.sub;
    f.about = got.about;
    f.heading = got.heading;
    f.enters = got.enters;
    f.locked = lockedWhy(e, f.doc);
    f.table_len = d.tableLen(keys[0].table());
    f.epoch = e.session.docs.epochOf(f.doc);
    // Before elab ran on the document as it is now, values are missing: `follow` reads again.
    f.generation = if (e.elab.current(e) != null) e.generation else e.generation -% 1;
    f.serial +%= 1;
    try title(e, d, got.title);
    assert(f.rows.len > 0);
    return true;
}

/// Those of `keys` that are still there.
fn still(a: Allocator, d: *const doc.Document, keys: []const ObjKey) Allocator.Error![]ObjKey {
    var out: std.ArrayList(ObjKey) = try .initCapacity(a, keys.len);
    for (keys) |k| if (scene.edit.locOf(d, k) != null) out.appendAssumeCapacity(k);
    assert(out.items.len <= keys.len);
    return out.items;
}

/// The rows something is typed in, in the frame's arena.
fn typedRows(a: Allocator, f: *const Form, d: *const doc.Document) Allocator.Error![]const Row {
    var out: std.ArrayList(Row) = .empty;
    if (f.rows.len == 0) return out.items;
    // A symbol's pin or shape is a row number: with a row more or less it may be another one.
    const table = f.targets[0].table();
    const by_row = table == .pins or table == .graphics;
    if (by_row and f.table_len != d.tableLen(table)) return out.items;
    for (f.rows) |*r| if (r.changed()) {
        var k = r.*;
        k.value = try a.dupe(u8, r.value);
        if (r.to == .attr) k.to = .{ .attr = try a.dupe(u8, r.to.attr) };
        try out.append(a, k);
    };
    return out.items;
}

/// The head's title and the Apply to line's words.
fn title(e: *Editor, d: *const doc.Document, name: []const u8) Allocator.Error!void {
    const f = &e.form;
    const a = e.frame.allocator();
    const s = f.arena.allocator();
    const on = try props_targets.together(a, d, e.selected());
    const ours = on.keys.len == f.targets.len and f.targets.len > 1;
    const left = if (ours) on.others else 0;
    f.title = if (left > 0)
        try std.fmt.allocPrint(s, "{s} ({d} other{s} selected)", .{
            name, left, if (left == 1) "" else "s",
        })
    else
        name;
    f.scopes = @splat("");
    assert(f.at < f.objs.len);
    const now = f.objs[f.at];
    const alike = try props_targets.alike(a, d, now);
    if (f.picked.len < 2 and alike.len < 2) return;
    const rec = try d.record(a, scene.edit.locOf(d, now).?);
    const it = props_rows.nameOf(&rec);
    f.scopes[0] = try std.fmt.allocPrint(s, "Only {s}", .{if (it.len > 0) it else "this one"});
    if (f.picked.len > 1) {
        f.scopes[1] = try std.fmt.allocPrint(s, "All {d} selected", .{f.picked.len});
    }
    if (alike.len > 1) f.scopes[2] = if (rec.kind == .inst)
        try std.fmt.allocPrint(s, "All {d} {s} in this cell", .{ alike.len, rec.fields[1] })
    else
        try std.fmt.allocPrint(s, "All {d} named {s}", .{ alike.len, it });
}

/// Why document `h` takes no edit ("": it takes them).
fn lockedWhy(e: *const Editor, h: DocHandle) []const u8 {
    return switch (e.project.whyRefused(h) orelse return "") {
        .version => "Read-only: a newer Schemify wrote this file",
        .conflict => "Read-only: the file changed on disk, settle that first",
        .recovery => "Read-only: unsaved edits wait to be recovered",
    };
}

/// Gives the keyboard to the first parameter that is typed in, else to the first such field.
fn focusFirst(e: *Editor) void {
    const f = &e.form;
    assert(f.state == .closed or f.rows.len > 0);
    if (f.state != .shown or f.locked.len > 0) return;
    var any: ?usize = null;
    const at = for (f.rows, 0..) |r, i| {
        if (r.control != .text) continue;
        if (r.group == .params) break i;
        if (any == null) any = i;
    } else any orelse return;
    focus(e, at);
}

/// Gives the keyboard to row `i`.
fn focus(e: *Editor, i: usize) void {
    e.form.hand = @intCast(i);
    e.dialogs.focus_next = e.form.control(i);
}

/// Typing in a field of the form (`field.typed`). Returns whether `node` is one.
pub fn typed(e: *Editor, node: []const u8, text: []const u8) Allocator.Error!bool {
    const f = &e.form;
    if (f.state != .shown or f.locked.len > 0) return false;
    const i = node_id.suffixIndex(node, VAL) orelse return false;
    if (i >= f.rows.len or f.rows[i].control != .text) return false;
    const trimmed = std.mem.trim(u8, text, " \t\r\n");
    f.hand = @intCast(i);
    f.rows[i].touched = trimmed.len > 0; // what differs and is empty again is left alone
    try set(e, &f.rows[i], try f.arena.allocator().dupe(u8, trimmed));
    return true;
}

/// Row `r` reads `value` now (which lives as long as the rows).
fn set(e: *Editor, r: *Row, value: []const u8) Allocator.Error!void {
    const f = &e.form;
    assert(r.control != .fixed);
    const d = e.project.doc(f.doc) orelse return;
    const loc = scene.edit.locOf(d, f.targets[0]) orelse return;
    const rec = try props_targets.recordAt(e.frame.allocator(), d, loc);
    r.value = value;
    try props_rows.check(e, f.arena.allocator(), f.doc, &rec, r);
    e.flags.ui_stale = true;
}

/// `props.pick`: a word of a choice (`props.form.val.<i>.<k>`), a check box (`props.form.val.<i>`)
/// or Defaults, which clears every parameter. Nothing is stored.
pub fn pick(e: *Editor, node: []const u8) Allocator.Error!bool {
    const f = &e.form;
    if (f.state != .shown or f.locked.len > 0) return false;
    if (std.mem.eql(u8, node, "props.form.defaults")) {
        for (f.rows) |*r| {
            if (r.group != .params or r.control == .fixed) continue;
            r.touched = true;
            try set(e, r, "");
        }
        f.serial +%= 1; // the field with the keyboard shows it too
        return true;
    }
    if (!std.mem.startsWith(u8, node, VAL)) return false;
    var it = std.mem.splitScalar(u8, node[VAL.len..], '.');
    const i = std.fmt.parseInt(usize, it.next().?, 10) catch return false;
    if (i >= f.rows.len) return false;
    assert(f.rows[i].control != .flag or f.rows[i].choices.len == 0);
    const r = &f.rows[i];
    if (r.control == .flag) {
        const on = !r.on();
        const is_default = on == std.mem.eql(u8, r.default, "true");
        try set(e, r, if (is_default) "" else if (on) "true" else "false");
        return true;
    }
    const k = std.fmt.parseInt(usize, it.next() orelse return false, 10) catch return false;
    if (r.control != .choice or k >= r.choices.len) return false;
    r.touched = true;
    try set(e, r, r.choices[k].value);
    return true;
}

/// `props.apply`: stores what is typed. OK, Enter in a field and the argument `close` also close
/// the form, once the edit is in the document.
pub fn commit(e: *Editor, reqs: *Reqs, node: []const u8, arg: []const u8) Allocator.Error!bool {
    if (e.form.state != .shown) return false;
    const ok = std.mem.eql(u8, node, "props.form.ok") or std.mem.startsWith(u8, node, VAL) or
        (node.len == 0 and std.mem.eql(u8, arg, "close"));
    return store(e, reqs, if (ok) .close else .stay);
}

/// `props.scope.<one|selected|alike>`: what Apply writes to. Only the person stores what is typed
/// on the way.
pub fn scopeTo(e: *Editor, reqs: *Reqs, arg: []const u8) Allocator.Error!bool {
    const f = &e.form;
    if (f.state != .shown) return false;
    const to = std.meta.stringToEnum(Scope, arg) orelse return false;
    if (to == f.scope or f.scopes[@backingInt(to)].len == 0) return false;
    const person = if (e.who) |w| w == .user else false;
    if (!person and f.typed()) {
        try e.say("props.scope: the properties form has changes that only you can store");
        return true;
    }
    return store(e, reqs, .{ .scope = to });
}

/// `props.step.<next|prev>`: the next or the previous object, after what is typed is stored.
pub fn step(e: *Editor, reqs: *Reqs, arg: []const u8) Allocator.Error!bool {
    const f = &e.form;
    if (f.state != .shown or f.objs.len < 2) return false;
    const by: i8 = if (std.mem.eql(u8, arg, "next"))
        1
    else if (std.mem.eql(u8, arg, "prev")) -1 else return false;
    return store(e, reqs, .{ .step = by });
}

/// Queues the changed fields as one transaction, and what to do once it landed. A field that
/// cannot be stored keeps all of them and gets the keyboard.
fn store(e: *Editor, reqs: *Reqs, after: After) Allocator.Error!bool {
    const f = &e.form;
    assert(f.state != .closed);
    if (f.firstBad()) |i| {
        if (isShown(e)) focus(e, i) else {
            try e.sayf("{s}: {s}: {s}", .{ f.title, f.rows[i].label, f.rows[i].problem });
        }
        return true;
    }
    const before = reqs.items.len;
    try apply.commit(e, reqs, f.doc, "edit properties", try changes(e));
    if (reqs.items.len > before) {
        f.after = after;
        return true;
    }
    _ = try then(e, after); // nothing to wait for
    return true;
}

/// What comes after the form's edit, or with none to wait for. Returns whether the form closed or
/// went to other rows.
fn then(e: *Editor, after: After) Allocator.Error!bool {
    switch (after) {
        .none, .stay => return false,
        .close => _ = close(e),
        .to => |keys| {
            try go(e, keys);
            focusFirst(e);
        },
        .scope => |s| try toScope(e, s),
        .step => |by| return toStep(e, by),
    }
    return true;
}

/// One op per changed row and target that does not store that yet: the fields first, so parameters
/// are checked against the cell they are for.
fn changes(e: *Editor) Allocator.Error![]doc.Op {
    const f = &e.form;
    const a = e.frame.allocator();
    const d = e.project.doc(f.doc) orelse return &.{};
    for (f.rows) |*r| if (r.syntax == .expr) {
        // A refused edit leaves the rows as they are: their texts stay in their own arena.
        const s = f.arena.allocator();
        if (try eval_text.withoutUnit(s, r.value, r.unit)) |bare| r.value = bare;
    };
    var ops: std.ArrayList(doc.Op) = .empty;
    for (f.targets) |key| {
        const loc = scene.edit.locOf(d, key) orelse continue;
        const rec = try props_targets.recordAt(a, d, loc);
        const t = try scene.edit.target(a, &rec, loc);
        // A pin is found by its name, which is its first field: that one is written last.
        for (0..f.rows.len) |k| {
            const r = &f.rows[f.rows.len - 1 - k];
            if (r.to == .field and differs(&rec, r)) try ops.append(a, try change(a, t, r));
        }
        for (f.rows) |*r| {
            if (r.to != .attr or !differs(&rec, r)) continue;
            const dir = std.mem.eql(u8, r.to.attr, props_record.DIR);
            const pin = if (dir) props_targets.pinOf(d, &rec) else null;
            try ops.append(a, if (pin) |name| .{ .set_field = .{
                .target = .{ .kind = .pin, .key = try a.dupe(u8, name) },
                .index = 1,
                .value = try a.dupe(u8, r.want()),
            } } else try change(a, t, r));
        }
    }
    assert(ops.items.len <= f.rows.len * f.targets.len);
    return ops.items;
}

/// Whether storing row `r` changes `rec`.
fn differs(rec: *const doc.RecordBuf, r: *const Row) bool {
    return r.changed() and !std.mem.eql(u8, props_rows.storedText(rec, r.to), r.want());
}

/// The op that stores row `r` in record `t`.
fn change(a: Allocator, t: doc.Target, r: *const Row) Allocator.Error!doc.Op {
    assert(r.changed());
    const value = try a.dupe(u8, r.want());
    switch (r.to) {
        .field => |i| return .{ .set_field = .{ .target = t, .index = i, .value = value } },
        .attr => |k| {
            const key = try a.dupe(u8, k);
            if (value.len == 0) return .{ .remove_attr = .{ .target = t, .key = key } };
            const values = try a.alloc([]const u8, 1);
            values[0] = value;
            return .{ .set_attr = .{ .target = t, .key = key, .values = values } };
        },
    }
}

/// Closes the form; what is typed goes.
pub fn close(e: *Editor) bool {
    if (e.form.state == .closed) return false;
    e.form.close();
    e.flags.ui_stale = true;
    return true;
}

/// Once a frame, after elab (module doc).
pub fn follow(e: *Editor) Allocator.Error!void {
    const f = &e.form;
    if (f.state == .closed) return;
    assert(f.targets.len > 0);
    if (e.project.doc(f.doc) == null) {
        _ = close(e);
        return;
    }
    if (try landed(e)) return;
    const was = f.state;
    f.state = if (isShown(e)) .shown else .hidden;
    if (f.state != was) e.flags.ui_stale = true;
    if (f.state != .shown) return;
    const moved = f.epoch != e.session.docs.epochOf(f.doc) or f.generation != e.generation or
        !std.meta.eql(f.op_key, props_op.keyOf(e));
    if (moved or !std.mem.eql(u8, f.locked, lockedWhy(e, f.doc))) {
        e.flags.ui_stale = true;
        if (!try read(e)) {
            try e.sayf("{s} is gone: properties closed", .{f.title});
            _ = close(e);
            return;
        }
    }
    try selected(e);
}

/// What waited for the form's edit, once the frame applied it or not. Returns whether the form
/// closed or moved.
fn landed(e: *Editor) Allocator.Error!bool {
    const f = &e.form;
    const after = f.after;
    f.after = .none;
    if (after == .none) return false;
    if (f.epoch == e.session.docs.epochOf(f.doc)) return false; // refused: all stays
    assert(f.state != .closed);
    if (after == .stay) f.rows = &.{}; // what was typed is stored: read as it is now
    return then(e, after);
}

/// The form goes with the selection: to the objects of it that can be edited together, closed when
/// there is none. With something typed it stays, and says so.
fn selected(e: *Editor) Allocator.Error!void {
    const f = &e.form;
    assert(f.state == .shown);
    if (f.sel_epoch == e.sel.epoch and (!f.pinned or f.typed())) return;
    f.sel_epoch = e.sel.epoch;
    const d = e.project.doc(f.doc) orelse return;
    const on = try props_targets.together(e.frame.allocator(), d, e.selected());
    const here = std.mem.eql(ObjKey, on.keys, f.targets);
    const pinned = !here and f.typed();
    if (pinned != f.pinned) {
        f.pinned = pinned;
        e.flags.ui_stale = true;
    }
    if (here or pinned) return;
    if (on.keys.len > 0 and on.keys.len <= props_targets.MAX) return go(e, on.keys);
    if (on.keys.len > 0) try e.sayf(TOO_MANY, .{on.keys.len});
    _ = close(e);
}
