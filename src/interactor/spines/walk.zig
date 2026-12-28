//! The hierarchy walk of `schemify tree` and the agent's `doc_tree`: an elaboration -> one
//! `tree.Node` row per instance path of a `.shcomp`, in pre-order. Below a node that does not
//! elaborate to its schematic, the children come from the node's cell elaborated on its own
//! (`request(null)`), memoised per cell row across views and marked not elaborated. Instances of
//! `.shprim` cells count as devices of their parent; ignored instances are left out.
//!
//! No recursion: an explicit frame stack, at most `tree.DEPTH_MAX` frames deep (deeper is
//! the error `<path>: hierarchy deeper than 1024`), and at most `tree.NODES_MAX` rows.
//! A cell already on the walked path is shown, not expanded again. Node texts are copied
//! into the caller's arena; the memo lives in `gpa` until `deinit`.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../../entity/doc/doc.zig");
const elab = @import("../../entity/elab/elab.zig");
const tree = @import("../../entity/tree/tree.zig");
const open = @import("open.zig");
const Elab = elab.Elab;
const NONE = elab.values.NONE;

/// The request of every tree elaboration: ngspice (a default template for every core
/// lang, so no node drops out for want of a format), no corner or overrides.
pub fn request(config: ?[]const u8, env: []const doc.Assignment) elab.Request {
    assert(env.len < 1 << 24);
    const r: elab.Request = .{ .config = config, .env = env, .dialect = .ngspice };
    assert(r.corner == null);
    return r;
}

/// One step of the walk: the instance rows `r..end` of one definition still to visit.
const Frame = struct {
    e: *const Elab,
    path: []const u8,
    r: u32,
    end: u32,
    /// The node that gets the devices of these rows, or `NONE`.
    parent: u32,
    /// The node this frame expands (`NONE`: the walk's outermost frame).
    at: u32,
    /// Verilog-A nodes found below so far.
    va: u32,
    /// The cell row this frame put on the cycle path, or `NONE`.
    row: u32,
    depth: u16,
    elaborated: bool,
};

