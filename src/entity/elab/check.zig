//! One cell's evaluated graph, documents and waivers in, its value and instance findings out:
//! expression errors (`E008`), override checks (`E001`, `W007`, `E030`), gating with waivers
//! (`gate.zig`) and stale Virtuoso-derived values. Details are interned in `names`.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../doc/doc.zig");
const format = @import("../format/format.zig");
const names_mod = @import("names.zig");
const iface_mod = @import("iface.zig");
const values = @import("values.zig");
const violations = @import("violations.zig");
const graph_mod = @import("graph.zig");
const eval = @import("eval.zig");
const gate_mod = @import("gate.zig");
const overrides = @import("overrides.zig");
const Names = names_mod.Names;
const Iface = iface_mod.Iface;
const Val = values.Val;
const NONE = values.NONE;
const Violation = violations.Violation;
const Code = violations.Code;
const Graph = graph_mod.Graph;

/// What one evaluation context of a cell is checked against.
pub const CellCtx = struct {
    doc: *const doc.Document,
    ifaces: []const Iface,
    own: u32,
    inst_iface: []const u32,
    graph: *const Graph,
    /// Sorted `gate.waiverKey`s.
    waivers: []const u64,
};

/// The codes the per-instance checks write, each once.
pub const INST_CODES = [_]Code{
    .E001, .W007, .E030, .E008, .E005, .E006, .E032, .E038, .E039, .I005,
};

/// Evaluation services of one check pass.
pub const Run = struct {
    env: graph_mod.Env,
    work: *eval.Work,
    gated: *std.ArrayList(gate_mod.Gated),
};

/// `E001`/`W007`/`E030` of every instance (`unresolved[i]`: why its cell did not resolve).
pub fn checkOverrides(
    gpa: Allocator,
    cx: CellCtx,
    unresolved: []const ?[]const u8,
    names: *Names,
    out: *std.ArrayList(Violation),
) Allocator.Error!void {
    assert(unresolved.len == cx.doc.instances.len);
    assert(cx.inst_iface.len == unresolved.len);
    for (unresolved, 0..) |why, i| try instOverrides(gpa, cx, i, why, names, out);
}

/// `checkOverrides` of instance row `i` alone.
pub fn instOverrides(
    gpa: Allocator,
    cx: CellCtx,
    i: usize,
    unresolved: ?[]const u8,
    names: *Names,
    out: *std.ArrayList(Violation),
) Allocator.Error!void {
    const d = cx.doc;
    const s = &d.strings;
    const cell = cx.ifaces[cx.own].cell;
    const id = d.instances.items(.id)[i];
    assert(i < d.instances.len);
    if (unresolved) |why| {
        assert(cx.inst_iface[i] == NONE);
        try out.append(gpa, .{
            .code = .E001,
            .cell = cell,
            .object = id,
            .detail = try names.intern(gpa, why),
        });
        return;
    }
    if (cx.inst_iface[i] == NONE) return;
    const c = &cx.ifaces[cx.inst_iface[i]];
    const span = d.instances.items(.attrs)[i];
    try out.ensureUnusedCapacity(gpa, span.end() - span.start); // at most one per attribute
    for (span.start..span.end()) |a| {
        const key = s.get(d.pool.attr_key.items[a]);
        if (!doc.schematic.isOverride(key)) continue;
        const name = try names.intern(gpa, key);
        var v: Violation = .{
            .code = .W007,
            .cell = cell,
            .object = id,
            .param = name,
        };
        if (c.param(name)) |p| {
            if (!c.param_computed.items[p]) continue;
            v.code = .E030;
            v.detail = try violations.fmt(gpa, names, "`{s}` is computed", .{key});
        } else v.detail = try violations.fmt(
            gpa,
            names,
            "{s} has no param `{s}`",
            .{ names.get(c.cell), key },
        );
        out.appendAssumeCapacity(v);
    }
}

