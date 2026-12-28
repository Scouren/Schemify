//! The tool calls of the log as UI records: a run of calls
//! shares one list; each is a line, "verb target summary" and a chevron, that a click opens to what
//! the call shows (`show.zig` projected it from the whole result) with the raw input and result
//! behind a line of their own; a failed one says why under its line. Reads that follow each
//! other fold into one line; a plan written is no line (`todo.zig`). Pure: rows in, records out.

const std = @import("std");
const assert = std.debug.assert;
const Writer = std.Io.Writer;
const harness = @import("../../entity/harness/harness.zig");
const chat = @import("../../entity/chat/port.zig");
const rec = @import("../editor/contribution.zig").records;
const toolcenter = @import("../../entity/toolcenter/toolcenter.zig");
const view = @import("chat.zig");
const icons = @import("icons.zig");
const rows = @import("rows.zig");
const todo = @import("todo.zig");

const Transcript = harness.transcript.Transcript;
const Tool = toolcenter.Tool;

/// Calls one list holds. The log builds only the lists on screen (`view/gui/tall.zig`), so a
/// list bounds what a long run of calls builds: a run in one list overflowed the frame. Before
/// a list was measured the log builds about 16 of them (its guess is a short row).
const LIST_MAX = 12;
/// Bytes of a failed call's first line drawn under it.
const WHY_MAX = 200;
/// Reads that fold: two or more. One is its own line.
const FOLD_MIN = 2;
/// The shortest thought that has a line, ms.
const THOUGHT_MIN = 5_000;

/// The walk over the rows, in order; `.{}` at any row that is no call.
pub const Walk = struct {
    /// The list panel the next call goes in (its first row); null: a new one.
    list: ?u32 = null,
    listed: u32 = 0,
    /// The run of reads the row is in, `fold..fold_end`, and how many lines it would have.
    fold: u32 = 0,
    fold_end: u32 = 0,
    lines: u32 = 0,
};

/// One call row: its transcript, index, what it calls and the tool's row (null: no core tool).
const Row = struct { r: *const Transcript, i: u32, k: rows.Called, t: ?*const Tool };

fn rowOf(r: *const Transcript, i: u32) Row {
    const k = rows.called(r, i);
    return .{ .r = r, .i = i, .k = k, .t = toolcenter.table.find(k.tool) };
}

/// Tool call row `i` of `r`.
pub fn step(
    w: *Writer,
    in: view.Inputs,
    r: *const Transcript,
    i: u32,
    at: *Walk,
) Writer.Error!void {
    assert(r.kindOf(i) == .step);
    const x = rowOf(r, i);
    if (i >= at.fold_end) {
        const run = runOf(x);
        at.fold = i;
        at.fold_end = run.end;
        at.lines = run.lines;
    }
    if (i == at.fold) if (thought(r, i)) |ms| {
        at.list = null;
        var buf: [32]u8 = undefined;
        var t_buf: [16]u8 = undefined;
        var said: [40]u8 = undefined;
        const whole = @divFloor(ms, 1000) * 1000;
        const text = view.print(&said, "Thought for {s}", .{took(&t_buf, whole)});
        const id = view.print(&buf, "agent.t{d}", .{i});
        try view.label(w, id, "agent.log", "chat-thought-line", text);
    };
    if (at.lines >= FOLD_MIN) {
        if (i == at.fold) try folded(w, in, r, at);
        if (!isOpen(in, chat.pane.FOLD + at.fold)) return;
    }
    if (todo.wrote(r, i)) return;
    var id_buf: [32]u8 = undefined;
    var list_buf: [32]u8 = undefined;
    try line(w, in, x, view.print(&id_buf, "agent.r{d}", .{i}), try listOf(w, at, i, &list_buf));
    // An open call ends its list: its card can be taller than the pane.
    if (isOpen(in, i)) at.list = null;
}

