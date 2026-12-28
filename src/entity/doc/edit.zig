//! A transaction's ops on one document -> applied all-or-nothing, each resolved in place (fresh ids
//! drawn, values snapped) and paired with its exact inverse. Edits (`E025`, `E026`, `E030`,
//! `E040`-`E043`);
//!
//! Spine: note which whole-document rules the ops can affect -> apply each op -> end
//! checks (`E026`, `E025`, `E042`) -> on any error replay the inverses and return every
//! (op index, code); else return the inverse ops in application order. Every change of an
//! existing record is "read, change a copy, validate, put back", so its inverse is one
//! `put` of the prior record. All results (inverses, errors, resolved op texts) live in
//! the caller's `arena`; the document's own memory is `gpa`. Allocation failure is
//! returned as is (the document stays valid but may be partly edited).

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const format = @import("../format/format.zig");
const document = @import("document.zig");
const ops_mod = @import("ops.zig");
const record = @import("record.zig");
const rows = @import("rows.zig");
const snap = @import("snap.zig");
const schematic = @import("schematic.zig");
const tables = @import("tables.zig");
const Document = document.Document;
const Op = ops_mod.Op;
const OpError = ops_mod.OpError;
const Target = ops_mod.Target;
const RecordBuf = record.RecordBuf;
const RecordKind = format.RecordKind;
const Loc = tables.Loc;
const Error = rows.Error;

/// The outcome of applying a transaction: the inverse ops, or every failure.
pub const Applied = union(enum) { ok: []Op, rejected: []OpError };

const Scope = union(enum) { all, key: []const u8, check_only };
const Rules = enum { end_of_transaction, records_only };

/// Applies `ops` all-or-nothing with parameter facts and the project's id generator (new
/// commits and stages).
pub fn apply(
    doc: *Document,
    gpa: Allocator,
    arena: Allocator,
    ops: []Op,
    params: snap.ParamMap,
    rng: *format.IdRng,
) Allocator.Error!Applied {
    assert(ops.len <= ops_mod.OPS_MAX);
    assert(doc.version >= 1);
    return applyWith(
        doc,
        .{ .gpa = gpa, .arena = arena, .params = params, .rng = rng },
        ops,
        .end_of_transaction,
    );
}

/// Re-applies ops that once validated onto possibly different content (recovery, rebase,
/// preview): every check, no parameter semantics, no id draws.
pub fn replay(doc: *Document, gpa: Allocator, arena: Allocator, ops: []Op) Allocator.Error!Applied {
    var rng = format.IdRng.init(0);
    assert(ops.len <= ops_mod.OPS_MAX);
    assert(doc.version >= 1);
    return applyWith(
        doc,
        .{ .gpa = gpa, .arena = arena, .params = .{}, .rng = &rng },
        ops,
        .end_of_transaction,
    );
}

/// Applies ops that restore a state that existed (undo, redo, rollback): record rules only.
pub fn restore(
    doc: *Document,
    gpa: Allocator,
    arena: Allocator,
    ops: []Op,
) Allocator.Error!Applied {
    var rng = format.IdRng.init(0);
    assert(ops.len <= ops_mod.OPS_MAX);
    assert(doc.version >= 1);
    return applyWith(
        doc,
        .{ .gpa = gpa, .arena = arena, .params = .{}, .rng = &rng },
        ops,
        .records_only,
    );
}

const Ctx = struct {
    gpa: Allocator,
    arena: Allocator,
    params: snap.ParamMap,
    rng: *format.IdRng,
};

