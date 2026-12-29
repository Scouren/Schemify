//! What core draws of simulators where SpiceRack's page (or another's) leaves room for it: which
//! one runs, with the reason (a page's `choose` slot writes the person's default, the Simulation
//! menu's the project's), the person's own simulators and the form that adds one (`add`), and the
//! fields of the person's own copy of a program Schemify knows (under its `program` slot).
//!
//! Pure: reads the store's tables, writes records. The only errors are the writer's and the
//! scratch arena's.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const config = @import("../../entity/config/config.zig");
const store = @import("../../entity/store/store.zig");
const rec = @import("../editor/contribution.zig").records;
const base = @import("store.zig");
const pack_tab = @import("pack_tab.zig");

const view = store.view;
const Store = view.Store;
const Field = view.Field;
const Error = base.Error;
const label = rec.label;
const panel = rec.panel;
const coreButton = pack_tab.coreButton;

// ---- the choice ----

/// The default of `choose` in the page: which simulator the person's runs start, and why.
pub fn choose(w: *Writer, s: *const Store, node: []const u8, a: Allocator) Error!void {
    assert(node.len > 0);
    const box = "core.choose.box";
    try panel(w, box, node, "core.slot");
    const row = "core.choose.row";
    try panel(w, row, box, "core.slot-row");
    try label(w, "core.choose.l", row, "Run simulations with", "core.slot-text");
    const id = "core.choose.default";
    try rec.node(w, id, "dropdown", row);
    try rec.attr(w, "label", titleOf(s, s.chosen.user));
    try rec.attr(w, "tooltip", "Your default; a project may choose another (Simulation menu)");
    try rec.attr(w, "style", "core.slot-button");
    try item(w, id, "core.choose.auto.user", "Automatic", s.chosen.user.len == 0);
    for (s.choices) |c| if (c.usable) {
        const it = try rec.fmt(a, "core.choose.user.{s}", .{c.name});
        try item(w, id, it, c.title, std.mem.eql(u8, s.chosen.user, c.name));
    };
    try label(w, "core.choose.why", box, try why(s, a), "core.slot-note");
}

/// The Simulation menu's chooser, when a started package's page asks for it: the project's
/// simulator.
pub fn menu(w: *Writer, s: *const Store, a: Allocator) Error!void {
    var wanted = false;
    for (s.tabs) |*t| for (t.body.slots) |x| {
        wanted = wanted or std.mem.eql(u8, x.node, store.tab.MENU);
    };
    if (!wanted) return;
    assert(s.tabs.len > 0);
    const id = "core.choose";
    try rec.node(w, id, "menu", store.tab.MENU);
    const runs = if (s.chosen.runs.len > 0) titleOf(s, s.chosen.runs) else "none";
    try rec.attr(w, "label", try rec.fmt(a, "Simulator ({s})", .{runs}));
    try w.writeAll("  order -1\n");
    try rec.node(w, "core.choose.now", "item", id);
    try rec.attr(w, "label", try why(s, a));
    try w.writeAll("  disabled 1\nnode core.choose.sep0 separator\n  parent core.choose\n");
    const mine = try rec.fmt(a, "Your default ({s})", .{titleOf(s, s.chosen.user)});
    try item(w, id, "core.choose.auto.menu", mine, s.chosen.project.len == 0);
    for (s.choices) |c| if (c.usable) {
        const it = try rec.fmt(a, "core.choose.menu.{s}", .{c.name});
        try item(w, id, it, c.title, std.mem.eql(u8, s.chosen.project, c.name));
    };
    try w.writeAll("node core.choose.sep1 separator\n  parent core.choose\n");
    try rec.node(w, "core.choose.more", "item", id);
    try w.writeAll("  label \"Simulators and compilers…\"\n  command view.store.sim\n");
}

fn item(w: *Writer, up: []const u8, id: []const u8, text: []const u8, on: bool) Error!void {
    assert(std.mem.startsWith(u8, id, "core.choose."));
    try rec.node(w, id, "item", up);
    try rec.attr(w, "label", text);
    try w.print("  command pkg.use_sim\n  checked {d}\n", .{@intFromBool(on)});
}

/// What runs here now, and why.
fn why(s: *const Store, a: Allocator) Allocator.Error![]const u8 {
    const now = &s.chosen;
    if (now.runs.len == 0) return if (now.why.len > 0) now.why else "Nothing runs yet";
    if (named(s, now.runs)) |x| if (!x.usable) {
        return rec.fmt(a, "{s} would run, but it needs {s}", .{ x.title, x.needs });
    };
    return rec.fmt(a, "Simulate uses {s}: {s}", .{ titleOf(s, s.chosen.runs), s.chosen.why });
}

