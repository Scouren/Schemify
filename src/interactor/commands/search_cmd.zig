//! The search dialog: its fields `field` (default `*`), `value`, `replace` and `exact`, which it
//! keeps for the next time. Find selects the matches and fits them, Replace all replaces every
//! match in one undo step. A match is the field `shell.find` looks at: an instance's `name`, `cell`
//! or attribute value, a label's or port's net, a text's text. Allocation failure is the only
//! error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../../entity/doc/doc.zig");
const router = @import("../../router/dialog.zig");
const scene = @import("../../entity/scene/scene.zig");
const ed = @import("editor.zig");
const apply = @import("apply.zig");
const canvas_ops = @import("canvas_ops.zig");
const shell = @import("shell.zig");
const Editor = ed.Editor;
const Query = shell.Query;
const Op = doc.Op;

const Choice = router.form.Choice;

/// The last search, `gpa`-owned: what the dialog opens with.
pub const Last = struct {
    texts: [KEYS.len][]u8 = @splat(&.{}),

    /// Frees the texts.
    pub fn deinit(l: *Last, gpa: Allocator) void {
        for (l.texts) |t| gpa.free(t);
        l.* = undefined;
    }

    fn keep(l: *Last, gpa: Allocator, fields: []const router.Field) Allocator.Error!void {
        for (&l.texts, KEYS) |*t, k| {
            const new = try gpa.dupe(u8, get(fields, k));
            gpa.free(t.*);
            t.* = new;
        }
    }
};

const KEYS = [_][]const u8{ "field", "value", "replace", "exact" };

/// Opens the dialog, with what was last searched for.
pub fn open(e: *Editor, h: doc.open.DocHandle) Allocator.Error!void {
    const s = e.dialogs.strings();
    const labels = [KEYS.len][]const u8{ "Search in", "Find", "Replace with", "Whole text only" };
    const fields = try s.alloc(router.Field, KEYS.len);
    for (fields, KEYS, labels, &e.last_search.texts) |*f, k, l, t| {
        const v = try s.dupe(u8, t);
        f.* = .{ .key = k, .label = l, .value = v, .original = v };
    }
    fields[0].control = .choice;
    fields[0].choices = try places(e, s, h);
    const known = for (fields[0].choices) |c| {
        if (std.mem.eql(u8, c.value, fields[0].value)) break true;
    } else false;
    if (!known) fields[0].value = fields[0].choices[0].value;
    fields[3].control = .flag;
    if (fields[3].value.len == 0) fields[3].value = "false";
    e.showDialog(.{ .props = .{
        .of = .search,
        .title = "Find and replace",
        .fields = fields,
    } }, "dialog.props");
    e.dialogs.focus_next = "dialog.props.val.1";
}

/// Where a search may look: everywhere, in what every sheet has, and in the parameters set on the
/// instances of `h`.
fn places(e: *Editor, s: Allocator, h: doc.open.DocHandle) Allocator.Error![]const Choice {
    var out: std.ArrayList(Choice) = .empty;
    try out.appendSlice(s, &.{
        .{ .value = "*", .label = "everything" },
        .{ .value = "name", .label = "instance names" },
        .{ .value = "cell", .label = "cell names" },
        .{ .value = "net", .label = "net names" },
        .{ .value = "text", .label = "texts" },
    });
    const d = e.project.doc(h) orelse return out.items;
    const fixed = out.items.len;
    for (d.instances.items(.attrs)) |span| for (span.start..span.end()) |i| {
        const key = d.strings.get(d.pool.attr_key.items[i]);
        if (!doc.schematic.isOverride(key)) continue;
        const seen = for (out.items) |c| {
            if (std.mem.eql(u8, c.value, key)) break true;
        } else false;
        if (seen) continue;
        const own = try s.dupe(u8, key);
        try out.append(s, .{
            .value = own,
            .label = try std.fmt.allocPrint(s, "parameter {s}", .{own}),
        });
    };
    std.mem.sort(Choice, out.items[fixed..], {}, struct {
        fn less(_: void, x: Choice, y: Choice) bool {
            return std.mem.order(u8, x.value, y.value) == .lt;
        }
    }.less);
    return out.items;
}

/// The value of field `key` of the dialog's `fields` ("" when absent).
fn get(fields: []const router.Field, key: []const u8) []const u8 {
    for (fields) |f| if (std.mem.eql(u8, f.key, key)) return f.value;
    return "";
}

