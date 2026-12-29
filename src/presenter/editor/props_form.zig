//! The properties form as ui records (`router.form.Form`, the interactor's): a panel under
//! `canvas` standing at a side of it (`view/gui/canvas.zig`), with a head, a scrolling body of
//! rows in four columns (name, control, unit, what an expression is worth) and a foot. Nothing is
//! static: a closed form costs nothing.
//!
//! What typing changes (values, worths, marks, whether Apply is on) is `set` records, which the
//! app patches in place; only a problem line, a notice or another object changes the tree.
//! Pure: the form in, records out.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const router = @import("../../router/dialog.zig");
const rec = @import("records.zig");
const icon = @import("../ui/icon.zig");
const Form = router.form.Form;
const Row = router.form.Row;
const fmt = rec.fmt;

/// A presenter's error: the writer's or the scratch arena's.
pub const Error = Writer.Error || Allocator.Error;

const F = "props.form";
const VAL = router.form.VAL;
const BODY = F ++ ".body";
const FOOT = F ++ ".foot";
const X = "M4 4 L12 12 M12 4 L4 12";
const OPEN = "M 5 6.5 L 8 9.5 L 11 6.5";
const LEFT = "M 10 3.5 L 5.5 8 L 10 12.5";
const RIGHT = "M 6 3.5 L 10.5 8 L 6 12.5";
/// Characters of a problem on one line: what fits from the controls' left edge to the form's.
const LINE = 44;

/// Appends the form to `w` while it is shown.
pub fn contribute(w: *Writer, a: Allocator, f: *const Form) Error!void {
    if (f.state != .shown) return;
    assert(f.title.len > 0);
    assert(f.rows.len > 0);
    try rec.node(w, F, "panel", "canvas");
    try rec.attr(w, "value", @tagName(f.side));
    try rec.attr(w, "style", "props-form");
    try head(w, f);
    try scope(w, f);
    try rec.node(w, BODY, "scroll", F);
    try rec.attr(w, "style", "props-body");
    var group: ?router.form.Group = null;
    for (f.rows, 0..) |*r, i| {
        if (group != r.group) {
            group = r.group;
            try rec.label(w, try fmt(a, F ++ ".s.{t}", .{r.group}), BODY, switch (r.group) {
                .object => f.heading,
                .params => "PARAMETERS",
                .unknown => "NOT IN THE CELL",
            }, "props-section");
        }
        try row(w, a, r, i, f.locked.len > 0);
    }
    if (f.nets.len > 0) try nets(w, a, f);
    if (f.op.len > 0) try operating(w, a, f);
    try foot(w, a, f);
}

/// The title, the cell, its schematic and the close button; then why nothing can be edited.
fn head(w: *Writer, f: *const Form) Error!void {
    try rec.panel(w, F ++ ".head", F, "props-head");
    try rec.label(w, F ++ ".title", F ++ ".head", f.title, "props-title");
    try rec.label(w, F ++ ".sub", F ++ ".head", f.sub, "props-sub");
    if (f.about.len > 0) try rec.attr(w, "tooltip", f.about);
    if (f.enters) {
        try button(w, "enter", F ++ ".head", "Open schematic", "edit.push_schematic", "props-link");
        try rec.attr(w, "tooltip", "Descend into its schematic");
    }
    try button(w, "x", F ++ ".head", "Close", "props.close", "settings-x");
    try rec.attr(w, "tooltip", "Close (Escape)");
    try rec.attr(w, "icon", X);
    if (f.locked.len > 0) try notice(w, f.locked);
}

/// The Apply to line, when there is more than one choice.
fn scope(w: *Writer, f: *const Form) Error!void {
    if (f.scopes[0].len == 0) return;
    const S = F ++ ".scope";
    try rec.panel(w, S, F, "props-scope");
    try rec.label(w, S ++ ".key", S, "Apply to", "props-key");
    try rec.node(w, S ++ ".val", "dropdown", S);
    try rec.attr(w, "style", "props-select");
    try rec.attr(w, "label", f.scopes[@backingInt(f.scope)]);
    for (f.scopes, std.enums.values(router.form.Scope)) |label, s| {
        if (label.len == 0) continue;
        try w.print("node " ++ S ++ ".{t} item\n  parent " ++ S ++ ".val\n", .{s});
        try rec.attr(w, "label", label);
        try w.print("  command props.scope.{t}\n  checked {d}\n", .{
            s, @intFromBool(s == f.scope),
        });
    }
}