/// The list call or fold `i` goes in, a new one when the last is full.
fn listOf(w: *Writer, at: *Walk, i: u32, buf: *[32]u8) Writer.Error![]const u8 {
    assert(at.listed <= LIST_MAX);
    const new = at.list == null or at.listed == LIST_MAX;
    if (new) {
        at.list = i;
        at.listed = 0;
    }
    at.listed += 1;
    const id = view.print(buf, "agent.s{d}", .{at.list.?});
    if (new) try view.node(w, id, "panel", "agent.log", "chat-steps");
    return id;
}

/// The call's line, then what is open of it.
fn line(w: *Writer, in: view.Inputs, x: Row, id: []const u8, list: []const u8) Writer.Error!void {
    assert(std.mem.startsWith(u8, id, "agent.r"));
    const r, const i = .{ x.r, x.i };
    const state = r.rows.items(.state)[i];
    const open = isOpen(in, i);
    const show = r.showOf(i);
    var buf: [64]u8 = undefined;
    const verbs = if (x.t) |t| t.verbs else toolcenter.row.PLAIN_VERBS;
    try head(w, list, id, i);
    const says = verbs[@intFromBool(state != .running)];
    try view.label(w, view.print(&buf, "{s}.verb", .{id}), id, "chat-step-verb", says);
    var t_buf: [160]u8 = undefined;
    const about = if (show.target.len > 0) show.target else rows.target(x.t, x.k.args);
    const what = rows.visible(&t_buf, about);
    const name = if (what.len > 0) what else x.k.tool;
    try view.label(w, view.print(&buf, "{s}.name", .{id}), id, "chat-step-name", name);
    try rec.attr(w, "tooltip", x.k.tool);
    if (show.sum.len > 0 and state != .failed) {
        const node = view.print(&buf, "{s}.sum", .{id});
        try view.label(w, node, id, tone(show.sum), show.sum);
        try rec.attr(w, "tooltip", show.sum);
    }
    if (state == .failed) {
        const cancelled = r.rows.items(.cancelled)[i];
        // A failed call's summary is what kind of error it was (`job_rows.end`).
        const word = if (cancelled) "cancelled" else if (show.sum.len > 0) show.sum else "failed";
        try view.label(w, view.print(&buf, "{s}.metric", .{id}), id, "chat-step-bad", word);
    }
    if (state == .running) {
        try going(w, in, r, i, id);
        try timed(w, in, r, i, id, id);
    }
    if (state == .failed and again(x.t)) {
        const node = view.print(&buf, "agent.retry.{d}", .{i});
        var cmd: [32]u8 = undefined;
        try pill(w, id, node, "Retry", view.print(&cmd, "agent.pick.r{d}", .{i}));
        try rec.attr(w, "tooltip", "Asks the agent to make this call again");
    }
    try tail(w, id, open, state == .failed);
    if (state == .failed and !open) try why(w, list, id, x.k.result orelse "");
    if (open) try opened(w, in, x, list, id, show.body);
}

/// A running job: how far it is (a value of its node: a tick composes no tree) and its Stop. Any
/// other call says in its verb that it runs.
fn going(
    w: *Writer,
    in: view.Inputs,
    r: *const Transcript,
    i: u32,
    id: []const u8,
) Writer.Error!void {
    assert(r.rows.items(.state)[i] == .running);
    var buf: [64]u8 = undefined;
    const node = view.print(&buf, "{s}.metric", .{id});
    const task = r.rows.items(.task)[i];
    if (task == 0) return;
    const far = if (in.tasks) |x| x.progressOf(task) else "";
    try view.node(w, node, "label", id, "chat-step-metric");
    try rows.value(w, node, "label", if (far.len > 0) far else "running");
    var id_buf: [40]u8 = undefined;
    var cmd: [40]u8 = undefined;
    const stop = view.print(&id_buf, "agent.stop.t{d}", .{task});
    try pill(w, id, stop, "Stop", view.print(&cmd, "agent.drop.t{d}", .{task}));
    try rec.attr(w, "tooltip", "Stops this job; the agent goes on");
}

