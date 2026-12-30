//! The editor's presenter: the session state projected into the plugin-declared nodes as one
//! ui-records text, which the UI composer patches over the composed tables (`ui.records.parseLive`
//! + `ui.patchLast`). Module root of `presenter/editor`.
//!
//! `present` is a projection: it reads the editor's tables and the composed UI and writes only its
//! `Model` (the text and the kind block's cache), so it may run more than once a frame. The frame
//! calls it when `Editor.flags.ui_stale` is set, so an idle frame recomposes nothing; the kind
//! block is also kept by a key of what it reads.
//!
//! The contribution comes in two parts: `tree`, the records that change the composed tree (node,
//! remove, style, parent, order), and `data`, the values of existing nodes (`set` label, checked,
//! disabled, tooltip, …). The app recomposes only when `tree` changes and patches `data` in place
//! (`ui.patchLast`), so a tab title or a check mark is a value the view reads, never a new tree.
//!
//! A step whose pane is hidden writes the "not shown" form
//! or nothing: the docs page and the cell panel are removed while their tab flag is off; packages
//! and the store write nothing (the diff bar and the Updates dialog write while they are shown),
//! and the text tab's body is `text_tab.zig`'s rows (one per line, the first 1024).

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const ui = @import("../../entity/ui/ui.zig");
const panes = @import("../../entity/panes/panes.zig");
const setup = @import("../../interactor/layout/layout.zig").setup;
const editor = @import("../../interactor/commands/editor.zig");
const text = @import("../../entity/text/text.zig");
const doc = @import("../../entity/doc/doc.zig");

pub const records = @import("records.zig");
const fmt = records.fmt;
const text_tab = @import("text_tab.zig");
pub const parity = @import("parity.zig");
pub const kind_block = @import("kind_block.zig");
pub const explorer = @import("explorer.zig");
pub const results = @import("results.zig");
pub const checks = @import("checks.zig");
pub const settings = @import("settings.zig");
pub const updates = @import("updates.zig");
pub const visual_diff = @import("visual_diff.zig");
pub const palette = @import("palette.zig");
pub const state_rows = @import("state_rows.zig");
pub const state_snapshot = @import("state_snapshot.zig");
pub const guest = @import("guest.zig");
pub const docs = @import("docs.zig");
pub const cell_panel = @import("cell_panel.zig");
pub const trust = @import("trust.zig");
pub const layout_pane = @import("layout_pane.zig");
const props_form = @import("props_form.zig");
pub const work = @import("work.zig");

const Editor = editor.Editor;
const Dock = panes.docks.Dock;
/// A presenter's error: the writer's (its allocation) or the scratch arena's.
pub const Error = Writer.Error || Allocator.Error;

/// What other owners tell the presenter: the composed UI and the values of the host and
/// the user config that the contribution shows.
pub const Inputs = struct {
    tables: *const ui.UiTables,
    strings: *const ui.Strings,
    /// The status bar's PDK segment (`sky130A 1a2b3c4`; empty: removed).
    pdk: []const u8 = "",
    /// The first remote simulator host (empty: removed).
    ssh_host: []const u8 = "",
    /// The user config's options, under the session's (`guest`); null: the defaults.
    user: ?*const @import("../../entity/config/config.zig").options.Options = null,
};

