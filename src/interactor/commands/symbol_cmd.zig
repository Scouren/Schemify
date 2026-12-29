//! Symbol generation and net labels: Make symbol from schematic (pins from the ports, a box, the
//! names), Make schematic from symbol (a port per pin without one), Attach net labels to the pins
//! of the selected instances, symbol pins from the selected ports, and labels or ports from the
//! highlighted nets attached to the pointer. Each edit is one undo entry; a command with nothing to
//! do says so. Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const commands = @import("../../entity/commands/cmd.zig");
const doc = @import("../../entity/doc/doc.zig");
const format = @import("../../entity/format/format.zig");
const scene = @import("../../entity/scene/scene.zig");
const selection = @import("../../entity/selection/selection.zig");
const ed = @import("editor.zig");
const apply = @import("apply.zig");
const asks = @import("asks.zig");
const highlight_cmd = @import("highlight_cmd.zig");
const symbol_gen = @import("../netlist/draw/draw.zig").symbol_gen;
const Cmd = commands.Cmd;
const Editor = ed.Editor;
const Orient = format.Orient;
const RecordBuf = doc.RecordBuf;
const Pair = [2][]const u8;
const Pt = selection.Pt;
const DocHandle = doc.open.DocHandle;
const UNIT = scene.UNIT;

/// The step of a column of ports or labels.
const PITCH: i32 = 20 * UNIT;
/// The argument of `symbol.make_symbol_from_schematic` that says yes to what it asks.
pub const REPLACE = "replace";

/// Runs the owned `cmd`. Returns whether anything visible changed.
pub fn run(e: *Editor, reqs: *apply.Reqs, cmd: Cmd, arg: []const u8) Allocator.Error!bool {
    assert(e.active() != null);
    const h, _ = e.active().?;
    const a = e.frame.allocator();
    switch (cmd) {
        .make_symbol => try makeSymbol(e, reqs, h, std.mem.eql(u8, arg, REPLACE)),
        .make_schematic => {
            const ops = try makeSchematic(e, a, h, e.pointerWorld());
            if (ops.len == 0) try e.say("every pin already has a port");
            try apply.commit(e, reqs, h, "make schematic", ops);
        },
        .attach_labels => {
            const ops = try attachLabels(e, a, h);
            if (ops.len == 0) try e.say("no unconnected pins on the selected instances");
            try apply.commit(e, reqs, h, "attach labels", ops);
        },
        .pins_from_ports => {
            const ops = try pinsFromPorts(a, e.project.doc(h).?, e.selected());
            if (ops.len == 0) try e.say("select schematic ports without a pin");
            try apply.commit(e, reqs, h, "pins from ports", ops);
        },
        .labels_from_nets, .labels_from_nets_i, .ports_from_nets => try fromNets(e, cmd),
        else => unreachable,
    }
    return true;
}

/// Symbol → Make symbol from schematic: pins from the ports (inputs left, outputs and
/// inouts right), a box, the cell name and pin names; replaces the cell's pins and symbol
/// graphics, which it asks about first unless `sure`.
fn makeSymbol(e: *Editor, reqs: *apply.Reqs, h: DocHandle, sure: bool) Allocator.Error!void {
    const a = e.frame.allocator();
    const d = e.project.doc(h).?;
    if (d.kind != .shcomp) return e.say("Only a cell with a schematic can make its symbol from it");
    const ports = try portList(a, d);
    if (ports.len == 0) {
        return e.say("The schematic has no ports to make a symbol from: add them with Symbol > " ++
            "Input port and Output port");
    }
    const ops = try symbol_gen.replace(a, d, ports, e.opts.symbol_width);
    const has = d.pins.len + d.graphics.len > 0;
    if (has and try isDrawn(a, d, ops)) return e.say("The symbol already is what the ports make");
    const person = if (e.who) |w| w == .user else false;
    if (has and person and !sure) return asks.beforeSymbol(e, h);
    try e.sayf("{s} the symbol with {d} pin(s)", .{ if (has) "Replaced" else "Made", ports.len });
    try apply.commit(e, reqs, h, "make symbol", ops);
}

/// Whether the symbol of `d` is the records `ops` would put in its place, in whatever order: an
/// insert goes after the last of its kind.
fn isDrawn(a: Allocator, d: *const doc.Document, ops: []const doc.Op) Allocator.Error!bool {
    var left: std.ArrayList(RecordBuf) = .empty;
    for ([_]doc.TableId{ .pins, .graphics }) |t| for (0..d.tableLen(t)) |r| {
        try left.append(a, try d.record(a, .at(t, @intCast(r))));
    };
    for (ops) |*op| if (op.* == .insert) {
        const k = for (left.items, 0..) |*old, k| {
            if (old.eql(&op.insert.rec)) break k;
        } else return false;
        _ = left.swapRemove(k);
    };
    return left.items.len == 0;
}

