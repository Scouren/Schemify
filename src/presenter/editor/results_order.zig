//! Which jobs the Results table lists and in what order: values ascending with no value last,
//! verdicts fail < unknown < pass, states in the table's enum order, ties by job index; the same
//! column again reverses. The filter keeps the rows whose text (job index, key line, state word and
//! `pass`/`fail` verdicts, lowercase) holds every filter word; "failed only" keeps the failed jobs
//! and the ones with a failed spec. Pure: tables in, job indices out.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const editor = @import("../../interactor/commands/editor.zig");

const rs = editor.sim_state.results;
const Tables = rs.Tables;
const State = rs.State;
const Column = rs.Column;

/// The job indices to list, in listing order (in `a`).
pub fn order(a: Allocator, t: Tables, st: *const State) Allocator.Error![]const u32 {
    const n = t.jobs.len();
    var idx: std.ArrayList(u32) = try .initCapacity(a, n);
    const words = try wordsOf(a, st.filter.items);
    for (0..n) |j| {
        if (!keeps(t, @intCast(j), st.failed_only)) continue;
        if (words.len > 0 and !try matches(a, t, @intCast(j), words)) continue;
        idx.appendAssumeCapacity(@intCast(j));
    }
    var keys: []const []const u8 = &.{};
    if (st.sort == .key) keys = try keyTexts(a, t);
    const c: Cmp = .{ .t = t, .col = st.sort, .keys = keys };
    std.mem.sort(u32, idx.items, c, Cmp.less);
    if (st.desc) std.mem.reverse(u32, idx.items);
    assert(idx.items.len <= n);
    return idx.items;
}

/// Whether job `j` is a failure (`failed_only`'s test).
fn failing(t: Tables, j: u32) bool {
    if (t.jobs.state.items[j] == .failed) return true;
    for (0..t.results.specs.len) |k| if (t.results.passOf(j, @intCast(k)) == .fail) return true;
    return false;
}

fn keeps(t: Tables, j: u32, failed_only: bool) bool {
    return !failed_only or failing(t, j);
}

/// The lowercase words of `text` (in `a`).
fn wordsOf(a: Allocator, text: []const u8) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeAny(u8, text, " \t\r\n");
    while (it.next()) |w| try out.append(a, try std.ascii.allocLowerString(a, w));
    return out.items;
}

/// Whether row `j`'s text holds every word.
fn matches(a: Allocator, t: Tables, j: u32, words: []const []const u8) Allocator.Error!bool {
    var text: std.ArrayList(u8) = .empty;
    try text.print(a, "{d} ", .{j});
    try t.jobs.writeKey(a, j, &text);
    try text.print(a, " {s}", .{t.jobs.state.items[j].asStr()});
    for (0..t.results.specs.len) |k| switch (t.results.passOf(j, @intCast(k))) {
        .pass => try text.appendSlice(a, " pass"),
        .fail => try text.appendSlice(a, " fail"),
        .unknown => {},
    };
    const lower = try std.ascii.allocLowerString(a, text.items);
    for (words) |w| if (std.mem.indexOf(u8, lower, w) == null) return false;
    return true;
}

fn keyTexts(a: Allocator, t: Tables) Allocator.Error![]const []const u8 {
    const out = try a.alloc([]const u8, t.jobs.len());
    for (out, 0..) |*o, j| {
        var key: std.ArrayList(u8) = .empty;
        try t.jobs.writeKey(a, @intCast(j), &key);
        o.* = key.items;
    }
    return out;
}

const Cmp = struct {
    t: Tables,
    col: Column,
    keys: []const []const u8,

    fn less(c: Cmp, a: u32, b: u32) bool {
        const o = switch (c.col) {
            .job => std.math.Order.eq,
            .key => std.mem.order(u8, c.keys[a], c.keys[b]),
            .state => std.math.order(
                @backingInt(c.t.jobs.state.items[a]),
                @backingInt(c.t.jobs.state.items[b]),
            ),
            .output => |k| c.value(a, b, k),
            .spec => |k| std.math.order(c.verdict(a, k), c.verdict(b, k)),
        };
        return if (o == .eq) a < b else o == .lt;
    }

    /// Values ascending, a job with none after every job with one.
    fn value(c: Cmp, a: u32, b: u32, k: u16) std.math.Order {
        if (k >= c.t.results.outputs.len) return .eq;
        const x = c.t.results.valueOf(a, k);
        const y = c.t.results.valueOf(b, k);
        if (x == null or y == null) {
            return std.math.order(@intFromBool(x == null), @intFromBool(y == null));
        }
        return std.math.order(x.?, y.?);
    }

    /// fail 0, unknown 1, pass 2.
    fn verdict(c: Cmp, j: u32, k: u16) u8 {
        if (k >= c.t.results.specs.len) return 1;
        return switch (c.t.results.passOf(j, k)) {
            .fail => 0,
            .unknown => 1,
            .pass => 2,
        };
    }
};
