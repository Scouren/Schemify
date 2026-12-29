//! Stamping one instance row: the resolved cell's symbol through the placement, its texts with
//! template identifiers bound to the instance's values, or a placeholder; and the in-place rewrite
//! of an instance's texts when only its values changed (`revalueTexts`).

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const canvas = @import("../canvas/canvas.zig");
const doc = @import("../doc/doc.zig");
const elab = @import("../elab/elab.zig");
const expr = @import("../expr/expr.zig");
const format = @import("../format/format.zig");
const scene = @import("scene.zig");
const symbols = @import("symbols.zig");
const geometry = @import("geometry.zig");
const build_mod = @import("build.zig");

const Build = build_mod.Build;
const Document = doc.Document;
const CellState = elab.state.CellState;
const Src = scene.Src;
const ObjKey = scene.ObjKey;
const Pt = scene.Pt;
const UNIT = scene.UNIT;
const PIN_HALF = scene.PIN_HALF;
const L = canvas.layer;

/// Reusable buffers of instance stamping: resolved cells, template inputs, text, points.
pub const Stamp = struct {
    gpa: Allocator,
    resolved: std.AutoHashMapUnmanaged(doc.Sym, ?u32) = .empty,
    inputs: std.ArrayList(expr.Value) = .empty,
    scratch: expr.Scratch,
    text: std.ArrayList(u8) = .empty,
    pts: std.ArrayList(Pt) = .empty,
    diag: std.heap.ArenaAllocator,

    /// Empty buffers over `gpa`, which every later allocation uses.
    pub fn init(gpa: Allocator) Stamp {
        return .{ .gpa = gpa, .scratch = .init(gpa), .diag = .init(gpa) };
    }

    /// Frees the buffers.
    pub fn deinit(st: *Stamp) void {
        assert(st.text.items.len <= st.text.capacity);
        assert(st.pts.items.len <= st.pts.capacity);
        st.resolved.deinit(st.gpa);
        st.inputs.deinit(st.gpa);
        st.scratch.deinit();
        st.text.deinit(st.gpa);
        st.pts.deinit(st.gpa);
        st.diag.deinit();
        st.* = undefined;
    }

    /// The cell row `cell` resolves to from `src.h`, resolved once per distinct cell.
    fn resolve(st: *Stamp, src: *const Src, d: *const Document, cell: doc.Sym) !?u32 {
        assert(cell != .none);
        const gop = try st.resolved.getOrPut(st.gpa, cell);
        if (!gop.found_existing) {
            gop.value_ptr.* = src.project.resolve(src.h, d.strings.get(cell)) catch null;
        }
        assert(st.resolved.count() > 0);
        return gop.value_ptr.*;
    }
};

/// Stamps instance row `i` of `d` (drawn for `src`; `src.values` already matched to `d`):
/// the resolved cell's symbol through the placement transform, or a placeholder box and
/// the cell reference when it does not resolve.
pub fn instance(b: *Build, src: *const Src, d: *const Document, i: usize, st: *Stamp) !void {
    const inst = d.instances.get(i);
    const objects = b.sc.objs.len();
    assert(inst.id != .none);
    const key: ObjKey = .init(.instances, @backingInt(inst.id));
    const at = Pt{ inst.x, inst.y };
    const o = inst.orient;
    const row = try st.resolve(src, d, inst.cell);
    const p = (if (row) |r| src.syms.get(r) else null) orelse {
        const u = 10 * UNIT;
        const box = [4]i32{ at[0] -| u, at[1] -| u, at[0] +| u, at[1] +| u };
        const obj = try b.sc.objs.push(b.gpa, key, box, .box);
        try b.rect(.{ box[0], box[1] }, .{ box[2], box[3] }, .{ .layer = L.MISSING }, obj);
        const f: scene.Font = .{ .size = 8 * UNIT, .layer = L.MISSING };
        _ = try b.text(.{ at[0] -| u, at[1] +| 11 * UNIT }, f, d.strings.get(inst.cell), obj);
        assert(b.sc.objs.len() == objects + 1);
        return;
    };
    const c0 = geometry.place(o, at, .{ p.bbox[0], p.bbox[1] });
    const c1 = geometry.place(o, at, .{ p.bbox[2], p.bbox[3] });
    const obj = try b.sc.objs.push(b.gpa, key, .{ c0[0], c0[1], c1[0], c1[1] }, .box);
    const box = boxed(src, row);
    if (box) try b.rect(c0, c1, .{ .layer = L.SYMBOL }, obj) else {
        try graphics(b, p, o, at, obj, st);
    }
    for (p.pins.items) |pin| {
        const q = geometry.place(o, at, pin);
        const lo = Pt{ q[0] -| PIN_HALF, q[1] -| PIN_HALF };
        try b.rect(lo, .{ q[0] +| PIN_HALF, q[1] +| PIN_HALF }, .{ .layer = L.PIN }, obj);
        try b.connAt(q, obj);
    }
    if (box and src.look.texts) try boxNames(b, d, inst, .{ c0, c1 }, obj);
    assert(b.sc.objs.len() == objects + 1);
    if (box or !src.look.texts) return;
    const ctx: Ctx = .{
        .d = d,
        .i = i,
        .iface = if (row) |r| src.project.interface(r) else null,
        .values = src.values,
    };
    for (p.texts.items) |*t| {
        const q = try instText(p, t, o, at, ctx, st);
        const f: scene.Font = .{ .size = t.size, .layer = t.layer, .rot = q[1] };
        _ = try b.text(q[0], f, st.text.items, obj);
    }
    assert(b.sc.objs.len() == objects + 1);
}

