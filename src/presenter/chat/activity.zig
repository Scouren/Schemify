//! The right drawer: the background tasks, with a search over them, opened by the header's last
//! icon (`interactor/chat/activity.zig`). A task's row opens what it said. Pure: the list in,
//! records out.

const std = @import("std");
const assert = std.debug.assert;
const rec = @import("../editor/contribution.zig").records;
const harness = @import("../../entity/harness/harness.zig");
const icons = @import("icons.zig");
const view = @import("chat.zig");
const Writer = std.Io.Writer;
const Task = harness.tasks.Task;
const d = "dialog.chat_activity";
const list = d ++ ".rows";

/// The query and selected job in the current conversation.
pub const State = struct {
    query: []const u8 = "",
    task: ?u32 = null,
    /// Every settled task is listed.
    all: bool = false,
};

fn contains(s: []const u8, query: []const u8) bool {
    return query.len == 0 or std.ascii.findIgnoreCase(s, query) != null;
}

fn hasTask(t: *const Task, query: []const u8) bool {
    var id: [20]u8 = undefined;
    return contains(t.tool, query) or contains(@tagName(t.state), query) or
        contains(t.progress(), query) or contains(view.print(&id, "t{d}", .{t.id}), query);
}

/// The first task the drawer shows for `q`.
pub fn first(tasks: *const harness.tasks.Tasks, q: []const u8) ?u32 {
    const rows = tasks.rows.items;
    var k = rows.len;
    while (k > 0) {
        k -= 1;
        if (hasTask(&rows[k], q)) return rows[k].id;
    }
    return null;
}

/// A drawer's search field `<dialog>.search`, its magnifier in the box before it.
pub fn search(
    w: *Writer,
    comptime dialog: []const u8,
    parent: []const u8,
    hint: []const u8,
    query: []const u8,
) Writer.Error!void {
    assert(hint.len > 0);
    const box = dialog ++ ".searchbox";
    const wide = parent.len > dialog.len; // beside another node: it takes the row's rest
    try view.node(w, box, "panel", parent, if (wide) "chat-search-wide" else "chat-search");
    try view.node(w, dialog ++ ".lens", "label", box, "chat-chev");
    try rec.attr(w, "icon", icons.ICON_SEARCH);
    try view.node(w, dialog ++ ".search", "text_input", box, "chat-search-text");
    try rec.attr(w, "value", query);
    try rec.attr(w, "label", hint);
    try rec.attr(w, "input", "agent.history");
    try rec.attr(w, "command", "agent.pick");
}

/// Settled tasks listed before "See all".
const SETTLED_MAX = 4;

/// The drawer: the search and what closes it, then the tasks that match, under how many there are
/// in all.
pub fn draw(w: *Writer, in: view.Inputs, state: State) Writer.Error!void {
    assert(in.gate == .open);
    try w.writeAll("node " ++ d ++ " dialog\n  label \"Background tasks\"\n" ++
        "  style chat-activity-drawer\n");
    try view.node(w, d ++ ".head", "panel", d, "chat-activity-head");
    try search(w, d, d ++ ".head", "Search tasks", state.query);
    try view.icon(w, d ++ ".close", d ++ ".head", "Close", icons.ICON_BAD, "dialog.close");
    try view.node(w, d ++ ".body", "scroll", d, "chat-history-list");
    try view.node(w, list, "panel", d ++ ".body", "chat-history-rows");
    if (try taskRows(w, in, state) > 0) return;
    const msg = if (state.query.len == 0) "No background tasks" else "No matches";
    try view.label(w, d ++ ".none", list, "palette-empty", msg);
}

/// A list's name and how many it has.
fn heading(w: *Writer, comptime name: []const u8, text: []const u8, n: usize) Writer.Error!void {
    assert(n > 0);
    var buf: [20]u8 = undefined;
    const id = d ++ "." ++ name;
    try view.node(w, id, "panel", list, "chat-work-top");
    try view.label(w, id ++ ".text", id, "chat-nav-note", text);
    try view.label(w, id ++ ".count", id, "chat-badge", view.print(&buf, "{d}", .{n}));
}

