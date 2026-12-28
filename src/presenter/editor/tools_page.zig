//! Settings → Agent's tools: what the agent may do, in words. Two lists and a third when packages
//! add tools, under the settings dialog's `list` frame: each effect with its default verdict
//! (freely, asks you, never), then the tools as an agent is offered them (`families.zig`), each
//! with the question it answers and its strictest verdict. Read-only: the person's rules file
//! changes a verdict, the page says where it is. The search box filters the tools. Pure: the
//! tables and `Editor.tools_dyn` in, records out; only ordinary ids and `settings-*` styles, so
//! a theme restyles it.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const families = @import("../../entity/agent/families.zig");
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
    .view = "Shows you something in the window",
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

/// Appends the page under `dialog.settings.list` (the dialog is open on it).
pub fn contribute(w: *Writer, a: Allocator, e: *const Editor) Error!void {
    assert(e.dialogs.open == .settings);
    const query = e.settings.query;
    var n: usize = 0;
    if (query.len == 0) {
        try head(w, a, &n, "What the agent may do");
        try hint(w, a, &n, "Ask mode lets it only read. A line `allow`, `ask` or `deny` and " ++
            "a tool's name in `~/.local/state/schemify/prompt/tools.rules` changes what is " ++
            "below; a project's `.schemify/rules/tools.rules` can only make it stricter.");
        for (std.enums.values(Effect)) |ef| try effectRow(w, a, &n, ef, e);
    }
    try head(w, a, &n, "Its tools");
    var shown = try toolRows(w, a, &n, query, &families.FAMILIES);
    if (e.tools_dyn) |d| {
        const rows = try a.alloc(Tool, d.rows.len);
        for (rows, 0..) |*r, i| r.* = d.rows.get(i);
        const more = try families.added(a, rows);
        if (more.len > 0) try head(w, a, &n, "Tools your packages add");
        shown += try toolRows(w, a, &n, query, more);
    }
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

/// A row for each family `query` finds; how many.
fn toolRows(
    w: *Writer,
    a: Allocator,
    n: *usize,
    query: []const u8,
    list: []const families.Family,
) Error!usize {
    const pol: policy.Policy = .{};
    var shown: usize = 0;
    for (list) |*f| {
        const says = if (f.lead.len > 0) f.lead else families.member(f, "").?.line();
        if (!matches(query, f.name) and !matches(query, says)) continue;
        var worst: Verdict = .allow;
        for (f.members) |m| {
            const v = policy.decide(families.rowOf(m), .agent, &pol, .{}).verdict;
            if (@backingInt(v) > @backingInt(worst)) worst = v;
        }
        try line(w, a, n, worst, f.name, says);
        shown += 1;
    }
    assert(shown <= list.len);
    return shown;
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
    const parts = [_]struct { text: []const u8, style: []const u8 }{
        .{ .text = word, .style = if (v == .allow) "settings-free" else "settings-asks" },
        .{ .text = name, .style = "settings-key" },
        .{ .text = says, .style = "settings-says" },
    };
    for (parts, 0..) |p, k| {
        if (p.text.len == 0) continue;
        const cid = try std.fmt.allocPrint(a, "{s}.{d}", .{ id, k });
        try rec.node(w, cid, "label", id);
        try rec.attr(w, "label", p.text);
        try rec.attr(w, "style", p.style);
    }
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
