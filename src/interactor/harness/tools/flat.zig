//! What the devices of an elaboration are to each other (`entity/harness/roles.zig`): the hierarchy
//! flattened to MOS devices, resistors and capacitors with their sizes, the bench's own sources and
//! loads beside them, and the roles the graph of it all gives each device.
//!
//! What a device is comes from its cell: `draw.symbols.classOf` (its prefix, its category, its pin
//! names), else the letter its SPICE template starts with, and an `X` whose model word names a MOS
//! (as `run.op_save` takes it). No model card and no kit file is read. The elements of the bench
//! (its code lines, and its leaves beside the cells it tests) set the rails and the load and are
//! not the design; a bench with no cell under it is the design itself.
//!
//! Contents: Flat, of.
// tidy: allow-file(allocation-in-loop, missing-reserve) once a run, in an arena: 200 devices a ms

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../../../entity/doc/doc.zig");
const draw = @import("../../netlist/draw/draw.zig");
const elab = @import("../../../entity/elab/elab.zig");
const expr = @import("../../../entity/expr/expr.zig");
const roles = @import("../../../entity/harness/harness.zig").roles;
const Elab = elab.Elab;
const NONE = elab.names.NONE;
const nan = std.math.nan(f64);

/// Deepest hierarchy walked, and most rows looked at.
const DEPTH_MAX = 64;
const ROWS_MAX = 1 << 16;

/// Most devices of a design that is looked at.
const DEVS_MAX = 4096;

/// One device. A number that is not known is NaN.
pub const Dev = struct {
    /// `X1/M2`, and the cell it is an instance in.
    path: []const u8,
    cell: []const u8,
    kind: enum { mos, res, cap },
    roles: roles.Roles = .{},
    /// The width times the multiplier and the fingers, the length; a resistor's or a capacitor's
    /// value.
    w: f64 = nan,
    l: f64 = nan,
    value: f64 = nan,
};

/// The design of one elaboration: its devices, or that it is too large to look at.
pub const Flat = struct { devs: []Dev, cut: bool = false };

/// The terminals of one leaf, as offsets into a row's connections, and its sizes' names.
const Leaf = struct {
    /// 0: the instance's own first letter says (a template that starts with `{name}`).
    letter: u8,
    pol: roles.Pol = .none,
    /// d, g, s, b; a two-terminal leaf's ends are the first and the third.
    at: [4]u32 = @splat(NONE),
    /// The hash of the cell it is.
    cell: u64,
};

/// One open definition of the walk.
const Frame = struct { row: usize, end: usize, id: u32, base: usize, cell: []const u8 };

const Walk = struct {
    a: Allocator,
    e: *const Elab,
    p: *const doc.project.Project,
    nets: std.AutoHashMapUnmanaged(u64, u32) = .empty,
    by_text: std.StringHashMapUnmanaged(u32) = .empty,
    globals: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    n: u32 = 0,
    leaves: []?Leaf,
    graph: std.ArrayList(roles.Device) = .empty,
    devs: std.ArrayList(Dev) = .empty,
    /// The graph device of each of `devs`.
    of: std.ArrayList(u32) = .empty,

    fn fresh(w: *Walk) u32 {
        defer w.n += 1;
        return w.n;
    }

    /// Net `name` of frame `id`: one of the design's global nets, or the frame's own.
    fn net(w: *Walk, id: u32, name: u32) Allocator.Error!u32 {
        if (name == NONE) return w.fresh();
        if (w.globals.get(name)) |g| return g;
        const slot = try w.nets.getOrPut(w.a, (@as(u64, id) << 32) | name);
        if (!slot.found_existing) slot.value_ptr.* = w.fresh();
        if (id == 0 and !slot.found_existing) {
            const low = try std.ascii.allocLowerString(w.a, w.e.names.get(name));
            const same = try w.by_text.getOrPut(w.a, low);
            // A simulator has one net by a name, whatever its case.
            if (same.found_existing) slot.value_ptr.* = same.value_ptr.* else {
                same.value_ptr.* = slot.value_ptr.*;
            }
        }
        return slot.value_ptr.*;
    }

    /// Net `text` of the bench's code.
    fn named(w: *Walk, text: []const u8) Allocator.Error!u32 {
        const low = try std.ascii.allocLowerString(w.a, text);
        const slot = try w.by_text.getOrPut(w.a, if (std.mem.eql(u8, low, "gnd")) "0" else low);
        if (!slot.found_existing) slot.value_ptr.* = w.fresh();
        return slot.value_ptr.*;
    }
};