/// Builds the rows of each view of one command (see module docs).
pub const Walk = struct {
    gpa: Allocator,
    alone: elab.Request,
    /// The plugin functions its own elaborations call.
    funcs: elab.Funcs = elab.no_funcs,
    /// Cell row -> that cell elaborated on its own (heap-pinned: frames point into it).
    elabs: std.AutoHashMapUnmanaged(u32, *Elab) = .empty,
    /// Cell rows on the path being walked.
    cycle: std.ArrayList(u32) = .empty,
    frames: std.ArrayList(Frame) = .empty,

    /// A walk whose own elaborations expand `${NAME}` from `env` (borrowed).
    pub fn init(gpa: Allocator, env: []const doc.Assignment) Walk {
        assert(env.len < 1 << 24);
        const w: Walk = .{ .gpa = gpa, .alone = request(null, env) };
        assert(w.frames.items.len == 0);
        return w;
    }

    /// Frees the memo.
    pub fn deinit(w: *Walk) void {
        assert(w.cycle.items.len == 0);
        assert(w.frames.items.len == 0);
        var it = w.elabs.valueIterator();
        while (it.next()) |e| {
            e.*.deinit(w.gpa);
            w.gpa.destroy(e.*);
        }
        w.elabs.deinit(w.gpa);
        w.cycle.deinit(w.gpa);
        w.frames.deinit(w.gpa);
        w.* = undefined;
    }

    /// Appends to `out` the rows of the bench `e` elaborates: one root per instance of a
    /// `.shcomp` in it. Null, or the error text (a cell below cannot be opened or
    /// elaborated, the tree is too large or too deep).
    pub fn bench(
        w: *Walk,
        a: Allocator,
        cells: anytype,
        e: *const Elab,
        out: *tree.Nodes,
    ) Allocator.Error!?[]const u8 {
        assert(out.len == 0);
        assert(w.frames.items.len == 0);
        if (e.top == NONE) return null;
        const at: Place = .{ .parent = NONE, .at = NONE, .row = NONE, .path = "", .depth = 0 };
        if (try w.pushFrame(a, e, e.top, at)) |m| return w.reset(m);
        switch (try w.run(a, cells, out)) {
            .va => {},
            .err => |m| return w.reset(m),
        }
        assert(w.cycle.items.len == 0);
        return null;
    }

    /// Appends to `out` the rows of cell `top`, `e` being its elaboration as the top: the cell is
    /// the root with its `default` impl, the instances of its schematic below, elaborated only when
    /// the root's impl is that schematic.
    pub fn cell(
        w: *Walk,
        a: Allocator,
        cells: anytype,
        top: doc.open.DocHandle,
        e: *const Elab,
        out: *tree.Nodes,
    ) Allocator.Error!?[]const u8 {
        assert(out.len == 0);
        assert(w.frames.items.len == 0);
        const d = cells.projectRef().doc(top).?; // the cell is open
        assert(d.kind == .shcomp);
        const root = try rootNode(a, d, e);
        try out.append(a, root);
        const row = e.cells.items[0].row;
        if (row != NONE) try w.cycle.append(w.gpa, row);
        var below: u32 = 0;
        if (e.top != NONE) {
            const at: Place = .{
                .parent = 0,
                .at = NONE,
                .row = NONE,
                .path = "",
                .depth = 1,
                .elaborated = std.mem.eql(u8, root.lang, "schematic"),
            };
            if (try w.pushFrame(a, e, e.top, at)) |m| return w.reset(m);
            switch (try w.run(a, cells, out)) {
                .va => |v| below = v,
                .err => |m| return w.reset(m),
            }
        }
        w.cycle.clearRetainingCapacity();
        const n: u32 = @intCast(out.len);
        out.items(.va)[0] += below;
        out.items(.end)[0] = n;
        assert(out.items(.va)[0] <= n); // at most one Verilog-A count per row
        return null;
    }

    /// Drops a walk left mid-way by an error, so the next view starts clean.
    fn reset(w: *Walk, why: []const u8) []const u8 {
        assert(w.frames.items.len <= tree.DEPTH_MAX);
        assert(why.len > 0);
        w.frames.clearRetainingCapacity();
        w.cycle.clearRetainingCapacity();
        return why;
    }

    const Walked = union(enum) { va: u32, err: []const u8 };

    /// Runs the frame stack empty; the outermost frame's Verilog-A count.
    fn run(w: *Walk, a: Allocator, cells: anytype, out: *tree.Nodes) Allocator.Error!Walked {
        assert(w.frames.items.len == 1);
        var top_va: u32 = 0;
        // Bounded: each pass visits one instance row (at most NODES_MAX nodes, each
        // expanded at most once) or pops a frame.
        while (w.frames.items.len > 0) {
            const fi = w.frames.items.len - 1;
            const f = w.frames.items[fi];
            if (f.r == f.end) {
                _ = w.frames.pop();
                if (f.row != NONE) _ = w.cycle.pop();
                if (f.at == NONE) {
                    top_va = f.va;
                } else {
                    w.finish(out, f.at, f.va);
                }
                continue;
            }
            w.frames.items[fi].r += 1;
            if (try w.visit(a, cells, f, out)) |m| return .{ .err = m };
        }
        assert(w.cycle.items.len <= 1);
        return .{ .va = top_va };
    }

    /// Closes node `at` with `below` Verilog-A nodes under it, counted into the frame now
    /// on top (its parent's).
    fn finish(w: *Walk, out: *tree.Nodes, at: u32, below: u32) void {
        assert(at < out.len);
        assert(w.frames.items.len > 0);
        const va = out.items(.va);
        va[at] += below;
        out.items(.end)[at] = @intCast(out.len);
        w.frames.items[w.frames.items.len - 1].va += va[at];
    }

    /// Visits instance row `f.r` of `f.e`: a device, or a node (expanded unless its cell
    /// is already on the path).
    fn visit(
        w: *Walk,
        a: Allocator,
        cells: anytype,
        f: Frame,
        out: *tree.Nodes,
    ) Allocator.Error!?[]const u8 {
        assert(f.r < f.end);
        const e = f.e;
        assert(f.r < e.insts.name.items.len);
        if (e.insts.ignore.items[f.r] != .no) return null;
        const t = targetOf(e, f.r);
        const fc = &e.cells.items[t.cell];
        const p = cells.projectRef();
        if (fc.row < p.cells.rows.len and p.cells.rows.items(.kind)[fc.row] == .shprim) {
            if (f.parent != NONE) out.items(.devices)[f.parent] += 1;
            return null;
        }
        if (out.len >= tree.NODES_MAX) {
            const why = "the hierarchy has more than {d} nodes";
            return try std.fmt.allocPrint(a, why, .{tree.NODES_MAX});
        }
        const path = try std.fmt.allocPrint(a, "{s}/{s}", .{
            f.path,
            e.names.get(e.insts.name.items[f.r]),
        });
        try out.append(a, try node(a, p, e, t, .{ .path = path, .depth = f.depth, .elab = f }));
        const at: u32 = @intCast(out.len - 1);
        if (fc.row == NONE or std.mem.indexOfScalar(u32, w.cycle.items, fc.row) != null) {
            w.finish(out, at, 0);
            return null;
        }
        var place: Place = .{
            .parent = at,
            .at = at,
            .row = fc.row,
            .path = path,
            .depth = f.depth + 1,
            .elaborated = f.elaborated,
        };
        if (t.def) |d| return w.pushFrame(a, e, d, place);
        const ae = switch (try w.aloneElab(cells, fc.row)) {
            .ok => |x| x,
            .err => |m| return m,
        };
        if (ae.top == NONE) {
            w.finish(out, at, 0);
            return null;
        }
        place.elaborated = false;
        return w.pushFrame(a, ae, ae.top, place);
    }

    /// Cell `row` elaborated on its own (opened first if needed), memoised.
    fn aloneElab(w: *Walk, cells: anytype, row: u32) Allocator.Error!Res(*const Elab) {
        assert(row != NONE);
        if (w.elabs.get(row)) |e| return .{ .ok = e };
        if (cells.projectRef().openHandle(row) == null) {
            if (try cells.openRow(row)) |m| return .{ .err = m };
        }
        const h = cells.projectRef().openHandle(row).?; // opened above
        var e = switch (try open.elaborateAll(w.gpa, cells, h, w.alone, w.funcs)) {
            .ok => |x| x,
            .err => |m| return .{ .err = m },
        };
        errdefer e.deinit(w.gpa);
        const pinned = try w.gpa.create(Elab);
        errdefer w.gpa.destroy(pinned);
        pinned.* = e;
        try w.elabs.put(w.gpa, row, pinned);
        assert(w.elabs.count() <= cells.projectRef().cells.rows.len);
        return .{ .ok = pinned };
    }

    /// Where a new frame hangs (see `Frame`).
    const Place = struct {
        parent: u32,
        at: u32,
        row: u32,
        path: []const u8,
        depth: u16,
        elaborated: bool = true,
    };

    fn pushFrame(
        w: *Walk,
        a: Allocator,
        e: *const Elab,
        def: u32,
        at: Place,
    ) Allocator.Error!?[]const u8 {
        assert(def < e.defs.cell.items.len);
        assert(w.frames.items.len <= tree.DEPTH_MAX);
        if (at.depth >= tree.DEPTH_MAX) {
            const why = "{s}: hierarchy deeper than {d}";
            return try std.fmt.allocPrint(a, why, .{ at.path, tree.DEPTH_MAX });
        }
        const range = e.instsOf(def);
        try w.frames.append(w.gpa, .{
            .e = e,
            .path = at.path,
            .r = @intCast(range[0]),
            .end = @intCast(range[1]),
            .parent = at.parent,
            .at = at.at,
            .va = 0,
            .row = at.row,
            .depth = at.depth,
            .elaborated = at.elaborated,
        });
        if (at.row != NONE) try w.cycle.append(w.gpa, at.row);
        return null;
    }
};