/// A small button of a call's line.
fn pill(w: *Writer, row: []const u8, id: []const u8, text: []const u8, cmd: []const u8) !void {
    assert(!std.mem.startsWith(u8, id, "core.")); // it consents to nothing
    assert(text.len > 0);
    try view.node(w, id, "button", row, "chat-step-act");
    try rec.attr(w, "label", text);
    try rec.attr(w, "command", cmd);
}

/// The style of a summary that begins with a verdict (`3 fail · 5 pass`, `pass · 2 reasons`).
fn tone(sum: []const u8) []const u8 {
    const word = std.mem.trimStart(u8, sum, "0123456789 ");
    const said = word[0 .. std.mem.indexOfAny(u8, word, " ·") orelse word.len];
    if (std.mem.eql(u8, said, "fail")) return "chat-step-bad";
    return if (std.mem.eql(u8, said, "pass")) "chat-step-ok" else "chat-step-metric";
}

/// Whether a failed call of `t` may be asked for again: a read, or a bench run. A write (what
/// stages, a search that stages its best point) is never.
fn again(t: ?*const Tool) bool {
    const x = t orelse return false;
    if (x.effect == .read) return true;
    const run = [_][]const u8{ "sim.run", "sim.sweep", "sim.mc" };
    for (run) |n| if (std.mem.eql(u8, x.name, n)) return true;
    return false;
}

/// The tool of failed call `i`, when Retry is offered for it.
pub fn retryable(r: *const Transcript, i: u32) ?[]const u8 {
    if (r.rows.items(.state)[i] != .failed) return null;
    const x = rowOf(r, i);
    return if (again(x.t)) x.t.?.name else null;
}

/// A line's panel: a click on it flips bit `toggle`.
fn head(w: *Writer, list: []const u8, id: []const u8, toggle: u32) Writer.Error!void {
    assert(id.len > 0);
    var buf: [48]u8 = undefined;
    try view.node(w, id, "panel", list, "chat-step");
    try rec.attr(w, "command", view.print(&buf, "agent.toggle.{d}", .{toggle}));
}

/// A line's end: a mark when it failed, and its chevron.
// tidy: allow-fn(bool-parameters) the line's two states, named at each call
fn tail(w: *Writer, id: []const u8, open: bool, failed: bool) Writer.Error!void {
    assert(id.len > 0);
    var buf: [64]u8 = undefined;
    if (failed) {
        try view.node(w, view.print(&buf, "{s}.state", .{id}), "label", id, "chat-step-bad");
        try rec.attr(w, "icon", icons.ICON_DOT);
    }
    try view.node(w, view.print(&buf, "{s}.arrow", .{id}), "label", id, "chat-chev");
    try rec.attr(w, "icon", if (open) icons.ICON_OPEN else icons.ICON_SHUT);
}

/// How long call `id` took, or runs by now (a value of its node: a tick composes no tree), in
/// `parent`.
fn timed(
    w: *Writer,
    in: view.Inputs,
    r: *const Transcript,
    i: u32,
    id: []const u8,
    parent: []const u8,
) Writer.Error!void {
    const cols = r.rows.slice();
    const start = cols.items(.start_ms)[i];
    const end = cols.items(.end_ms)[i];
    const running = cols.items(.state)[i] == .running;
    if (start <= 0 or (running and in.now_ms == 0) or (!running and end < start)) return;
    var buf: [64]u8 = undefined;
    const node = view.print(&buf, "{s}.time", .{id});
    try view.node(w, node, "label", parent, "chat-step-metric");
    var text: [16]u8 = undefined;
    const ms = @max(if (running) in.now_ms -| start else end - start, 0);
    if (running) return rows.value(w, node, "label", took(&text, @divFloor(ms, 1000) * 1000));
    // Nothing a person waited for.
    try rec.attr(w, "label", if (ms < 100) "" else took(&text, ms));
}

