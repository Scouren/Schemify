//! Gating of one evaluated param value: min/max (`E005`), grid or step (`E032`), choices (`E006`)
//! and the `valid` rule (`E038`), plus the fast-path predicate `passes` and the document's waivers.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../doc/doc.zig");
const expr = @import("../expr/expr.zig");
const names_mod = @import("names.zig");
const iface_mod = @import("iface.zig");
const values = @import("values.zig");
const violations = @import("violations.zig");
const Name = names_mod.Name;
const Names = names_mod.Names;
const Val = values.Val;
const Code = violations.Code;
const MIN = iface_mod.MIN;
const MAX = iface_mod.MAX;
const STEP = iface_mod.STEP;
const GRID = iface_mod.GRID;
const VALID = iface_mod.VALID;

/// One gating finding: code and interned detail.
pub const Gated = struct { code: Code, detail: Name };

/// Waivers of one document as sorted `(instance id << 32) | param name` keys. A waiver
/// naming a param no interface has (not in `names`) can match nothing and is left out.
pub fn waivers(
    gpa: Allocator,
    d: *const doc.Document,
    names: *const Names,
    out: *std.ArrayList(u64),
) Allocator.Error!void {
    out.clearRetainingCapacity();
    const s = &d.strings;
    try out.ensureTotalCapacity(gpa, d.waivers.len);
    for (d.waivers.items(.fields)) |f| {
        assert(f[1] != .none); // a waive names its instance and param
        const inst = doc.ObjId.find(s.get(f[1]), s) orelse continue;
        const param = names.find(s.get(f[2])) orelse continue;
        out.appendAssumeCapacity(waiverKey(inst, param));
    }
    std.mem.sortUnstable(u64, out.items, {}, std.sort.asc(u64));
    assert(out.items.len <= d.waivers.len);
}

/// The waiver key of `(inst, param)`.
fn waiverKey(inst: doc.ObjId, param: Name) u64 {
    assert(param != names_mod.NONE);
    return (@as(u64, @backingInt(inst)) << 32) | param;
}

/// Whether `(inst, param)` is waived.
pub fn waived(keys: []const u64, inst: doc.ObjId, param: Name) bool {
    assert(keys.len < 2 or keys[0] <= keys[1]);
    return std.sort.binarySearch(u64, keys, waiverKey(inst, param), orderU64) != null;
}

fn orderU64(a: u64, b: u64) std.math.Order {
    return std.math.order(a, b);
}

/// Gating of one evaluated param value; appends a finding per violated rule (order: below min,
/// above max, grid or step, choices, valid). `bounds` are the evaluated `min max step grid valid`.
pub fn gate(
    gpa: Allocator,
    v: Val,
    bounds: [iface_mod.BOUNDS]?Val,
    choices: []const Name,
    names: *Names,
    out: *std.ArrayList(Gated),
) Allocator.Error!void {
    const before = out.items.len;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    if (!v.isErr()) try v.writeText(gpa, names, &text);
    if (v.asF64()) |x| try gateNumber(gpa, x, bounds, text.items, names, out);
    if (choices.len > 0 and !v.isErr() and !hit(v, text.items, choices, names)) {
        try push(gpa, names, out, .E006, "{s} is not one of the choices", .{text.items});
    }
    if (bounds[VALID]) |rule| switch (rule) {
        .bool => |b| if (!b) try push(
            gpa,
            names,
            out,
            .E038,
            "{s} is not a legal value (its valid rule is false)",
            .{text.items},
        ),
        else => {
            var t: std.ArrayList(u8) = .empty;
            defer t.deinit(gpa);
            try rule.writeText(gpa, names, &t);
            try push(gpa, names, out, .E038, "its valid rule gives {s}, not a bool", .{t.items});
        },
    };
    assert(out.items.len - before <= 5);
}

