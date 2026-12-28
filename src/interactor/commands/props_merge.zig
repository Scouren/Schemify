//! The properties form's rows for several objects of one kind: the rows every one of them has, in
//! the first one's order. Where they store the same, the row is as for one object; where they
//! differ it is empty and says what they have (`mixed: 4u, 8u`), and a check box becomes a
//! dropdown. An instance's own name is no row: names differ.
//!
//! The objects of one cell are read against that cell's rows once, so a thousand devices cost a
//! thousand records, not a thousand schemas. Texts in the form's arena.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../../entity/doc/doc.zig");
const router = @import("../../router/dialog.zig");
const ed = @import("editor.zig");
const props_rows = @import("props_rows.zig");
const Editor = ed.Editor;
const RecordBuf = doc.RecordBuf;
const DocHandle = doc.open.DocHandle;
const Row = router.form.Row;
const Choice = router.form.Choice;
const eql = std.mem.eql;

/// Different texts a row names.
const NAMED = 3;

/// What the objects read so far have in one row.
const Seen = struct {
    /// The first object's control does for all of them, one stores what only a text says, or one
    /// has no such row.
    fit: enum(u8) { control, text, none } = .control,
    one_default: bool = true,
    texts: [NAMED + 1][]const u8 = undefined,
    n: u8 = 0,

    fn add(x: *Seen, text: []const u8) void {
        assert(x.n <= x.texts.len);
        for (x.texts[0..x.n]) |y| if (eql(u8, text, y)) return;
        if (x.n == x.texts.len) return; // `...` says there are more
        x.texts[x.n] = text;
        x.n += 1;
    }
};

/// The rows of `recs`, at least two records of one kind of document `h`, in `s`.
pub fn read(
    e: *const Editor,
    s: Allocator,
    h: DocHandle,
    recs: []const RecordBuf,
) Allocator.Error!props_rows.Read {
    assert(recs.len > 1);
    var out = try props_rows.read(e, s, h, &recs[0]);
    const seen = try s.alloc(Seen, out.rows.len);
    for (seen, out.rows) |*x, *r| {
        x.* = .{ .fit = if (isName(recs[0].kind, r)) .none else .control };
        x.add(try said(s, r, r.original));
    }
    for (recs[1..]) |*rec| {
        assert(rec.kind == recs[0].kind);
        const same = rec.kind != .inst or eql(u8, rec.fields[1], recs[0].fields[1]);
        const theirs = if (same) null else (try props_rows.read(e, s, h, rec)).rows;
        for (seen, out.rows) |*x, *r| {
            if (x.fit == .none) continue;
            if (theirs) |t| try other(s, x, r, t) else try alike(e, s, x, r, rec);
        }
    }
    var rows: std.ArrayList(Row) = try .initCapacity(s, out.rows.len);
    for (seen, out.rows) |*x, r| {
        if (x.fit != .none) rows.appendAssumeCapacity(try merged(s, x, r));
    }
    out.rows = rows.items;
    out.enters = false;
    out.title = try std.fmt.allocPrint(s, "{d} {s}", .{ recs.len, plural(recs[0].kind) });
    out.sub = try names(s, recs);
    return out;
}

/// Whether `r` is what tells one object of `kind` from another.
fn isName(kind: @FieldType(RecordBuf, "kind"), r: *const Row) bool {
    if (kind == .pin) return r.to == .field and r.to.field == 0;
    return r.syntax == .name;
}

/// What an object that stores `original` in row `r` is said to have.
fn said(s: Allocator, r: *const Row, original: []const u8) Allocator.Error![]const u8 {
    if (r.control == .fixed) return r.value;
    if (original.len > 0) return original;
    if (r.hint.len == 0 and r.default.len == 0) return "none";
    const d = if (r.hint.len > 0) r.hint else r.default;
    return std.fmt.allocPrint(s, "default {s}", .{d});
}

/// Adds `rec`, an object of the first one's cell, to what row `r` has.
fn alike(e: *const Editor, s: Allocator, x: *Seen, r: *const Row, rec: *const RecordBuf) !void {
    if (r.control == .fixed) return x.add(try props_rows.fixedText(e, s, rec, r.to.attr));
    const v = props_rows.storedText(rec, r.to);
    if (r.group == .unknown and v.len == 0) x.fit = .none;
    const listed = for (r.choices) |c| {
        if (eql(u8, c.value, v)) break true;
    } else v.len == 0;
    if (r.control == .choice and !listed) x.fit = .text;
    if (r.control == .flag and v.len > 0 and !props_rows.isFlag(v)) x.fit = .text;
    x.add(try said(s, r, v));
}

/// Adds an object of another cell, whose rows are `theirs`, to what row `r` has.
fn other(s: Allocator, x: *Seen, r: *const Row, theirs: []const Row) !void {
    const it = for (theirs) |*t| {
        if (t.to.eql(r.to) and t.group == r.group and eql(u8, t.kind, r.kind)) break t;
    } else {
        x.fit = .none;
        return;
    };
    if ((it.control == .fixed) != (r.control == .fixed)) {
        x.fit = .none;
        return;
    }
    if (it.control != r.control or !sameWords(it.choices, r.choices)) x.fit = .text;
    if (!eql(u8, it.default, r.default)) x.one_default = false;
    x.add(try said(s, it, it.original));
}

fn sameWords(a: []const Choice, b: []const Choice) bool {
    if (a.len != b.len) return false;
    for (a, b) |x, y| if (!eql(u8, x.value, y.value) or !eql(u8, x.label, y.label)) return false;
    return true;
}

/// Row `r` as all the objects have it.
fn merged(s: Allocator, x: *const Seen, first: Row) Allocator.Error!Row {
    assert(x.n > 0);
    var r = first;
    if (x.fit == .text) {
        r.control = .text;
        r.syntax = props_rows.syntaxOf(r.kind);
        r.choices = &.{};
    }
    if (!x.one_default) {
        r.default = ""; // the default of one is an override of another
        r.hint = "";
    }
    if (x.n == 1) return r;
    const shown = x.texts[0..@min(x.n, NAMED)];
    const more = if (x.n > NAMED) ", ..." else "";
    const text = try std.mem.concat(s, u8, &.{
        "mixed: ", try std.mem.join(s, ", ", shown), more,
    });
    if (r.control == .fixed) {
        r.value = text;
        return r;
    }
    r.mixed = text;
    r.original = "";
    if (r.control == .flag) {
        const on = eql(u8, r.default, "true");
        r.control = .choice;
        r.choices = try s.dupe(Choice, &.{
            .{ .value = "", .label = if (on) "on (default)" else "off (default)" },
            if (on) .{ .value = "false", .label = "off" } else .{ .value = "true", .label = "on" },
        });
    }
    return r;
}

fn plural(kind: @FieldType(RecordBuf, "kind")) []const u8 {
    return switch (kind) {
        .inst => "instances",
        .poly => "polygons",
        .rect => "rectangles",
        .text, .stext => "texts",
        inline else => |k| @tagName(k) ++ "s",
    };
}

/// What the objects are called, as far as the form's head shows it.
fn names(s: Allocator, recs: []const RecordBuf) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (recs) |*rec| {
        const n = props_rows.nameOf(rec);
        if (n.len == 0) continue;
        if (out.items.len > 0) try out.appendSlice(s, ", ");
        try out.appendSlice(s, n);
        if (out.items.len > 120) break; // the label cuts it long before
    }
    return out.items;
}