/// `E008` of every node, then the gating and `E039` rows of every instance.
pub fn checkValues(
    gpa: Allocator,
    cx: CellCtx,
    vals: []const Val,
    r: Run,
    out: *std.ArrayList(Violation),
) Allocator.Error!void {
    assert(vals.len == cx.graph.len());
    assert(cx.inst_iface.len == cx.doc.instances.len);
    for (0..cx.graph.len()) |n| try valueError(gpa, cx, vals, @intCast(n), r.env.names, out);
    for (0..cx.doc.instances.len) |i| try instRules(gpa, cx, i, vals, r, out);
}

/// The `E008` row of node `n`, if its value is its own error (a child-scope node whose
/// program is bad is the cell's own fault, reported in its own elaboration).
pub fn valueError(
    gpa: Allocator,
    cx: CellCtx,
    vals: []const Val,
    n: u32,
    names: *Names,
    out: *std.ArrayList(Violation),
) Allocator.Error!void {
    const g = cx.graph;
    assert(n < vals.len);
    assert(vals.len == g.len());
    const e = switch (vals[n]) {
        .err => |e| e,
        else => return,
    };
    const owner = g.owner.items[n];
    const child_scope = owner != NONE and g.table.items[n] != graph_mod.OWN;
    if (child_scope and g.code(n, cx.ifaces).* == .bad) return;
    const object: doc.ObjId = if (owner == NONE) .none else cx.doc.instances.items(.id)[owner];
    try out.append(gpa, try violations.row(
        gpa,
        names,
        .{
            .code = .E008,
            .cell = cx.ifaces[cx.own].cell,
            .object = object,
            .param = g.nodeParam(n, cx.ifaces),
        },
        "{s}: {s}",
        .{ e.code.asStr(), names.get(e.msg) },
    ));
    assert(out.items.len > 0);
}

/// Gating (`E005 E006 E032 E038`, waived `I005`) and stale derived values (`E039`) of
/// instance row `i`.
pub fn instRules(
    gpa: Allocator,
    cx: CellCtx,
    i: usize,
    vals: []const Val,
    r: Run,
    out: *std.ArrayList(Violation),
) Allocator.Error!void {
    const g = cx.graph;
    assert(i < cx.doc.instances.len);
    assert(vals.len == g.len());
    if (cx.inst_iface[i] == NONE) return;
    const c = &cx.ifaces[cx.inst_iface[i]];
    const first = g.inst_first.items[i];
    assert(first != NONE);
    if (c.vinputs.items.len > 0 and std.mem.indexOfScalar(
        bool,
        c.param_vderived.items,
        true,
    ) != null) {
        try staleDerived(gpa, cx, i, vals[first..], r.env.names, out);
    }
    for (0..c.param_name.items.len) |k| {
        const v = vals[first + k];
        if (v.isErr() or !hasRules(c, k) or fastPass(c, k, v)) continue;
        var bounds: [iface_mod.BOUNDS]?Val = undefined;
        for (&bounds, 0..) |*b, which| b.* = try eval.bound(
            g,
            r.env,
            r.work,
            .{ .inst = i, .param = k, .which = which },
            vals,
        );
        r.gated.clearRetainingCapacity();
        try gate_mod.gate(gpa, v, bounds, c.choicesOf(k), r.env.names, r.gated);
        try out.ensureUnusedCapacity(gpa, r.gated.items.len);
        const id = cx.doc.instances.items(.id)[i];
        const pn = c.param_name.items[k];
        const waived = gate_mod.waived(cx.waivers, id, pn);
        for (r.gated.items) |gd| {
            var row: Violation = .{
                .code = gd.code,
                .cell = cx.ifaces[cx.own].cell,
                .object = id,
                .param = pn,
                .detail = gd.detail,
            };
            if (waived and gd.code.waivable()) {
                row = try waive(gpa, r.env.names, row, r.env.names.get(gd.detail));
            }
            out.appendAssumeCapacity(row);
        }
    }
}

/// `row` as the `I005` a `waive` record turns it into: `waived <code>: <detail>`.
fn waive(
    gpa: Allocator,
    names: *Names,
    row: Violation,
    detail: []const u8,
) Allocator.Error!Violation {
    assert(row.code.waivable());
    var r = row;
    r.code = .I005;
    return violations.row(gpa, names, r, "waived {s}: {s}", .{ row.code.asStr(), detail });
}