/// The numeric rules of `gate` for value `x` (text `text`): min, max, then grid or step.
fn gateNumber(
    gpa: Allocator,
    x: f64,
    bounds: [iface_mod.BOUNDS]?Val,
    text: []const u8,
    names: *Names,
    out: *std.ArrayList(Gated),
) Allocator.Error!void {
    assert(std.math.isFinite(x));
    const before = out.items.len;
    var nb: [2][expr.num_text.num_text_max]u8 = undefined;
    if (num(bounds[MIN])) |m| {
        const msg = "{s} is below min {s}";
        if (x < m) try push(gpa, names, out, .E005, msg, .{ text, fmtNum(&nb[0], m) });
    }
    if (num(bounds[MAX])) |m| {
        const msg = "{s} is above max {s}";
        if (x > m) try push(gpa, names, out, .E005, msg, .{ text, fmtNum(&nb[0], m) });
    }
    const grid = nonZero(num(bounds[GRID]));
    const step = nonZero(num(bounds[STEP]));
    if (grid) |g| {
        const msg = "{s} is off grid {s}";
        if (!onGrid(x, 0.0, g)) try push(gpa, names, out, .E032, msg, .{ text, fmtNum(&nb[0], g) });
    } else if (step) |st| {
        const base = num(bounds[MIN]) orelse 0.0;
        const msg = "{s} is off step {s} from {s}";
        const args = .{ text, fmtNum(&nb[0], st), fmtNum(&nb[1], base) };
        if (!onGrid(x, base, st)) try push(gpa, names, out, .E032, msg, args);
    }
    assert(out.items.len - before <= 3);
}

fn hit(v: Val, text: []const u8, choices: []const Name, names: *const Names) bool {
    assert(!v.isErr());
    assert(choices.len > 0);
    for (choices) |cn| {
        const c = names.get(cn);
        if (std.mem.eql(u8, c, text)) return true;
        const a = switch (expr.num_text.parseNum(c)) {
            .ok => |a| a,
            .err => continue,
        };
        if (v.asF64()) |b| if (a == b) return true;
    }
    return false;
}

fn push(
    gpa: Allocator,
    names: *Names,
    out: *std.ArrayList(Gated),
    code: Code,
    comptime f: []const u8,
    args: anytype,
) Allocator.Error!void {
    const before = out.items.len;
    assert(code.severity() == .err); // a gate failure is an error
    const detail = try violations.fmt(gpa, names, f, args);
    try out.append(gpa, .{ .code = code, .detail = detail });
    assert(out.items.len == before + 1);
}

fn num(v: ?Val) ?f64 {
    const x = v orelse return null;
    return x.asF64();
}

fn nonZero(x: ?f64) ?f64 {
    const y = x orelse return null;
    return if (y != 0.0) y else null;
}

fn fmtNum(buf: *[expr.num_text.num_text_max]u8, x: f64) []const u8 {
    const s = expr.num_text.formatNum(buf, x);
    assert(s.len > 0);
    return s;
}

/// Whether `gate` finds nothing for a number `x` against numeric bounds `b` (`MIN MAX
/// STEP GRID`) and no choices: the per-instance fast path.
pub fn passes(x: f64, b: [4]?f64) bool {
    assert(std.math.isFinite(x));
    const grid = nonZero(b[GRID]);
    const step = nonZero(b[STEP]);
    const base = b[MIN] orelse 0.0;
    assert(!std.math.isNan(base));
    if (b[MIN]) |m| if (x < m) return false;
    if (b[MAX]) |m| if (x > m) return false;
    if (grid) |g| return onGrid(x, 0.0, g);
    if (step) |st| return onGrid(x, base, st);
    return true;
}

/// Whether `x` is `base + k * step` for an integer `k`, to a relative 1e-9.
pub fn onGrid(x: f64, base: f64, step: f64) bool {
    assert(step != 0.0);
    assert(std.math.isFinite(base));
    const r = (x - base) / step;
    return @abs(r - @round(r)) <= 1e-9 * @max(@abs(r), 1.0);
}

const testing = std.testing;