/// `ms` as a person reads it: `0.4 s`, `12 s`, `3:07`, `1:02:03`.
pub fn took(buf: *[16]u8, ms: i64) []const u8 {
    assert(ms >= 0);
    const s: u64 = @intCast(@divFloor(@min(ms, 359_999_000), 1000));
    if (ms < 10_000 and @mod(ms, 1000) != 0) {
        const tenths: u64 = @intCast(@divFloor(@mod(ms, 1000), 100));
        return view.print(buf, "{d}.{d} s", .{ s, tenths });
    }
    if (s < 60) return view.print(buf, "{d} s", .{s});
    if (s < 3600) return view.print(buf, "{d}:{d:0>2}", .{ s / 60, s % 60 });
    return view.print(buf, "{d}:{d:0>2}:{d:0>2}", .{ s / 3600, (s / 60) % 60, s % 60 });
}

/// Whether row `x` is a read that looks around: what it found is the next answer's business.
fn looks(x: Row) bool {
    const t = x.t orelse return false;
    if (t.effect != .read or std.mem.eql(u8, t.name, "check")) return false;
    return switch (t.group) {
        .discovery, .design, .edit, .elab, .files => true,
        .flow => std.mem.startsWith(u8, t.name, "t"), // todo.write, task.*
        else => false,
    };
}

/// The run of reads that begins at `x`: where it ends and how many lines it has (a plan none).
fn runOf(x: Row) struct { end: u32, lines: u32 } {
    var lines: u32 = @intFromBool(!todo.wrote(x.r, x.i));
    var end = x.i + 1;
    if (!looks(x)) return .{ .end = end, .lines = lines };
    while (end < x.r.len() and x.r.kindOf(end) == .step and looks(rowOf(x.r, end))) : (end += 1) {
        lines += @intFromBool(!todo.wrote(x.r, end));
    }
    assert(end <= x.r.len());
    return .{ .end = end, .lines = lines };
}

/// The first row of the folded run of reads row `i` is in; null: it has a line of its own.
pub fn foldOf(r: *const Transcript, i: u32) ?u32 {
    assert(i < r.len());
    if (r.kindOf(i) != .step or !looks(rowOf(r, i))) return null;
    var from = i;
    while (from > 0 and r.kindOf(from - 1) == .step and looks(rowOf(r, from - 1))) from -= 1;
    return if (runOf(rowOf(r, from)).lines >= FOLD_MIN) from else null;
}

/// How long the model thought before call `i`, ms: since what came before it in its turn ended.
/// Null when that is not known or not worth a line.
fn thought(r: *const Transcript, i: u32) ?i64 {
    const cols = r.rows.slice();
    const start = cols.items(.start_ms)[i];
    var k = i;
    // Bounded by the rows since the turn's last call.
    while (k > 0) : (k -= 1) switch (r.kindOf(k - 1)) {
        .step, .user => {
            const step_ = r.kindOf(k - 1) == .step;
            const end = if (step_) cols.items(.end_ms) else cols.items(.start_ms);
            const took_ms = start -| end[k - 1];
            return if (start > 0 and end[k - 1] > 0 and took_ms >= THOUGHT_MIN) took_ms else null;
        },
        .text, .note, .ask => if (r.kindOf(k - 1) == .ask) return null, // the person's time
    };
    return null;
}

