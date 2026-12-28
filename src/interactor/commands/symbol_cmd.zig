//! Symbol generation and net labels: Make symbol from schematic (pins from the ports, a box, the
//! names), Make schematic from symbol (a port per pin without one), Attach net labels to the pins
//! of the selected instances, symbol pins from the selected ports, and labels or ports from the
//! highlighted nets attached to the pointer. Each edit is one undo entry; a command with nothing to
//! do says so. Allocation failure is the only error. ponytail: `symbol.make_subcircuit` is not
//! ported; it stays the stub's refusal.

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
const highlight_cmd = @import("highlight_cmd.zig");
const Cmd = commands.Cmd;
const Editor = ed.Editor;
const Orient = format.Orient;
const RecordBuf = doc.RecordBuf;
const Pt = selection.Pt;
const UNIT = scene.UNIT;

/// Pin pitch of generated symbols and port columns.
pub const PITCH: i32 = 20 * UNIT;

/// Runs the owned `cmd`. Returns whether anything visible changed.
pub fn run(e: *Editor, reqs: *apply.Reqs, cmd: Cmd) Allocator.Error!bool {
    assert(e.active() != null);
    const h, _ = e.active().?;
    const a = e.frame.allocator();
    switch (cmd) {
        .make_symbol => try apply.commit(e, reqs, h, "make symbol", try makeSymbol(e, a, h)),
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
/// graphics.
fn makeSymbol(e: *Editor, a: Allocator, h: doc.open.DocHandle) Allocator.Error![]doc.Op {
    assert(e.project.doc(h) != null);
    const d = e.project.doc(h).?;
    if (d.kind != .shcomp) {
        try e.say("make symbol: only a .shcomp has a symbol and a schematic");
        return &.{};
    }
    const p = d.ports.slice();
    const ports = try a.alloc(Port, p.len);
    for (ports, 0..) |*o, i| o.* = .{
        .name = try a.dupe(u8, d.strings.get(p.items(.text)[i])),
        .o = p.items(.orient)[i],
        .at = .{ p.items(.x)[i], p.items(.y)[i] },
    };
    const recs = try symbolRecords(a, ports, e.opts.symbol_width);
    if (recs.len == 0) {
        try e.say("make symbol: the schematic has no ports");
        return &.{};
    }
    return replaceSymbolOps(a, d, recs);
}

/// Symbol → Make schematic from symbol: a port for every pin without one, in a column at
/// `at` (inputs R0, outputs R180).
fn makeSchematic(e: *Editor, a: Allocator, h: doc.open.DocHandle, at: Pt) Allocator.Error![]doc.Op {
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
/// instances that touches nothing else.
fn attachLabels(e: *Editor, a: Allocator, h: doc.open.DocHandle) Allocator.Error![]doc.Op {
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
        for (pts, iface.pins.items(.name)) |q, n| {
            // The pin itself is one connection point; anything else touching it is another.
            if (countAt(occupied.items, q) > 1) continue;
            const name = try a.dupe(u8, iface.strings.get(n));
            const rec = try scene.edit.placed(a, .label, q, .R0, name, scene.edit.AUTO_ID);
            try ops.append(a, .{ .insert = .{ .rec = rec } });
        }
    }
    return ops.items;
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
/// whose name has no pin yet, at the port's position (R180/MR0 ports are outputs).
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
        const o = s.rec.fields[3];
        const dir: []const u8 = if (std.mem.eql(u8, o, "R180") or std.mem.eql(u8, o, "MR0"))
            "out"
        else if (std.mem.eql(u8, o, "R0") or std.mem.eql(u8, o, "MR180")) "in" else "inout";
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

// ---- generated symbols ----

/// A schematic port as the symbol generator reads it.
pub const Port = struct { name: []const u8, o: Orient, at: Pt };

const Right = struct { name: []const u8, dir: []const u8 };

/// A generated symbol for `ports` (Symbol → Make symbol): pins first (inputs, `R0` and
/// `MR180` ports, on the left; outputs, `R180` and `MR0`, and inouts on the right, each side
/// top to bottom in the ports' (y, x) order, one per name), then the graphics (a box `width`
/// wide, pin leads, pin names, the `{name}` text). Empty with no ports.
pub fn symbolRecords(a: Allocator, ports: []const Port, width: i32) Allocator.Error![]RecordBuf {
    const order = try a.alloc(usize, ports.len);
    for (order, 0..) |*o, i| o.* = i;
    const By = struct {
        ports: []const Port,
        fn less(c: @This(), x: usize, y: usize) bool {
            const p, const q = .{ c.ports[x].at, c.ports[y].at };
            return ptLess({}, .{ p[1], p[0] }, .{ q[1], q[0] });
        }
    };
    std.mem.sort(usize, order, By{ .ports = ports }, By.less);
    var left: std.ArrayList([]const u8) = .empty;
    var right: std.ArrayList(Right) = .empty;
    for (order) |i| {
        const name = ports[i].name;
        if (listed(left.items, right.items, name)) continue;
        switch (ports[i].o) {
            .R0, .MR180 => try left.append(a, name),
            .R180, .MR0 => try right.append(a, .{ .name = name, .dir = "out" }),
            else => try right.append(a, .{ .name = name, .dir = "inout" }),
        }
    }
    if (left.items.len == 0 and right.items.len == 0) return &.{};
    const n: i32 = @intCast(@max(left.items.len, right.items.len));
    const half_w: i32 = @max(@divTrunc(width, 2), 2 * PITCH);
    const top = @divTrunc(-(n * PITCH), 2) - @divTrunc(PITCH, 2);
    const bottom = top + (n + 1) * PITCH;
    var pins: std.ArrayList(RecordBuf) = .empty;
    var gfx: std.ArrayList(RecordBuf) = .empty;
    try gfx.append(a, try fieldsOf(a, .rect, &.{
        try scene.xrecord.coord(a, -half_w + PITCH), try scene.xrecord.coord(a, top),
        try scene.xrecord.coord(a, half_w - PITCH),  try scene.xrecord.coord(a, bottom),
    }));
    try gfx.append(a, try (try fieldsOf(a, .stext, &.{
        "0", try scene.xrecord.coord(a, top - 15 * UNIT), "R0", "{name}",
    })).attr(a, "hcenter", &.{}));
    for (left.items, 0..) |name, k| {
        const y = top + (@as(i32, @intCast(k)) + 1) * PITCH;
        try pins.append(a, try pinRec(a, name, "in", -half_w, y));
        try gfx.append(a, try scene.edit.shape(a, .line, .{ -half_w, y }, .{ -half_w + PITCH, y }));
        try gfx.append(a, try labelRec(a, name, -half_w + PITCH + 2 * UNIT, y));
    }
    for (right.items, 0..) |r, k| {
        const y = top + (@as(i32, @intCast(k)) + 1) * PITCH;
        try pins.append(a, try pinRec(a, r.name, r.dir, half_w, y));
        try gfx.append(a, try scene.edit.shape(a, .line, .{ half_w - PITCH, y }, .{ half_w, y }));
        const chars = std.unicode.utf8CountCodepoints(r.name) catch r.name.len;
        const w: i32 = @intCast(chars * 6 * UNIT);
        try gfx.append(a, try labelRec(a, r.name, half_w - PITCH - 2 * UNIT - w, y));
    }
    assert(gfx.items.len == 2 + 2 * pins.items.len);
    try pins.appendSlice(a, gfx.items);
    return pins.items;
}

fn listed(left: []const []const u8, right: []const Right, name: []const u8) bool {
    for (left) |l| if (std.mem.eql(u8, l, name)) return true;
    for (right) |r| if (std.mem.eql(u8, r.name, name)) return true;
    return false;
}

fn pinRec(a: Allocator, name: []const u8, dir: []const u8, x: i32, y: i32) !RecordBuf {
    const xs = try scene.xrecord.coord(a, x);
    return fieldsOf(a, .pin, &.{ name, dir, xs, try scene.xrecord.coord(a, y) });
}

fn labelRec(a: Allocator, name: []const u8, x: i32, y: i32) !RecordBuf {
    const xs = try scene.xrecord.coord(a, x);
    const ys = try scene.xrecord.coord(a, y - 5 * UNIT);
    return (try fieldsOf(a, .stext, &.{ xs, ys, "R0", name })).attr(a, "size", &.{"0.2"});
}

/// A record of `kind` with positional `fields`.
fn fieldsOf(a: Allocator, kind: format.RecordKind, fields: []const []const u8) !RecordBuf {
    var r: RecordBuf = .init(kind);
    const own = try a.alloc([]const u8, fields.len);
    for (own, fields) |*o, f| o.* = try a.dupe(u8, f);
    r.fields = own;
    return r;
}

/// Ops replacing every pin and symbol graphic of `d` with `recs`.
fn replaceSymbolOps(
    a: Allocator,
    d: *const doc.Document,
    recs: []const RecordBuf,
) Allocator.Error![]doc.Op {
    assert(recs.len > 0);
    var ops: std.ArrayList(doc.Op) = .empty;
    for (d.pins.items(.name)) |n| {
        const key = try a.dupe(u8, d.strings.get(n));
        try ops.append(a, .{ .delete = .{ .kind = .pin, .key = key } });
    }
    // Row 0 each time: the rows of the graphics still to delete shift up.
    for (d.graphics.items(.shape)) |kind| {
        try ops.append(a, .{ .delete = .{ .kind = kind, .key = "0" } });
    }
    const deletes = ops.items.len;
    for (recs) |r| try ops.append(a, .{ .insert = .{ .rec = r } });
    assert(ops.items.len > deletes);
    return ops.items;
}
