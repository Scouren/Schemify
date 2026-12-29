//! Symbol → Make schematic and symbol from selected components (xschem Ctrl+Shift+H): the selection
//! moves into a new cell beside this one, under the name the person gives it, and an instance of it
//! takes its place, wired to the nets the selection boundary cut, so the parent's connectivity is
//! unchanged. Ports stay the parent's interface. The new cell has a port where each cut net touched
//! the rest and a symbol made from those ports (inputs left, outputs and inouts right). A global
//! net (ground, a supply) is no port: a side that loses its label gets one. The instance is placed
//! clear of what remains (`subckt_place.zig`); each pin is wired to every part of its net that
//! remains, by wires that touch no other net, else a label of the net's name joins them. One undo;
//! the new file leaves as a queued new cell (`saving.newFile`), indexed when it lands.
//!
//! Allocation failure is the only error. Texts live in the frame arena. ponytail: the cut scans
//! every item of both sides per net, O(cut nets x objects), as the test oracle does; the sorted
//! variant when a cell with thousands of cut nets shows up.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../../entity/doc/doc.zig");
const elab = @import("../../entity/elab/elab.zig");
const format = @import("../../entity/format/format.zig");
const scene = @import("../../entity/scene/scene.zig");
const selection = @import("../../entity/selection/selection.zig");
const ed = @import("editor.zig");
const apply = @import("apply.zig");
const bench_cmd = @import("bench_cmd.zig");
const canvas_ops = @import("canvas_ops.zig");
const files = @import("files.zig");
const net_members = @import("net_members.zig");
const place = @import("subckt_place.zig");
const saving = @import("saving.zig");
const symbol_gen = @import("../netlist/draw/draw.zig").symbol_gen;
const Editor = ed.Editor;
const Document = doc.Document;
const ObjKey = selection.ObjKey;
const Pt = selection.Pt;
const wiring = scene.wiring;

/// New cell names tried (`<cell>_sub1` ... `_sub99`).
const NAMES_MAX: u32 = 99;

const NO_COMP = place.NO_NET;
const NetSeg = place.NetSeg;
const Side = place.Side;

/// A net the boundary cuts: objects inside and outside the selection.
const Crossing = struct {
    net: u32,
    name: []const u8,
    dir: doc.PinDir,
    /// Where the new cell's port goes.
    port_at: Pt,
    /// Where the outside part touched the inside part (sorted, distinct).
    contacts: []const Pt,
    /// It is the same net in every cell.
    global: bool,
};

/// Make schematic and symbol from selected, the new cell called `name`; without one a person is
/// asked, and anyone else gets the first free `<cell>_sub<k>`. Returns true (the status changed).
pub fn run(
    e: *Editor,
    reqs: *apply.Reqs,
    h: doc.open.DocHandle,
    name: []const u8,
) Allocator.Error!bool {
    assert(e.selected().len <= doc.ops.OPS_MAX);
    const a = e.frame.allocator();
    var sel: std.ArrayList(ObjKey) = .empty;
    const d = e.project.doc(h) orelse return false;
    // A key an undo or another view's edit took away is not part of the new cell.
    for (e.selected()) |k| if (scene.edit.locOf(d, k) != null) switch (k.table()) {
        .instances, .wires, .labels, .noconns, .texts, .shapes => try sel.append(a, k),
        else => {},
    };
    if (sel.items.len == 0) {
        try e.say("select the components to move into a new cell");
        return true;
    }
    const cell = e.elab.current(e) orelse {
        try e.say("the cell is not elaborated");
        return true;
    };
    if (d.kind == .shprim) return false; // `Cmd.accepts` refuses a primitive first
    const path = e.session.docs.pathOf(h) orelse return false;
    if (!std.fs.path.isAbsolute(path)) { // a built-in library's cell: no folder to write in
        try e.sayf("{s}: a built-in cell; save a copy of it in the project first", .{path});
        return true;
    }
    const person = if (e.who) |w| w == .user else false;
    if (name.len == 0 and person) {
        const free = try freeName(e, h, path) orelse "";
        e.openText(.new_cell, "Name of the new cell");
        e.dialogs.open.text.typed = try e.dialogs.strings().dupe(u8, free);
        return true;
    }
    const stem = if (name.len > 0) name else try freeName(e, h, path) orelse {
        try e.say("There are too many cells named after this one: give the new one a name");
        return true;
    };
    if (try wrongName(e, h, stem)) |why| {
        try e.refuse(why);
        return true;
    }
    const file = try fileOf(a, path, stem);
    const centre = try canvas_ops.pivot(e, d);
    const job: Job = .{ .e = e, .a = a, .d = d, .cell = cell, .sel = sel.items };
    const made = plan(job, stem, centre) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Refused => return true, // said
    };
    try saving.newFile(e, .cell, h, file, made.bytes);
    try apply.commit(e, reqs, h, "make subcircuit", made.ops);
    try e.setSelection(&.{});
    try e.setPartial(&.{});
    try e.sayf("new cell {s} with {d} port(s)", .{ stem, made.ports });
    return true;
}