fn named(s: *const Store, name: []const u8) ?*const view.Choice {
    for (s.choices) |*c| if (std.mem.eql(u8, c.name, name)) return c;
    return null;
}

/// Simulator `name` as a person reads it ("" `Automatic`).
fn titleOf(s: *const Store, name: []const u8) []const u8 {
    if (name.len == 0) return "Automatic";
    return if (named(s, name)) |c| c.title else name;
}

// ---- the person's own ----

/// The person's own simulators, and the form that adds one.
pub fn add(w: *Writer, s: *const Store, node: []const u8, a: Allocator) Error!void {
    assert(node.len > 0);
    const box = "core.program.mine";
    try panel(w, box, node, "core.slot");
    const open = s.form_for;
    var any = false;
    for (s.sims.rows, 0..) |*r, i| if (r.own()) {
        any = true;
        const card = try rec.fmt(a, "core.program.card.{d}", .{i});
        try panel(w, card, box, "core.slot-card");
        const top = try rec.fmt(a, "{s}.top", .{card});
        try panel(w, top, card, "core.slot-row");
        try label(w, try rec.fmt(a, "{s}.n", .{card}), top, r.name, "core.slot-name");
        const c = named(s, r.name);
        const state = if (c) |x| x.state else "";
        const ok = if (c) |x| x.usable else false;
        const style = if (ok) "core.slot-here" else "core.slot-away";
        try label(w, try rec.fmt(a, "{s}.s", .{card}), top, state, style);
        try panel(w, try rec.fmt(a, "{s}.sp", .{card}), top, "core.tab-spacer");
        const here = open == .own and std.mem.eql(u8, s.field(.kind), r.name);
        const edit = try rec.fmt(a, "core.program.mine.{d}", .{i});
        try coreButton(w, edit, top, if (here) "Close" else "Change", "sim.form", false);
        const text = try rec.fmt(a, "{s}. Reads {s}", .{ r.path, what(r.grammar) });
        try label(w, try rec.fmt(a, "{s}.t", .{card}), card, text, "core.slot-note");
        if (here) try fields(w, s, card, a);
    };
    for (s.sims.refused, 0..) |off, i| {
        const id = try rec.fmt(a, "core.program.off.{d}", .{i});
        try label(w, id, box, try rec.fmt(a, "Off: {s}", .{off}), "core.slot-note");
    }
    if (open == .new) {
        const card = "core.program.card.new";
        try panel(w, card, box, "core.slot-card");
        try label(w, "core.program.card.new.n", card, "A simulator of your own", "core.slot-name");
        return fields(w, s, card, a);
    }
    const row = "core.program.mine.row";
    try panel(w, row, box, "core.slot-row");
    try coreButton(w, "core.program.new", row, "Add a simulator…", "sim.form", !any);
}

/// What grammar `g` is, after `Reads`.
fn what(g: []const u8) []const u8 {
    for (READS) |r| if (std.mem.eql(u8, r[0], g)) return r[1];
    return std.fs.path.basename(g);
}

/// The simulators whose netlists one of the person's own may read, as they are called.
const READS = [_][2][]const u8{
    .{ "ngspice", "ngspice" }, .{ "xyce", "Xyce" },     .{ "hspice", "HSPICE" },
    .{ "spectre", "Spectre" }, .{ "vacask", "VACASK" }, .{ "ltspice", "LTspice" },
};

comptime {
    assert(READS.len == config.table.GRAMMARS.len);
}

/// Every field of a simulator of the person's own, then what to do with it.
fn fields(w: *Writer, s: *const Store, box: []const u8, a: Allocator) Error!void {
    assert(s.form_for != .known);
    if (s.form_for == .new) try line(w, s, box, .{
        .kind, "Name", "Letters, digits, - and _",
    }, a);
    try line(w, s, box, .{ .host, "Runs on", "[user@]host over ssh. Empty: this computer" }, a);
    try line(w, s, box, .{ .path, "File", "Its full path there, or its name on PATH" }, a);
    const g = s.field(.grammar);
    const row = "core.program.line.reads";
    try panel(w, row, box, "core.slot-row");
    try label(w, row ++ ".l", row, "Reads", "core.slot-field-label");
    for (READS) |r| {
        const id = try rec.fmt(a, "core.program.reads.{s}", .{r[0]});
        try chip(w, id, row, r[1], std.mem.eql(u8, r[0], g));
    }
    const file = !config.table.isGrammarWord(g);
    const row2 = "core.program.line.reads2";
    try panel(w, row2, box, "core.slot-row");
    try label(w, row2 ++ ".l", row2, "", "core.slot-field-label");
    try chip(w, "core.program.reads.file", row2, "A grammar file of mine", file);
    if (file) try line(w, s, box, .{
        .grammar, "Grammar", "The full path of a .spgrammar file: how its netlists are written",
    }, a);
    try line(w, s, box, .{
        .args, "Arguments", "{netlist} and {raw} stand for the files of the run",
    }, a);
    try line(w, s, box, .{ .raw, "Writes", "The waveform files it leaves beside the netlist" }, a);
    const row3 = "core.program.line.format";
    try panel(w, row3, box, "core.slot-row");
    try label(w, row3 ++ ".l", row3, "As", "core.slot-field-label");
    const ascii = std.mem.eql(u8, s.field(.format), "hspice-ascii");
    try chip(w, "core.program.format.spice3", row3, "SPICE raw files", !ascii);
    try chip(w, "core.program.format.hspice-ascii", row3, "HSPICE ASCII files", ascii);
    try line(w, s, box, .{ .env, "Environment", "NAME=value words, for a licence server" }, a);
    try actions(w, s, box);
}