/// The presenter's output and caches (`gpa`-owned, kept between frames).
pub const Model = struct {
    gpa: Allocator,
    /// The state contribution, whole record lines.
    out: Writer.Allocating,
    /// `out` split by `split`: the tree records, then the value records.
    parts: [2]std.ArrayList(u8) = .{ .empty, .empty },
    kind: kind_block.Cache = .{},
    /// The Checks pane's text, kept while the findings table's epoch holds.
    checks: checks.Cache = .{},

    /// An empty model.
    pub fn init(gpa: Allocator) Model {
        return .{ .gpa = gpa, .out = .init(gpa) };
    }

    /// Frees the text and the caches.
    pub fn deinit(m: *Model) void {
        m.out.deinit();
        for (&m.parts) |*p| p.deinit(m.gpa);
        m.kind.deinit(m.gpa);
        m.checks.deinit(m.gpa);
        m.* = undefined;
    }

    /// The last contribution.
    pub fn text(m: *Model) []const u8 {
        return m.out.written();
    }

    /// Splits the last contribution into `tree` and `data` (each record whole, in order).
    pub fn split(m: *Model) Allocator.Error!struct { tree: []const u8, data: []const u8 } {
        const all = m.out.written();
        assert(all.len == 0 or all[all.len - 1] == '\n'); // whole record lines
        for (&m.parts) |*p| p.clearRetainingCapacity();
        var at: usize = 0;
        while (at < all.len) {
            var end = std.mem.indexOfScalarPos(u8, all, at, '\n').? + 1;
            while (end < all.len and all[end] == ' ') {
                end = std.mem.indexOfScalarPos(u8, all, end, '\n').? + 1;
            }
            const rec = all[at..end];
            try m.parts[@intFromBool(isValue(rec))].appendSlice(m.gpa, rec);
            at = end;
        }
        assert(m.parts[0].items.len + m.parts[1].items.len == all.len);
        return .{ .tree = m.parts[0].items, .data = m.parts[1].items };
    }
};

/// Whether record `rec` sets a value of an existing node (not its place, order or class).
fn isValue(rec: []const u8) bool {
    assert(rec.len > 0);
    assert(rec[rec.len - 1] == '\n');
    assert(rec[0] != ' '); // a record starts at its keyword
    var it = std.mem.tokenizeScalar(u8, rec, ' ');
    if (!std.mem.eql(u8, it.next() orelse "", "set")) return false;
    _ = it.next() orelse return false;
    const prop = ui.Prop.parse(it.next() orelse return false) orelse return false;
    return prop != .style;
}

/// Rebuilds `m`'s contribution from `e` and `in`; `scratch` is the frame's arena.
pub fn present(e: *const Editor, in: Inputs, m: *Model, scratch: Allocator) Error!void {
    m.out.clearRetainingCapacity();
    const w = &m.out.writer;
    try docs.contribute(w, scratch, e); // 1. the docs page
    try layoutView(w, scratch, e); // before its half is placed
    try work.contribute(w, e); // 2. the halves and their view strips
    try firstSteps(w, scratch, e, in);
    if (e.activeKind()) |kind| {
        const u: kind_block.Ui = .{ .tables = in.tables, .strings = in.strings };
        try kind_block.write(w, &m.kind, m.gpa, e, u, kind);
    }
    try cell_panel.contribute(w, scratch, e); // 4. the cell panel
    try w.writeAll(GDS_ITEM);
    try shellPanes(w, scratch, e);
    if (e.docks.isOpen("checks")) try checks.contribute(w, &m.checks, m.gpa, e);
    try settings.contribute(w, scratch, e);
    try updates.contribute(w, e);
    try notice(w, e);
    try visual_diff.contribute(w, scratch, e);
    try props_form.contribute(w, scratch, &e.form);
    if (has(in, "tabs")) try guest.write(w, scratch, e, in.user);
    if (has(in, "status")) try status(w, scratch, e, in);
    try integration(w, scratch, e);
    try parity.contribute(w, e);
    try trust.contribute(w, e);
    if (e.dialogs.open == .palette) try palette.contribute(w, &e.palette);
    if (e.chat.flow and has(in, "menu.simulation")) try w.writeAll(GATE_ITEM);
    const chat = e.docks.isOpen("agent") and e.chat.pane.items.len > 0;
    if (chat) try w.writeAll(e.chat.pane.items);
    try docks(w, scratch, e, in, if (chat) "agent" else "");
    assert(m.text().len > 0);
    assert(m.text()[m.text().len - 1] == '\n'); // whole record lines
}

/// The Tools menu's KLayout item.
const GDS_ITEM = "node tools.layout_open item\n  parent menu.tools\n" ++
    "  label \"Open layout in KLayout\"\n  command layout.open\n";

/// The Simulation menu's design-flow item, while the harness runs: the person's, never the agent's.
const GATE_ITEM = "node gate.add_block item\n  parent menu.simulation\n" ++
    "  label \"Add as a design-flow block\"\n  command gate.add_block\n";