/// A line across the form.
fn notice(w: *Writer, text: []const u8) Error!void {
    assert(text.len > 0);
    try rec.panel(w, F ++ ".notice", F, "props-notice");
    try rec.label(w, F ++ ".notice.text", F ++ ".notice", text, "props-notice-text");
}

fn button(
    w: *Writer,
    comptime id: []const u8,
    parent: []const u8,
    label: []const u8,
    command: []const u8,
    style: []const u8,
) Error!void {
    try rec.node(w, F ++ "." ++ id, "button", parent);
    try rec.attr(w, "label", label);
    try rec.attr(w, "command", command);
    try rec.attr(w, "style", style);
}

/// Row `i`: its label, control, unit and worth, then the lines of its problem.
fn row(w: *Writer, a: Allocator, r: *const Row, i: usize, locked: bool) Error!void {
    assert(r.label.len > 0);
    const id = try fmt(a, F ++ ".row.{d}", .{i});
    try rec.panel(w, id, BODY, "props-row");
    const stands = r.mixed.len > 0 and !r.touched;
    const over = r.group != .object and (stands or r.want().len > 0) and r.control != .fixed;
    const key = try fmt(a, F ++ ".key.{d}", .{i});
    try rec.label(w, key, id, r.label, if (over) "props-key-on" else "props-key");
    if (r.tip.len > 0) try rec.attr(w, "tooltip", try fmt(a, "{s}: {s}", .{ r.label, r.tip }));
    const val = try fmt(a, VAL ++ "{d}", .{i});
    if (locked or r.control == .fixed) {
        try rec.label(w, val, id, reads(r), "props-fixed");
    } else switch (r.control) {
        .text => {
            try rec.node(w, val, "text_input", id);
            try rec.attr(w, "label", if (r.mixed.len > 0 and !cleared(r)) r.mixed else r.hint);
            try w.writeAll("  command props.apply\n  input field.typed\n");
            try rec.attr(w, "style", "props-input");
            try set(w, val, "value", r.value);
        },
        .choice => try choice(w, a, r, val, id),
        .flag => try flag(w, a, r, i, id),
        .fixed => unreachable, // written above
    }
    if (r.group == .object) return problem(w, a, r, i); // its control takes the whole line
    try rec.label(w, try fmt(a, F ++ ".unit.{d}", .{i}), id, r.unit, "props-unit");
    const worth = try fmt(a, F ++ ".worth.{d}", .{i});
    try rec.label(w, worth, id, "", "props-worth");
    try set(w, worth, "label", r.worth);
    try problem(w, a, r, i);
}

/// A choice as a dropdown of its words, the one that holds marked.
fn choice(w: *Writer, a: Allocator, r: *const Row, val: []const u8, parent: []const u8) Error!void {
    assert(r.choices.len > 0);
    try rec.node(w, val, "dropdown", parent);
    try rec.attr(w, "style", "props-select");
    try set(w, val, "label", reads(r));
    const want = r.want();
    for (r.choices, 0..) |c, k| {
        const id = try fmt(a, "{s}.{d}", .{ val, k });
        try rec.node(w, id, "item", val);
        try rec.attr(w, "label", c.label);
        try rec.attr(w, "command", "props.pick");
        const on = (r.mixed.len == 0 or r.touched) and std.mem.eql(u8, c.value, want);
        try w.print("set {s} checked {d}\n", .{ id, @intFromBool(on) });
    }
}

/// A flag as a check box and its word.
fn flag(w: *Writer, a: Allocator, r: *const Row, i: usize, parent: []const u8) Error!void {
    assert(r.control == .flag);
    const box = try fmt(a, F ++ ".box.{d}", .{i});
    const val = try fmt(a, VAL ++ "{d}", .{i});
    const word = try fmt(a, F ++ ".flag.{d}", .{i});
    try rec.panel(w, box, parent, "props-flag");
    try rec.node(w, val, "checkbox", box);
    try rec.attr(w, "label", r.label); // its accessible name: the icon stands for it
    try rec.attr(w, "icon", icon.CHECK);
    try rec.attr(w, "command", "props.pick");
    try rec.attr(w, "style", "props-check");
    try w.print("set {s} checked {d}\n", .{ val, @intFromBool(r.on()) });
    try rec.label(w, word, box, "", "props-dim");
    try set(w, word, "label", reads(r));
}