fn chip(w: *Writer, id: []const u8, up: []const u8, text: []const u8, on: bool) Error!void {
    try rec.node(w, id, "button", up);
    try rec.attr(w, "label", text);
    try w.print("  command sim.form\n  style {s}\n", .{
        if (on) "core.slot-chip-on" else "core.slot-chip",
    });
}

pub const Line = struct { Field, []const u8, []const u8 };

/// One labelled text field of the form.
pub fn line(w: *Writer, s: *const Store, box: []const u8, f: Line, a: Allocator) Error!void {
    const row = try rec.fmt(a, "core.program.line.{t}", .{f[0]});
    try panel(w, row, box, "core.slot-row");
    try label(w, try rec.fmt(a, "{s}.l", .{row}), row, f[1], "core.slot-field-label");
    try rec.node(w, try rec.fmt(a, "core.program.f.{t}", .{f[0]}), "text_input", row);
    try rec.attr(w, "input", "sim.form");
    try rec.attr(w, "value", s.field(f[0]));
    try rec.attr(w, "label", f[2]);
    // Empty, the field shows the same words itself.
    if (s.field(f[0]).len > 0) try rec.attr(w, "tooltip", f[2]);
    try rec.attr(w, "style", "core.slot-field");
}

// ---- a program Schemify knows ----

/// The fields of the person's own copy of `o`, under its slot.
pub fn known(
    w: *Writer,
    s: *const Store,
    o: *const view.Offer,
    box: []const u8,
    a: Allocator,
) Error!void {
    assert(std.mem.eql(u8, s.field(.kind), o.row.id));
    try line(w, s, box, .{
        .path, "File", "The program's file: an absolute path here, or on the host",
    }, a);
    // A compiler is started by the run itself: its file is all there is to say.
    if (o.row.here.len == 0) {
        try line(w, s, box, .{ .args, "Arguments", "In place of the usual ones" }, a);
        try line(w, s, box, .{ .env, "Environment", "NAME=value words, for a licence server" }, a);
        const here = o.row.sim != null and !o.row.sim.?.flags.remote;
        if (!here) try line(w, s, box, .{
            .host, "ssh host", "[user@]host. Empty: this computer",
        }, a);
    }
    try actions(w, s, box);
}

/// Save, Check and Forget, and what the last Check found.
fn actions(w: *Writer, s: *const Store, box: []const u8) Error!void {
    assert(s.field(.kind).len > 0 or s.form_for == .new);
    const row = "core.program.actions";
    try panel(w, row, box, "core.slot-row");
    const c = &s.checked;
    const about = c.name.len > 0 and std.mem.eql(u8, c.name, s.field(.kind)) and
        std.mem.eql(u8, c.host, s.field(.host));
    const busy = about and c.result == .runs;
    const fails = about and c.result == .fails; // a licence server may be off just now
    const save = if (fails) "Save anyway" else "Save";
    try coreButton(w, "core.program.save", row, save, "sim.save", !fails);
    const word = if (busy) "Checking…" else "Check";
    try coreButton(w, "core.program.check", row, word, "sim.probe", false);
    if (busy) try w.writeAll("  disabled 1\n");
    if (s.form_for == .new) {
        try coreButton(w, "core.program.new", row, "Cancel", "sim.form", false);
    } else {
        try coreButton(w, "core.program.forget", row, "Forget", "sim.forget", false);
        try rec.attr(w, "tooltip", "Remove what you saved here");
    }
    // The line is always there: the form does not move under the pointer.
    const said: [2][]const u8 = if (busy or !about)
        .{ if (busy) "Checking…" else "Not checked yet", "core.slot-note" }
    else
        .{ c.text, if (c.result == .works) "core.slot-ok" else "core.slot-bad" };
    try rec.node(w, "core.program.checked", "prose", box); // a program's own words may be many
    try rec.attr(w, "value", said[0]);
    try rec.attr(w, "style", said[1]);
}