/// Why no cell beside `h` can be named `stem`; null: it can.
pub fn wrongName(
    e: *Editor,
    h: doc.open.DocHandle,
    stem: []const u8,
) Allocator.Error!?[]const u8 {
    const a = e.frame.allocator();
    if (files.nameProblem(stem)) |why| return try std.fmt.allocPrint(a, "{s}: {s}", .{ stem, why });
    const file = try fileOf(a, e.session.docs.pathOf(h) orelse return null, stem);
    if (!bench_cmd.nameTaken(e, h, stem, file, .shcomp)) return null;
    return try std.fmt.allocPrint(a, "There is a cell {s} already: choose another name", .{stem});
}

/// The file of cell `stem` beside the one at `path`.
fn fileOf(a: Allocator, path: []const u8, stem: []const u8) Allocator.Error![]const u8 {
    const dir = std.fs.path.dirname(path) orelse "";
    return std.fmt.allocPrint(a, "{s}/{s}.shcomp", .{ dir, stem });
}

/// The first `<cell>_sub<k>` no cell beside `path` has.
fn freeName(e: *Editor, h: doc.open.DocHandle, path: []const u8) Allocator.Error!?[]const u8 {
    const a = e.frame.allocator();
    for (1..NAMES_MAX + 1) |k| {
        const stem = try std.fmt.allocPrint(a, "{s}_sub{d}", .{ std.fs.path.stem(path), k });
        if (!bench_cmd.nameTaken(e, h, stem, try fileOf(a, path, stem), .shcomp)) return stem;
    }
    return null;
}

/// What `plan` makes.
const Plan = struct { bytes: []u8, ops: []doc.Op, ports: usize };

const PlanError = error{ OutOfMemory, Refused };

fn refuse(e: *Editor, comptime fmt: []const u8, args: anytype) PlanError {
    e.sayf("make subcircuit: " ++ fmt, args) catch return error.OutOfMemory;
    return error.Refused;
}

/// What one command works on.
const Job = struct {
    e: *Editor,
    a: Allocator,
    d: *const Document,
    cell: *const elab.CellState,
    sel: []const ObjKey,
};