fn applyWith(doc: *Document, c: Ctx, ops: []Op, rules: Rules) Allocator.Error!Applied {
    assert(!doc.readOnly()); // callers refuse read-only documents (E044)
    assert(ops.len <= ops_mod.OPS_MAX);
    const end_rules = rules == .end_of_transaction;
    var kind_rules = false;
    var refs = false;
    for (ops) |*op| {
        kind_rules = kind_rules or touchesKindRules(op.subject().kind);
        refs = refs or touchesRefs(op);
    }
    const rules_before = end_rules and kind_rules and doc.kindRulesOk();
    const dangling_before: ?[]rows.Dangling =
        if (end_rules and refs) try doc.dangling(c.arena) else null;
    var inverse: std.ArrayList(Op) = try .initCapacity(c.arena, ops.len);
    var errors: std.ArrayList(OpError) = .empty;
    for (ops, 0..) |*op, i| {
        if (applyOne(doc, c, op)) |inv| {
            assert(inv.subject().kind == op.subject().kind);
            inverse.appendAssumeCapacity(inv);
        } else |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => |ce| try errors.append(c.arena, .{ .op = @intCast(i), .code = .fromError(ce) }),
        }
    }
    if (end_rules) try endChecks(doc, c.arena, ops, rules_before, dangling_before, &errors);
    if (errors.items.len > 0) {
        try undoPartial(doc, c, inverse.items);
        std.mem.sort(OpError, errors.items, {}, byOp);
        return .{ .rejected = errors.items };
    }
    std.mem.reverse(Op, inverse.items);
    assert(inverse.items.len == ops.len);
    return .{ .ok = inverse.items };
}

fn byOp(_: void, a: OpError, b: OpError) bool {
    return a.op < b.op;
}

fn undoPartial(doc: *Document, c: Ctx, inverse: []Op) Allocator.Error!void {
    assert(!doc.readOnly());
    var rng = format.IdRng.init(0);
    const plain: Ctx = .{ .gpa = c.gpa, .arena = c.arena, .params = .{}, .rng = &rng };
    var i = inverse.len;
    while (i > 0) {
        i -= 1;
        _ = applyOne(doc, plain, &inverse[i]) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => std.debug.panic("the inverse of an applied op always applies: {t}", .{e}),
        };
    }
    assert(i == 0);
}

fn touchesKindRules(kind: RecordKind) bool {
    return kind == .pin or kind == .impl or kind == .header;
}

fn touchesRefs(op: *const Op) bool {
    const k = op.subject().kind;
    const referencing = switch (k) {
        .waive, .constraint, .body, .spec, .impl, .output, .header => true,
        else => false,
    };
    return referencing or (op.* == .delete and op.delete.kind.keyRule() == .id);
}

/// Index of the last op whose subject matches, else the last op (0 when empty).
fn lastOp(ops: []const Op, ctx: anytype) u32 {
    assert(ops.len <= ops_mod.OPS_MAX);
    var i = ops.len;
    while (i > 0) {
        i -= 1;
        const s = ops[i].subject();
        if (ctx.matches(s.kind, s.key)) return @intCast(i);
    }
    return @intCast(ops.len -| 1);
}