/// Whether a row whose objects differ will have nothing stored on any.
fn cleared(r: *const Row) bool {
    return r.touched and r.want().len == 0;
}

/// What a row that cannot be typed in reads: its value, or its default and that it is one.
fn reads(r: *const Row) []const u8 {
    if (r.mixed.len > 0 and !r.touched) return if (r.control == .choice) "mixed" else r.mixed;
    if (r.control == .flag) {
        if (r.want().len > 0) return if (r.on()) "on" else "off";
        return if (r.on()) "on (default)" else "off (default)";
    }
    const want = r.want();
    for (r.choices) |c| if (std.mem.eql(u8, c.value, want)) return c.label;
    return if (want.len > 0 or r.control == .fixed) r.value else r.hint;
}

/// Row `i`'s problem under its control, in as many lines as its words need.
fn problem(w: *Writer, a: Allocator, r: *const Row, i: usize) Error!void {
    if (r.problem.len == 0) return;
    const id = try fmt(a, F ++ ".bad.{d}", .{i});
    const lines = try fmt(a, "{s}.lines", .{id});
    try rec.panel(w, id, BODY, "props-problem");
    try rec.panel(w, try fmt(a, "{s}.pad", .{id}), id, "props-key");
    try rec.panel(w, lines, id, "props-lines");
    var rest = r.problem;
    var k: usize = 0;
    while (rest.len > 0) : (k += 1) {
        const n = lineEnd(rest);
        const style = if (r.tone == .bad) "props-bad" else "props-warn";
        try rec.label(w, try fmt(a, "{s}.{d}", .{ id, k }), lines, rest[0..n], style);
        rest = std.mem.trimStart(u8, rest[n..], " ");
    }
}

/// The head of a section of lines, which a click folds (`view/gui/ui.zig`, a `tree`).
fn fold(w: *Writer, comptime id: []const u8, label: []const u8, beside: []const u8) Error!void {
    try rec.node(w, F ++ "." ++ id, "tree", BODY);
    try rec.attr(w, "style", "props-fold");
    inline for (.{ .{ "open", OPEN, "1" }, .{ "shut", RIGHT, "0" } }) |c| {
        try rec.label(w, F ++ "." ++ id ++ "." ++ c[0], F ++ "." ++ id, "", "props-arrow");
        try rec.attr(w, "icon", c[1]);
        try rec.attr(w, "checked", c[2]);
    }
    try rec.label(w, F ++ "." ++ id ++ ".label", F ++ "." ++ id, label, "props-fold-label");
    const N = F ++ "." ++ id;
    if (beside.len > 0) try rec.label(w, N ++ ".of", N, beside, "props-dim");
}

/// The connections, or the net.
fn nets(w: *Writer, a: Allocator, f: *const Form) Error!void {
    assert(f.nets.len > 0);
    try fold(w, "nets", if (std.mem.eql(u8, f.heading, "INSTANCE")) "CONNECTIONS" else "NET", "");
    for (f.nets, 0..) |*l, i| {
        var rest = l.value;
        var k: usize = 0;
        while (rest.len > 0) : (k += 1) {
            const n = lineEnd(rest);
            const id = try fmt(a, F ++ ".net.{d}.{d}", .{ i, k });
            try rec.panel(w, id, BODY, "props-info");
            const name = if (k == 0) l.name else "";
            try rec.label(w, try fmt(a, "{s}.name", .{id}), id, name, "props-key");
            const style = if (l.tone != null) "props-said-warn" else "props-said";
            try rec.label(w, try fmt(a, "{s}.value", .{id}), id, rest[0..n], style);
            if (l.extra.len > 0) {
                try rec.label(w, try fmt(a, "{s}.extra", .{id}), id, l.extra, "props-dim");
            }
            rest = std.mem.trimStart(u8, rest[n..], " ");
        }
    }
}

/// Values of the operating point on one line.
const ACROSS = 3;