fn plan(job: Job, stem: []const u8, centre: Pt) PlanError!Plan {
    const e, const a, const d, const cell, const sel =
        .{ job.e, job.a, job.d, job.cell, job.sel };
    assert(sel.len > 0);
    const all, var outside = try crossings(a, d, cell, sel);
    var ops: std.ArrayList(doc.Op) = .empty;
    try ops.appendSlice(a, try scene.edit.delete(a, d, sel));
    for (all) |*c| if (!c.global) try place.drawBack(a, d, c.net, &c.contacts, &outside, &ops);
    var cuts: std.ArrayList(Crossing) = .empty;
    var globals: std.ArrayList(Crossing) = .empty;
    for (all) |c| try (if (c.global) &globals else &cuts).append(a, c);
    // A pin per name: two nets of one name at the boundary would share it, and merge.
    for (cuts.items, 0..) |c, i| for (cuts.items[0..i]) |o| if (std.mem.eql(u8, c.name, o.name)) {
        return refuse(e, "two nets are named {s}: name one apart first", .{c.name});
    };
    var ids: scene.edit.Ids = .{ .rng = &e.rng, .a = a };
    // The symbol: the inputs land left, the rest right.
    const ports = try a.alloc([2][]const u8, cuts.items.len);
    for (ports, cuts.items) |*p, c| p.* = .{ c.name, c.dir.asStr() };
    const symbol = if (ports.len == 0)
        &.{}
    else
        try symbol_gen.records(a, ports, e.opts.symbol_width);
    var frag: std.ArrayList(doc.RecordBuf) = .empty;
    try frag.appendSlice(a, symbol);
    for (try scene.edit.selectedRecords(a, d, sel)) |s| {
        if (isSchematic(s.rec.kind)) try frag.append(a, s.rec);
    }
    for (cuts.items) |c| {
        // The name on the side away from what moved.
        const o: format.Orient = if (c.port_at[0] <= centre[0]) .R0 else .R180;
        const id = try ids.draw(d);
        const rec = try scene.edit.placed(a, .port, c.port_at, o, c.name, id.text);
        try frag.append(a, try rec.attr(a, "dir", &.{c.dir.asStr()}));
    }
    for (globals.items) |c| {
        if (!labelled(d, cell, sel, c.net, true)) try globalLabel(a, d, &ids, c, 1, &frag);
    }
    const bytes = try cellText(e, a, frag.items);
    errdefer e.gpa.free(bytes);
    const placed = try instanceOps(e, a, d, .{
        .sel = sel,
        .cuts = cuts.items,
        .symbol = symbol,
        .centre = centre,
        .outside = &outside,
        .cellref = try std.fmt.allocPrint(a, "./{s}", .{stem}),
        .ids = &ids,
    }, &ops);
    if (!placed) return refuse(e, "there is no room near the selection for the new block", .{});
    var labels: std.ArrayList(doc.RecordBuf) = .empty;
    for (globals.items) |c| {
        if (labelled(d, cell, sel, c.net, false)) continue;
        try globalLabel(a, d, &ids, c, c.contacts.len, &labels);
    }
    for (labels.items) |rec| try ops.append(a, .{ .insert = .{ .rec = rec } });
    return .{ .bytes = bytes, .ops = ops.items, .ports = cuts.items.len };
}

/// The new cell's file (`gpa`-owned): `recs` with a schematic implementation.
fn cellText(e: *Editor, a: Allocator, recs: []const doc.RecordBuf) PlanError![]u8 {
    const raw = try selection.clip.encode(a, a, recs);
    const text = try std.mem.replaceOwned(
        u8,
        a,
        raw,
        "impl clipboard schematic",
        "impl sch schematic",
    );
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    var parsed = format.parse(a, text, &diags) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Invalid => {
            const why = if (diags.items.len > 0) diags.items[0].detail else "invalid";
            return refuse(e, "new cell: {s}", .{why});
        },
    };
    defer parsed.deinit(a);
    return format.write(e.gpa, &parsed);
}

/// Whether a label in the selection (`inside`), or one that stays, names net `net`.
fn labelled(
    d: *const Document,
    cell: *const elab.CellState,
    sel: []const ObjKey,
    net: u32,
    inside: bool,
) bool {
    for (d.labels.items(.id), cell.nets.label_net.items) |id, n| {
        if (n == net and wiring.has(sel, .init(.labels, @backingInt(id))) == inside) return true;
    }
    return false;
}

/// Labels of the global net `c` where its two sides touched, `most` at the most.
fn globalLabel(
    a: Allocator,
    d: *const Document,
    ids: *scene.edit.Ids,
    c: Crossing,
    most: usize,
    out: *std.ArrayList(doc.RecordBuf),
) Allocator.Error!void {
    for (c.contacts[0..@min(most, c.contacts.len)]) |q| {
        const id = (try ids.draw(d)).text;
        if (std.mem.eql(u8, c.name, "0")) {
            const x: scene.xrecord.Xform = .{ .m = .{ 1, 0, 0, 1 }, .t = .{ 0, 0 } };
            try out.append(a, try scene.edit.netLabel(a, .ground, q, x, id));
            continue;
        }
        const rec = try scene.edit.placed(a, .label, q, .R270, c.name, id);
        try out.append(a, try rec.attr(a, "global", &.{"true"}));
    }
}

