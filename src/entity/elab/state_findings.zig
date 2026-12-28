//! Findings of one open document: the connectivity patch's and the touched instances' findings in,
//! `CellState.violations` updated in place and the pass delta (`CellState.changes`) out; or the
//! full check pass.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../doc/doc.zig");
const names_mod = @import("names.zig");
const violations = @import("violations.zig");
const check_mod = @import("check.zig");
const gate = @import("gate.zig");
const port_lines = @import("port_lines.zig");
const state = @import("state.zig");
const CellState = state.CellState;
const RowKey = state.RowKey;
const Violation = violations.Violation;
const Delta = violations.Delta;
const Names = names_mod.Names;
const NONE = std.math.maxInt(u32);

/// Whether a recheck covers the own scope's `E008` rows besides the instance rows.
pub const OwnScope = enum(u8) { kept, rechecked };

/// What a recheck covers: instance rows (sorted, unique) and maybe the own scope.
pub const Recheck = struct { rows: []const u32, own: OwnScope };

/// Changes past this count merge in one pass instead of a memmove per row.
const MERGE_MIN = 32;

fn cx(st: *const CellState, d: *const doc.Document) check_mod.CellCtx {
    assert(st.ifaces.items.len > 0);
    assert(st.inst_iface.items.len == d.instances.len);
    return .{
        .doc = d,
        .ifaces = st.ifaces.items,
        .own = 0,
        .inst_iface = st.inst_iface.items,
        .graph = &st.graph,
        .waivers = st.waivers.items,
    };
}

fn run(st: *CellState, gpa: Allocator, src: state.Src) check_mod.Run {
    return .{ .env = st.env(gpa, src.funcs), .work = &st.work, .gated = &st.gated };
}

/// Recomputes every finding (the full pass).
pub fn check(
    st: *CellState,
    gpa: Allocator,
    d: *const doc.Document,
    src: state.Src,
) Allocator.Error!void {
    assert(st.unresolved.items.len == st.inst_iface.items.len);
    assert(st.ifaces.items.len > 0);
    try gate.waivers(gpa, d, &st.names, &st.waivers);
    var rows: std.ArrayList(Violation) = .empty;
    errdefer rows.deinit(gpa);
    try st.live.rows(gpa, &st.nets, &st.ifaces.items[0], &st.names, &rows);
    std.mem.sort(Violation, rows.items, &st.names, violations.lessKey);
    try indexNetRows(st, gpa, rows.items);
    try port_lines.cell(gpa, d, &st.ifaces.items[0], &st.names, &rows);
    const c = cx(st, d);
    const unresolved = try gpa.alloc(?[]const u8, st.unresolved.items.len);
    defer gpa.free(unresolved);
    for (st.unresolved.items, unresolved) |u, *o| {
        o.* = if (u == names_mod.NONE) null else st.names.get(u);
    }
    try check_mod.checkOverrides(gpa, c, unresolved, &st.names, &rows);
    try check_mod.checkValues(gpa, c, st.graph.vals.items, run(st, gpa, src), &rows);
    var fresh = try violations.Violations.fromRows(gpa, rows, &st.names);
    errdefer fresh.deinit(gpa);
    var changes: Delta = .{};
    errdefer changes.deinit(gpa);
    if (st.pass != 0) try fresh.diff(gpa, &st.violations, &st.names, &changes);
    st.violations.deinit(gpa);
    st.violations = fresh;
    nextPass(st, gpa, src.passes, changes);
}