/// The operating point: which device and job, what to know of it, then its values.
fn operating(w: *Writer, a: Allocator, f: *const Form) Error!void {
    assert(f.op_head.len > 0);
    try fold(w, "op", "OPERATING POINT", f.op_head);
    if (f.op_note.len > 0) {
        try rec.panel(w, F ++ ".opnote", BODY, "props-info");
        try rec.label(w, F ++ ".opnote.text", F ++ ".opnote", f.op_note, "props-warn");
    }
    for (f.op, 0..) |*l, i| {
        const line = try fmt(a, F ++ ".opline.{d}", .{i / ACROSS});
        if (i % ACROSS == 0) try rec.panel(w, line, BODY, "props-info");
        const id = try fmt(a, F ++ ".op.{d}", .{i});
        try rec.label(w, try fmt(a, "{s}.name", .{id}), line, l.name, "props-op-name");
        const last = i + 1 == f.op.len; // the region: a word, with the line to itself
        const value = if (last) "props-op-region" else "props-op-value";
        const style = if (l.tone != null) "props-op-warn" else value;
        try rec.label(w, try fmt(a, "{s}.value", .{id}), line, l.value, style);
    }
}

/// Where the first line of `text` ends: at a word, within `LINE` characters.
fn lineEnd(text: []const u8) usize {
    if (text.len <= LINE) return text.len;
    if (std.mem.lastIndexOfScalar(u8, text[0..LINE], ' ')) |at| if (at > 0) return at;
    var n: usize = LINE;
    while (n < text.len and text[n] & 0xc0 == 0x80) n += 1; // whole letters
    assert(n > 0);
    return n;
}

/// The buttons; what keeps the form where it is stands over them.
fn foot(w: *Writer, a: Allocator, f: *const Form) Error!void {
    assert(f.rows.len > 0);
    const locked = f.locked.len > 0;
    if (f.pinned and !locked) {
        try notice(w, if (f.targets.len > 1)
            "The objects of this form have changes: Apply or Cancel"
        else
            try fmt(a, "{s} has changes: Apply or Cancel", .{f.title}));
    }
    try rec.panel(w, FOOT, F, "props-foot");
    if (locked) {
        try button(w, "cancel", FOOT, "Close", "props.close", "props-btn");
        return steps(w, a, f);
    }
    try button(w, "ok", FOOT, "OK", "props.apply", "props-ok");
    try button(w, "apply", FOOT, "Apply", "props.apply", "props-btn");
    try button(w, "cancel", FOOT, "Cancel", "props.close", "props-btn");
    const typed = f.typed();
    var params = false;
    for (f.rows) |*r| params = params or (r.group == .params and r.control != .fixed);
    if (params) {
        if (f.objs.len < 2) try rec.panel(w, F ++ ".fill", FOOT, "spacer");
        try button(w, "defaults", FOOT, "Defaults", "props.pick", "props-btn");
        try rec.attr(w, "tooltip", "Clear every parameter; nothing is stored before Apply");
    }
    try w.print("set " ++ F ++ ".apply disabled {d}\n", .{@intFromBool(!typed)});
    try steps(w, a, f);
}

/// Previous and Next at the foot's right end, around where the form is in its list.
fn steps(w: *Writer, a: Allocator, f: *const Form) Error!void {
    if (f.objs.len < 2) return;
    assert(f.at < f.objs.len);
    const one = f.scope == .one;
    try rec.panel(w, F ++ ".fill", FOOT, "spacer");
    try button(w, "prev", FOOT, "Previous", "props.step.prev", "props-step");
    try rec.attr(w, "tooltip", "Previous: what is typed is stored first");
    try rec.attr(w, "icon", LEFT);
    if (one and f.at == 0) try w.writeAll("  disabled 1\n");
    const n = f.objs.len;
    const where = if (one)
        try fmt(a, "{d} of {d}", .{ f.at + 1, n })
    else
        try fmt(a, "all {d}", .{n});
    try rec.label(w, F ++ ".where", FOOT, where, "props-dim");
    try button(w, "next", FOOT, "Next", "props.step.next", "props-step");
    try rec.attr(w, "tooltip", "Next: what is typed is stored first");
    try rec.attr(w, "icon", RIGHT);
    if (one and f.at + 1 == n) try w.writeAll("  disabled 1\n");
}

/// A value of node `id` the app patches in place.
fn set(w: *Writer, id: []const u8, comptime prop: []const u8, value: []const u8) Error!void {
    assert(id.len > 0);
    try w.print("set {s} " ++ prop ++ " ", .{id});
    try rec.quote(w, value);
    try w.writeByte('\n');
}