/// Find or Replace all on document `h`: says what it did. Returns whether anything visible changed.
pub fn ok(
    e: *Editor,
    reqs: *apply.Reqs,
    h: doc.open.DocHandle,
    fields: []const router.Field,
    what: enum { find, replace },
) Allocator.Error!bool {
    assert(fields.len > 0);
    try e.last_search.keep(e.gpa, fields);
    const field = get(fields, "field");
    const q: Query = .{
        .field = if (field.len == 0) "*" else field,
        .value = get(fields, "value"),
        .exact = std.mem.eql(u8, get(fields, "exact"), "true"),
    };
    if (q.value.len == 0) {
        try e.say("Nothing to look for: type it in Find");
        return true;
    }
    const d = e.project.doc(h) orelse return true;
    const a = e.frame.allocator();
    if (what == .find) {
        const keys = try shell.find(a, d, q);
        if (keys.len == 0) {
            try e.sayf("{s} is not found", .{q.value});
        } else try e.sayf("{d} object(s) found", .{keys.len});
        try e.setSelection(keys);
        if (canvas_ops.selectionBox(e)) |b| canvas_ops.fit(e, b);
        return true;
    }
    const ops = try replaceOps(a, d, q, get(fields, "replace"));
    if (ops.len == 0) try e.sayf("{s} is not found: nothing is replaced", .{q.value}) else {
        try e.sayf("{d} replacement(s)", .{ops.len});
    }
    try apply.commit(e, reqs, h, "replace", ops);
    return true;
}

/// The text of `s` with `q.value` replaced by `with` (all of it when exact).
fn replaced(a: Allocator, q: Query, s: []const u8, with: []const u8) Allocator.Error![]const u8 {
    if (q.exact) return with;
    return std.mem.replaceOwned(u8, a, s, q.value, with);
}

/// Ops replacing every match of `q` by `with`, one per matched field; a field whose text would not
/// change writes nothing.
fn replaceOps(
    a: Allocator,
    d: *const doc.Document,
    q: Query,
    with: []const u8,
) Allocator.Error![]Op {
    assert(q.value.len > 0);
    const keys = try shell.find(a, d, q);
    const recs = try scene.edit.selectedRecords(a, d, keys);
    var ops: std.ArrayList(Op) = .empty;
    for (recs) |r| switch (r.rec.kind) {
        .inst => try instOps(a, &ops, r, q, with),
        .label, .port, .text => {
            if (r.rec.fields.len <= 4 or !shell.match(q, r.rec.fields[4])) continue;
            const new = try replaced(a, q, r.rec.fields[4], with);
            if (std.mem.eql(u8, new, r.rec.fields[4])) continue;
            try ops.append(a, .{ .set_field = .{ .target = r.target, .index = 4, .value = new } });
        },
        else => {},
    };
    assert(ops.items.len <= keys.len * 8);
    return ops.items;
}

fn instOps(
    a: Allocator,
    ops: *std.ArrayList(Op),
    r: scene.edit.Sel,
    q: Query,
    with: []const u8,
) Allocator.Error!void {
    const rec = &r.rec;
    assert(rec.kind == .inst);
    assert(rec.fields.len > 1);
    if (shell.wants(q, "cell") and shell.match(q, rec.fields[1])) {
        const new = try replaced(a, q, rec.fields[1], with);
        if (!std.mem.eql(u8, new, rec.fields[1])) {
            try ops.append(a, .{ .set_field = .{ .target = r.target, .index = 1, .value = new } });
        }
    }
    for (rec.attrs) |at| {
        if (at.values.len == 0) continue;
        const name = std.mem.eql(u8, at.key, "name");
        const hit = if (name)
            shell.wants(q, "name")
        else
            (std.mem.eql(u8, q.field, at.key) and !std.mem.eql(u8, at.key, "at")) or
                (std.mem.eql(u8, q.field, "*") and doc.schematic.isOverride(at.key));
        if (!hit or !shell.match(q, at.values[0])) continue;
        const new = try replaced(a, q, at.values[0], with);
        if (std.mem.eql(u8, new, at.values[0])) continue;
        const values = try a.alloc([]const u8, 1);
        values[0] = new;
        const op: Op = .{ .set_attr = .{ .target = r.target, .key = at.key, .values = values } };
        try ops.append(a, op);
    }
}