/// `net_rows` from the connectivity rows (sorted by key): one stable sort by raw key, then
/// the runs.
// tidy: allow-fn(allocation-in-loop) one list per row key; how many rows share a key depends on
// the findings
fn indexNetRows(st: *CellState, gpa: Allocator, net: []const Violation) Allocator.Error!void {
    var it = st.net_rows.valueIterator();
    while (it.next()) |l| l.deinit(gpa);
    st.net_rows.clearRetainingCapacity();
    const keyed = try gpa.dupe(Violation, net);
    defer gpa.free(keyed);
    std.mem.sort(Violation, keyed, {}, lessRaw);
    for (keyed) |v| {
        const e = try st.net_rows.getOrPut(gpa, rowKey(v));
        if (!e.found_existing) e.value_ptr.* = .empty;
        try e.value_ptr.append(gpa, v);
    }
    assert(st.net_rows.count() <= net.len);
}

fn lessRaw(_: void, a: Violation, b: Violation) bool {
    return lessKeyRaw(rowKey(a), rowKey(b));
}

fn lessKeyRaw(a: RowKey, b: RowKey) bool {
    const x = [5]u32{ a.code, a.cell, a.object, a.path, a.param };
    const y = [5]u32{ b.code, b.cell, b.object, b.path, b.param };
    return std.mem.order(u32, &x, &y) == .lt;
}

/// The raw-handle key of `v`.
pub fn rowKey(v: Violation) RowKey {
    return .{
        .code = @backingInt(v.code),
        .cell = v.cell,
        .object = @backingInt(v.object),
        .path = v.path,
        .param = v.param,
    };
}

/// Starts a new check pass whose delta from the current one is `changes` (taken).
pub fn nextPass(st: *CellState, gpa: Allocator, passes: *state.Passes, changes: Delta) void {
    st.prev_pass = st.pass;
    st.pass = passes.take();
    st.changes.deinit(gpa);
    st.changes = changes;
    assert(st.pass > st.prev_pass);
    assert(st.pass != 0);
}

fn lessDetail(names: *const Names, a: Violation, b: Violation) bool {
    return switch (violations.cmpKey(&a, &b, names)) {
        .lt => true,
        .gt => false,
        .eq => names.cmp(a.detail, b.detail) == .lt,
    };
}

/// Posts a connectivity patch's findings: `delta.gone` leave the table and `delta.added`
/// enter it (rows on both sides cancel). Appends what the table lost and gained to `out`,
/// each in key order. The table keeps one row per key.
// tidy: allow-fn(allocation-in-loop) the per-key lists of `net_rows` grow by data-dependent
// amounts; the output lists are reserved
pub fn applyNetDelta(
    st: *CellState,
    gpa: Allocator,
    delta: *Delta,
    out: *Delta,
) Allocator.Error!void {
    const names = &st.names;
    std.mem.sort(Violation, delta.gone.items, names, lessDetail);
    std.mem.sort(Violation, delta.added.items, names, lessDetail);
    var kept: Delta = .{};
    defer kept.deinit(gpa);
    try cancel(gpa, names, delta.gone.items, delta.added.items, &kept);
    assert(kept.gone.items.len <= delta.gone.items.len);
    assert(kept.added.items.len <= delta.added.items.len);
    // A gone row loses and gains at most one row; an added row gains at most one.
    try out.gone.ensureUnusedCapacity(gpa, kept.gone.items.len);
    try out.added.ensureUnusedCapacity(gpa, kept.gone.items.len + kept.added.items.len);
    const rows = &st.violations.rows;
    const before = rows.items.len;
    for (kept.gone.items) |r| {
        const e = st.net_rows.getPtr(rowKey(r)).?; // a gone finding is a connectivity row
        const at = for (e.items, 0..) |x, k| {
            if (x.eql(r)) break k;
        } else unreachable;
        _ = e.orderedRemove(at);
        const first: ?Violation = if (e.items.len > 0) e.items[0] else null;
        if (e.items.len == 0) {
            e.deinit(gpa);
            _ = st.net_rows.remove(rowKey(r));
        }
        const t = findKey(rows.items, r, names).?; // its key is in the table
        if (first) |k| {
            if (rows.items[t].eql(r)) {
                out.gone.appendAssumeCapacity(rows.items[t]);
                rows.items[t] = k;
                out.added.appendAssumeCapacity(k);
            }
        } else out.gone.appendAssumeCapacity(rows.orderedRemove(t));
    }
    for (kept.added.items) |r| {
        const e = try st.net_rows.getOrPut(gpa, rowKey(r));
        if (!e.found_existing) e.value_ptr.* = .empty;
        try e.value_ptr.append(gpa, r);
        const t = lowerKey(rows.items, r, names);
        if (t < rows.items.len and violations.cmpKey(&rows.items[t], &r, names) == .eq) continue;
        try rows.insert(gpa, t, r);
        out.added.appendAssumeCapacity(r);
    }
    std.mem.sort(Violation, out.gone.items, names, violations.lessKey);
    std.mem.sort(Violation, out.added.items, names, violations.lessKey);
    assert(rows.items.len + out.gone.items.len == before + out.added.items.len);
}