fn isSchematic(k: format.RecordKind) bool {
    return switch (k) {
        .inst, .wire, .label, .port, .noconn, .text, .shape => true,
        else => false,
    };
}

/// Splits the cell's connection geometry at `sel`: the nets the boundary cuts, and the
/// outside side.
fn crossings(
    a: Allocator,
    d: *const Document,
    cell: *const elab.CellState,
    sel: []const ObjKey,
) Allocator.Error!struct { []Crossing, Side } {
    const n = &cell.nets;
    assert(n.wire_net.items.len == d.wires.len);
    var inside: Side = .{};
    var outside: Side = .{};
    var dirs: std.ArrayList(NetDir) = .empty;
    const w = d.wires.slice();
    for (0..w.len) |r| {
        const side = sideOf(&inside, &outside, sel, .init(.wires, @backingInt(w.items(.id)[r])));
        const c = n.wire_net.items[r];
        const p: Pt = .{ w.items(.x1)[r], w.items(.y1)[r] };
        const q: Pt = .{ w.items(.x2)[r], w.items(.y2)[r] };
        try side.pts.appendSlice(a, &.{ .{ .net = c, .at = p }, .{ .net = c, .at = q } });
        try side.segs.append(a, .{ .net = c, .a = p, .b = q, .row = @intCast(r) });
    }
    const placed = [_]struct { doc.TableId, *const doc.schematic.Placed, []const u32 }{
        .{ .labels, &d.labels, n.label_net.items },
        .{ .ports, &d.ports, n.port_net.items },
    };
    for (placed) |pl| {
        const t = pl[1].slice();
        assert(pl[2].len == t.len);
        for (0..t.len) |r| {
            const side = sideOf(&inside, &outside, sel, .init(pl[0], @backingInt(t.items(.id)[r])));
            try side.pts.append(a, .{ .net = pl[2][r], .at = .{ t.items(.x)[r], t.items(.y)[r] } });
        }
    }
    const nc = d.noconns.slice();
    for (0..nc.len) |r| {
        if (wiring.has(sel, .init(.noconns, @backingInt(nc.items(.id)[r])))) continue;
        try outside.pts.append(a, .{ .net = NO_COMP, .at = .{ nc.items(.x)[r], nc.items(.y)[r] } });
    }
    for (0..d.instances.len) |i| {
        const key: ObjKey = .init(.instances, @backingInt(d.instances.items(.id)[i]));
        const in = wiring.has(sel, key);
        var pins: std.ArrayList(net_members.PinAt) = .empty;
        try net_members.pinsOf(a, d, cell, i, &pins);
        const side = if (in) &inside else &outside;
        for (pins.items) |p| try side.pts.append(a, .{ .net = p.comp, .at = p.at });
        if (!in) continue;
        const iface = cell.inst_iface.items[i];
        if (iface == elab.values.NONE) continue;
        const f = &cell.ifaces.items[iface];
        var ordinary: std.ArrayList(doc.PinDir) = .empty;
        for (f.pin_dir.items, f.pin_inherit.items) |dir, inh| {
            if (inh == elab.names.NONE) try ordinary.append(a, dir);
        }
        for (pins.items) |p| try dirs.append(a, .{ .net = p.comp, .dir = ordinary.items[p.pin] });
    }
    const cuts = try cut(a, cell, &inside, &outside, dirs.items);
    // The parent's own port on the net knows better than the pins inside.
    for (cuts) |*c| for (d.ports.items(.id), n.port_net.items, 0..) |id, net, r| {
        const stays = !wiring.has(sel, .init(.ports, @backingInt(id)));
        if (net == c.net and stays) c.dir = scene.draw.portDir(d, r);
    };
    return .{ cuts, outside };
}