/// The ports of `d` by name and direction, each name once: the inputs before the rest, each from
/// the top of the sheet to its foot.
fn portList(a: Allocator, d: *const doc.Document) Allocator.Error![]const Pair {
    const order = try a.alloc(usize, d.ports.len);
    for (order, 0..) |*o, i| o.* = i;
    const By = struct {
        d: *const doc.Document,
        fn less(c: @This(), x: usize, y: usize) bool {
            const p, const q = .{ c.d.ports.get(x), c.d.ports.get(y) };
            return if (p.y != q.y) p.y < q.y else p.x < q.x;
        }
    };
    std.mem.sort(usize, order, By{ .d = d }, By.less);
    var out: std.ArrayList(Pair) = try .initCapacity(a, order.len);
    for ([_]bool{ true, false }) |inputs| for (order) |i| {
        const dir = scene.draw.portDir(d, i);
        const name = d.strings.get(d.ports.items(.text)[i]);
        if ((dir == .in) != inputs or listed(out.items, name)) continue;
        out.appendAssumeCapacity(.{ try a.dupe(u8, name), dir.asStr() });
    };
    return out.items;
}

fn listed(ports: []const Pair, name: []const u8) bool {
    for (ports) |p| if (std.mem.eql(u8, p[0], name)) return true;
    return false;
}

/// Symbol → Make schematic from symbol: a port for every pin without one, in a column at
/// `at` (inputs R0, outputs R180).
fn makeSchematic(e: *Editor, a: Allocator, h: DocHandle, at: Pt) Allocator.Error![]doc.Op {
    const d = e.project.doc(h).?;
    if (d.kind != .shcomp) {
        try e.say("make schematic: the active cell is not a .shcomp");
        return &.{};
    }
    var ops: std.ArrayList(doc.Op) = .empty;
    const pins = d.pins.slice();
    var k: i32 = 0;
    for (pins.items(.name), pins.items(.dir)) |n, dir| {
        const name = try a.dupe(u8, d.strings.get(n));
        const has = for (d.ports.items(.text)) |t| {
            if (std.mem.eql(u8, d.strings.get(t), name)) break true;
        } else false;
        if (has) continue;
        const o: Orient = if (dir == .out) .R180 else .R0;
        const to: Pt = .{ at[0], at[1] +| k * PITCH };
        const rec = try scene.edit.placed(a, .port, to, o, name, scene.edit.AUTO_ID);
        try ops.append(a, .{ .insert = .{ .rec = rec } });
        k += 1;
    }
    assert(ops.items.len <= pins.len);
    return ops.items;
}

/// Symbol → Attach net labels: a label named after the pin on every pin of the selected
/// instances that touches nothing else, its name on the side away from the instance.
fn attachLabels(e: *Editor, a: Allocator, h: DocHandle) Allocator.Error![]doc.Op {
    assert(e.project.doc(h) != null);
    const d = e.project.doc(h).?;
    const conn = e.scene.conn.slice();
    var occupied: std.ArrayList(Pt) = .empty;
    for (conn.items(.p), conn.items(.owner)) |p, owner| {
        if (owner != scene.NONE) try occupied.append(a, p);
    }
    std.mem.sortUnstable(Pt, occupied.items, {}, ptLess);
    var ops: std.ArrayList(doc.Op) = .empty;
    for (e.selected()) |k| {
        if (k.table() != .instances) continue;
        const loc = scene.edit.locOf(d, k) orelse continue;
        const cellref = d.strings.get(d.instances.items(.cell)[loc.row]);
        const row = e.project.resolve(h, cellref) catch continue;
        const iface = e.project.interface(row) orelse continue;
        const pts = try scene.wiring.instPins(a, &e.project, h, d, loc.row);
        try e.syms.ensure(e.gpa, &e.project, row);
        const sym = e.syms.get(row).?;
        for (pts, iface.pins.items(.name), 0..) |q, n, pin| {
            // The pin itself is one connection point; anything else touching it is another.
            if (countAt(occupied.items, q) > 1) continue;
            const name = try a.dupe(u8, iface.strings.get(n));
            const o = outward(sym, pin, d.instances.items(.orient)[loc.row]);
            // What the part writes beside the pin is left clear by a short wire.
            const at = if (e.scene.find(k)) |i|
                past(e.scene.objs.bbox(i), q, o, occupied.items)
            else
                q;
            if (!std.meta.eql(at, q)) {
                const stub = try scene.edit.wireRec(a, scene.edit.AUTO_ID, q, at, &.{});
                try ops.append(a, .{ .insert = .{ .rec = stub } });
            }
            const rec = try scene.edit.placed(a, .label, at, o, name, scene.edit.AUTO_ID);
            try ops.append(a, .{ .insert = .{ .rec = rec } });
        }
    }
    return ops.items;
}

/// The first grid point from pin `q` in the direction of `o` that is past `box`; `q` when that is
/// where it is already, or something of `occupied` is on the way.
fn past(box: [4]i32, q: Pt, o: Orient, occupied: []const Pt) Pt {
    const way = scene.geometry.place(o, .{ 0, 0 }, .{ 1, 0 });
    const left = if (way[0] > 0) box[2] - q[0] else if (way[0] < 0)
        q[0] - box[0]
    else if (way[1] > 0) box[3] - q[1] else q[1] - box[1];
    if (left <= 2 * scene.PIN_HALF) return q; // the pin's own square
    const grid = 10 * UNIT;
    const far = @divTrunc(left + grid - 1, grid) * grid;
    const at: Pt = .{ q[0] +| way[0] * far, q[1] +| way[1] * far };
    for (occupied) |p| {
        if (std.meta.eql(p, at) or scene.wiring.onInterior(p, q, at)) return q;
    }
    return at;
}