const Res = @import("../platform/platform.zig").Res;

/// An instance row's target: its cell, the impl it elaborates to, and its definition
/// (a schematic) or leaf impl row.
const Target = struct { cell: u32, imp: u32, def: ?u32, leaf: ?u32 };

fn targetOf(e: *const Elab, r: u32) Target {
    assert(r < e.insts.target.items.len);
    const t: Target = switch (e.insts.target.items[r]) {
        .def => |d| blk: {
            const c = e.defs.cell.items[d];
            const k = e.cells.items[c].schematicImpl(&e.names).?; // a def is a schematic
            break :blk .{ .cell = c, .imp = k, .def = d, .leaf = null };
        },
        .leaf => |id| .{
            .cell = e.impls.cell.items[id],
            .imp = e.impls.index.items[id],
            .def = null,
            .leaf = id,
        },
    };
    assert(t.cell < e.cells.items.len);
    return t;
}

const NodeAt = struct { path: []const u8, depth: u16, elab: Frame };

/// The node of an instance with target `t` (texts copied into `a`).
fn node(
    a: Allocator,
    p: *const doc.project.Project,
    e: *const Elab,
    t: Target,
    at: NodeAt,
) Allocator.Error!tree.Node {
    assert(t.cell < e.cells.items.len);
    const fc = &e.cells.items[t.cell];
    assert(t.imp < fc.impl_name.items.len);
    const lang = e.names.get(fc.impl_lang.items[t.imp]);
    const body: []const elab.Name = if (t.leaf) |id| blk: {
        const bs = e.impls.body_start.items;
        break :blk e.impls.body.items[bs[id]..bs[id + 1]];
    } else &.{};
    var va = tree.isVeriloga(lang, "");
    for (body) |l| va = va or tree.isVeriloga(lang, e.names.get(l));
    const fundamental = fc.row != NONE and isFundamental(p.interface(fc.row));
    return .{
        .path = at.path,
        .cell = try a.dupe(u8, e.names.get(fc.cell)),
        .imp = try a.dupe(u8, e.names.get(fc.impl_name.items[t.imp])),
        .lang = try a.dupe(u8, lang),
        .devices = 0,
        .va = @intFromBool(va),
        .end = 0,
        .depth = at.depth,
        .flags = .{ .veriloga = va, .fundamental = fundamental, .elaborated = at.elab.elaborated },
    };
}