/// The line of the run of reads `at`: how many files and other things, and what failed.
fn folded(w: *Writer, in: view.Inputs, r: *const Transcript, at: *Walk) Writer.Error!void {
    assert(at.lines >= FOLD_MIN);
    assert(at.lines <= at.fold_end - at.fold);
    var files: u32 = 0;
    var failed: u32 = 0;
    var first: ?u32 = null; // that failed
    var runs = false;
    for (at.fold..at.fold_end) |k| {
        if (todo.wrote(r, @intCast(k))) continue;
        const x = rowOf(r, @intCast(k));
        const about = x.t.?.ui.target;
        files += @intFromBool(std.mem.eql(u8, about, "path") or std.mem.eql(u8, about, "cell"));
        const state = r.rows.items(.state)[k];
        failed += @intFromBool(state == .failed);
        if (state == .failed and first == null) first = @intCast(k);
        runs = runs or state == .running;
    }
    var id_buf: [32]u8 = undefined;
    var list_buf: [32]u8 = undefined;
    const list = try listOf(w, at, at.fold, &list_buf);
    const id = view.print(&id_buf, "agent.f{d}", .{at.fold});
    const bit = chat.pane.FOLD + at.fold;
    try head(w, list, id, bit);
    var buf: [64]u8 = undefined;
    const says = if (runs) "Exploring" else "Explored";
    try view.label(w, view.print(&buf, "{s}.verb", .{id}), id, "chat-step-verb", says);
    const other = at.lines - files;
    var said: [64]u8 = undefined;
    var sw: Writer = .fixed(&said);
    if (files > 0) try sw.print("{d} file{s}", .{ files, plural(files) });
    if (files > 0 and other > 0) try sw.writeAll(" · ");
    if (other > 0) try sw.print("{d} lookup{s}", .{ other, plural(other) });
    try view.label(w, view.print(&buf, "{s}.name", .{id}), id, "chat-step-name", sw.buffered());
    if (failed > 0) {
        const n = view.print(&said, "{d} failed", .{failed});
        try view.label(w, view.print(&buf, "{s}.metric", .{id}), id, "chat-step-bad", n);
    }
    try tail(w, id, isOpen(in, bit), failed > 0);
    const x = first orelse return;
    if (!isOpen(in, bit)) try why(w, list, id, r.resultOf(x) orelse "");
}

fn plural(n: u32) []const u8 {
    return if (n == 1) "" else "s";
}

/// The first line of a failed call's result, under its row.
fn why(w: *Writer, list: []const u8, id: []const u8, result: []const u8) Writer.Error!void {
    const said = std.mem.sliceTo(std.mem.trimStart(u8, result, " \n"), '\n');
    if (said.len == 0) return;
    var n = @min(said.len, WHY_MAX);
    while (n < said.len and n > 0 and said[n] & 0xc0 == 0x80) n -= 1; // at a character
    assert(n <= WHY_MAX);
    var buf: [48]u8 = undefined;
    try view.label(w, view.print(&buf, "{s}.why", .{id}), list, "chat-step-why", said[0..n]);
    try rec.attr(w, "tooltip", said);
}

/// Whether bit `bit` of `in.open` is set: a row's, or `FOLD` or `RAW` and a row's. A row past
/// `OPEN_MAX` is never open (its bit would be another's).
fn isOpen(in: view.Inputs, bit: u32) bool {
    return bit < chat.pane.Rows.bit_length and in.open.isSet(bit);
}

/// Parts of a progress bar.
const CELLS = 24;
const BAR_MAX = CELLS + 2;

/// `done/total …` as a bar; "" when it is no such text.
fn progressBar(buf: *[BAR_MAX]u8, far: []const u8) []const u8 {
    const slash = std.mem.indexOfScalar(u8, far, '/') orelse return "";
    const end = std.mem.indexOfScalarPos(u8, far, slash, ' ') orelse far.len;
    const done = std.fmt.parseInt(u32, far[0..slash], 10) catch return "";
    const all = std.fmt.parseInt(u32, far[slash + 1 .. end], 10) catch return "";
    if (all == 0 or done > all) return "";
    const full = @as(u64, done) * CELLS / all;
    @memset(buf, '-');
    @memset(buf[1..][0..full], '#');
    buf[0] = '[';
    buf[BAR_MAX - 1] = ']';
    assert(full <= CELLS);
    return buf;
}

