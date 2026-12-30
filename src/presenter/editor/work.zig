//! The main area as ui records: the panes on screen in their places under the split `work`, a view
//! strip on each, and the menu of a strip's right click. Pure: the tab's halves and the cell's kind
//! in (`editor.work_cmd`), records out.
//!
//! The strip of the first half is the default UI's `view.switch`, moved to the pane that half
//! shows; the second half's is `view.switch.2`, written here. On a canvas a strip floats (the
//! view's rule for a canvas's child); on a page it is the page's first row.

const std = @import("std");
const assert = std.debug.assert;
const Writer = std.Io.Writer;
const editor = @import("../../interactor/commands/editor.zig");
const session = @import("../../entity/session/session.zig");
const rec = @import("records.zig");
const Editor = editor.Editor;
const work_cmd = editor.work_cmd;
const Name = work_cmd.Name;
const Pane = session.work.Pane;
const Side = session.work.Side;

/// The strip's buttons, as they are called on it.
const LABELS = [_][]const u8{ "Schematic", "Symbol", "Layout", "Docs", "Settings" };
/// The default UI's node of each button.
const NODES = [_][]const u8{ "schematic", "symbol", "layout", "docs", "cell" };

comptime {
    assert(LABELS.len == std.enums.values(Name).len);
    assert(NODES.len == LABELS.len);
}

/// Px a strip takes with its usual padding: every label, the x, the gaps between them and its own
/// frame.
// ponytail: 6.9 px a letter at size 12, a little more than the bundled font has on average;
// measure it if the font can be chosen.
const STRIP_WIDTH: f64 = width: {
    var letters: f64 = 1; // the x
    for (LABELS) |l| letters += l.len;
    break :width 6.9 * letters + (24 + 2) * (LABELS.len + 1) + 8;
};

/// What a strip that does not fit gets. Six views and the x then fit the narrowest half there is
/// (`work_cmd.HALF_MIN`).
const TIGHT = "style view-switch\n  pad 0\n  gap 0\n" ++
    "style viewsw\n  pad 3\n  font 11\nstyle viewsw-on\n  pad 3\n  font 11\n" ++
    "style viewsw-rest\n  pad 3\n  font 11\nstyle viewsw-off\n  pad 3\n  font 11\n";

/// Whether the strips are drawn tight: one of the panes on screen is too narrow for the usual.
pub fn tight(e: *const Editor) bool {
    assert(e.narrowest >= 0);
    const size: f64 = @floatFromInt(e.opts.ui_zoom);
    return e.narrowest > 0 and e.narrowest < STRIP_WIDTH * size / 100;
}

/// The node a pane is, under `work`.
pub fn nodeOf(p: Pane) []const u8 {
    return switch (p) {
        .canvas => "canvas",
        .layout => "layout.view",
        .docs => "docs.pane",
        .settings => "cell.pane",
    };
}

/// The panes in their places and their strips; a text tab has neither.
pub fn contribute(w: *Writer, e: *const Editor) Writer.Error!void {
    const panes = work_cmd.seen(e) orelse
        return w.writeAll("remove view.switch\n");
    const tab = e.session.tabs.area().?;
    assert(panes.len == 1 or tab.two);
    if (!work_cmd.onScreen(e, .canvas)) try w.writeAll("remove canvas\n");
    if (tight(e)) try w.writeAll(TIGHT);
    if (panes.len == 2) {
        if (tab.stacked) try w.writeAll("set work style work-stack\n");
        for (panes, 1..) |p, i| try w.print("set {s} order {d}\n", .{ nodeOf(p), i });
    }
    for (panes, 0..) |p, i| try strip(w, e, p, i, panes.len == 1 or tab.keys == i);
}