/// Whether the composed UI has node `id`.
fn has(in: Inputs, id: []const u8) bool {
    const sym = in.strings.find(id) orelse return false;
    return in.tables.nodes.find(sym) != null;
}

/// 5. The Explorer, Search and Results panes while shown.
fn shellPanes(w: *Writer, a: Allocator, e: *const Editor) Error!void {
    const start = w.end;
    if (e.docks.isOpen("explorer")) try explorer.contribute(w, a, e);
    if (e.docks.isOpen("search")) try explorer.search(w, a, e);
    if (e.docks.isOpen("results")) try results.contribute(w, a, e);
    assert(w.end >= start); // records are appended, never removed
}

/// What a person can do with an empty schematic, over it: each step an item, so with its key.
fn firstSteps(w: *Writer, a: Allocator, e: *const Editor, in: Inputs) Error!void {
    if (e.g.tool != .idle or e.dialogs.open != .none) return;
    if (!editor.work_cmd.onScreen(e, .canvas) or !has(in, "canvas")) return;
    const h, const view = e.active() orelse return;
    if (view != .schematic) return;
    const d = e.project.doc(h) orelse return;
    if (d.kind != .shcomp or e.project.stages(h).len > 0) return;
    inline for (.{ .instances, .wires, .labels, .ports, .texts, .shapes }) |t| {
        if (@field(d, @tagName(t)).len > 0) return;
    }
    const steps = [_][2][]const u8{
        .{ "Insert a part", "tools.insert_symbol" },
        .{ "Draw a wire", "tools.insert_wire" },
        .{ "Open a cell", "file.open" },
        .{ "Ask your agent", "view.toggle_right" },
        .{ "Find any command", "view.palette" },
    };
    try records.node(w, "canvas.start", "panel", "canvas");
    try records.attr(w, "style", "canvas-start");
    try records.attr(w, "value", "middle");
    const lit = editor.theme_cmd.shownSheet(e);
    for (steps, 0..) |x, i| {
        try records.node(w, try fmt(a, "canvas.start.{d}", .{i}), "item", "canvas.start");
        try records.attr(w, "label", x[0]);
        try records.attr(w, "command", x[1]);
        // The sheet they stand on is light or dark on its own.
        try records.attr(w, "style", if (lit) "canvas-start-lit" else "canvas-start-step");
    }
}

/// The Layout view while it is on screen, with the name of the project's kit.
fn layoutView(w: *Writer, a: Allocator, e: *const Editor) Error!void {
    if (!editor.work_cmd.onScreen(e, .layout)) return;
    const sets = e.project.manifest.sets;
    const kit = try setup.kit(a, e.session.root, sets, e.sim.rig.env);
    try layout_pane.contribute(w, a, e, switch (kit) {
        .ok => |k| k.name,
        .err => "",
    });
}

/// 5. The status bar's segments after the message; an empty segment is removed.
fn status(w: *Writer, a: Allocator, e: *const Editor, in: Inputs) Error!void {
    const start = w.end;
    var hs: std.ArrayList(doc.open.DocHandle) = .empty;
    try e.project.handles(a, &hs);
    assert(hs.items.len <= doc.open.DOCS_MAX);
    var staged: usize = 0;
    for (hs.items) |h| staged += e.project.stages(h).len;
    const files = e.explorer.agent.paths.items.len;
    const agent: []const u8 = switch (e.chat.unseen) {
        .nothing => "",
        .works => "The agent works…",
        .waits => "The agent waits for your answer",
        .done => "The agent has answered",
    };
    const segments = [_]struct { []const u8, []const u8 }{
        .{ "status.agent", agent },
        .{ "status.changes", try changes(a, e) },
        .{ "status.staged", if (staged > 0) try fmt(a, "staged: {d}", .{staged}) else "" },
        .{ "status.pdk", in.pdk },
        .{ "activity.agent.count", if (files > 0) try fmt(a, "{d}", .{files}) else "" },
        .{ "status.host", if (in.ssh_host.len > 0) try fmt(a, "ssh {s}", .{in.ssh_host}) else "" },
    };
    for (segments) |s| {
        if (s[1].len == 0) {
            try w.print("remove {s}\n", .{s[0]});
            continue;
        }
        try w.print("set {s} label ", .{s[0]});
        try records.quote(w, s[1]);
        try w.writeByte('\n');
    }
    assert(w.end > start); // a line per segment
}