fn endChecks(
    doc: *const Document,
    arena: Allocator,
    ops: []const Op,
    rules_before: bool,
    before: ?[]rows.Dangling,
    errors: *std.ArrayList(OpError),
) Allocator.Error!void {
    const errors_before = errors.items.len;
    assert(ops.len <= ops_mod.OPS_MAX);
    var wires: std.ArrayList([]const u8) = .empty;
    try wires.ensureTotalCapacity(arena, ops.len);
    for (ops) |*op| {
        const s = op.subject();
        if (s.kind == .wire) wires.appendAssumeCapacity(s.key);
    }
    std.mem.sort([]const u8, wires.items, {}, strLess);
    for (wires.items, 0..) |w, i| {
        if (i > 0 and std.mem.eql(u8, wires.items[i - 1], w)) continue;
        const l = doc.locate(.wire, w) orelse continue;
        if (!doc.wireZero(l)) continue;
        const M = struct {
            w: []const u8,
            fn matches(m: @This(), k: RecordKind, key: []const u8) bool {
                return k == .wire and std.mem.eql(u8, key, m.w);
            }
        };
        try errors.append(arena, .{ .op = lastOp(ops, M{ .w = w }), .code = .E026 });
    }
    if (rules_before and !doc.kindRulesOk()) {
        const M = struct {
            fn matches(_: @This(), k: RecordKind, _: []const u8) bool {
                return touchesKindRules(k);
            }
        };
        try errors.append(arena, .{ .op = lastOp(ops, M{}), .code = .E025 });
    }
    if (before) |b| {
        for (try doc.dangling(arena)) |d| {
            if (findDangling(b, d)) continue;
            const M = struct {
                d: rows.Dangling,
                fn matches(m: @This(), k: RecordKind, key: []const u8) bool {
                    return (k == m.d.kind and std.mem.eql(u8, key, m.d.key)) or std.mem.eql(
                        u8,
                        key,
                        m.d.target,
                    );
                }
            };
            try errors.append(arena, .{ .op = lastOp(ops, M{ .d = d }), .code = .E042 });
        }
    }
    for (errors.items[errors_before..]) |e| assert(e.op < @max(ops.len, 1));
}

fn findDangling(sorted: []const rows.Dangling, d: rows.Dangling) bool {
    const Ctx2 = struct {
        fn cmp(key: rows.Dangling, x: rows.Dangling) std.math.Order {
            return rows.Dangling.order(key, x);
        }
    };
    return std.sort.binarySearch(rows.Dangling, sorted, d, Ctx2.cmp) != null;
}

