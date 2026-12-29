//! The Results pane's own commands: `results.sort` orders the table by a header column (again:
//! reversed), `results.filter` takes the field's text or toggles failed-only, `results.history` is
//! the earlier runs' (`sim_follow.zig`), `results.log.<word>` picks what is shown of the job
//! picked: its waves or one of its files. Disk reads happen here, never in the frame path: a log
//! is read when a job is picked, a tab chosen, a run loaded or finished. ponytail: no Monte Carlo
//! yield row.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const commands = @import("../../entity/commands/cmd.zig");
const platform = @import("../platform/platform.zig");
const run_entity = @import("../../entity/run/run.zig");
const op_save = @import("../run/run.zig").op_save;
const ed = @import("editor.zig");
const node_id = @import("node_id.zig");
const sim_follow = @import("sim_follow.zig");
const waves = @import("waves.zig");
const rs = @import("results_state.zig");

const Editor = ed.Editor;
const Cmd = commands.Cmd;
const L = run_entity.limits;
const fs = platform.fs;

/// The four commands (`net` family arms of `arms.run`).
pub fn run(e: *Editor, cmd: Cmd, arg: []const u8, node: []const u8) Allocator.Error!bool {
    assert(e.active() != null);
    switch (cmd) {
        .results_sort => try sort(e, node),
        .results_filter => try filter(e, arg, node),
        .results_history => try sim_follow.history(e, node),
        .results_log => try log(e, node),
        .waves_clear => try clearWaves(e),
        else => unreachable,
    }
    return true;
}

fn changed(e: *Editor) void {
    e.sim.epoch +%= 1;
    e.flags.ui_stale = true;
}

/// `results.head.<col>`: sorts by the column; the same column again reverses.
fn sort(e: *Editor, node: []const u8) Allocator.Error!void {
    const col_word = node_id.afterLast(node, '.');
    const col = rs.columnOf(col_word) orelse return e.say("results.sort: no such column");
    const rv = &e.sim.rv;
    if (std.meta.eql(col, rv.sort)) rv.desc = !rv.desc else {
        rv.sort = col;
        rv.desc = false;
    }
    changed(e);
    const outs: []const []const u8 = if (e.sim.view()) |x| x.results.outputs else &.{};
    const word = switch (col) {
        .output => |k| if (k < outs.len) outs[k] else "value",
        .spec => "spec",
        else => col_word,
    };
    try e.sayf("results sorted by {s}{s}", .{ word, if (rv.desc) " (reversed)" else "" });
}

/// `results.filter`: the field's text (every word must be in a row), or the failed-only button.
fn filter(e: *Editor, arg: []const u8, node: []const u8) Allocator.Error!void {
    const rv = &e.sim.rv;
    if (std.mem.endsWith(u8, node, ".failed")) {
        rv.failed_only = !rv.failed_only;
        try e.sayf("results: {s}", .{if (rv.failed_only) "failed jobs only" else "every job"});
    } else {
        rv.filter.clearRetainingCapacity();
        try rv.filter.appendSlice(e.gpa, std.mem.trim(u8, arg, " \t\r\n"));
    }
    changed(e);
}

/// `results.log.<word>`: what is shown of the selected job.
fn log(e: *Editor, node: []const u8) Allocator.Error!void {
    const word = node_id.afterLast(node, '.');
    const tab = std.meta.stringToEnum(rs.Tab, word) orelse
        return e.sayf("results.log: `{s}` is not a log tab", .{word});
    const s = &e.sim;
    // The job's own waves, not a file's opened by hand.
    if (tab == .waves and (s.waves_job == null or s.wv.file.items.len > 0)) return waves.openJob(e);
    e.sim.rv.tab = tab;
    try readJob(e);
    changed(e);
}

/// `waves.clear`: closes the waves, unloading the raw file; the signals picked are forgotten.
fn clearWaves(e: *Editor) Allocator.Error!void {
    const s = &e.sim;
    if (s.waves_job == null) return e.say("waves.clear: no waves are open");
    if (s.ctx) |ctx| {
        waves.clear(s, ctx.gpa);
        s.wv.forget(ctx.gpa);
        s.wv.whole();
        s.wv.is.picked = false;
    }
    if (s.rv.tab == .waves) {
        s.rv.tab = .output;
        try readJob(e);
    }
    changed(e);
    try e.say("waves closed");
}

/// Reads what the pane shows of the job picked: its waves or its log.
pub fn readJob(e: *Editor) Allocator.Error!void {
    try waves.follow(e);
    try readLog(e);
}

