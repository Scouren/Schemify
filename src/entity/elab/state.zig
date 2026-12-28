//! The editor's derived state of one open document (`CellState`): the document and the ops `doc`
//! just applied in, its connectivity, its expression graph evaluated in the default context, and
//! its context-free violations out. Value edits re-evaluate only the affected nodes
//! (`state_revalue.zig`), geometry edits patch only the nets they touch (`live*.zig`) and post only
//! the findings they change (`state_findings.zig`); everything else rebuilds what it touched. The
//! result always equals a fresh `build` (the incremental oracle).
//!
//! No globals: check-pass ids come from the caller's `Passes` counter. Change logs for presenters:
//! `pass`/`prev_pass`/`changes` (violations), `nets_epoch` + `net_touched` (components),
//! `values_epoch` + `revalued` (values).

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../doc/doc.zig");
const names_mod = @import("names.zig");
const nets = @import("nets.zig");
const iface_mod = @import("iface.zig");
const values = @import("values.zig");
const violations = @import("violations.zig");
const graph_mod = @import("graph.zig");
const eval = @import("eval.zig");
const gate = @import("gate.zig");
const cells = @import("cells.zig");
const connect = @import("connect.zig");
const live_mod = @import("live.zig");
const touched_mod = @import("touched.zig");
const revalue = @import("state_revalue.zig");
const findings = @import("state_findings.zig");
const Name = names_mod.Name;
const Names = names_mod.Names;
const NO_NAME = names_mod.NONE;
const Iface = iface_mod.Iface;
const NONE = values.NONE;
const Project = doc.project.Project;
const DocHandle = doc.open.DocHandle;

/// Check-pass ids, unique per owner (the session); 0 means "no pass".
pub const Passes = struct {
    next: u64 = 1,

    /// Hands out the next id.
    pub fn take(p: *Passes) u64 {
        assert(p.next != 0);
        const id = p.next;
        p.next += 1;
        return id;
    }
};

/// What `recompute` did to the connectivity.
pub const NetChange = enum(u8) { unchanged, patched, rebuilt };

/// What `recompute` did.
const Recomputed = struct {
    nets: NetChange = .unchanged,
    /// The graph was rebuilt and fully evaluated.
    graph: bool = false,
    /// Nodes re-evaluated incrementally (0 when the graph was rebuilt).
    evaluated: usize = 0,
};

/// Where a state reads from: the project, the document, plugin functions and the pass ids.
pub const Src = struct {
    project: *const Project,
    h: DocHandle,
    funcs: values.Funcs,
    passes: *Passes,
};

/// A finding's key as raw handles: (code, cell, object, path, param).
pub const RowKey = extern struct { code: u32, cell: u32, object: u32, path: u32, param: u32 };