fn isFundamental(d: ?*const doc.Document) bool {
    const x = d orelse return false;
    assert(x.version >= 1);
    const c = x.headerValue("category") orelse return false;
    assert(c.len < 1 << 16);
    return std.mem.eql(u8, c, "fundamental");
}

/// The root of a cell's tree: its `default` impl, else its only impl, else none.
fn rootNode(a: Allocator, d: *const doc.Document, e: *const Elab) Allocator.Error!tree.Node {
    assert(e.cells.items.len > 0);
    const f = &e.cells.items[0];
    const names = f.impl_name.items;
    assert(names.len == f.impl_lang.items.len);
    var k: ?usize = if (names.len == 1) 0 else null;
    if (d.headerValue("default")) |want| {
        k = for (names, 0..) |n, i| {
            if (std.mem.eql(u8, e.names.get(n), want)) break i;
        } else null;
    }
    const imp = if (k) |i| e.names.get(names[i]) else "";
    const lang = if (k) |i| e.names.get(f.impl_lang.items[i]) else "";
    var va = tree.isVeriloga(lang, "");
    const bodies = d.bodies.slice();
    for (bodies.items(.fields), bodies.items(.verbatim)) |fields, span| {
        if (k == null or !std.mem.eql(u8, d.strings.get(fields[0]), imp)) continue;
        for (d.pool.lines.items[span.start..span.end()]) |l| {
            va = va or tree.isVeriloga(lang, d.strings.get(l));
        }
        break;
    }
    return .{
        .path = "",
        .cell = try a.dupe(u8, e.names.get(f.cell)),
        .imp = try a.dupe(u8, imp),
        .lang = try a.dupe(u8, lang),
        .devices = 0,
        .va = @intFromBool(va),
        .end = 0,
        .depth = 0,
        .flags = .{ .veriloga = va, .fundamental = isFundamental(d), .elaborated = true },
    };
}