fn strLess(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

/// Addresses the record at `loc` by its key.
pub fn targetAt(doc: *const Document, arena: Allocator, loc: Loc) Allocator.Error!Target {
    const t: Target = .{ .kind = doc.kindAt(loc), .key = try doc.keyOf(arena, loc) };
    assert(doc.locate(t.kind, t.key).?.eql(loc));
    return t;
}

/// Applies one op; returns its inverse. On a code error the document is unchanged.
fn applyOne(doc: *Document, c: Ctx, op: *Op) Error!Op {
    switch (op.*) {
        .insert => |*ins| {
            if (ins.rec.kind == .header) return error.E043;
            try assignId(doc, c, &ins.rec);
            try doc.check(&ins.rec);
            try instParams(c, &ins.rec, .all);
            const loc = try doc.insert(c.gpa, &ins.rec, ins.at);
            assert(loc.row < doc.tableLen(loc.table));
            return .{ .delete = try targetAt(doc, c.arena, loc) };
        },
        .delete => |t| {
            const loc = try locateTarget(doc, t);
            const prior = try doc.record(c.arena, loc);
            const at: ?u32 = if (loc.table.ordered()) loc.row else null;
            try doc.delete(c.gpa, loc);
            assert(t.kind.keyRule() == .position or doc.locate(t.kind, t.key) == null);
            return .{ .insert = .{ .rec = prior, .at = at } };
        },
        .put => |*p| {
            if (p.target.kind == .header) return putHeader(doc, c, &p.rec);
            const loc = try locateTarget(doc, p.target);
            if (p.rec.kind.keyRule() == .id and (p.rec.fields.len == 0 or !std.mem.eql(
                u8,
                p.rec.fields[0],
                p.target.key,
            ))) {
                return error.E043;
            }
            try doc.check(&p.rec);
            try instParams(c, &p.rec, .all);
            const prior = try doc.record(c.arena, loc);
            const l = try doc.put(c.gpa, loc, &p.rec);
            return .{ .put = .{ .target = try targetAt(doc, c.arena, l), .rec = prior } };
        },
        .set_field => |f| return setField(doc, c, f.target, f.index, f.value),
        .set_attr => |*a| return setAttrOp(doc, c, a.target, a.key, &a.values),
        .remove_attr => |r| return removeAttr(doc, c, r.target, r.key, r.first),
        .reorder => |r| {
            const loc = try locateTarget(doc, r.target);
            const from = loc.row;
            const new = try doc.reorder(c.gpa, loc, r.to);
            assert(new.row == r.to);
            return .{ .reorder = .{ .target = try targetAt(doc, c.arena, new), .to = from } };
        },
    }
}

fn setField(doc: *Document, c: Ctx, target: Target, index: u32, value: []const u8) Error!Op {
    if (target.kind == .header) return error.E043;
    const loc = try locateTarget(doc, target);
    const prior = try doc.record(c.arena, loc);
    if (index >= prior.fields.len) return error.E043;
    if (index == 0 and prior.kind.keyRule() == .id) return error.E043;
    var rec = try prior.clone(c.arena);
    assert(rec.fields.len == prior.fields.len);
    assert(index < rec.fields.len);
    rec.fields[index] = value;
    try doc.check(&rec);
    try instParams(c, &rec, .check_only); // a new cellref re-checks E030
    return modify(doc, c, loc, prior, &rec);
}

fn setAttrOp(
    doc: *Document,
    c: Ctx,
    target: Target,
    key: []const u8,
    values: *[][]const u8,
) Error!Op {
    if (!format.isWord(key)) return error.E028;
    const r = try read(doc, c.arena, target);
    var rec = try r.rec.clone(c.arena);
    const line = try setAttr(c.arena, &rec, key, values.*);
    assert(line < rec.attrs.len);
    assert(std.mem.eql(u8, rec.attrs[line].key, key));
    const loc = r.loc orelse return putHeader(doc, c, &rec);
    try doc.check(&rec);
    try instParams(c, &rec, .{ .key = key });
    // Journal the snapped value: it is what was stored.
    if (!record.textsEql(values.*, rec.attrs[line].values)) values.* = rec.attrs[line].values;
    return modify(doc, c, loc, r.rec, &rec);
}

fn removeAttr(
    doc: *Document,
    c: Ctx,
    target: Target,
    key: []const u8,
    first: ?[]const u8,
) Error!Op {
    const r = try read(doc, c.arena, target);
    var rec = try r.rec.clone(c.arena);
    var kept: usize = 0;
    for (rec.attrs) |a| {
        const hit = std.mem.eql(u8, a.key, key) and (first == null or
            (a.values.len > 0 and std.mem.eql(u8, a.values[0], first.?)));
        if (hit) continue;
        rec.attrs[kept] = a;
        kept += 1;
    }
    if (kept == rec.attrs.len) return error.E040;
    assert(kept < rec.attrs.len); // at least one line matched and went
    rec.attrs = rec.attrs[0..kept];
    const loc = r.loc orelse return putHeader(doc, c, &rec);
    try doc.check(&rec);
    return modify(doc, c, loc, r.rec, &rec);
}

/// Puts the validated, modified copy `rec` of the record at `loc` back.
fn modify(doc: *Document, c: Ctx, loc: Loc, prior: RecordBuf, rec: *const RecordBuf) Error!Op {
    assert(prior.kind == rec.kind);
    const l = try doc.put(c.gpa, loc, rec);
    const inv: Op = .{ .put = .{ .target = try targetAt(doc, c.arena, l), .rec = prior } };
    assert(inv == .put);
    return inv;
}

const Read = struct { loc: ?Loc, rec: RecordBuf };

/// Reads the target (the header has no `Loc`).
fn read(doc: *const Document, arena: Allocator, t: Target) Error!Read {
    if (t.kind == .header) {
        const h = try doc.headerRecord(arena);
        assert(h.fields.len == 0);
        return .{ .loc = null, .rec = h };
    }
    const loc = try locateTarget(doc, t);
    const rec = try doc.record(arena, loc);
    assert(rec.kind == t.kind);
    return .{ .loc = loc, .rec = rec };
}

fn putHeader(doc: *Document, c: Ctx, rec: *RecordBuf) Error!Op {
    if (rec.kind != .header) return error.E043;
    rec.fields = &.{};
    try doc.check(rec);
    const prior = try doc.headerRecord(c.arena);
    assert(prior.kind == .header);
    try doc.putHeader(c.gpa, rec);
    assert(doc.header.len == rec.attrs.len);
    return .{ .put = .{ .target = .header, .rec = prior } };
}

fn locateTarget(doc: *const Document, t: Target) Error!Loc {
    if (t.kind == .header) return error.E043;
    const loc = doc.locate(t.kind, t.key) orelse return error.E040;
    assert(loc.row < doc.tableLen(loc.table));
    assert(doc.kindAt(loc) == t.kind);
    return loc;
}

fn assignId(doc: *const Document, c: Ctx, rec: *RecordBuf) Allocator.Error!void {
    if (rec.kind.keyRule() != .id) return;
    if (rec.fields.len == 0 or !std.mem.eql(u8, rec.fields[0], ops_mod.NEW_ID)) return;
    const id = format.freshId(c.rng, document.Taken{ .doc = doc });
    const fields = try record.dupeTexts(c.arena, rec.fields);
    assert(fields.len == rec.fields.len);
    fields[0] = try c.arena.dupe(u8, id.asStr());
    rec.fields = fields;
    assert(!(document.Taken{ .doc = doc }).isTaken(rec.fields[0]));
}

/// Instance parameter semantics on a validated record: `E030` for an override of a computed param,
/// snapping of plain-number overrides in `scope`.
fn instParams(c: Ctx, rec: *RecordBuf, scope: Scope) Error!void {
    if (rec.kind != .inst) return;
    assert(rec.fields.len == 2);
    const got = c.params.get(rec.fields[1]) orelse return;
    const facts = got orelse return; // unresolved cell: elab reports E001
    for (rec.attrs) |*a| {
        if (!schematic.isOverride(a.key)) continue;
        const p = findFact(facts, a.key) orelse continue; // unknown param: elab's W007
        if (p.computed) return error.E030;
        const snap_this = switch (scope) {
            .all => true,
            .key => |k| std.mem.eql(u8, k, a.key),
            .check_only => false,
        };
        if (!snap_this or a.values.len == 0) continue;
        if (try p.snap(c.arena, a.values[0])) |s| {
            const vals = try record.dupeTexts(c.arena, a.values);
            assert(vals.len == a.values.len);
            vals[0] = s;
            a.values = vals;
        }
    }
}

fn findFact(facts: []const snap.ParamFacts, name: []const u8) ?*const snap.ParamFacts {
    assert(facts.len < 1 << 16);
    for (facts) |*p| if (std.mem.eql(u8, p.name, name)) return p;
    return null;
}

/// Sets an attribute line on a record copy (see `Op.set_attr`); returns its index.
fn setAttr(
    arena: Allocator,
    rec: *RecordBuf,
    key: []const u8,
    values: []const []const u8,
) Allocator.Error!usize {
    assert(format.isWord(key));
    const lines = rec.attrs.len;
    const repeat = if (rec.kind.schema().attr(key)) |h| h.schema.repeat else false;
    const vals = try record.dupeTexts(arena, values);
    for (rec.attrs, 0..) |*a, i| {
        if (!std.mem.eql(u8, a.key, key)) continue;
        if (repeat and !firstEql(a.values, values)) continue;
        a.values = vals;
        return i;
    }
    const list = try arena.alloc(record.Attr, lines + 1);
    @memcpy(list[0..lines], rec.attrs);
    list[lines] = .{ .key = key, .values = vals };
    rec.attrs = list;
    assert(rec.attrs.len == lines + 1);
    return lines;
}

fn firstEql(a: []const []const u8, b: []const []const u8) bool {
    if (a.len == 0 or b.len == 0) return a.len == b.len;
    return std.mem.eql(u8, a[0], b[0]);
}