/// The label orientation that points away from an instance turned `o` at pin `k` of its symbol:
/// the way the pin's lead runs, else away from the middle of the pins.
fn outward(sym: *const scene.symbols.SymPrims, k: usize, o: Orient) Orient {
    const pin = sym.pins.items[k];
    const from: Pt = for (sym.lines.items) |l| {
        const p: Pt, const q: Pt = .{ l.c[0..2].*, l.c[2..4].* };
        if (std.meta.eql(p, pin)) break q;
        if (std.meta.eql(q, pin)) break p;
    } else .{ @divTrunc(sym.bbox[0] +| sym.bbox[2], 2), @divTrunc(sym.bbox[1] +| sym.bbox[3], 2) };
    const dx = pin[0] -| from[0];
    const dy = pin[1] -| from[1];
    const flat = @abs(dx) >= @abs(dy);
    const way: Pt = if (flat) .{ if (dx < 0) -1 else 1, 0 } else .{ 0, if (dy < 0) -1 else 1 };
    const to = scene.geometry.place(o, .{ 0, 0 }, way);
    return for ([_]Orient{ .R0, .R90, .R180, .R270 }) |x| {
        if (std.meta.eql(scene.geometry.place(x, .{ 0, 0 }, .{ 1, 0 }), to)) break x;
    } else unreachable; // a quarter turn for each of the four ways
}

fn ptLess(_: void, x: Pt, y: Pt) bool {
    return if (x[0] != y[0]) x[0] < y[0] else x[1] < y[1];
}

fn countAt(sorted: []const Pt, q: Pt) usize {
    const lo = std.sort.lowerBound(Pt, sorted, q, orderPt);
    const hi = std.sort.upperBound(Pt, sorted, q, orderPt);
    return hi - lo;
}

fn orderPt(q: Pt, x: Pt) std.math.Order {
    if (ptLess({}, q, x)) return .lt;
    return if (ptLess({}, x, q)) .gt else .eq;
}

/// Symbol → Create symbol pins from selected schematic ports: one pin per selected port
/// whose name has no pin yet, at the port's position.
fn pinsFromPorts(
    a: Allocator,
    d: *const doc.Document,
    sel: []const selection.ObjKey,
) Allocator.Error![]doc.Op {
    if (d.kind != .shcomp) return &.{};
    var made: std.StringHashMapUnmanaged(void) = .empty;
    var ops: std.ArrayList(doc.Op) = .empty;
    for (try scene.edit.selectedRecords(a, d, sel)) |s| {
        if (s.rec.kind != .port) continue;
        const name = s.rec.fields[4];
        const have = for (d.pins.items(.name)) |n| {
            if (std.mem.eql(u8, d.strings.get(n), name)) break true;
        } else false;
        if (have or made.contains(name)) continue;
        const dir = scene.draw.portDir(d, s.loc.row).asStr();
        const rec = try fieldsOf(a, .pin, &.{ name, dir, s.rec.fields[1], s.rec.fields[2] });
        try ops.append(a, .{ .insert = .{ .rec = rec } });
        try made.put(a, name, {});
    }
    assert(ops.items.len <= sel.len);
    return ops.items;
}

/// Labels or ports named after the highlighted nets of the shown level, in a column,
/// attached to the pointer as a paste.
fn fromNets(e: *Editor, cmd: Cmd) Allocator.Error!void {
    const names = try highlight_cmd.localNames(e, e.frame.allocator());
    if (names.len == 0) return e.say("no highlighted nets at this level (k)");
    const ta = e.toolArena();
    const kind: format.RecordKind = if (cmd == .ports_from_nets) .port else .label;
    const prefix: []const u8 = if (cmd == .labels_from_nets_i) "i" else "";
    const recs = try ta.alloc(RecordBuf, names.len);
    for (recs, names, 0..) |*r, n, i| {
        const text = try std.fmt.allocPrint(ta, "{s}{s}", .{ prefix, n });
        const at: Pt = .{ 0, @as(i32, @intCast(i)) * PITCH };
        r.* = try scene.edit.placed(ta, kind, at, .R0, text, scene.edit.AUTO_ID);
    }
    const at = e.pointerWorld();
    e.g.tool = .{ .place = .{ .what = .{ .paste = recs }, .at = at, .lin = .identity } };
}

/// A record of `kind` with positional `fields`.
fn fieldsOf(a: Allocator, kind: format.RecordKind, fields: []const []const u8) !RecordBuf {
    var r: RecordBuf = .init(kind);
    const own = try a.alloc([]const u8, fields.len);
    for (own, fields) |*o, f| o.* = try a.dupe(u8, f);
    r.fields = own;
    return r;
}
