//! Settings → Agent's tools: what the agent may do, in words. Two lists and a third when packages
//! add tools, under the settings dialog's `list` frame: each effect with its default verdict
//! (freely, asks you, never), then the tools as an agent is offered them (`families.zig`), each
//! with what it does and its strictest verdict, then each package with the names of its own. What
//! a tool's row tells the agent is written for a program and is not shown. Read-only: a rules file
//! changes a verdict (README, "Your own agent"). The search box filters the tools. Pure: the tables
//! and `Editor.tools_dyn` in, records out; only ordinary ids and `settings-*` styles, so a theme
//! restyles it.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const families = @import("../../entity/agent/families.zig");
const mcp = @import("../../entity/agent/mcp.zig");
const toolcenter = @import("../../entity/toolcenter/toolcenter.zig");
const editor = @import("../../interactor/commands/editor.zig");
const rec = @import("records.zig");
const Editor = editor.Editor;
const Tool = toolcenter.Tool;
const Effect = toolcenter.Effect;
const Verdict = toolcenter.policy.Verdict;
const policy = toolcenter.policy;

const LIST = "dialog.settings.list";

/// A presenter's error: the writer's or the scratch arena's.
pub const Error = Writer.Error || Allocator.Error;

/// What each effect is, for the person.
const SAYS = std.enums.EnumArray(Effect, []const u8).init(.{
    .read = "Reads circuits, netlists, results and the project's text files",
    .view = "Opens a cell, a panel or a page in the window",
    .stage = "Stages a change, which you accept or reject",
    .spawn = "Runs a simulator, a layout check or a search for sizes",
    .writes = "Writes a file that is not a design",
    .leaves = "Runs one of the editor's commands, or reaches past the project",
    .settings = "Changes a setting",
    .install = "Installs, updates or removes a package",
    .exec = "Runs Python it wrote",
    .commit = "Accepts its own change, or saves a design",
    .consent = "Answers a question that is put to you",
});

/// What each of the app's tools does, for the person, in the order of `families.FAMILIES`.
const DOES = [families.FAMILIES.len][2][]const u8{
    .{ "netlist_read", "Reads a cell or a bench as a netlist" },
    .{ "netlist_stage", "Proposes a changed circuit" },
    .{ "edit_stage", "Proposes changes of a bench, a cell's parameters or a script" },
    .{ "sim_run", "Simulates a bench" },
    .{ "sim_search", "Searches for sizes that meet a bench's specs" },
    .{ "job", "Waits for long work, or stops it" },
    .{ "results_read", "Reads what a run measured" },
    .{ "device_op", "Reads the operating point and the noise of a run's devices" },
    .{ "waves_measure", "Measures a run's waveforms" },
    .{ "pdk_devices", "Looks up the devices of your kits" },
    .{ "gate_check", "Has Schemify check a finished block" },
    .{ "editor_state", "Sees what is open, selected and proposed in the window" },
    .{ "layout_check", "Checks a cell's layout" },
    .{ "editor_show", "Shows you something in the window, or takes a picture of it" },
    .{ "command_run", "Runs any other command of the window" },
    .{ "netlist_files", "Writes and translates netlist files" },
    .{ "topology", "Looks up proven circuits" },
    .{ "store", "Finds and installs packages, simulators and kits" },
    .{ "python", "Runs Python with Schemify's own packages" },
    .{ "skill_read", "Reads the skills you keep" },
};

comptime {
    for (DOES, families.FAMILIES) |d, f| assert(std.mem.eql(u8, d[0], f.name));
}

/// Appends the page under `dialog.settings.list` (the dialog is open on it).
pub fn contribute(w: *Writer, a: Allocator, e: *const Editor) Error!void {
    assert(e.dialogs.open == .settings);
    const query = e.settings.query;
    var n: usize = 0;
    if (query.len == 0) {
        try head(w, a, &n, "What the agent may do");
        try hint(w, a, &n, "In Ask mode it only reads. In Agent mode:");
        for (std.enums.values(Effect)) |ef| try effectRow(w, a, &n, ef, e);
    }
    try head(w, a, &n, "Its tools");
    var shown: usize = 0;
    for (DOES, &families.FAMILIES) |d, *f| {
        if (!matches(query, d[0]) and !matches(query, d[1])) continue;
        var worst: Verdict = .allow;
        for (f.members) |m| worst = stricter(worst, families.rowOf(m));
        try line(w, a, &n, worst, d[0], d[1]);
        shown += 1;
    }
    if (e.tools_dyn) |d| shown += try packageRows(w, a, &n, query, d);
    if (shown == 0) try hint(w, a, &n, "No tool matches.");
}