/// The strip of half `i`, on pane `p`: the view it shows lit, brightly when the half has the
/// keyboard (`front`); a view the cell lacks grey, with the reason.
fn strip(w: *Writer, e: *const Editor, p: Pane, i: usize, front: bool) Writer.Error!void {
    assert(i < 2);
    const root = if (i == 0) "view.switch" else "view.switch.2";
    const id = if (i == 0) "switch" else "switch.2";
    // On a canvas the strip floats; a page has a row for it, with the strip in the middle.
    const page = p == .docs or p == .settings;
    const row_id = if (i == 0) "view.head" else "view.head.2";
    if (page) {
        try w.print("node {s} panel\n  parent {s}\n  order -1\n", .{ row_id, nodeOf(p) });
        try w.writeAll("  style view-head\n");
        for ([_][]const u8{ "a", "b" }, 0..) |x, k| {
            try w.print("node {s}.{s} panel\n  parent {s}\n", .{ row_id, x, row_id });
            try w.print("  order {d}\n  style spacer\n", .{2 * k});
        }
    }
    const host = if (page) row_id else if (p == .layout) "layout.canvas" else nodeOf(p);
    if (i == 0) {
        try w.print("set {s} parent {s}\n", .{ root, host });
    } else try rec.panel(w, root, host, "view-switch");
    if (page) try w.print("set {s} order 1\n", .{root});
    for (std.enums.values(Name)) |n| {
        const k = @backingInt(n);
        if (i == 1) {
            try w.print("node {s}.{s} button\n  parent {s}\n", .{ id, NODES[k], root });
            try w.print("  label {s}\n", .{LABELS[k]});
        }
        const why = work_cmd.missing(e, n);
        const lit = n.pane() == p and work_cmd.shows(e, n) != null;
        const style = if (why != null) "viewsw-off" else if (!lit)
            "viewsw"
        else if (front) "viewsw-on" else "viewsw-rest";
        try w.print("set {s}.{s} style {s}\n", .{ id, NODES[k], style });
        try w.print("set {s}.{s} disabled {d}\n", .{ id, NODES[k], @intFromBool(why != null) });
        try w.print("set {s}.{s} command view.open.{t}\n", .{ id, NODES[k], n });
        try w.print("set {s}.{s} input view.open_menu.{t}\n", .{ id, NODES[k], n });
        if (why) |text| {
            try w.print("set {s}.{s} tooltip ", .{ id, NODES[k] });
            try rec.quote(w, text);
            try w.writeByte('\n');
        }
    }
    if (!e.session.tabs.area().?.two) return;
    try w.print("node {s}.close button\n  parent {s}\n  order 9\n  label x\n", .{ id, root });
    try w.writeAll("  command view.split.close\n  style viewsw\n  tooltip \"Close this half\"\n");
}

/// The menu of the strip's button `n` (`dialog.ctx`): open here, at each side, and with two
/// halves what they do. What cannot be is grey, with the reason.
pub fn menu(w: *Writer, e: *const Editor, n: Name) Writer.Error!void {
    const two = e.session.tabs.area().?.two;
    const here = work_cmd.shows(e, n);
    const keys = e.session.tabs.area().?.keys;
    var i: usize = 0;
    try w.print("set dialog.ctx.title label {s}\n", .{LABELS[@backingInt(n)]});
    const open: ?[]const u8 = if (here != null and here.? == keys) "it is shown here" else null;
    try row(w, &i, "Open here", .{ "open", @tagName(n), "" }, open);
    const why = work_cmd.alone(e, n);
    const sides = [_]struct { []const u8, Side }{
        .{ "Open to the right", .right }, .{ "Open to the left", .left },
        .{ "Open above", .top },          .{ "Open below", .bottom },
    };
    for (sides) |s| try row(w, &i, s[0], .{ "open", @tagName(n), @tagName(s[1]) }, why);
    if (!two) return;
    try w.writeAll("node dialog.ctx.rule separator\n  parent dialog.ctx\n");
    try row(w, &i, "Swap the two halves", .{ "split", "swap", "" }, null);
    try row(w, &i, "Close this half", .{ "split", "close", "" }, null);
    assert(i == 7);
}

/// Row `i` of the menu: `label` running `view.<cmd[0]>.<cmd[1]>[_<cmd[2]>]`; grey with `why`.
fn row(
    w: *Writer,
    i: *usize,
    label: []const u8,
    cmd: [3][]const u8,
    why: ?[]const u8,
) Writer.Error!void {
    assert(cmd[0].len > 0);
    assert(cmd[1].len > 0);
    try w.print("node dialog.ctx.row.{d} item\n  parent dialog.ctx\n  label ", .{i.*});
    try rec.quote(w, label);
    const mark = if (cmd[2].len > 0) "_" else "";
    try w.print("\n  command view.{s}.{s}{s}{s}\n", .{ cmd[0], cmd[1], mark, cmd[2] });
    if (why) |text| {
        try w.writeAll("  disabled 1\n");
        try rec.attr(w, "tooltip", text);
    }
    i.* += 1;
}