/// What the drawing shows of the changes since the last commit; empty when there are none.
fn changes(a: Allocator, e: *const Editor) Allocator.Error![]const u8 {
    const v = &e.visual;
    if (v.key != null) {
        if (!v.theirs() or v.diff.len() == 0) return "";
        const n = editor.visual_cmd.text.tally(&v.diff);
        return fmt(a, "Changes: {s}", .{try editor.visual_cmd.text.counted(a, n)});
    }
    const h, _ = e.active() orelse return "";
    for (v.compares.items) |c| if (c.doc.eql(h)) return "Changes hidden";
    return "";
}

/// 5. The text tab and the two check marks.
fn integration(w: *Writer, a: Allocator, e: *const Editor) Error!void {
    const start = w.end;
    if (e.session.tabs.textView()) |v| try text_tab.contribute(w, a, v);
    try w.print("set simulation.show_netlist_after_netlist_command checked {d}\n", .{
        @intFromBool(e.flags.show_netlist),
    });
    try w.print("set waves.op_annotate checked {d}\n", .{@intFromBool(e.flags.op_on)});
    assert(w.end > start);
}

/// 7. The docks (last: they re-parent the panes' content written above): each dock's head
/// and pane, then the icon bar's and View menu's check marks. `filled` names a pane that draws its
/// own head (the chat), or is empty: over it stand only the tabs of a dock it shares.
fn docks(
    w: *Writer,
    a: Allocator,
    e: *const Editor,
    in: Inputs,
    filled: []const u8,
) Error!void {
    const d = &e.docks;
    const start = w.end;
    assert(filled.len == 0 or d.isOpen(filled));
    for (std.enums.values(Dock)) |dock| {
        const dn = @tagName(dock);
        const id = d.shown(dock) orelse "";
        if (titleOf(e.panes, id) == null or d.dockOf(e.panes, id) != dock) {
            try w.print("remove dock.{s}\n", .{dn});
            continue;
        }
        const own = std.mem.eql(u8, id, filled);
        if (!own or try shares(a, e, in, dock)) try dockHead(w, a, e, in, dock);
        for (panes.docks.NOTES) |note| if (!own and std.mem.eql(u8, note[0], id)) {
            try w.print("node {s}.pane panel\n  style dock-pane\n", .{id});
            try w.print("node {s}.note prose\n  parent {s}.pane\n  value ", .{ id, id });
            try records.quote(w, note[1]);
            try w.writeAll("\n  style dock-note\n");
        };
        try w.print("set {s}.pane parent dock.{s}\n", .{ id, dn });
    }
    // A page covers the panes: its own icon is lit instead of theirs.
    const page: []const u8 = switch (e.dialogs.open) {
        .settings => "settings",
        .store, .grants => "packages",
        else => "",
    };
    for (e.panes) |p| {
        const on = page.len == 0 and d.isOpen(p.id);
        try w.print("set activity.{s} checked {d}\n", .{ p.id, @intFromBool(on) });
    }
    for ([_][]const u8{ "settings", "packages" }) |id| {
        const on = std.mem.eql(u8, id, page);
        try w.print("set activity.{s} checked {d}\n", .{ id, @intFromBool(on) });
    }
    for (std.enums.values(Dock)) |dock| {
        // The right one's item is the agent's, wherever that is docked.
        const on = @intFromBool(if (dock == .right) d.isOpen("agent") else d.shown(dock) != null);
        try w.print("set view.toggle_{s} checked {d}\n", .{ @tagName(dock), on });
    }
    assert(w.end > start); // every dock writes a line
}