fn hasRules(c: *const Iface, k: usize) bool {
    assert(k < c.param_bound.items.len);
    assert(k + 1 < c.choice_start.items.len);
    for (c.param_bound.items[k]) |b| if (b != NONE) return true;
    return c.choice_start.items[k] != c.choice_start.items[k + 1];
}

/// Constant bounds, no choices, and a value that passes them: nothing to report.
fn fastPass(c: *const Iface, k: usize, v: Val) bool {
    assert(!v.isErr());
    assert(k < c.param_bound.items.len);
    if (c.choice_start.items[k] != c.choice_start.items[k + 1]) return false;
    for (0..iface_mod.BOUNDS) |w| {
        if (c.param_bound.items[k][w] != NONE and c.boundKonst(k, w) == null) return false;
    }
    if (c.boundKonst(k, iface_mod.VALID)) |valid| {
        if (!(valid == .bool and valid.bool)) return false;
    }
    const x = v.asF64() orelse return true;
    var b: [4]?f64 = undefined;
    for (&b, 0..) |*e, w| e.* = if (c.boundKonst(k, w)) |kv| kv.asF64() else null;
    return gate_mod.passes(x, b);
}

/// The digest of an instance's `vinputs` values: FNV-1a 64 of one `<name>=<cached text>` line per
/// input as 16 lowercase hex digits, into `out`; false when an input is not a param of the cell or
/// has no value.
// tidy: allow-fn(allocation-in-loop, missing-reserve) one line per input; its length depends on
// the value texts
fn inputsDigest(
    gpa: Allocator,
    c: *const Iface,
    vals: []const Val,
    names: *const Names,
    out: *[16]u8,
) Allocator.Error!bool {
    assert(vals.len >= c.param_name.items.len);
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(gpa);
    for (c.vinputs.items) |n| {
        const p = c.param(n) orelse return false;
        const v = vals[p];
        if (v.isErr() or v == .cnum) return false;
        try text.print(gpa, "{s}=", .{names.get(n)});
        try values.cachedText(v, gpa, names, &text);
        try text.append(gpa, '\n');
    }
    // Big-endian digits: `hex` writes the low byte first.
    out.* = std.fmt.hex(@byteSwap(format.fnv1a64(format.FNV_OFFSET, text.items)));
    assert(out.len == 16);
    return true;
}

const never_derived = "an input is set, and Virtuoso never derived it for these values";

/// `E039` for each `vderived` param of instance row `i` whose `cached` value was derived
/// from other inputs than the instance has now, or that has none while an input is set.
fn staleDerived(
    gpa: Allocator,
    cx: CellCtx,
    i: usize,
    vals: []const Val,
    names: *Names,
    out: *std.ArrayList(Violation),
) Allocator.Error!void {
    assert(i < cx.doc.instances.len);
    assert(cx.inst_iface[i] != NONE);
    const c = &cx.ifaces[cx.inst_iface[i]];
    assert(c.param_vderived.items.len == c.param_name.items.len);
    var now: [16]u8 = undefined;
    if (!try inputsDigest(gpa, c, vals, names, &now)) return; // an input failed: its E008
    const d = cx.doc;
    var set = false;
    for (c.vinputs.items) |n| set = set or overrides.cachedOf(d, i, names.get(n)).own_override;
    const id = d.instances.items(.id)[i];
    try out.ensureUnusedCapacity(gpa, c.param_vderived.items.len);
    for (c.param_vderived.items, 0..) |vd, k| {
        if (!vd) continue;
        const found = overrides.cachedOf(d, i, names.get(c.param_name.items[k]));
        if (found.own_override) continue;
        const detail: []const u8 = if (found.digest) |dg| blk: {
            if (std.mem.eql(u8, dg, &now)) continue;
            break :blk "its inputs changed since Virtuoso derived it";
        } else if (set) never_derived else continue;
        const pn = c.param_name.items[k];
        var row: Violation = .{
            .code = .E039,
            .cell = cx.ifaces[cx.own].cell,
            .object = id,
            .param = pn,
            .detail = try names.intern(gpa, detail),
        };
        if (gate_mod.waived(cx.waivers, id, pn)) row = try waive(gpa, names, row, detail);
        out.appendAssumeCapacity(row);
    }
}
