//! The default UI's `state` projection: the session-state rows (`state_rows.zig`) rendered
//! into the default UI's own nodes. The tab bar (`tab.0`, then `tab.<i>` under `tabs`), the status
//! fields (`status.snap`, `status.grid`, `status.msg` with the tool banner, the pointer, the
//! selection and the path, then the message), the option check marks, and the titles, fields and
//! rows of `dialog.enter_text`, `dialog.choose` and `dialog.props`.
//!
//! A UI plugin that renders the same tables another way contributes its own `state` records.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const config = @import("../../entity/config/config.zig");
const editor = @import("../../interactor/commands/editor.zig");
const router = @import("../../router/dialog.zig");
const icon = @import("../ui/icon.zig");
const records = @import("records.zig");
const state_rows = @import("state_rows.zig");

const Editor = editor.Editor;
const Rows = state_rows.StateRows;
/// The writer's error or the scratch arena's.
pub const Error = Writer.Error || Allocator.Error;

/// Writes the projection of `e` (options over `user`, else the defaults) to `w`.
pub fn write(
    w: *Writer,
    a: Allocator,
    e: *const Editor,
    user: ?*const config.options.Options,
) Error!void {
    const start = w.end;
    const base: config.options.Options = if (user) |u| u.* else .{};
    const r = try state_rows.build(a, e, &base, "modern", &.{});
    try tabs(w, a, e, &r);
    try status(w, a, e, &r);
    try dialog(w, a, e, &r);
    assert(w.end >= start);
    assert(w.end == start or w.buffered()[w.end - 1] == '\n'); // whole record lines
}

/// The tab bar: `tab.0` is this UI's own first tab, the others are added under `tabs`; a
/// symbol view says so, a dirty file ends in `*`.
fn tabs(w: *Writer, a: Allocator, e: *const Editor, r: *const Rows) Error!void {
    const titles = r.tab_title.items;
    assert(titles.len == r.tab_active.items.len);
    for (titles, 0..) |title, i| {
        const name = try std.fmt.allocPrint(a, "{s}{s}{s}", .{
            title,
            if (r.tab_symbol.items[i] == 1) " (symbol)" else "",
            if (r.tab_dirty.items[i] == 1) "*" else "",
        });
        const checked = r.tab_active.items[i];
        if (i == 0) {
            try w.writeAll("set tab.0 label ");
            try records.quote(w, name);
            try w.print("\nset tab.0 checked {d}\nset tab.0 order -1\n", .{checked});
        } else {
            try w.print("node tab.{d} tab\n  parent tabs\n  label ", .{i});
            try records.quote(w, name);
            try w.print("\n  command tab.select\n  checked {d}\n  order -1\n", .{checked});
        }
        try w.print("set tab.{d} input tab.menu\nset tab.{d} tooltip ", .{ i, i });
        try records.quote(w, try pathOf(a, e, i));
        try w.writeByte('\n');
        try w.print("node tab.close.{d} button\n  parent tab.{d}\n  label Close\n", .{ i, i });
        try w.writeAll("  command tab.close\n  tooltip \"Close (middle click)\"\n" ++
            "  icon \"" ++ icon.CROSS ++ "\"\n  style tab-close\n");
    }
    assert(titles.len == r.tab_doc.items.len);
}

/// Where tab `i`'s file is: in the project, or its whole path. A text made here is not a file yet.
fn pathOf(a: Allocator, e: *const Editor, i: usize) Allocator.Error![]const u8 {
    const t = &e.session.tabs;
    const path = if (t.tabs.items[i].text) |v| v.path else path: {
        break :path e.session.docs.pathOf(t.shownAt(i).doc) orelse return "";
    };
    const root = e.session.root;
    if (!std.mem.startsWith(u8, path, root) or path.len <= root.len + 1) return path;
    if (path[root.len] != '/') return path;
    const dir = std.fs.path.basename(root);
    return if (dir.len == 0) path else std.fmt.allocPrint(a, "{s}{s}", .{ dir, path[root.len..] });
}

/// The status bar (snap, grid, the message line) and the option check marks.
fn status(w: *Writer, a: Allocator, e: *const Editor, r: *const Rows) Error!void {
    assert(r.option_name.items.len == r.option_value.items.len);
    const start = w.end;
    if (num(r, "snap")) |snap| try line(w, "set status.snap value ", try coord(a, snap));
    if (num(r, "grid")) |grid| try line(w, "set status.grid value ", try coord(a, grid));
    try line(w, "set status.msg label ", try message(a, r));
    // What was said, in one of two labels: a refusal looks unlike the rest.
    for ([_][]const u8{ "status.say", "status.refused" }, [_]bool{ false, true }) |id, refused| {
        const text = if (e.session.tabs.refused == refused) r.message else "";
        for ([_][]const u8{ "label", "tooltip" }) |prop| {
            try w.print("set {s} {s} ", .{ id, prop });
            try line(w, "", text);
        }
    }
    if (r.option_name.items.len == 0) return;
    const flags = [_]struct { []const u8, bool }{
        .{ "options.draw_grid", is(r, "show_grid", "1") },
        .{ "options.enable_orthogonal_wiring", is(r, "orthogonal", "1") },
        .{ "edit.unconstrained_move", is(r, "constrain", "0") },
        .{ "edit.constrained_horizontal_move", is(r, "constrain", "1") },
        .{ "edit.constrained_vertical_move", is(r, "constrain", "2") },
    };
    for (flags) |f| try w.print("set {s} checked {d}\n", .{ f[0], @intFromBool(f[1]) });
    assert(w.end > start);
}