const NetDir = struct { net: u32, dir: doc.PinDir };

fn sideOf(inside: *Side, outside: *Side, sel: []const ObjKey, k: ObjKey) *Side {
    return if (wiring.has(sel, k)) inside else outside;
}

fn cut(
    a: Allocator,
    cell: *const elab.CellState,
    inside: *const Side,
    outside: *const Side,
    dirs: []const NetDir,
) Allocator.Error![]Crossing {
    assert(dirs.len <= inside.pts.items.len);
    var nets: std.ArrayList(u32) = .empty;
    for (inside.pts.items) |p| {
        if (p.net == NO_COMP or std.mem.indexOfScalar(u32, nets.items, p.net) != null) continue;
        if (for (outside.pts.items) |q| {
            if (q.net == p.net) break true;
        } else false) try nets.append(a, p.net);
    }
    std.mem.sort(u32, nets.items, {}, std.sort.asc(u32));
    var out: std.ArrayList(Crossing) = .empty;
    for (nets.items) |c| {
        var contacts: std.ArrayList(Pt) = .empty;
        var first: ?Pt = null;
        for (inside.pts.items) |p| if (p.net == c) {
            first = first orelse p.at;
            if (touches(p.at, c, outside)) try contacts.append(a, p.at);
        };
        for (outside.pts.items) |q| if (q.net == c and onNetSeg(q.at, c, inside.segs.items)) {
            try contacts.append(a, q.at);
        };
        std.mem.sort(Pt, contacts.items, {}, wiring.ptLess);
        const uniq = wiring.dedup(contacts.items);
        var any_out = false;
        var all_in = true;
        var any = false;
        for (dirs) |x| if (x.net == c) {
            any = true;
            any_out = any_out or x.dir == .out;
            all_in = all_in and x.dir == .in;
        };
        try out.append(a, .{
            .net = c,
            .name = net_members.netName(cell, c),
            .dir = if (any_out) .out else if (any and all_in) .in else .inout,
            .port_at = if (uniq.len > 0) uniq[0] else first.?,
            .contacts = uniq,
            .global = cell.nets.net_global.items[c] != 0,
        });
    }
    return out.items;
}

/// Whether inside point `p` of net `c` is an outside point of `c` or on an outside wire of it.
fn touches(p: Pt, c: u32, outside: *const Side) bool {
    for (outside.pts.items) |q| if (q.net == c and wiring.eql(q.at, p)) return true;
    return onNetSeg(p, c, outside.segs.items);
}

fn onNetSeg(p: Pt, c: u32, segs: []const NetSeg) bool {
    for (segs) |s| if (s.net == c and wiring.onInterior(p, s.a, s.b)) return true;
    return false;
}

const Place = struct {
    sel: []const ObjKey,
    cuts: []const Crossing,
    symbol: []const doc.RecordBuf,
    centre: Pt,
    outside: *const Side,
    cellref: []const u8,
    ids: *scene.edit.Ids,
};

/// The parts net `c` falls into outside the selection, each the places on it a wire may end at,
/// a contact first.
fn partsOf(a: Allocator, c: Crossing, outside: *const Side) Allocator.Error![]const []const Pt {
    var segs: std.ArrayList(NetSeg) = .empty;
    for (outside.segs.items) |s| if (s.net == c.net) try segs.append(a, s);
    const seen = try a.alloc(bool, segs.items.len);
    var out: std.ArrayList([]const Pt) = .empty;
    next: for (c.contacts) |t| {
        for (out.items) |part| for (part) |p| if (wiring.eql(p, t)) continue :next;
        @memset(seen, false);
        var reached: std.ArrayList(Pt) = .empty;
        try reached.append(a, t);
        var k: usize = 0;
        while (k < reached.items.len) : (k += 1) { // each wire is taken once
            const p = reached.items[k];
            for (segs.items, seen) |s, *done| {
                const on = wiring.eql(p, s.a) or wiring.eql(p, s.b) or
                    wiring.onInterior(p, s.a, s.b);
                if (done.* or !on) continue;
                done.* = true;
                try reached.appendSlice(a, &.{ s.a, s.b });
                // What ends in the middle of it is on it too.
                for (segs.items) |o| for ([_]Pt{ o.a, o.b }) |q| {
                    if (wiring.onInterior(q, s.a, s.b)) try reached.append(a, q);
                };
                for (c.contacts) |q| if (wiring.onInterior(q, s.a, s.b)) try reached.append(a, q);
            }
        }
        try out.append(a, reached.items);
    }
    return out.items;
}