/// The design of `e`, an elaboration of project `p`; texts and scratch in `a`.
pub fn of(a: Allocator, e: *const Elab, p: *const doc.project.Project) Allocator.Error!Flat {
    assert(e.impls.cell.items.len == e.impls.index.items.len);
    assert(e.cells.items.len == e.nets.items.len);
    var w: Walk = .{ .a = a, .e = e, .p = p, .leaves = try a.alloc(?Leaf, e.impls.cell.items.len) };
    for (w.leaves, 0..) |*l, i| l.* = try leafOf(&w, i);
    const ground = w.fresh();
    try w.by_text.put(a, "0", ground);
    for (e.globals.items) |g| {
        const text = e.names.get(g);
        const zero = std.mem.eql(u8, text, "0") or std.ascii.eqlIgnoreCase(text, "gnd");
        const n = if (zero) ground else w.fresh();
        try w.globals.put(a, g, n);
        try w.by_text.put(a, try std.ascii.allocLowerString(a, text), n);
    }
    const none: Flat = .{ .devs = &.{}, .cut = true };
    if (e.top == NONE) return none;
    if (!try walk(&w)) return none;
    try code(&w);
    // A port no device is on is a net too: they are numbered before the table is made.
    for (e.ports(e.top)) |port| if (port != NONE) {
        _ = try w.net(0, port);
    };
    const ext = try a.alloc(bool, w.n);
    @memset(ext, false);
    // A cell looked at alone goes on outside at its ports.
    for (e.ports(e.top)) |port| if (port != NONE) {
        ext[try w.net(0, port)] = true;
    };
    const g: roles.Graph = .{
        .devs = w.graph.items,
        .nets = w.n,
        .ground = ground,
        .ext = ext[0..w.n],
    };
    const got = try roles.recognize(a, &g);
    for (w.devs.items, w.of.items) |*d, i| d.roles = got.roles[i];
    return .{ .devs = w.devs.items };
}

/// Flattens the hierarchy; false when it is too large.
fn walk(w: *Walk) Allocator.Error!bool {
    assert(w.e.top != NONE);
    assert(w.devs.items.len == 0);
    const e = w.e;
    var path: std.ArrayList(u8) = .empty;
    var stack: std.ArrayList(Frame) = .empty;
    const top = e.instsOf(e.top);
    // Only a bench has elements that are not the design.
    const row = e.cells.items[e.defs.cell.items[e.top]].row;
    const file = if (row == NONE) null else w.p.interface(row);
    const tests = if (file) |d| d.kind == .shbench else true;
    const under = tests and for (top[0]..top[1]) |r| {
        if (e.insts.target.items[r] == .def and e.insts.ignore.items[r] == .no) break true;
    } else false;
    const cell = cellOf(e, e.top);
    try stack.append(w.a, .{ .row = top[0], .end = top[1], .id = 0, .base = 0, .cell = cell });
    var ids: u32 = 0;
    var seen: usize = 0;
    // Each pass looks at one row or closes a definition: `ROWS_MAX` rows at most.
    while (stack.items.len > 0) {
        const f = &stack.items[stack.items.len - 1];
        path.shrinkRetainingCapacity(f.base);
        if (f.row == f.end) {
            _ = stack.pop();
            continue;
        }
        const r = f.row;
        f.row += 1;
        seen += 1;
        if (seen > ROWS_MAX or w.devs.items.len >= DEVS_MAX) return false;
        if (e.insts.ignore.items[r] != .no) continue;
        try path.appendSlice(w.a, e.names.get(e.insts.name.items[r]));
        switch (e.insts.target.items[r]) {
            .leaf => |i| {
                const l = w.leaves[i] orelse continue;
                const bench = under and f.id == 0;
                try leaf(w, &l, r, f.id, f.cell, path.items, bench);
            },
            .def => |d| {
                if (stack.items.len == DEPTH_MAX) return false;
                ids += 1;
                for (e.ports(d), 0..) |port, k| {
                    const conns = e.conns(r);
                    const outer = if (k < conns.len) conns[k] else NONE;
                    const n = try w.net(f.id, outer);
                    if (w.globals.contains(port)) continue;
                    try w.nets.put(w.a, (@as(u64, ids) << 32) | port, n);
                }
                try path.append(w.a, '/');
                const rows = e.instsOf(d);
                try stack.append(w.a, .{
                    .row = rows[0],
                    .end = rows[1],
                    .id = ids,
                    .base = path.items.len,
                    .cell = cellOf(e, d),
                });
            },
        }
    }
    return true;
}

