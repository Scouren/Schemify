//! The results file: `write` turns a jobs table and its results into the `schemify 1 results` text,
//! `read` reads it back into fresh tables (byte-exact round trip). Values are quoted with the
//! plugin ABI's value lexer. Failure on read: `line {n}: …` in the caller's arena.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const abi = @import("../../abi/abi.zig");
const expr = @import("../expr/expr.zig");
const limits = @import("limits.zig");
const jobs_mod = @import("jobs.zig");
const results_mod = @import("results.zig");
const num = @import("num.zig");
const results_read = @import("results_read.zig");

const Jobs = jobs_mod.Jobs;
const Results = results_mod.Results;
const List = std.ArrayList(u8);

/// Appends the results file of `jobs` and `r` to `out`.
pub fn write(gpa: Allocator, jobs: *const Jobs, r: *const Results, out: *List) !void {
    assert(r.rows <= jobs.len());
    try out.appendSlice(gpa, "schemify 1 results\n  design ");
    try out.appendSlice(gpa, &std.fmt.bytesToHex(r.design, .lower));
    try out.append(gpa, '\n');
    try section(gpa, out, "output", r.outputs, null);
    try section(gpa, out, "spec", r.outputs, r.specs);
    try section(gpa, out, "var", r.vars, null);
    const order = try gpa.alloc(u32, r.error_job.items.len);
    defer gpa.free(order);
    for (order, 0..) |*o, i| o.* = @intCast(i);
    std.sort.block(u32, order, r, lessError);
    var e: usize = 0;
    for (0..jobs.len()) |jj| {
        const j: u32 = @intCast(jj);
        try out.print(gpa, "\njob {d} {s}\n", .{ j, jobs.state.items[j].asStr() });
        try jobAttrs(gpa, jobs, r, j, out);
        while (e < order.len and r.error_job.items[order[e]] == j) : (e += 1) {
            const o = r.error_output.items[order[e]];
            const what = if (o == limits.JOB_LEVEL) "-" else r.outputs[o];
            try attr(gpa, out, "error", &.{ what, r.error_message.items[order[e]] });
        }
    }
    assert(e == order.len);
    assert(out.items[out.items.len - 1] == '\n');
}

fn section(
    gpa: Allocator,
    out: *List,
    word: []const u8,
    names: []const []const u8,
    idx: ?[]const u16,
) !void {
    assert(word.len > 0);
    const n = if (idx) |x| x.len else names.len;
    if (n > 0) try out.append(gpa, '\n');
    for (0..n) |k| {
        try out.appendSlice(gpa, word);
        try out.append(gpa, ' ');
        try abi.text.pushValue(out, gpa, if (idx) |x| names[x[k]] else names[k]);
        try out.append(gpa, '\n');
    }
    assert(out.items.len > 0);
}

fn lessError(r: *const Results, x: u32, y: u32) bool {
    assert(x < r.error_job.items.len);
    assert(y < r.error_job.items.len);
    const jx = r.error_job.items[x];
    const jy = r.error_job.items[y];
    if (jx != jy) return jx < jy;
    return r.error_output.items[x] < r.error_output.items[y];
}

fn jobAttrs(gpa: Allocator, jobs: *const Jobs, r: *const Results, j: u32, out: *List) !void {
    assert(r.rows <= jobs.len());
    assert(j < jobs.len());
    var buf: [32]u8 = undefined;
    if (jobs.configOf(j)) |c| try attr(gpa, out, "config", &.{c});
    if (jobs.cornerOf(j)) |c| try attr(gpa, out, "corner", &.{c});
    const s = jobs.sample.items[j];
    if (s != limits.NO_SAMPLE) try attr(
        gpa,
        out,
        "sample",
        &.{try std.fmt.bufPrint(&buf, "{d}", .{s})},
    );
    if (jobs.seedOf(j)) |x| try attr(gpa, out, "seed", &.{try std.fmt.bufPrint(&buf, "{d}", .{x})});
    const ar = jobs.assignRange(j);
    for (ar[0]..ar[1]) |a| {
        const x = jobs.assignment(@intCast(a));
        try attr(gpa, out, "set", &.{ x.name, x.value });
    }
    var nb: [expr.num_text.num_text_max]u8 = undefined;
    for (r.vars, 0..) |n, v| if (r.varValue(j, @intCast(v))) |x|
        try attr(gpa, out, "var", &.{ n, expr.num_text.formatNum(&nb, x) });
    for (r.outputs, 0..) |n, o| if (r.valueOf(j, @intCast(o))) |x|
        try attr(gpa, out, "value", &.{ n, expr.num_text.formatNum(&nb, x) });
    for (r.specs, 0..) |o, k| switch (r.passOf(j, @intCast(k))) {
        .pass => try attr(gpa, out, "pass", &.{ r.outputs[o], "pass" }),
        .fail => try attr(gpa, out, "pass", &.{ r.outputs[o], "fail" }),
        .unknown => {},
    };
}

fn attr(gpa: Allocator, out: *List, key: []const u8, vals: []const []const u8) !void {
    assert(key.len > 0);
    assert(std.mem.indexOfScalar(u8, key, ' ') == null);
    assert(out.items[out.items.len - 1] == '\n');
    try out.appendSlice(gpa, "  ");
    try out.appendSlice(gpa, key);
    for (vals) |v| {
        try out.append(gpa, ' ');
        try abi.text.pushValue(out, gpa, v);
    }
    try out.append(gpa, '\n');
}

/// See `results_read.Read`.
pub const Read = results_read.Read;
/// See `results_read.read`.
pub const read = results_read.read;