/// Whether what `t` shows names objects of a cell that can be selected.
fn names(t: ?*const Tool) bool {
    const x = t orelse return false;
    if (std.mem.eql(u8, x.name, "waves.op") or std.mem.eql(u8, x.name, "layout.lvs")) return true;
    return switch (x.group) {
        .design, .edit, .elab => std.mem.eql(u8, x.ui.target, "cell") or
            std.mem.eql(u8, x.ui.target, "path") or std.mem.eql(u8, x.ui.target, "query"),
        else => false,
    };
}

/// An open call's card: the tool and what it shows, its input and result behind Raw; a call
/// that shows nothing has them at once.
fn opened(
    w: *Writer,
    in: view.Inputs,
    x: Row,
    list: []const u8,
    id: []const u8,
    body: []const u8,
) Writer.Error!void {
    assert(x.i < chat.pane.OPEN_MAX);
    var buf: [64]u8 = undefined;
    var box_buf: [48]u8 = undefined;
    const box = view.print(&box_buf, "{s}.detail", .{id});
    try view.node(w, box, "panel", list, "chat-detail");
    var top_buf: [56]u8 = undefined;
    const top = view.print(&top_buf, "{s}.top", .{box});
    try view.node(w, top, "panel", box, "chat-detail-top");
    try view.label(w, view.print(&buf, "{s}.tool", .{box}), top, "chat-detail-tool", x.k.tool);
    if (x.r.rows.items(.state)[x.i] != .running) try timed(w, in, x.r, x.i, id, top);
    const raw = chat.pane.RAW + x.i;
    const far = if (in.tasks) |k| k.progressOf(x.r.rows.items(.task)[x.i]) else "";
    if (x.r.rows.items(.state)[x.i] == .running and far.len > 0) {
        var b: [BAR_MAX]u8 = undefined;
        const node = view.print(&buf, "{s}.far", .{box});
        try view.node(w, node, "label", box, "chat-detail-tool");
        try rows.value(w, node, "label", progressBar(&b, far));
    }
    // What a job answers at once (`{task, state}`) is no result yet.
    const yet = far.len > 0 and x.r.rows.items(.state)[x.i] == .running;
    if (body.len > 0 or yet) {
        if (body.len > 0 and !yet) {
            const shown = view.print(&buf, "{s}.show", .{box});
            try view.node(w, shown, "prose", box, "chat-detail-code");
            try rec.attr(w, "value", body);
        }
        if (names(x.t) and body.len > 0 and !yet) {
            // A click on a word of it goes to what it names (`view/gui/ui.zig`).
            try rec.attr(w, "command", "agent.toggle");
            try rec.attr(w, "tooltip", "Click a device or net name to select it on the canvas");
        }
        const bar = view.print(&buf, "{s}.raw", .{box});
        const open = isOpen(in, raw);
        try view.node(w, bar, "panel", box, if (open) "chat-step-open" else "chat-step");
        var cmd: [40]u8 = undefined;
        try rec.attr(w, "command", view.print(&cmd, "agent.toggle.{d}", .{raw}));
        var l_buf: [72]u8 = undefined;
        try view.label(w, view.print(&l_buf, "{s}.label", .{bar}), bar, "chat-detail-head", "Raw");
        if (!open) return;
    }
    if (x.k.args.len > 2) { // not `{}`
        try view.label(w, view.print(&buf, "{s}.in", .{box}), box, "chat-detail-head", "Input");
        try rows.code(w, view.print(&buf, "{s}.args", .{box}), box, x.k.args);
    }
    try view.label(w, view.print(&buf, "{s}.out", .{box}), box, "chat-detail-head", "Result");
    const none = "(no result yet)";
    try rows.code(w, view.print(&buf, "{s}.result", .{box}), box, x.k.result orelse none);
}