/// The block of the new cell: its box with the name over it, its pins, and what it must not cover.
fn blockOf(e: *Editor, a: Allocator, p: Place) Allocator.Error!place.Block {
    const pins = try a.alloc(place.Pin, p.cuts.len);
    for (pins, p.cuts, 0..) |*o, c, i| o.* = .{
        .at = wiring.recPt(&p.symbol[i], 2),
        .net = c.net,
        .parts = try partsOf(a, c, p.outside),
    };
    var box: [4]i32 = .{ -symbol_gen.PITCH, -symbol_gen.PITCH, symbol_gen.PITCH, symbol_gen.PITCH };
    for (p.symbol) |*r| if (r.kind == .rect) {
        const lo, const hi = .{ wiring.recPt(r, 0), wiring.recPt(r, 2) };
        box = .{ lo[0], lo[1] -| symbol_gen.PITCH, hi[0], hi[1] };
    };
    var boxes: std.ArrayList([4]i32) = .empty;
    if (e.scene.built != null) for (e.scene.objs.keys(), 0..) |k, i| {
        if (!wiring.has(p.sel, k)) try boxes.append(a, e.scene.objs.bbox(i));
    };
    for (p.outside.segs.items) |s| try boxes.append(a, .{
        @min(s.a[0], s.b[0]), @min(s.a[1], s.b[1]), @max(s.a[0], s.b[0]), @max(s.a[1], s.b[1]),
    });
    return .{ .box = box, .pins = pins, .outside = p.outside, .boxes = boxes.items };
}

/// Appends the instance and the wires of its pins; false when there is no place for it.
fn instanceOps(
    e: *Editor,
    a: Allocator,
    d: *const Document,
    p: Place,
    ops: *std.ArrayList(doc.Op),
) Allocator.Error!bool {
    const b = try blockOf(e, a, p);
    const middle = try place.spot(a, b, p.centre) orelse return false;
    var taken: std.StringHashMapUnmanaged(void) = .empty;
    const name = try scene.edit.uniqueName(a, d, "X", &taken);
    const id = try p.ids.draw(d);
    const inst = try scene.edit.instance(a, p.cellref, middle, .R0, name, id.text);
    try ops.append(a, .{ .insert = .{ .rec = inst } });
    for (b.pins, p.cuts) |pin, c| {
        const q: Pt = .{ pin.at[0] +| middle[0], pin.at[1] +| middle[1] };
        // A net joined by its name alone, and one no clear way leads to: labels join it.
        var named = pin.parts.len == 0;
        for (pin.parts) |part| {
            if (try place.way(a, b, middle, pin, part)) |w| {
                try ops.appendSlice(a, (try scene.edit.wires(a, d, w, p.ids)).ops);
                continue;
            }
            named = true;
            try ops.append(a, try label(a, d, p.ids, part[0], .R0, c.name));
        }
        const o: format.Orient = if (pin.at[0] < 0) .R180 else .R0;
        if (named) try ops.append(a, try label(a, d, p.ids, q, o, c.name));
    }
    assert(ops.items.len > p.sel.len);
    return true;
}

fn label(
    a: Allocator,
    d: *const Document,
    ids: *scene.edit.Ids,
    q: Pt,
    o: format.Orient,
    net: []const u8,
) Allocator.Error!doc.Op {
    const id = try ids.draw(d);
    return .{ .insert = .{ .rec = try scene.edit.placed(a, .label, q, o, net, id.text) } };
}