/// Derived data of one open document in its default context.
pub const CellState = struct {
    names: Names = .{},
    /// Index 0 is this document's own interface; the rest are instantiated cells.
    ifaces: std.ArrayList(Iface) = .empty,
    /// Interface of each instance row (`NONE`: unresolved, `E001`).
    inst_iface: std.ArrayList(u32) = .empty,
    nets: nets.CellNets = .{},
    graph: graph_mod.Graph = .{},
    /// Context-free findings of this document, sorted.
    violations: violations.Violations = .{},
    /// What the last check pass changed in `violations` (from `prev_pass` to `pass`).
    changes: violations.Delta = .{},
    pass: u64 = 0,
    /// 0 after `build` (no delta: take all).
    prev_pass: u64 = 0,
    /// Instance rows whose evaluated params changed in the last `recompute`, sorted; empty
    /// after a build or a graph rebuild.
    revalued: std.ArrayList(u32) = .empty,
    /// Bumped on every patch or rebuild of `nets`.
    nets_epoch: u32 = 0,
    /// Components the last patch freed or built (meaningful when `nets_epoch` moved by one
    /// through a patch; after a rebuild take all).
    net_touched: std.ArrayList(u32) = .empty,
    /// Whether the last `nets_epoch` bump was a rebuild.
    nets_rebuilt: bool = true,
    /// Bumped whenever any value may have changed.
    values_epoch: u32 = 0,
    /// The E001 reason per instance row (`NONE`: resolved), interned.
    unresolved: std.ArrayList(Name) = .empty,
    /// Connectivity findings by raw key, duplicates kept in run order.
    net_rows: std.AutoHashMapUnmanaged(RowKey, std.ArrayList(violations.Violation)) = .empty,
    live: live_mod.Live = .{},
    waivers: std.ArrayList(u64) = .empty,
    ev: ?values.Ev = null,
    work: eval.Work = .{},
    gated: std.ArrayList(gate.Gated) = .empty,

    /// Frees everything.
    pub fn deinit(st: *CellState, gpa: Allocator) void {
        assert(st.unresolved.items.len == st.inst_iface.items.len);
        for (st.ifaces.items) |*f| f.deinit(gpa);
        st.ifaces.deinit(gpa);
        var it = st.net_rows.valueIterator();
        while (it.next()) |l| l.deinit(gpa);
        st.net_rows.deinit(gpa);
        if (st.ev) |*e| e.deinit(gpa);
        inline for (.{
            "names",
            "inst_iface",
            "nets",
            "graph",
            "violations",
            "changes",
            "revalued",
            "net_touched",
            "unresolved",
            "live",
            "waivers",
            "work",
            "gated",
        }) |f| {
            @field(st, f).deinit(gpa);
        }
        st.* = undefined;
    }

    /// What changed since a caller's view: nothing, a delta, or everything.
    pub fn Since(comptime T: type) type {
        return union(enum) { current, delta: T, all };
    }

    /// The violation rows changed since pass `pass`: `changes` when it is the previous
    /// pass, nothing when it is the current one, else take every row.
    pub fn violationsSince(st: *const CellState, pass: u64) Since(*const violations.Delta) {
        assert(st.pass >= st.prev_pass);
        if (pass == st.pass) return .current;
        if (st.prev_pass != 0 and pass == st.prev_pass) return .{ .delta = &st.changes };
        return .all;
    }

    /// The components the last patch touched, when `epoch` is the one before it.
    pub fn netsSince(st: *const CellState, epoch: u32) Since([]const u32) {
        assert(st.net_touched.items.len <= st.nets.net_name.items.len);
        if (epoch == st.nets_epoch) return .current;
        if (!st.nets_rebuilt and epoch +% 1 == st.nets_epoch) return .{
            .delta = st.net_touched.items,
        };
        return .all;
    }

    /// The evaluation services of this state.
    pub fn env(st: *CellState, gpa: Allocator, funcs: values.Funcs) graph_mod.Env {
        assert(st.ev != null);
        return .{
            .gpa = gpa,
            .ifaces = st.ifaces.items,
            .funcs = funcs,
            .ev = &st.ev.?,
            .names = &st.names,
        };
    }

    /// Builds the state of document `src.h`; null for a stale handle. Connectivity
    /// O(n log n), graph O(nodes + edges), one full evaluation and the checks.
    pub fn build(gpa: Allocator, src: Src) Allocator.Error!?CellState {
        const p = src.project;
        const d = p.doc(src.h) orelse return null;
        var st: CellState = .{ .ev = .init(gpa) };
        errdefer st.deinit(gpa);
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const cn = if (cells.rowOf(
            p,
            d,
        )) |r| try cells.display(arena.allocator(), p, r) else cells.CellName.top;
        try st.ifaces.append(
            gpa,
            try .fromDoc(
                gpa,
                &st.ev.?,
                d,
                .{ .cell = cn.cell, .stem = cn.stem, .row = NONE, .held = .open },
                &st.names,
            ),
        );
        try st.resolveAll(gpa, arena.allocator(), src, d);
        try st.rebuildNets(gpa, d);
        try st.rebuildGraph(gpa, d, src.funcs);
        try findings.check(&st, gpa, d, src);
        assert(st.inst_iface.items.len == d.instances.len);
        assert(st.unresolved.items.len == st.inst_iface.items.len);
        return st;
    }

    /// One interface per instantiated cell row, in first-use order.
    // tidy: allow-fn(allocation-in-loop) one interface per distinct cell row: the count depends
    // on which cells the document instantiates
    fn resolveAll(
        st: *CellState,
        gpa: Allocator,
        arena: Allocator,
        src: Src,
        d: *const doc.Document,
    ) Allocator.Error!void {
        const p = src.project;
        var by_row: std.AutoHashMapUnmanaged(u32, u32) = .empty;
        defer by_row.deinit(gpa);
        assert(st.inst_iface.items.len == 0);
        assert(st.unresolved.items.len == 0);
        try nets.reserveEach(gpa, d.instances.len, .{ &st.inst_iface, &st.unresolved });
        for (d.instances.items(.cell)) |sym| {
            const text = d.strings.get(sym);
            const found = p.resolve(src.h, text) catch null;
            switch (try cells.readable(arena, p, found, text)) {
                .reason => |why| {
                    st.inst_iface.appendAssumeCapacity(NONE);
                    st.unresolved.appendAssumeCapacity(try st.names.intern(gpa, why));
                },
                .row => |row| {
                    const e = try by_row.getOrPut(gpa, row);
                    if (!e.found_existing) {
                        e.value_ptr.* = @intCast(st.ifaces.items.len);
                        const n = try cells.display(arena, p, row);
                        const held: iface_mod.Held = if (p.openHandle(
                            row,
                        ) != null) .open else .indexed;
                        const cnm: iface_mod.Named = .{
                            .cell = n.cell,
                            .stem = n.stem,
                            .row = row,
                            .held = held,
                        };
                        try st.ifaces.append(
                            gpa,
                            try .fromDoc(gpa, &st.ev.?, p.interface(row).?, cnm, &st.names),
                        );
                    }
                    st.inst_iface.appendAssumeCapacity(e.value_ptr.*);
                    st.unresolved.appendAssumeCapacity(NO_NAME);
                },
            }
        }
        assert(st.inst_iface.items.len == d.instances.len);
    }

    /// Brings the state up to date after `ops` were applied to document `src.h` (a commit,
    /// an undo's inverse ops or a redo). Asserts the handle is live.
    pub fn recompute(
        st: *CellState,
        gpa: Allocator,
        src: Src,
        ops: []const doc.Op,
    ) Allocator.Error!Recomputed {
        const d = src.project.doc(src.h).?;
        assert(st.graph.vals.items.len == st.graph.len());
        if (st.live.instancesMoved(d)) return st.rebuild(gpa, src);
        var t = try touched_mod.Touched.of(gpa, ops, d) orelse return st.rebuild(gpa, src);
        defer t.deinit(gpa);
        t.flags.geom = t.flags.geom or st.live.rowsMoved(d);
        var delta: violations.Delta = .{};
        defer delta.deinit(gpa);
        const patched = try st.patchNets(gpa, d, ops, &t, &delta);
        var done: Recomputed = .{
            .nets = if (t.flags.nets) .rebuilt else if (patched) .patched else .unchanged,
        };
        var dirty: std.ArrayList(u32) = .empty;
        defer dirty.deinit(gpa);
        done.graph = t.flags.graph or !try revalue.diffValues(
            st,
            gpa,
            d,
            t.insts.items,
            t.flags.vars,
            &dirty,
        ) or
            !try revalue.refreshCached(
                st,
                gpa,
                d,
                t.cached_vars.items,
                t.cached_params.items,
                &dirty,
            );
        var changed: std.ArrayList(u32) = .empty;
        defer changed.deinit(gpa);
        if (done.graph) {
            try st.rebuildGraph(gpa, d, src.funcs);
        } else if (dirty.items.len > 0) {
            done.evaluated = try eval.recompute(
                &st.graph,
                st.env(gpa, src.funcs),
                &st.work,
                dirty.items,
                &changed,
            );
        }
        const own = try st.noteRevalued(gpa, changed.items);
        if (done.graph or changed.items.len > 0) st.values_epoch +%= 1;
        try st.postFindings(gpa, d, src, &t, .{
            .graph = done.graph,
            .own = own,
            .delta = if (patched) &delta else null,
        });
        if (done.graph) st.revalued.clearRetainingCapacity();
        assert(!done.graph or done.evaluated == 0);
        assert(st.graph.vals.items.len == st.graph.len());
        return done;
    }

    /// Connectivity: patch, or rebuild when the patch gives up. Returns whether a patch's
    /// delta is in `delta`.
    fn patchNets(
        st: *CellState,
        gpa: Allocator,
        d: *const doc.Document,
        ops: []const doc.Op,
        t: *touched_mod.Touched,
        delta: *violations.Delta,
    ) Allocator.Error!bool {
        var patched = false;
        assert(st.inst_iface.items.len == d.instances.len);
        if (!t.flags.nets and t.flags.geom) {
            patched = try st.live.update(st.w(gpa, d), ops, delta);
            t.flags.nets = !patched;
        }
        if (!t.flags.nets and t.renamed.items.len > 0) {
            if (try st.live.rename(
                st.w(gpa, d),
                t.renamed.items,
                delta,
            )) patched = true else t.flags.nets = true;
        }
        if (t.flags.nets) {
            delta.clear();
            try st.rebuildNets(gpa, d);
            return false;
        }
        if (patched) try st.notePatch(gpa);
        assert(t.flags.nets or patched or !t.flags.geom);
        return patched;
    }

    fn w(st: *CellState, gpa: Allocator, d: *const doc.Document) live_mod.Edit {
        assert(st.inst_iface.items.len == d.instances.len);
        assert(st.ifaces.items.len > 0);
        return .{
            .gpa = gpa,
            .cx = .{
                .doc = d,
                .own = &st.ifaces.items[0],
                .ifaces = st.ifaces.items,
                .inst_iface = st.inst_iface.items,
                .globals = st.live.globals.items,
                .checking = true,
            },
            .cn = &st.nets,
            .names = &st.names,
        };
    }

    /// Records the components the last patch touched (the nets change log).
    fn notePatch(st: *CellState, gpa: Allocator) Allocator.Error!void {
        st.net_touched.clearRetainingCapacity();
        try st.net_touched.ensureTotalCapacity(gpa, st.live.cmark.items.len);
        for (st.live.cmark.items, 0..) |m, c| {
            if (m == st.live.epoch) st.net_touched.appendAssumeCapacity(@intCast(c));
        }
        assert(st.net_touched.items.len <= st.live.cmark.items.len);
        st.nets_epoch +%= 1;
        st.nets_rebuilt = false;
        assert(st.net_touched.items.len <= st.nets.net_name.items.len);
    }

    /// The value delta: instance rows owning a changed node; whether an own node changed.
    fn noteRevalued(
        st: *CellState,
        gpa: Allocator,
        changed: []const u32,
    ) Allocator.Error!findings.OwnScope {
        const owner = st.graph.owner.items;
        for (changed) |n| assert(n < owner.len);
        var own: findings.OwnScope = .kept;
        st.revalued.clearRetainingCapacity();
        try st.revalued.ensureTotalCapacity(gpa, changed.len);
        for (changed) |n| {
            if (owner[n] == NONE) own = .rechecked else st.revalued.appendAssumeCapacity(owner[n]);
        }
        st.revalued.shrinkRetainingCapacity(names_mod.sortDedup(st.revalued.items).len);
        assert(st.revalued.items.len <= st.inst_iface.items.len);
        return own;
    }

    /// Findings: post the patch's and the touched instances', or rerun the pass.
    fn postFindings(
        st: *CellState,
        gpa: Allocator,
        d: *const doc.Document,
        src: Src,
        t: *const touched_mod.Touched,
        f: struct { graph: bool, own: findings.OwnScope, delta: ?*violations.Delta },
    ) Allocator.Error!void {
        if (t.flags.nets or f.graph or t.flags.waived) return findings.check(st, gpa, d, src);
        var rows: std.ArrayList(u32) = .empty;
        defer rows.deinit(gpa);
        try rows.ensureTotalCapacity(gpa, t.insts.items.len + st.revalued.items.len);
        for (t.insts.items) |id| if (d.findId(id)) |l| rows.appendAssumeCapacity(l.row);
        rows.appendSliceAssumeCapacity(st.revalued.items);
        rows.shrinkRetainingCapacity(names_mod.sortDedup(rows.items).len);
        assert(rows.items.len <= d.instances.len);
        var net: violations.Delta = .{};
        defer net.deinit(gpa);
        if (f.delta) |dl| try findings.applyNetDelta(st, gpa, dl, &net);
        var changes: violations.Delta = .{};
        errdefer changes.deinit(gpa);
        const which: findings.Recheck = .{ .rows = rows.items, .own = f.own };
        if (!try findings.recheck(st, gpa, d, src, which, &changes)) {
            changes.deinit(gpa);
            return findings.check(st, gpa, d, src);
        }
        try changes.gone.appendSlice(gpa, net.gone.items);
        try changes.added.appendSlice(gpa, net.added.items);
        std.mem.sort(violations.Violation, changes.gone.items, &st.names, violations.lessKey);
        std.mem.sort(violations.Violation, changes.added.items, &st.names, violations.lessKey);
        findings.nextPass(st, gpa, src.passes, changes);
        assert(st.pass != 0);
    }

    /// Replaces the state by a fresh build.
    fn rebuild(st: *CellState, gpa: Allocator, src: Src) Allocator.Error!Recomputed {
        const epochs = .{ st.nets_epoch, st.values_epoch };
        assert(src.project.doc(src.h) != null);
        const fresh = try build(gpa, src) orelse unreachable; // recompute's handle is live
        st.deinit(gpa);
        st.* = fresh;
        st.nets_epoch = epochs[0] +% 1;
        st.values_epoch = epochs[1] +% 1;
        assert(st.prev_pass == 0);
        return .{ .nets = .rebuilt, .graph = true };
    }

    /// Rebuilds the connectivity and reseeds the live patcher from it.
    fn rebuildNets(st: *CellState, gpa: Allocator, d: *const doc.Document) Allocator.Error!void {
        assert(st.ifaces.items.len > 0);
        assert(st.inst_iface.items.len == d.instances.len);
        var globals: std.ArrayList(Name) = .empty;
        defer globals.deinit(gpa);
        try nets.globalLabels(gpa, d, &st.names, &globals);
        const g = names_mod.sortDedup(globals.items);
        var seed: nets.Seed = .{};
        defer seed.deinit(gpa);
        var found: std.ArrayList(violations.Violation) = .empty;
        defer found.deinit(gpa);
        const cx: connect.Cx = .{
            .doc = d,
            .own = &st.ifaces.items[0],
            .ifaces = st.ifaces.items,
            .inst_iface = st.inst_iface.items,
            .globals = g,
            .checking = true,
        };
        var cn = try connect.connectSeeded(gpa, cx, &st.names, &found, &seed);
        errdefer cn.deinit(gpa);
        st.nets.deinit(gpa);
        st.nets = cn;
        const edit: live_mod.Edit = .{ .gpa = gpa, .cx = cx, .cn = &st.nets, .names = &st.names };
        const lv = try live_mod.Live.init(edit, &seed, found.items);
        st.live.deinit(gpa);
        st.live = lv;
        st.nets_epoch +%= 1;
        st.nets_rebuilt = true;
        st.net_touched.clearRetainingCapacity();
        assert(st.nets.elem_start.items.len == st.inst_iface.items.len + 1);
    }

    /// Rebuilds the own interface (own vars may have changed) and the graph, and evaluates
    /// every node.
    fn rebuildGraph(
        st: *CellState,
        gpa: Allocator,
        d: *const doc.Document,
        funcs: values.Funcs,
    ) Allocator.Error!void {
        assert(st.ifaces.items.len > 0);
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const cell = try arena.allocator().dupe(u8, st.names.get(st.ifaces.items[0].cell));
        const stem = try arena.allocator().dupe(u8, st.names.get(st.ifaces.items[0].stem));
        const own = try Iface.fromDoc(
            gpa,
            &st.ev.?,
            d,
            .{ .cell = cell, .stem = stem, .row = NONE, .held = .open },
            &st.names,
        );
        st.ifaces.items[0].deinit(gpa);
        st.ifaces.items[0] = own;
        const e = st.env(gpa, funcs);
        var g = try graph_mod.Graph.build(e, d, 0, st.inst_iface.items, &.{});
        errdefer g.deinit(gpa);
        try eval.evalAll(&g, e, &st.work, null, .{ .vals = &g.vals, .unv = &g.unverified });
        st.graph.deinit(gpa);
        st.graph = g;
        st.values_epoch +%= 1;
        assert(st.graph.vals.items.len == st.graph.len());
        assert(st.graph.unverified.items.len == st.graph.len());
    }
};