fn run(v0: anytype, b: [4]?f64, choices: []const []const u8) ![]const Code {
    const gpa = testing.allocator;
    var names: Names = .{};
    defer names.deinit(gpa);
    const v: Val = switch (@TypeOf(v0)) {
        f64 => .{ .num = v0 },
        i64 => .{ .int = v0 },
        else => .{ .str = try names.intern(gpa, v0) },
    };
    return runVal(&names, v, b, choices);
}

/// The codes `gate` gives `v` (checked against `passes` without choices).
fn runVal(names: *Names, v: Val, b: [4]?f64, choices: []const []const u8) ![]const Code {
    const gpa = testing.allocator;
    var cs: std.ArrayList(Name) = .empty;
    defer cs.deinit(gpa);
    try cs.ensureTotalCapacity(gpa, choices.len);
    for (choices) |c| cs.appendAssumeCapacity(try names.intern(gpa, c));
    var bounds: [iface_mod.BOUNDS]?Val = @splat(null);
    for (b, 0..) |x, k| bounds[k] = if (x) |y| Val{ .num = y } else null;
    var out: std.ArrayList(Gated) = .empty;
    defer out.deinit(gpa);
    try gate(gpa, v, bounds, cs.items, names, &out);
    if (choices.len == 0) if (v.asF64()) |x| try testing.expectEqual(
        out.items.len == 0,
        passes(x, b),
    );
    const S = struct {
        var codes: [8]Code = undefined;
    };
    assert(out.items.len <= S.codes.len);
    for (out.items, 0..) |g, k| S.codes[k] = g.code;
    return S.codes[0..out.items.len];
}

test "gating matches the rules over a small domain" {
    var i: i32 = -10;
    while (i <= 40) : (i += 1) {
        const x = @as(f64, @floatFromInt(i)) * 0.05;
        const in_range = x >= 0.15 - 1e-12 and x <= 1.5 + 1e-12;
        var want: [2]Code = undefined;
        var n: usize = 0;
        if (!in_range) {
            want[n] = .E005;
            n += 1;
        }
        if (@mod(i, 2) != 0) {
            want[n] = .E032;
            n += 1;
        }
        try testing.expectEqualSlices(
            Code,
            want[0..n],
            try run(x, .{ 0.15, 1.5, null, 0.1 }, &.{}),
        );
        n = 0;
        if (x < 0.25 - 1e-12) {
            want[n] = .E005;
            n += 1;
        }
        if (@rem(i - 5, 5) != 0) {
            want[n] = .E032;
            n += 1;
        }
        try testing.expectEqualSlices(
            Code,
            want[0..n],
            try run(x, .{ 0.25, null, 0.25, null }, &.{}),
        );
    }
    try testing.expectEqual(
        @as(usize, 0),
        (try run(@as(f64, 0.3), .{ null, null, null, 0.1 }, &.{})).len,
    );
    try testing.expectEqual(
        @as(usize, 0),
        (try run(@as(f64, 1.15e-6), .{ null, null, null, 5e-9 }, &.{})).len,
    );
    try testing.expectEqualSlices(
        Code,
        &.{.E032},
        try run(@as(f64, 1.151e-6), .{ null, null, null, 5e-9 }, &.{}),
    );
    try testing.expectEqualSlices(
        Code,
        &.{.E005},
        try run(@as(i64, 0), .{ 1.0, null, null, null }, &.{}),
    );
    try testing.expectEqual(@as(usize, 0), (try run("x", .{ 1.0, 2.0, null, 0.5 }, &.{})).len);
}

test "choices compare text or number" {
    const none: [4]?f64 = @splat(null);
    try testing.expectEqual(@as(usize, 0), (try run("nfet", none, &.{ "nfet", "pfet" })).len);
    try testing.expectEqualSlices(Code, &.{.E006}, try run("lvt", none, &.{ "nfet", "pfet" }));
    try testing.expectEqual(@as(usize, 0), (try run(@as(f64, 2.0), none, &.{ "1", "2" })).len);
    try testing.expectEqual(@as(usize, 0), (try run(@as(i64, 2), none, &.{"2.0"})).len);
    try testing.expectEqualSlices(Code, &.{.E006}, try run(@as(i64, 3), none, &.{ "1", "2" }));
}