/// The tasks that match, newest first: each that runs, and of the others the first few until the
/// person wants them all or looks for one. How many.
fn taskRows(w: *Writer, in: view.Inputs, state: State) Writer.Error!usize {
    const jobs = if (in.tasks) |t| t.rows.items else &.{};
    assert(in.gate == .open);
    var n: usize = 0;
    var settled: usize = 0;
    var k = jobs.len;
    while (k > 0) {
        k -= 1;
        if (!hasTask(&jobs[k], state.query)) continue;
        if (n == 0) try heading(w, "jobs", "Background tasks", jobs.len);
        n += 1;
        settled += @intFromBool(jobs[k].state != .running);
        const past = settled > SETTLED_MAX and jobs[k].state != .running;
        if (past and !state.all and state.query.len == 0 and state.task != jobs[k].id) continue;
        try taskRow(w, in, &jobs[k], state.task == jobs[k].id);
    }
    if (settled <= SETTLED_MAX or state.all or state.query.len > 0) return n;
    try view.node(w, d ++ ".all", "button", list, "chat-work-all");
    try rec.attr(w, "label", "See all");
    try rec.attr(w, "command", "agent.history.all");
    return n;
}

/// A row: whether it is the one shown, its mark, its words, and the command it runs.
const Line = struct {
    on: bool,
    icon: []const u8,
    name: []const u8,
    note: []const u8,
    go: []const u8,
};

fn row(w: *Writer, id: []const u8, l: Line) Writer.Error!void {
    assert(l.name.len > 0);
    var buf: [64]u8 = undefined;
    try view.node(w, id, "panel", list, if (l.on) "chat-work-on" else "chat-work-row");
    try rec.attr(w, "tooltip", l.name);
    try rec.attr(w, "command", l.go);
    try view.node(w, view.print(&buf, "{s}.mark", .{id}), "label", id, "chat-chev");
    try rec.attr(w, "icon", l.icon);
    const text = view.print(&buf, "{s}.name", .{id});
    try view.label(w, text, id, if (l.on) "chat-past-title-on" else "chat-past-title", l.name);
    try view.label(w, view.print(&buf, "{s}.note", .{id}), id, "chat-past-when", l.note);
}

fn taskRow(w: *Writer, in: view.Inputs, job: *const Task, selected: bool) Writer.Error!void {
    assert(job.tool.len > 0);
    var id_buf: [40]u8 = undefined;
    var buf: [96]u8 = undefined;
    const id = view.print(&id_buf, d ++ ".t{d}", .{job.id});
    const go = view.print(&buf, "agent.history.task{d}", .{job.id});
    const icon = switch (job.state) {
        .running => icons.ICON_BUSY,
        .done => icons.ICON_CHECK_CIRCLE,
        .failed, .cancelled => icons.ICON_ERROR,
    };
    const note = if (job.state == .running) job.progress() else @tagName(job.state);
    try row(w, id, .{ .on = selected, .icon = icon, .name = job.tool, .note = note, .go = go });
    if (job.state == .running) {
        // The same as Stop on the call's line in the log.
        const stop = view.print(&buf, "agent.drop.t{d}", .{job.id});
        var stop_id: [48]u8 = undefined;
        const at = view.print(&stop_id, "{s}.stop", .{id});
        try view.node(w, at, "button", id, "chat-icon-sm");
        try rec.attr(w, "label", "Cancel");
        try rec.attr(w, "icon", icons.ICON_BAD);
        try rec.attr(w, "tooltip", "Cancel this task");
        try rec.attr(w, "command", stop);
    }
    if (!selected) return;
    const text = view.print(&buf, "Task t{d}", .{job.id});
    try view.label(w, d ++ ".id", list, "chat-work-note", text);
    if (job.progress().len != 0) {
        try view.label(w, d ++ ".progress", list, "chat-work-note", job.progress());
    }
    const rows = in.rows orelse return;
    for (rows.rows.items(.task), 0..) |task, i| {
        if (task != job.id) continue;
        // The transcript carries the disclosure-filtered result already visible to this user.
        const detail = rows.detailOf(@intCast(i));
        if (detail.len > 0) {
            var n = @min(detail.len, 2048);
            while (n < detail.len and n > 0 and detail[n] & 0xc0 == 0x80) n -= 1;
            try view.node(w, d ++ ".detail", "prose", list, "chat-detail-code");
            try rec.attr(w, "value", detail[0..n]);
            if (n < detail.len) {
                const more = "Full result in the conversation";
                try view.label(w, d ++ ".more", list, "chat-work-note", more);
            }
        }
        return;
    }
}