fn cellOf(e: *const Elab, d: u32) []const u8 {
    return e.names.get(e.cells.items[e.defs.cell.items[d]].cell);
}

/// Adds leaf row `r` at `path`: to the graph, and to the design unless it is the bench's own.
// tidy: allow(too-many-parameters) one row of the walk and where it is
fn leaf(
    w: *Walk,
    l: *const Leaf,
    r: usize,
    frame: u32,
    cell: []const u8,
    path: []const u8,
    bench: bool,
) Allocator.Error!void {
    assert(path.len > 0);
    assert(w.devs.items.len == w.of.items.len);
    const e = w.e;
    const letter = if (l.letter != 0) l.letter else std.ascii.toUpper(path[localAt(path)]);
    const kind: roles.Kind = switch (letter) {
        'M' => .mos,
        'R' => .res,
        'C' => .cap,
        'V' => .vsrc,
        'I' => .isrc,
        else => return,
    };
    const conns = e.conns(r);
    var n: [4]u32 = @splat(roles.NONE);
    for (&n, l.at) |*x, at| if (at != NONE and at < conns.len) {
        x.* = try w.net(frame, conns[at]);
    };
    if (n[0] == roles.NONE or n[2] == roles.NONE) return;
    if (kind == .mos and n[1] == roles.NONE) return;
    const dev: roles.Device = if (kind == .mos)
        .{ .kind = .mos, .pol = l.pol, .d = n[0], .g = n[1], .s = n[2], .b = n[3] }
    else
        .{ .kind = kind, .d = n[0], .s = n[2] };
    var d: Dev = .{ .path = "", .cell = cell, .kind = .mos };
    sizes(e, r, kind, &d);
    try w.graph.append(w.a, dev);
    if (bench) return;
    d.kind = switch (kind) {
        .mos => .mos,
        .res => .res,
        .cap => .cap,
        .vsrc, .isrc => return,
    };
    d.path = try w.a.dupe(u8, path);
    try w.of.append(w.a, @intCast(w.graph.items.len - 1));
    try w.devs.append(w.a, d);
}

fn localAt(path: []const u8) usize {
    assert(path.len > 0);
    return if (std.mem.lastIndexOfScalar(u8, path, '/')) |i| i + 1 else 0;
}

/// The sizes of row `r`: what is a width, a length, a value and how many, whatever the kit calls
/// them.
fn sizes(e: *const Elab, r: usize, kind: roles.Kind, d: *Dev) void {
    assert(r < e.insts.name.items.len);
    assert(std.math.isNan(d.w));
    var times: f64 = 1;
    const range = e.paramsOf(r);
    for (range[0]..range[1]) |k| {
        const name = e.names.get(e.insts.param_name.items[k]);
        const x = number(e, k);
        if (!std.math.isNan(x)) switch (sizeOf(name, kind)) {
            .w => d.w = x,
            .l => d.l = x,
            .value => d.value = x,
            .times => times *= x,
            .rest => {},
        };
    }
    d.w *= times;
    if (kind == .cap) d.value *= times;
    if (kind == .res and times > 0) d.value /= times;
    // A kit's resistor or capacitor is given by its shape.
    if (kind != .mos and std.math.isNan(d.value)) {
        d.value = if (kind == .cap) d.w * d.l else d.l / d.w;
    }
    if (kind != .mos) d.w, d.l = .{ nan, nan };
}

const Size = enum { w, l, value, times, rest };

