//! The spec table as the agent reads it, one shape wherever a run's verdict is told (`sim.run`'s
//! settled task, `results.read`, `waves.op`): `run_entity.spec_table` rows → JSON.
// tidy: allow-file(allocation-in-loop, missing-reserve) cold, per call, in the call's arena

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const json = @import("../../../entity/json/json.zig");
const run_entity = @import("../../../entity/run/run.zig");
const waves = @import("waves.zig");
const table = run_entity.spec_table;
const Out = std.ArrayList(u8);

/// Bytes of a reason a row shows.
const WHY_MAX = 200;
/// Rows a settled run's table lists (the failing ones first).
const SETTLE_MAX = 24;

/// `"verdicts":{"pass":…,"fail":…,"unmeasured":…}` of `rows`.
pub fn verdicts(a: Allocator, rows: []const table.Row, out: *Out) Allocator.Error!void {
    const n = table.counts(rows);
    const text = "\"verdicts\":{{\"pass\":{d},\"fail\":{d},\"unmeasured\":{d}}}";
    try out.print(a, text, .{ n[2], n[0], n[1] });
}

/// The members of `r`'s object, its brace left open for what a caller adds.
pub fn open(a: Allocator, r: *const table.Row, out: *Out) Allocator.Error!void {
    assert(r.name.len > 0);
    try out.appendSlice(a, "{\"spec\":");
    try json.writeStr(r.name, a, out);
    try word(a, out, "unit", r.unit);
    const numbers = .{ .{ "min", r.min }, .{ "max", r.max }, .{ "nominal", r.nominal } };
    inline for (numbers) |n| try number(a, out, n[0], n[1]);
    try number(a, out, "worst", r.worst);
    try word(a, out, "corner", r.corner);
    try number(a, out, "margin", r.margin);
    try number(a, out, "norm_margin", r.norm_margin);
    try word(a, out, "verdict", @tagName(r.verdict));
    if (r.unmeasured > 0) try out.print(a, ",\"unmeasured\":{d}", .{r.unmeasured});
    if (r.why.len > 0) {
        var n = @min(r.why.len, WHY_MAX);
        while (n > 0 and n < r.why.len and r.why[n] & 0xC0 == 0x80) n -= 1;
        try word(a, out, "why", r.why[0..n]);
    }
}

fn word(a: Allocator, out: *Out, key: []const u8, v: ?[]const u8) Allocator.Error!void {
    try out.print(a, ",\"{s}\":", .{key});
    if (v) |s| try json.writeStr(s, a, out) else try out.appendSlice(a, "null");
}

/// `,"key":x` to six digits, null for none.
pub fn number(a: Allocator, out: *Out, key: []const u8, x: ?f64) Allocator.Error!void {
    try out.print(a, ",\"{s}\":", .{key});
    try waves.num(a, out, if (x) |v| waves.short(v, 6) else null);
}

/// `,"not_run":[corners]`, nothing when every corner of the bench ran.
pub fn notRun(a: Allocator, in: table.In, out: *Out) Allocator.Error!void {
    const gone = try table.cornersNotRun(a, in);
    if (gone.len == 0) return;
    try out.appendSlice(a, ",\"not_run\":");
    try @import("reply.zig").writeStrs(a, out, gone);
}

/// A settled run's part: `,"verdicts"`, `,"specs"` and `,"not_run"`; nothing for a bench that
/// has no spec.
pub fn settled(
    a: Allocator,
    rows: []const table.Row,
    in: table.In,
    out: *Out,
) Allocator.Error!void {
    if (rows.len > 0) {
        try out.append(a, ',');
        try verdicts(a, rows, out);
        try out.appendSlice(a, ",\"specs\":[");
        for (rows[0..@min(rows.len, SETTLE_MAX)], 0..) |*r, i| {
            if (i > 0) try out.append(a, ',');
            try open(a, r, out);
            try out.append(a, '}');
        }
        try out.append(a, ']');
    }
    try notRun(a, in, out);
}
