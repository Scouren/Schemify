//! What core draws of layout tools where the Layout page leaves room for it: which program runs
//! each check now, with the reason and a choice (the page's `choose` slot), and the person's own
//! tools with the form that adds one (`add`).
//!
//! Pure: reads the store's tables, writes records. The only errors are the writer's and the
//! scratch arena's.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const store = @import("../../entity/store/store.zig");
const rec = @import("../editor/contribution.zig").records;
const base = @import("store.zig");
const pack_tab = @import("pack_tab.zig");
const sim_forms = @import("sim_forms.zig");

const view = store.view;
const Store = view.Store;
const Error = base.Error;
const label = rec.label;
const panel = rec.panel;
const coreButton = pack_tab.coreButton;

/// A row per check: its name, the program that runs it (a menu of those that can), and why.
pub fn checks(w: *Writer, s: *const Store, node: []const u8, a: Allocator) Error!void {
    assert(node.len > 0);
    const box = "core.check.box";
    try panel(w, box, node, "core.slot");
    for (s.checks) |*c| {
        const row = try rec.fmt(a, "core.check.row.{s}", .{c.check});
        try panel(w, row, box, "core.slot-row");
        try label(w, try rec.fmt(a, "{s}.l", .{row}), row, c.title, "core.slot-field-label");
        const id = try rec.fmt(a, "core.check.menu.{s}", .{c.check});
        try rec.node(w, id, "dropdown", row);
        try rec.attr(w, "label", if (c.runs.len > 0) c.runs else "Nothing yet");
        try rec.attr(w, "style", "core.slot-button");
        const auto = try rec.fmt(a, "core.check.use.{s}.auto", .{c.check});
        try item(w, id, auto, "Automatic", !c.picked);
        for (c.picks) |p| {
            const it = try rec.fmt(a, "core.check.use.{s}.{s}", .{ c.check, p.word });
            try item(w, id, it, p.name, c.picked and std.mem.eql(u8, p.name, c.runs));
            if (!p.usable) try w.writeAll("  disabled 1\n");
        }
        const style = if (c.ready) "core.slot-note" else "core.slot-away";
        try label(w, try rec.fmt(a, "{s}.why", .{row}), row, c.why, style);
        try rec.attr(w, "tooltip", c.why);
    }
    const last = "core.check.last";
    try panel(w, last, box, "core.slot-row");
    const decks = "Rule decks and hosts…";
    try coreButton(w, "core.check.decks", last, decks, "view.settings.layout", false);
    try label(w, "core.check.kit", last, s.checks_kit, "core.slot-note");
}

fn item(w: *Writer, up: []const u8, id: []const u8, text: []const u8, on: bool) Error!void {
    try rec.node(w, id, "item", up);
    try rec.attr(w, "label", text);
    try w.print("  command sim.use\n  checked {d}\n", .{@intFromBool(on)});
}

/// The person's own layout tools, and the form that adds one.
pub fn add(w: *Writer, s: *const Store, node: []const u8, a: Allocator) Error!void {
    assert(node.len > 0);
    const box = "core.program.tools";
    try panel(w, box, node, "core.slot");
    for (s.tools, 0..) |*t, i| {
        const card = try rec.fmt(a, "core.program.tool.card.{d}", .{i});
        try panel(w, card, box, "core.slot-card");
        const top = try rec.fmt(a, "{s}.top", .{card});
        try panel(w, top, card, "core.slot-row");
        try label(w, try rec.fmt(a, "{s}.n", .{card}), top, t.name, "core.slot-name");
        const state = if (t.host.len > 0)
            try rec.fmt(a, "On {s}", .{t.host})
        else if (t.found) "Found here" else "File not found";
        const ok = t.found or t.host.len > 0;
        const style = if (ok) "core.slot-here" else "core.slot-away";
        try label(w, try rec.fmt(a, "{s}.s", .{card}), top, state, style);
        try panel(w, try rec.fmt(a, "{s}.sp", .{card}), top, "core.tab-spacer");
        const here = s.form_for == .tool and std.mem.eql(u8, s.field(.kind), t.name);
        const edit = try rec.fmt(a, "core.program.tool.mine.{d}", .{i});
        try coreButton(w, edit, top, if (here) "Close" else "Change", "sim.form", false);
        var runs: std.ArrayList(u8) = .empty;
        for (store.view.CHECKS, t.args) |c, args| if (args.len > 0) {
            if (runs.items.len > 0) try runs.appendSlice(a, ", ");
            try runs.appendSlice(a, c[1]);
        };
        const text = try rec.fmt(a, "{s}. Runs {s}", .{ t.path, runs.items });
        try label(w, try rec.fmt(a, "{s}.t", .{card}), card, text, "core.slot-note");
        if (here) try fields(w, s, card, a);
    }
    if (s.form_for == .tool_new) {
        const card = "core.program.tool.card.new";
        try panel(w, card, box, "core.slot-card");
        const title = "A layout tool of your own";
        try label(w, "core.program.tool.new.n", card, title, "core.slot-name");
        return fields(w, s, card, a);
    }
    const row = "core.program.tool.row";
    try panel(w, row, box, "core.slot-row");
    const first = s.tools.len == 0;
    const more = "Add a layout tool…";
    try coreButton(w, "core.program.tool.new", row, more, "sim.form", first);
}

fn fields(w: *Writer, s: *const Store, box: []const u8, a: Allocator) Error!void {
    if (s.form_for == .tool_new) try sim_forms.line(w, s, box, .{
        .kind, "Name", "Small letters, digits, - and _",
    }, a);
    try sim_forms.line(w, s, box, .{
        .path, "File", "The program: its full path here, or on the host",
    }, a);
    try sim_forms.line(w, s, box, .{
        .host, "Runs on", "[user@]host over ssh. Empty: this computer",
    }, a);
    for (store.view.CHECKS, store.view.CHECK_FIELDS) |c, f| {
        const hint = if (f == .lvs) "{gds} {netlist} -o {report}" else "{gds} --top {cell} -o {report}";
        const words = try rec.fmt(a, "Such as {s}. Empty: no {s}", .{ hint, c[1] });
        try sim_forms.line(w, s, box, .{ f, c[1], words }, a);
    }
    const row = "core.program.actions";
    try panel(w, row, box, "core.slot-row");
    try coreButton(w, "core.program.save", row, "Save", "sim.save", true);
    if (s.form_for == .tool_new) {
        try coreButton(w, "core.program.tool.new", row, "Cancel", "sim.form", false);
    } else {
        try coreButton(w, "core.program.forget", row, "Forget", "sim.forget", false);
        try rec.attr(w, "tooltip", "Remove what you saved here");
    }
}