/// The status line of `e`, as `write` sets it: for a frame that moved the pointer only.
pub fn statusLine(a: Allocator, e: *const Editor) Allocator.Error![]const u8 {
    var r: Rows = .{};
    try state_rows.status(a, e, &r);
    return message(a, &r);
}

fn message(a: Allocator, r: *const Rows) Allocator.Error![]const u8 {
    const n = r.selected;
    const some = if (n == 0) "" else try std.fmt.allocPrint(a, "  {d} selected", .{n});
    const deep = !std.mem.eql(u8, r.path, "."); // below the cell of the tab
    return std.fmt.allocPrint(a, "{s}x {s}  y {s}{s}{s}{s}", .{
        banner(r.tool),
        try coord(a, r.pointer[0]),
        try coord(a, r.pointer[1]),
        some,
        if (deep) "  in " else "",
        if (deep) r.path else "",
    });
}

/// The open dialog's title, field and rows (enter text, chooser, properties).
fn dialog(w: *Writer, a: Allocator, e: *const Editor, r: *const Rows) Error!void {
    const d = r.dialog orelse return;
    const labels = r.row_label.items;
    assert(labels.len == r.row_value.items.len);
    if (std.mem.eql(u8, d.kind, "text")) {
        try line(w, "set dialog.enter_text.title label ", d.title);
        const note = "dialog.enter_text.note";
        if (d.note.len > 0) {
            try line(w, "set " ++ note ++ " label ", d.note);
        } else try w.writeAll("remove " ++ note ++ "\n");
        try line(w, "set dialog.enter_text.input value ", d.text);
        try w.writeAll("set dialog.enter_text.input input field.typed\n");
    } else if (std.mem.eql(u8, d.kind, "choose")) {
        try line(w, "set dialog.choose.title label ", chooseTitle(d));
        try line(w, "set dialog.choose.filter value ", d.text);
        try w.writeAll("set dialog.choose.filter input field.typed\n");
        for (labels, r.row_value.items, 0..) |l, about, i| {
            try w.print("node dialog.choose.row.{d} item\n  parent dialog.choose.list\n", .{i});
            try line(w, "  label ", l);
            if (about.len > 0) try line(w, "  accel ", about);
            try w.writeAll("  command choose.pick\n  style palette-row\n");
        }
        // What was picked is on already: there is nothing to cancel.
        if (std.mem.eql(u8, d.purpose, "theme")) {
            try line(w, "set dialog.choose.cancel label ", "Done");
        }
        if (labels.len == 0) {
            try w.writeAll("node dialog.choose.none label\n  parent dialog.choose.list\n");
            const why = std.mem.eql(u8, d.purpose, "insert") and d.note.len > 0;
            try line(w, "  label ", if (why) d.note else "Nothing matches");
            try w.writeAll("  style palette-empty\n");
        }
    } else if (e.dialogs.open == .props) try fields(w, a, &e.dialogs.open.props);
    assert(r.row_label.items.len == r.row_editable.items.len);
}

/// A fields dialog: a row per field with its label and what it is edited with, and the buttons of a
/// search.
fn fields(w: *Writer, a: Allocator, p: *const router.Props) Error!void {
    const fmt = std.fmt.allocPrint;
    try line(w, "set dialog.props.title label ", p.title);
    for (p.fields, 0..) |f, i| {
        const row = try fmt(a, "dialog.props.row.{d}", .{i});
        const val = try fmt(a, "dialog.props.val.{d}", .{i});
        try records.panel(w, row, "dialog.props.fields", "dialog-row");
        try records.label(w, try fmt(a, "dialog.props.key.{d}", .{i}), row, f.label, "dialog-key");
        switch (f.control) {
            .text => {
                try records.node(w, val, "text_input", row);
                try line(w, "  value ", f.value);
                try w.writeAll("  command props.ok\n  input field.typed\n  style dialog-input\n");
            },
            .flag => {
                try records.node(w, val, "checkbox", row);
                try records.attr(w, "label", f.label); // its name for a screen reader
                try records.attr(w, "icon", icon.TICK);
                try w.writeAll("  command props.field\n  style props-check\n");
                const on = std.mem.eql(u8, f.value, "true");
                try w.print("set {s} checked {d}\n", .{ val, @intFromBool(on) });
            },
            .choice => {
                try records.node(w, val, "dropdown", row);
                try records.attr(w, "style", "dialog-select");
                for (f.choices, 0..) |c, k| {
                    const on = std.mem.eql(u8, c.value, f.value);
                    if (on) try w.print("set {s} label ", .{val});
                    if (on) try records.quote(w, c.label);
                    if (on) try w.writeByte('\n');
                    try records.node(w, try fmt(a, "{s}.{d}", .{ val, k }), "item", val);
                    try records.attr(w, "label", c.label);
                    try w.print("  command props.field\n  checked {d}\n", .{@intFromBool(on)});
                }
            },
        }
    }
    if (p.of == .pull) try w.writeAll("set dialog.props.ok label Import\n");
    if (p.of != .search) return;
    try w.writeAll("set dialog.props.ok label Find\nset dialog.props.cancel order 1\n" ++
        "node dialog.props.replace button\n  parent dialog.props.buttons\n" ++
        "  label \"Replace all\"\n  command props.ok\n  style dialog-button\n");
}