/// Reads the shown tab's log of the selected job into `rv.log`.
pub fn readLog(e: *Editor) Allocator.Error!void {
    const s = &e.sim;
    const rv = &s.rv;
    const ctx = s.ctx orelse return;
    rv.log.clearRetainingCapacity();
    rv.log_job = null;
    rv.log_fail = 0;
    const t = s.view() orelse return;
    assert(rv.log.items.len == 0);
    if (s.selected >= t.jobs.len()) return;
    var scratch: std.heap.ArenaAllocator = .init(ctx.gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const dir = try std.fmt.allocPrint(a, "{s}/{d}", .{ t.dir, s.selected });
    const out = &rv.log;
    switch (rv.tab) {
        .waves => return,
        .output => {
            try command(e, a, dir);
            const head = out.items.len;
            try file(e, a, dir, L.STDOUT);
            // A host sends one log, what the job says and its errors: only a failed job's is red.
            const one = out.items.len == head and t.jobs.state.items[s.selected] != .failed;
            rv.log_fail = if (one) 0 else @intCast(out.items.len);
            try file(e, a, dir, L.STDERR);
        },
        .deck => try file(e, a, dir, L.DECK),
        .decklog => try file(e, a, dir, L.DECK_LOG),
        .netlist => try file(e, a, dir, L.NETLIST),
    }
    const over = t.jobs.state.items[s.selected].finished();
    const none = if (over) "(empty)\n" else "(nothing yet)\n";
    if (out.items.len == 0) try out.appendSlice(ctx.gpa, none);
    rv.log_job = s.selected;
}

/// `$ <command line>`: the first non-blank line of `command.log`.
fn command(e: *Editor, a: Allocator, dir: []const u8) Allocator.Error!void {
    const ctx = e.sim.ctx.?;
    const path = try std.fmt.allocPrint(a, "{s}/{s}", .{ dir, L.COMMAND });
    const text = switch (try fs.readTail(ctx.io, a, path, rs.LOG_BYTES)) {
        .ok => |t| t.bytes,
        .err => return,
    };
    var lines = std.mem.tokenizeAny(u8, text, "\r\n");
    const first = lines.next() orelse return;
    const out = &e.sim.rv.log;
    if (!std.mem.startsWith(u8, first, "$")) try out.appendSlice(ctx.gpa, "$ ");
    try appendClean(ctx.gpa, out, first);
}

/// The lines of file `name` of `dir`, without the ones only the app asked for; a note when it is
/// not there. Of a longer one than `LOG_LINES` the end, which is where a simulator says how it
/// went, but the start of what was handed to it.
fn file(e: *Editor, a: Allocator, dir: []const u8, name: []const u8) Allocator.Error!void {
    const ctx = e.sim.ctx.?;
    const out = &e.sim.rv.log;
    assert(name.len > 0);
    const path = try std.fmt.allocPrint(a, "{s}/{s}", .{ dir, name });
    const text = switch (try fs.readTail(ctx.io, a, path, rs.LOG_BYTES)) {
        .ok => |t| t.bytes,
        .err => {
            const note = "(no such file in this job)\n";
            if (e.sim.rv.tab != .output) try out.appendSlice(ctx.gpa, note);
            return;
        },
    };
    var all: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, text, "\r\n"), '\n');
    while (it.next()) |raw| if (!op_save.asked(raw)) try all.append(a, overwritten(raw));
    const said = e.sim.rv.tab == .output or e.sim.rv.tab == .decklog;
    const cut = all.items.len -| rs.LOG_LINES;
    const shown = if (said) all.items[cut..] else all.items[0 .. all.items.len - cut];
    if (text.len == 0) return;
    const which = if (said) "last" else "first";
    if (cut > 0) try out.print(ctx.gpa, "(the {s} {d} of {d} lines: all of them are in {s})\n", .{
        which, shown.len, all.items.len, path[@min(path.len, e.session.root.len + 1)..],
    });
    for (shown) |line| try appendClean(ctx.gpa, out, line);
}

/// What a terminal is left with of a line that wrote over itself (a progress count).
fn overwritten(line: []const u8) []const u8 {
    const l = std.mem.trimEnd(u8, line, "\r");
    return if (std.mem.lastIndexOfScalar(u8, l, '\r')) |i| l[i + 1 ..] else l;
}

/// Most bytes of a line shown: a longer one is data written into it, a source's points.
const LINE_MAX = 4096;

/// `line` and a newline, with bytes that are no text as `?`, and a longer one cut.
fn appendClean(gpa: Allocator, out: *std.ArrayList(u8), line: []const u8) Allocator.Error!void {
    var n = @min(line.len, LINE_MAX);
    while (n > 0 and n < line.len and line[n] & 0xc0 == 0x80) n -= 1; // a character stays whole
    const text = std.unicode.utf8ValidateSlice(line[0..n]);
    for (line[0..n]) |c| {
        const ok = c >= 0x20 and c != 0x7f and (c < 0x7f or text);
        const shown: []const u8 = if (c == '\t') "    " else if (ok) &.{c} else "?";
        try out.appendSlice(gpa, shown);
    }
    if (n < line.len) try out.appendSlice(gpa, "...");
    try out.append(gpa, '\n');
}

const LONG: [LINE_MAX - 1]u8 = @splat('x');

test "a progress line shows its last count, tabs and long lines keep to the pane" {
    const t = std.testing;
    try t.expectEqualStrings(" 3 %", overwritten(" 1 %\r 2 %\r 3 %\r"));
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(t.allocator);
    try appendClean(t.allocator, &out, "a\tb\x07 µ");
    try t.expectEqualStrings("a    b? µ\n", out.items);
    out.clearRetainingCapacity();
    try appendClean(t.allocator, &out, LONG ++ "µ");
    try t.expectEqualStrings(LONG ++ "...\n", out.items);
}