/// Whether an instance of cell `row` is a box in `src.look`.
fn boxed(src: *const Src, row: ?u32) bool {
    return switch (src.look.boxes) {
        .none => false,
        .cells => src.project.cells.rows.items(.kind)[row orelse return false] == .shcomp,
        .all => true,
    };
}

/// What a boxed instance says, clear of what stands at its pins: its name over the box between
/// `ends`, its cell under it.
fn boxNames(b: *Build, d: *const Document, inst: anytype, ends: [2]Pt, obj: u32) !void {
    const box = geometry.boxOf(ends[0], ends[1]);
    const f: scene.Font = .{ .size = 10 * UNIT, .layer = L.TEXT };
    const ref = d.strings.get(inst.cell);
    const cell = ref[if (std.mem.lastIndexOfAny(u8, ref, ":/")) |k| k + 1 else 0..];
    _ = try b.text(.{ box[0], box[1] -| 12 * UNIT }, f, d.strings.get(inst.name), obj);
    _ = try b.text(.{ box[0], box[3] }, f, cell, obj);
}

/// The symbol's lines, rects, arcs and polys through the placement `o` at `at`.
fn graphics(
    b: *Build,
    p: *const symbols.SymPrims,
    o: format.Orient,
    at: Pt,
    obj: u32,
    st: *Stamp,
) !void {
    const rows0 = b.sc.prims.len();
    defer assert(b.sc.prims.len() >= rows0);
    for (p.lines.items) |l| {
        const a = geometry.place(o, at, l.c[0..2].*);
        const c = geometry.place(o, at, l.c[2..4].*);
        try b.line(a, c, .{ .layer = l.layer, .style = l.style }, obj);
    }
    for (p.rects.items) |l| {
        const a = geometry.place(o, at, l.c[0..2].*);
        const c = geometry.place(o, at, l.c[2..4].*);
        try b.rect(a, c, .{ .layer = l.layer, .style = l.style }, obj);
    }
    for (p.arcs.items) |a| {
        const angles = geometry.arcPlaced(o, a.c[3], a.c[4]);
        const c = geometry.place(o, at, a.c[0..2].*);
        try b.arc(c, a.c[2], angles, .{ .layer = a.layer, .style = a.style }, obj);
    }
    for (p.polys.items) |q| {
        const src = p.pointsOf(q);
        st.pts.clearRetainingCapacity();
        try st.pts.ensureTotalCapacity(st.gpa, src.len);
        for (src) |pt| st.pts.appendAssumeCapacity(geometry.place(o, at, pt));
        try b.poly(st.pts.items, q.closed, .{ .layer = q.layer, .style = q.style }, obj);
    }
    assert(obj < b.sc.objs.len());
}

/// Re-renders the texts of instance row `i` (object `o`, whose only change is its values)
/// into its own text rows in place (`CanvasPrims.retext`, logged). False when a text would
/// move, resize, appear or vanish: then the caller re-stamps the instance whole.
pub fn revalueTexts(
    b: *Build,
    src: *const Src,
    d: *const Document,
    i: usize,
    o: u32,
    st: *Stamp,
) !bool {
    const sc = b.sc;
    assert(o < sc.objs.len());
    const inst = d.instances.get(i);
    const row = try st.resolve(src, d, inst.cell);
    if (!src.look.texts or boxed(src, row)) return true; // none of its texts shows a value
    const p = (if (row) |r| src.syms.get(r) else null) orelse return false; // a placeholder
    const ctx: Ctx = .{
        .d = d,
        .i = i,
        .iface = if (row) |r| src.project.interface(r) else null,
        .values = src.values,
    };
    const rows = build_mod.stamped(sc.stamps[5].items, sc.objs.rows.items(.stamp)[o]);
    var next = rows.start;
    const tx = sc.prims.texts.labels.slice();
    for (p.texts.items) |*t| {
        const q = try instText(p, t, inst.orient, .{ inst.x, inst.y }, ctx, st);
        const now = st.text.items;
        const start = symbols.textStart(q[0], t.size, now, q[1]) orelse continue;
        if (next == rows.end) return false;
        const r = next;
        next += 1;
        assert(sc.owner[5].items[r] == o);
        const c = canvas.chain(tx.items(.end), r);
        const old = sc.prims.texts.text.items[c.start..c.end];
        const same = tx.items(.x)[r] == start[0][0] and tx.items(.y)[r] == start[0][1] and
            tx.items(.size)[r] == t.size and tx.items(.layer)[r] == t.layer and
            tx.items(.rot)[r] == start[1];
        if (!same or old.len != now.len or chars(old) != chars(now)) return false;
        if (!std.mem.eql(u8, old, now)) try sc.prims.retext(b.gpa, r, now);
    }
    assert(next <= rows.end);
    return next == rows.end;
}