/// The chooser's title by what it is for.
fn chooseTitle(d: state_rows.DialogRow) []const u8 {
    const eq = std.mem.eql;
    assert(eq(u8, d.kind, "choose"));
    const p = d.purpose;
    if (eq(u8, p, "insert"))
        return "Insert a part: type its name or what it is; Enter takes the marked one";
    if (eq(u8, p, "open")) return "Open a cell: type its name, or a path that starts with / or ~";
    if (eq(u8, p, "project")) return "Open a project: its folder, or a cell in it";
    if (eq(u8, p, "import")) return "Import xschem drawings: their folder";
    if (eq(u8, p, "virtuoso")) return "Import from Virtuoso: the .sfyx file it wrote";
    if (eq(u8, p, "package")) return "Install a package: its .schemify-plugin file";
    if (eq(u8, p, "waves"))
        return "Open a waveform file: pick one, or type the path of a .raw file";
    if (eq(u8, p, "deck")) return "Choose the check's deck: a rule file of the project or its kit";
    if (eq(u8, p, "theme")) return "Theme: type a name; Enter or a click tries it on";
    if (eq(u8, p, "merge")) return "Merge: insert a cell's schematic at the pointer";
    if (eq(u8, p, "delete")) return "Delete a cell file";
    if (eq(u8, p, "compare")) return "Compare the active schematic with";
    return d.title;
}

/// The status line's tool banner (xschem's words).
fn banner(tool: []const u8) []const u8 {
    const words = [_][2][]const u8{
        .{ "wire", "Wire  " },          .{ "rect", "Rectangle  " },
        .{ "line", "Line  " },          .{ "poly", "Polygon  " },
        .{ "arc", "Arc  " },            .{ "circle", "Circle  " },
        .{ "unselect", "Unselect  " },  .{ "copy", "Copy  " },
        .{ "move", "Move  " },          .{ "place", "Place  " },
        .{ "zoom", "Zoom to a box  " },
    };
    for (words) |p| if (std.mem.eql(u8, p[0], tool)) return p[1];
    return "";
}

/// `prefix` then `value` as one record token, then a newline.
fn line(w: *Writer, prefix: []const u8, value: []const u8) Writer.Error!void {
    assert(prefix.len == 0 or prefix[prefix.len - 1] == ' '); // the value is its own token
    try w.writeAll(prefix);
    try records.quote(w, value);
    try w.writeByte('\n');
}

fn opt(r: *const Rows, name: []const u8) ?[]const u8 {
    for (r.option_name.items, r.option_value.items) |n, v| if (std.mem.eql(u8, n, name)) return v;
    return null;
}

fn is(r: *const Rows, name: []const u8, value: []const u8) bool {
    return std.mem.eql(u8, opt(r, name) orelse return false, value);
}

fn num(r: *const Rows, name: []const u8) ?i32 {
    return std.fmt.parseInt(i32, opt(r, name) orelse return null, 10) catch null;
}

/// Milli-units: `-1.5`, `10`, no trailing zeros.
pub fn coord(a: Allocator, milli: i32) Allocator.Error![]const u8 {
    const mag: u64 = @abs(@as(i64, milli));
    const sign = if (milli < 0) "-" else "";
    const whole = mag / 1000;
    const frac = mag % 1000;
    if (frac == 0) return std.fmt.allocPrint(a, "{s}{d}", .{ sign, whole });
    var s = try std.fmt.allocPrint(a, "{s}{d}.{d:0>3}", .{ sign, whole, frac });
    while (s[s.len - 1] == '0') s = s[0 .. s.len - 1];
    assert(s[s.len - 1] != '.');
    return s;
}

test "coord writes milli-units as recorded" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("10", try coord(a, 10_000));
    try std.testing.expectEqualStrings("-1.5", try coord(a, -1500));
    try std.testing.expectEqualStrings("0.025", try coord(a, 25));
    try std.testing.expectEqualStrings("0", try coord(a, 0));
}