/// One effect: its default verdict; Python's is option `agent_python`'s.
fn effectRow(w: *Writer, a: Allocator, n: *usize, ef: Effect, e: *const Editor) Error!void {
    const python = if (e.cfg) |c| c.table.opts.agent_python else 0;
    const v = if (ef == .exec and python == 0) .deny else usual(ef);
    try line(w, a, n, v, "", SAYS.get(ef));
}

/// What `policy.decide` says of a call of the agent with effect `ef` when no rule names it.
fn usual(ef: Effect) Verdict {
    return switch (ef) {
        .commit, .consent => .deny,
        .settings, .install, .writes, .leaves, .exec => .ask,
        .read, .view, .stage, .spawn => .allow,
    };
}

/// A row for each package that adds tools `query` finds, with their names; how many.
fn packageRows(
    w: *Writer,
    a: Allocator,
    n: *usize,
    query: []const u8,
    d: *const toolcenter.Dynamic,
) Error!usize {
    var shown: usize = 0;
    for (d.pkgs.items) |p| {
        var worst: Verdict = .allow;
        var names: std.ArrayList(u8) = .empty;
        for (0..d.rows.len) |i| {
            const t = d.rows.get(i);
            if (t.source != .package or t.source.package != p.id or !mcp.offered(&t)) continue;
            worst = stricter(worst, &t);
            const dot = std.mem.indexOfScalar(u8, t.name, '.');
            const own = if (dot) |x| t.name[x + 1 ..] else t.name;
            const before = if (names.items.len > 0) ", " else "Its tools: ";
            try names.print(a, "{s}{s}", .{ before, own });
        }
        std.mem.replaceScalar(u8, names.items, '_', ' ');
        if (names.items.len == 0) continue;
        if (!matches(query, p.who.name) and !matches(query, names.items)) continue;
        if (shown == 0) try head(w, a, n, "Tools your packages add");
        try line(w, a, n, worst, p.who.name, names.items);
        shown += 1;
    }
    return shown;
}

/// The stricter of `v` and what the policy says of a call of `t` by the agent.
fn stricter(v: Verdict, t: *const Tool) Verdict {
    const own = policy.decide(t, .agent, &.{}, .{}).verdict;
    return if (@backingInt(own) > @backingInt(v)) own else v;
}

fn matches(query: []const u8, text: []const u8) bool {
    return query.len == 0 or std.ascii.findIgnoreCase(text, query) != null;
}

/// A row: the verdict (blue when it is free), a tool's name, and what it is.
fn line(
    w: *Writer,
    a: Allocator,
    n: *usize,
    v: Verdict,
    name: []const u8,
    says: []const u8,
) Error!void {
    assert(says.len > 0);
    const id = try std.fmt.allocPrint(a, "dialog.settings.tools.{d}", .{n.*});
    n.* += 1;
    try rec.panel(w, id, LIST, "settings-toolrow");
    const word = switch (v) {
        .allow => "Freely",
        .ask => "Asks you",
        .deny => "Never",
    };
    const free = if (v == .allow) "settings-free" else "settings-asks";
    try rec.label(w, try std.fmt.allocPrint(a, "{s}.0", .{id}), id, word, free);
    if (name.len > 0) {
        try rec.label(w, try std.fmt.allocPrint(a, "{s}.1", .{id}), id, name, "settings-tool");
    }
    try rec.node(w, try std.fmt.allocPrint(a, "{s}.2", .{id}), "prose", id); // it may be long
    try rec.attr(w, "value", says);
    try rec.attr(w, "style", "settings-says");
}

fn head(w: *Writer, a: Allocator, n: *usize, text: []const u8) Error!void {
    try labelled(w, a, n, text, "label", "settings-section");
}

fn hint(w: *Writer, a: Allocator, n: *usize, text: []const u8) Error!void {
    try labelled(w, a, n, text, "prose", "settings-note");
}

fn labelled(
    w: *Writer,
    a: Allocator,
    n: *usize,
    text: []const u8,
    kind: []const u8,
    style: []const u8,
) Error!void {
    const id = try std.fmt.allocPrint(a, "dialog.settings.tools.{d}", .{n.*});
    n.* += 1;
    try rec.node(w, id, kind, LIST);
    try rec.attr(w, if (std.mem.eql(u8, kind, "prose")) "value" else "label", text);
    try rec.attr(w, "style", style);
}

test "the page says of an effect what the policy decides for each row that has it" {
    const pol: policy.Policy = .{};
    for (&toolcenter.table.CORE) |*t| {
        const v = policy.decide(t, .agent, &pol, .{}).verdict;
        std.testing.expectEqual(usual(t.effect), v) catch |err| {
            std.debug.print("{s}\n", .{t.name});
            return err;
        };
    }
}