fn sizeOf(name: []const u8, kind: roles.Kind) Size {
    const Names = struct { []const []const u8, Size };
    const common = [_]Names{
        .{ &.{ "w", "width" }, .w },
        .{ &.{ "l", "length" }, .l },
        .{ &.{ "m", "mult", "multi", "mf", "nf", "ng", "fingers" }, .times },
    };
    for (common) |n| for (n[0]) |x| if (std.ascii.eqlIgnoreCase(x, name)) return n[1];
    const own: []const []const u8 = switch (kind) {
        .res => &.{ "value", "r", "res", "resistance" },
        .cap => &.{ "value", "c", "cap", "capacitance" },
        .mos => &.{},
        .vsrc, .isrc => &.{ "value", "dc" },
    };
    for (own) |x| if (std.ascii.eqlIgnoreCase(x, name)) return .value;
    return .rest;
}

/// Param entry `k` as a number, also when it is a text that is one (`1k`, `2.5u`); NaN for none.
fn number(e: *const Elab, k: usize) f64 {
    if (e.insts.param_val.items[k].asF64()) |x| return x;
    return spice(e.names.get(e.insts.param_text.items[k]));
}

fn spice(text: []const u8) f64 {
    const s = std.mem.trim(u8, text, " \t\"'");
    return switch (expr.num_text.parseNum(s)) {
        .ok => |x| if (std.math.isFinite(x)) x else nan,
        .err => nan,
    };
}

/// What leaf impl `i` is; null for what is no device here.
fn leafOf(w: *Walk, i: usize) Allocator.Error!?Leaf {
    assert(i < w.e.impls.cell.items.len);
    const e = w.e;
    const ci = e.impls.cell.items[i];
    const f = &e.cells.items[ci];
    const t = e.impls.template.items[i];
    const template = if (t == NONE) "" else e.names.get(t);
    const d: ?*const doc.Document = if (f.row == NONE) null else w.p.interface(f.row);
    const prefix = if (d) |x| x.headerValue("prefix") else null;
    const category = if (d) |x| x.headerValue("category") else null;
    const bare = std.mem.trimStart(u8, skip(template, "{spiceprefix}"), " ");
    const named = std.mem.startsWith(u8, bare, "{name}");
    const written: u8 = if (bare.len > 0 and bare[0] != '{') std.ascii.toUpper(bare[0]) else 0;
    var pins: std.ArrayList(draw.symbols.Pin) = .empty;
    var at: std.ArrayList(u32) = .empty;
    var inherited = f.bits_total;
    for (f.pin_name.items, 0..) |pn, k| {
        if (f.pin_alias.items[k] != NONE) continue;
        const bits = f.pin_bit_start.items[k + 1] - f.pin_bit_start.items[k];
        if (bits != 1 or pins.items.len == 8) return null;
        const off = if (f.pin_off.items[k] != NONE) f.pin_off.items[k] else blk: {
            inherited += 1;
            break :blk inherited - 1;
        };
        try pins.append(w.a, .{ .name = e.names.get(pn), .at = .{ 0, 0 } });
        try at.append(w.a, off);
    }
    var l: Leaf = .{ .letter = written, .cell = std.hash.Wyhash.hash(0, e.names.get(f.cell)) };
    const letter = [1]u8{written};
    const by: ?[]const u8 = prefix orelse if (written != 0) &letter else null;
    if (by) |b| if (b.len == 1) switch (std.ascii.toUpper(b[0])) {
        'V', 'I' => |c| {
            l.letter = c;
            return twoPins(&l, at.items);
        },
        else => {},
    };
    if (try draw.symbols.classOf(w.a, by, category, pins.items)) |c| {
        return classed(w, &l, c.cls, c.polarity, c.roles, at.items, f, template);
    }
    // A kit's device that is a subcircuit, with nothing said of it but its model.
    if (written == 'X' and pins.items.len >= 3 and model(modelOf(e, f, template)) != .none) {
        const c = (try draw.symbols.classOf(w.a, "M", null, pins.items)) orelse return null;
        return classed(w, &l, c.cls, c.polarity, c.roles, at.items, f, template);
    }
    if (named and prefix == null and at.items.len == 2) {
        l.letter = 0;
        return twoPins(&l, at.items);
    }
    return null;
}

fn skip(text: []const u8, head: []const u8) []const u8 {
    return if (std.mem.startsWith(u8, text, head)) text[head.len..] else text;
}