fn lowerKey(rows: []const Violation, r: Violation, names: *const Names) usize {
    var lo: usize = 0;
    var hi: usize = rows.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        if (violations.cmpKey(&rows[mid], &r, names) == .lt) lo = mid + 1 else hi = mid;
    }
    assert(lo <= rows.len);
    assert(lo == 0 or violations.cmpKey(&rows[lo - 1], &r, names) == .lt);
    return lo;
}

fn findKey(rows: []const Violation, r: Violation, names: *const Names) ?usize {
    const t = lowerKey(rows, r, names);
    assert(t <= rows.len);
    if (t < rows.len and violations.cmpKey(&rows[t], &r, names) == .eq) return t;
    return null;
}

/// Drops the findings both sorted lists hold; appends what remains of each to `out`.
fn cancel(
    gpa: Allocator,
    names: *const Names,
    gone: []const Violation,
    new: []const Violation,
    out: *Delta,
) Allocator.Error!void {
    try out.gone.ensureUnusedCapacity(gpa, gone.len);
    try out.added.ensureUnusedCapacity(gpa, new.len);
    var a: usize = 0;
    var b: usize = 0;
    while (a < gone.len or b < new.len) {
        if (a == gone.len) {
            out.added.appendAssumeCapacity(new[b]);
            b += 1;
        } else if (b == new.len) {
            out.gone.appendAssumeCapacity(gone[a]);
            a += 1;
        } else if (lessDetail(names, gone[a], new[b])) {
            out.gone.appendAssumeCapacity(gone[a]);
            a += 1;
        } else if (lessDetail(names, new[b], gone[a])) {
            out.added.appendAssumeCapacity(new[b]);
            b += 1;
        } else {
            a += 1;
            b += 1;
        }
    }
    assert(a == gone.len);
    assert(b == new.len);
    assert((gone.len + new.len - out.gone.items.len - out.added.items.len) % 2 == 0);
}