fn chars(s: []const u8) usize {
    return std.unicode.utf8CountCodepoints(s) catch s.len;
}

/// The evaluated value of param `name` of instance row `i` (null: unresolved cell, no such
/// param, or an evaluation error).
fn paramValue(st: *const CellState, i: usize, name: []const u8) ?expr.Value {
    assert(name.len > 0);
    assert(st.graph.vals.items.len == st.graph.len());
    if (i >= st.inst_iface.items.len) return null;
    const fi = st.inst_iface.items[i];
    if (fi >= st.ifaces.items.len) return null;
    const n = st.names.find(name) orelse return null;
    const names = st.ifaces.items[fi].param_name.items;
    const k = std.mem.indexOfScalar(elab.Name, names, n) orelse return null;
    const node = st.graph.instParam(i, k) orelse return null;
    if (node >= st.graph.vals.items.len) return null;
    return st.graph.vals.items[node].value(&st.names);
}

/// What a template identifier of instance row `i` binds to.
const Ctx = struct {
    d: *const Document,
    i: usize,
    iface: ?*const Document,
    values: ?*const CellState,

    /// `name`, `cell`, then elab's evaluated param, then the instance's override text,
    /// then the cell's default (numbers as numbers, the rest as text).
    pub fn lookup(c: Ctx, name: []const u8) ?expr.Value {
        assert(c.i < c.d.instances.len);
        const s = &c.d.strings;
        const is_name = std.mem.eql(u8, name, "name");
        const is_cell = std.mem.eql(u8, name, "cell");
        const text = if (is_name) s.get(c.d.instances.items(.name)[c.i]) else if (is_cell) blk: {
            const ref = s.get(c.d.instances.items(.cell)[c.i]);
            const k = std.mem.lastIndexOfAny(u8, ref, ":/");
            break :blk if (k) |j| ref[j + 1 ..] else ref;
        } else blk: {
            if (c.values) |v| if (paramValue(v, c.i, name)) |x| return x;
            const attrs = c.d.instances.items(.attrs)[c.i];
            assert(attrs.end() <= c.d.pool.attr_key.items.len);
            if (c.d.pool.findAttr(s, attrs, name)) |v| if (v.len > 0) break :blk s.get(v[0]);
            break :blk doc.open.paramDefault(c.iface orelse return null, name) orelse return null;
        };
        if (!is_name) switch (expr.num_text.parseNum(text)) {
            .ok => |v| return .{ .num = v },
            .err => {},
        };
        return .{ .str = text };
    }
};

/// Renders symbol text `t` of an instance placed at `at` turned `o` into `st.text`;
/// returns its anchor and quarter turns, as `Build.text` takes them.
fn instText(
    p: *const symbols.SymPrims,
    t: *const symbols.SymText,
    o: format.Orient,
    at: Pt,
    ctx: Ctx,
    st: *Stamp,
) !struct { Pt, u8 } {
    assert(t.size > 0);
    st.text.clearRetainingCapacity();
    const rendered = if (t.template) |*tpl| try render(tpl, ctx, st) else false;
    if (!rendered) {
        st.text.clearRetainingCapacity();
        try st.text.appendSlice(st.gpa, p.rawOf(t));
    }
    const turned = geometry.compose(o, t.orient);
    const rot = turned.quarterTurns();
    assert(rot < 4);
    const anchor = geometry.place(o, at, t.at);
    return .{ symbols.symTextAt(anchor, t, st.text.items, rot, turned.mirrored()), rot };
}

fn render(tpl: *const expr.Template, ctx: Ctx, st: *Stamp) !bool {
    assert(st.text.items.len == 0);
    _ = st.diag.reset(.retain_capacity);
    var diag = expr.Diag.init(st.diag.allocator());
    try st.inputs.resize(st.gpa, tpl.program.identCount());
    tpl.program.bind(st.inputs.items, ctx, &diag) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    const out: expr.TemplateOut = .{ .gpa = st.gpa, .list = &st.text };
    tpl.render(st.inputs.items, &st.scratch, out, &diag) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return false,
    };
    assert(st.inputs.items.len == tpl.program.identCount());
    return true;
}