fn twoPins(l: *const Leaf, at: []const u32) ?Leaf {
    if (at.len < 2) return null;
    var out = l.*;
    out.at = .{ at[0], NONE, at[1], NONE };
    return out;
}

/// `l` as `classOf` sees it.
// tidy: allow(too-many-parameters) a leaf and what its cell says it is
fn classed(
    w: *Walk,
    l: *const Leaf,
    cls: []const u8,
    polarity: []const u8,
    pin_roles: []const []const u8,
    at: []const u32,
    f: *const elab.Iface,
    template: []const u8,
) Allocator.Error!?Leaf {
    assert(pin_roles.len == at.len);
    var out = l.*;
    const eql = std.mem.eql;
    if (eql(u8, cls, "mos")) {
        out.letter = 'M';
        for (pin_roles, at) |r, x| {
            for ([_][]const u8{ "drain", "gate", "source", "bulk" }, &out.at) |want, *slot| {
                if (eql(u8, r, want)) slot.* = x;
            }
        }
        out.pol = if (eql(u8, polarity, "n")) .n else if (eql(u8, polarity, "p")) .p else blk: {
            const m = model(modelOf(w.e, f, template));
            break :blk if (m != .none) m else model(w.e.names.get(f.stem));
        };
        return out;
    }
    if (eql(u8, cls, "res") or eql(u8, cls, "cap")) {
        out.letter = if (cls[0] == 'r') 'R' else 'C';
        for (pin_roles, at) |r, x| {
            if (eql(u8, r, "a")) out.at[0] = x;
            if (eql(u8, r, "b")) out.at[2] = x;
        }
        return out;
    }
    return null;
}

/// Where a leaf's model is named: its template.
// ponytail: a template whose model is a parameter (`{model}`) is read by the cell's name; read the
// row's parameter when a kit has one cell for both polarities.
fn modelOf(e: *const Elab, f: *const elab.Iface, template: []const u8) []const u8 {
    const stem = e.names.get(f.stem);
    return if (model(template) != .none) template else stem;
}

/// The polarity a model's or a cell's name says: none when it says neither, or both.
pub fn model(text: []const u8) roles.Pol {
    const n = any(text, &.{ "nmos", "nfet", "nch", "nsvt", "nlvt", "nhvt" });
    const p = any(text, &.{ "pmos", "pfet", "pch", "psvt", "plvt", "phvt" });
    if (n == p or any(text, &.{"cap_"})) return .none;
    return if (n) .n else .p;
}

fn any(text: []const u8, words: []const []const u8) bool {
    for (words) |w| if (std.ascii.findIgnoreCase(text, w) != null) return true;
    return false;
}

/// The bench's code: its sources, resistors and capacitors join the graph.
fn code(w: *Walk) Allocator.Error!void {
    assert(w.by_text.contains("0"));
    const b = &w.e.bench;
    for (b.code_lines.items) |line| {
        const text = std.mem.trim(u8, w.e.names.get(line), " \t\r");
        if (text.len == 0) continue;
        const kind: roles.Kind = switch (std.ascii.toUpper(text[0])) {
            'V' => .vsrc,
            'I' => .isrc,
            'R' => .res,
            'C' => .cap,
            else => continue,
        };
        var words = std.mem.tokenizeAny(u8, text, " \t(),");
        _ = words.next();
        const x = words.next() orelse continue;
        const y = words.next() orelse continue;
        const value = words.next() orelse "";
        var d: roles.Device = .{ .kind = kind, .d = try w.named(x), .s = try w.named(y) };
        // `1.8`, `dc 1.8`, `{VDD}`: what a supply is written as.
        const dc = std.ascii.eqlIgnoreCase(value, "dc");
        if (kind == .vsrc) d.dc = valueOf(w.e, if (dc) words.next() orelse "" else value);
        try w.graph.append(w.a, d);
    }
}

/// A code line's value: a number, or `{VAR}` of a var that is one.
fn valueOf(e: *const Elab, text: []const u8) f64 {
    const v = std.mem.trim(u8, text, "{}");
    if (v.len == text.len) return spice(text);
    for (e.bench.var_name.items, e.bench.var_text.items) |n, t| {
        if (std.ascii.eqlIgnoreCase(e.names.get(n), v)) return spice(e.names.get(t));
    }
    return nan;
}