/// Reruns the per-instance checks of instance rows `rows` (sorted, unique) and, with
/// `.rechecked`, the own scope's `E008` rows, and replaces those rows of the table,
/// appending what it lost and gained to `out`. False near `VIOLATIONS_MAX` (the caller
/// runs the full pass).
pub fn recheck(
    st: *CellState,
    gpa: Allocator,
    d: *const doc.Document,
    src: state.Src,
    which: Recheck,
    out: *Delta,
) Allocator.Error!bool {
    const rows = which.rows;
    for (1..@max(1, rows.len)) |k| assert(rows[k - 1] < rows[k]);
    if (st.violations.rows.items.len >= violations.VIOLATIONS_MAX / 2) return false;
    if (rows.len == 0 and which.own == .kept) return true;
    var fresh: std.ArrayList(Violation) = .empty;
    defer fresh.deinit(gpa);
    try freshRows(st, gpa, d, src, which, &fresh);
    var old: std.ArrayList(usize) = .empty;
    defer old.deinit(gpa);
    try oldRows(st, gpa, d, which, &old);
    const names = &st.names;
    const table = st.violations.rows.items;
    var gone: std.ArrayList(usize) = .empty;
    defer gone.deinit(gpa);
    try gone.ensureTotalCapacity(gpa, old.items.len);
    try out.added.ensureUnusedCapacity(gpa, fresh.items.len);
    try out.gone.ensureUnusedCapacity(gpa, old.items.len);
    var a: usize = 0;
    var b: usize = 0;
    while (a < old.items.len or b < fresh.items.len) {
        if (a < old.items.len and b < fresh.items.len and table[old.items[a]].eql(fresh.items[b])) {
            a += 1;
            b += 1;
        } else if (a < old.items.len and (b == fresh.items.len or violations.cmpKey(
            &table[old.items[a]],
            &fresh.items[b],
            names,
        ) != .gt)) {
            gone.appendAssumeCapacity(old.items[a]);
            a += 1;
        } else {
            out.added.appendAssumeCapacity(fresh.items[b]);
            b += 1;
        }
    }
    assert(a == old.items.len);
    assert(b == fresh.items.len);
    for (gone.items) |o| out.gone.appendAssumeCapacity(table[o]);
    try replaceRows(st, gpa, gone.items, out.added.items);
    return true;
}

fn replaceRows(
    st: *CellState,
    gpa: Allocator,
    gone: []const usize,
    new: []const Violation,
) Allocator.Error!void {
    const rows = &st.violations.rows;
    const names = &st.names;
    const before = rows.items.len;
    for (1..@max(1, gone.len)) |k| assert(gone[k - 1] < gone[k]);
    if (gone.len + new.len > MERGE_MIN) {
        var merged: std.ArrayList(Violation) = .empty;
        errdefer merged.deinit(gpa);
        try merged.ensureTotalCapacity(gpa, rows.capacity + new.len);
        var k: usize = 0;
        var n: usize = 0;
        for (rows.items, 0..) |r, t| {
            if (k < gone.len and gone[k] == t) {
                k += 1;
                continue;
            }
            while (n < new.len and violations.cmpKey(
                &new[n],
                &r,
                names,
            ) == .lt) : (n += 1) merged.appendAssumeCapacity(new[n]);
            merged.appendAssumeCapacity(r);
        }
        merged.appendSliceAssumeCapacity(new[n..]);
        rows.deinit(gpa);
        rows.* = merged;
    } else {
        var k = gone.len;
        while (k > 0) {
            k -= 1;
            _ = rows.orderedRemove(gone[k]);
        }
        for (new) |r| {
            const t = lowerKey(rows.items, r, names);
            assert(t == rows.items.len or violations.cmpKey(&rows.items[t], &r, names) != .eq);
            try rows.insert(gpa, t, r);
        }
    }
    assert(rows.items.len + gone.len == before + new.len);
}