/// Whether several panes dock at `dock` and one of them has no icon in the icon bar: then only tabs
/// on the dock's head lead from one to another.
fn shares(a: Allocator, e: *const Editor, in: Inputs, dock: Dock) Error!bool {
    var n: usize = 0;
    var bare = false;
    for (e.panes) |p| {
        if (e.docks.dockOf(e.panes, p.id) != dock) continue;
        n += 1;
        bare = bare or !has(in, try fmt(a, "activity.{s}", .{p.id}));
    }
    return n > 1 and bare;
}

/// The word over the drawing, at its foot; a window that shows no drawing has the status line's.
fn notice(w: *Writer, e: *const Editor) Error!void {
    const said = e.notice.text.items;
    if (said.len == 0 or !editor.work_cmd.onScreen(e, .canvas)) return;
    const bad = e.notice.bad;
    try records.node(w, "notice", "toolbar", "canvas");
    try w.print("  style {s}\n", .{if (bad) "notice-bad" else "notice"});
    try records.label(w, "notice.text", "notice", said, "notice-text");
}

/// The head of `dock` over the pane it shows: its title or the tabs, and the pane's menu.
fn dockHead(w: *Writer, a: Allocator, e: *const Editor, in: Inputs, dock: Dock) Error!void {
    const id = e.docks.shown(dock).?;
    const title = titleOf(e.panes, id).?;
    assert(e.docks.dockOf(e.panes, id) == dock);
    const dn = @tagName(dock);
    try w.print("node dock.{s}.bar panel\n  parent dock.{s}\n", .{ dn, dn });
    try w.writeAll("  style dock-bar\n  order -1\n");
    if (dock == .bottom or try shares(a, e, in, dock)) {
        for (e.panes) |p| {
            if (e.docks.dockOf(e.panes, p.id) != dock) continue;
            try w.print("node dock.{s}.tab.{s} button\n", .{ dn, p.id });
            try w.print("  parent dock.{s}.bar\n  label ", .{dn});
            try records.quote(w, try std.ascii.allocUpperString(a, p.title));
            try w.print("\n  command view.pane.{s}\n  checked {d}\n  style dock-tab\n", .{
                p.id,
                @intFromBool(std.mem.eql(u8, p.id, id)),
            });
        }
    } else {
        try w.print("node dock.{s}.title label\n  parent dock.{s}.bar\n  label ", .{ dn, dn });
        try records.quote(w, try std.ascii.allocUpperString(a, title));
        try w.writeAll("\n  style dock-title\n");
    }
    try w.print("node dock.{s}.spacer panel\n  parent dock.{s}.bar\n  style spacer\n", .{ dn, dn });
    try w.print("node dock.{s}.more button\n  parent dock.{s}.bar\n  label \"···\"\n" ++
        "  command view.pane_menu.{s}\n  tooltip ", .{ dn, dn, id });
    try records.quote(w, try std.fmt.allocPrint(a, "Move or close {s}", .{title}));
    try w.writeAll("\n  style dock-button\n");
}

fn titleOf(ps: []const panes.docks.Pane, id: []const u8) ?[]const u8 {
    if (id.len == 0) return null;
    for (ps) |p| if (std.mem.eql(u8, p.id, id)) return p.title;
    return null;
}

test {
    _ = text_tab;
    std.testing.refAllDecls(@This());
    // A test binary that links `config` references its Lua exports (see entity/tool).
    std.testing.refAllDecls(@import("../../entity/config/config.zig").Config);
    _ = records;
    _ = parity;
    _ = kind_block;
    _ = explorer;
    _ = results;
    _ = checks;
    _ = settings;
    _ = docs;
    _ = cell_panel;
    _ = trust;
    _ = layout_pane;
    _ = @import("test/checks_test.zig");
    _ = @import("test/view_state_test.zig");
    _ = @import("test/docs_test.zig");
    _ = @import("test/cell_test.zig");
    _ = @import("test/settings_test.zig");
    _ = @import("test/tools_test.zig");
    _ = palette;
    _ = state_rows;
    _ = state_snapshot;
    _ = guest;
    _ = @import("test/present_test.zig");
    _ = @import("test/layout_pane_test.zig");
    _ = @import("test/form_test.zig");
}