/// The per-instance findings of `rows` (and the own scope's with `.rechecked`), sorted and
/// one per key.
fn freshRows(
    st: *CellState,
    gpa: Allocator,
    d: *const doc.Document,
    src: state.Src,
    which: Recheck,
    out: *std.ArrayList(Violation),
) Allocator.Error!void {
    const rows = which.rows;
    const g = &st.graph;
    var nodes: std.ArrayList(u32) = .empty;
    defer nodes.deinit(gpa);
    // Own nodes, each row's param nodes, and at most every child var.
    var total: usize = g.child_vars.items.len;
    if (which.own == .rechecked) total += g.params + g.vars;
    for (rows) |i| {
        const t = st.inst_iface.items[i];
        if (t != NONE) total += st.ifaces.items[t].param_name.items.len;
    }
    try nodes.ensureTotalCapacity(gpa, total);
    if (which.own == .rechecked) {
        for (0..g.params + g.vars) |n| nodes.appendAssumeCapacity(@intCast(n));
    }
    for (rows) |i| {
        assert(i < st.inst_iface.items.len);
        if (st.inst_iface.items[i] == NONE) continue;
        const c = &st.ifaces.items[st.inst_iface.items[i]];
        const first = g.inst_first.items[i];
        for (first..first + c.param_name.items.len) |n| nodes.appendAssumeCapacity(@intCast(n));
        const cv = g.child_vars.items;
        var at = std.sort.partitionPoint(@TypeOf(cv[0]), cv, i, struct {
            fn before(inst: u32, e: @TypeOf(cv[0])) bool {
                return e.inst < inst;
            }
        }.before);
        while (at < cv.len and cv[at].inst == i) : (at += 1) {
            nodes.appendAssumeCapacity(cv[at].node);
        }
    }
    assert(nodes.items.len <= total);
    std.mem.sortUnstable(u32, nodes.items, {}, std.sort.asc(u32));
    const c = cx(st, d);
    for (rows) |i| {
        const u = st.unresolved.items[i];
        try check_mod.instOverrides(
            gpa,
            c,
            i,
            if (u == names_mod.NONE) null else st.names.get(u),
            &st.names,
            out,
        );
    }
    for (nodes.items) |n| try check_mod.valueError(gpa, c, g.vals.items, n, &st.names, out);
    const r = run(st, gpa, src);
    for (rows) |i| try check_mod.instRules(gpa, c, i, g.vals.items, r, out);
    out.shrinkRetainingCapacity(violations.sortFirstOfKey(out.items, &st.names));
}

/// Indices of the table rows the per-instance checks wrote last time for `rows` (and the
/// own scope with `.rechecked`), ascending.
fn oldRows(
    st: *const CellState,
    gpa: Allocator,
    d: *const doc.Document,
    which: Recheck,
    out: *std.ArrayList(usize),
) Allocator.Error!void {
    assert(out.items.len == 0);
    var objs: std.ArrayList(u32) = .empty;
    defer objs.deinit(gpa);
    try objs.ensureTotalCapacity(gpa, which.rows.len + 1);
    const ids = d.instances.items(.id);
    for (which.rows) |r| objs.appendAssumeCapacity(@backingInt(ids[r]));
    if (which.own == .rechecked) objs.appendAssumeCapacity(NONE);
    std.mem.sortUnstable(u32, objs.items, {}, std.sort.asc(u32));
    const table = st.violations.rows.items;
    for (check_mod.INST_CODES) |code| {
        const lo = bound(table, 0, table.len, code, false);
        const hi = bound(table, lo, table.len, code, true);
        for (objs.items) |o| {
            const a = boundObj(table, lo, hi, o, false);
            const b = boundObj(table, a, hi, o, true);
            try out.ensureUnusedCapacity(gpa, b - a);
            for (a..b) |t| out.appendAssumeCapacity(t);
        }
    }
    std.mem.sortUnstable(usize, out.items, {}, std.sort.asc(usize));
    assert(out.items.len <= table.len);
}

/// First row in `[lo, hi)` whose code text is above `code` (`past`) or not below it.
fn bound(
    table: []const Violation,
    lo0: usize,
    hi0: usize,
    code: violations.Code,
    past: bool,
) usize {
    assert(lo0 <= hi0);
    assert(hi0 <= table.len);
    var lo = lo0;
    var hi = hi0;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const o = std.mem.order(u8, table[mid].code.asStr(), code.asStr());
        if (o == .lt or (past and o == .eq)) lo = mid + 1 else hi = mid;
    }
    return lo;
}

/// The same over one code's run (one cell): by object value.
fn boundObj(table: []const Violation, lo0: usize, hi0: usize, obj: u32, past: bool) usize {
    assert(lo0 <= hi0);
    assert(hi0 <= table.len);
    var lo = lo0;
    var hi = hi0;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        const v = @backingInt(table[mid].object);
        if (v < obj or (past and v == obj)) lo = mid + 1 else hi = mid;
    }
    return lo;
}
