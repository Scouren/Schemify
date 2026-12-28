//! Symbol → Make schematic and symbol from selected components (xschem Ctrl+Shift+H): the selection
//! moves into a new cell `<cell>_sub<k>.shcomp` beside this one and an instance of it takes its
//! place, wired to the nets the selection boundary cut, so the parent's connectivity is unchanged.
//! Ports stay the parent's interface. The new cell has a port where each cut net touched the rest
//! and a symbol made from those ports (inputs left, outputs and inouts right); the instance sits
//! where none of its pins touches what remains; each pin is wired to every point where its net's
//! outside part touched the moved objects, by wires that touch no other net, else a label of the
//! net's name joins them. One undo; the new file leaves as a queued new cell (`saving.newFile`),
//! indexed when it lands.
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
const net_members = @import("net_members.zig");
const saving = @import("saving.zig");
const symbol_cmd = @import("symbol_cmd.zig");
const Editor = ed.Editor;
const Document = doc.Document;
const ObjKey = selection.ObjKey;
const Pt = selection.Pt;
const wiring = scene.wiring;

/// Net of a point that belongs to no net (a noconn): foreign to every crossing.
const NO_COMP: u32 = std.math.maxInt(u32);
/// Rings of grid offsets searched around the selection for the instance's place.
const RINGS: i32 = 8;
/// New cell names tried (`<cell>_sub1` ... `_sub99`).
const NAMES_MAX: u32 = 99;

const NetPt = struct { net: u32, at: Pt };
const NetSeg = struct { net: u32, a: Pt, b: Pt };

/// Connection geometry of one side of the selection boundary, each item with its net.
const Side = struct {
    pts: std.ArrayList(NetPt) = .empty,
    segs: std.ArrayList(NetSeg) = .empty,
};

/// A net the boundary cuts: objects inside and outside the selection.
const Crossing = struct {
    net: u32,
    name: []const u8,
    dir: doc.PinDir,
    /// Where the new cell's port goes.
    port_at: Pt,
    /// Where the outside part touched the inside part (sorted, distinct).
    contacts: []const Pt,
};

/// Make schematic and symbol from selected. Returns true (the status changed).
pub fn run(e: *Editor, reqs: *apply.Reqs, h: doc.open.DocHandle) Allocator.Error!bool {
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
    const centre = try canvas_ops.pivot(e, d);
    const job: Job = .{ .e = e, .a = a, .h = h, .d = d, .cell = cell, .sel = sel.items };
    const made = plan(job, path, centre) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Refused => return true, // said
    };
    try saving.newFile(e, .cell, h, made.file, made.bytes);
    try apply.commit(e, reqs, h, "make subcircuit", made.ops);
    try e.setSelection(&.{});
    try e.setPartial(&.{});
    try e.sayf("new cell {s} with {d} port(s)", .{ made.file, made.ports });
    return true;
}

/// What `plan` makes.
const Plan = struct { file: []const u8, bytes: []u8, ops: []doc.Op, ports: usize };

const PlanError = error{ OutOfMemory, Refused };

fn refuse(e: *Editor, comptime fmt: []const u8, args: anytype) PlanError {
    e.sayf("make subcircuit: " ++ fmt, args) catch return error.OutOfMemory;
    return error.Refused;
}

/// What one command works on.
const Job = struct {
    e: *Editor,
    a: Allocator,
    h: doc.open.DocHandle,
    d: *const Document,
    cell: *const elab.CellState,
    sel: []const ObjKey,
};

fn plan(job: Job, path: []const u8, centre: Pt) PlanError!Plan {
    const e, const a, const h, const d, const cell, const sel =
        .{ job.e, job.a, job.h, job.d, job.cell, job.sel };
    assert(sel.len > 0);
    const cuts, const outside = try crossings(a, d, cell, sel);
    const stem = std.fs.path.stem(path);
    const dir = std.fs.path.dirname(path) orelse "";
    var file: ?[]const u8 = null;
    var sub_stem: []const u8 = "";
    for (1..NAMES_MAX + 1) |k| {
        sub_stem = try std.fmt.allocPrint(a, "{s}_sub{d}", .{ stem, k });
        const full = try std.fmt.allocPrint(a, "{s}/{s}.shcomp", .{ dir, sub_stem });
        if (!bench_cmd.nameTaken(e, h, sub_stem, full, .shcomp)) {
            file = full;
            break;
        }
    }
    const target = file orelse return refuse(e, "{s}_sub*.shcomp: no free name", .{stem});
    // The symbol: ports oriented by direction, so inputs land left, the rest right.
    const ports = try a.alloc(symbol_cmd.Port, cuts.len);
    for (ports, cuts) |*p, c| p.* = .{ .name = c.name, .o = switch (c.dir) {
        .in => .R0,
        .out => .R180,
        .inout => .R90,
    }, .at = c.port_at };
    const symbol = try symbol_cmd.symbolRecords(a, ports, e.opts.symbol_width);
    var frag: std.ArrayList(doc.RecordBuf) = .empty;
    try frag.appendSlice(a, symbol);
    for (try scene.edit.selectedRecords(a, d, sel)) |s| {
        if (isSchematic(s.rec.kind)) try frag.append(a, s.rec);
    }
    var ids: scene.edit.Ids = .{ .rng = &e.rng, .a = a };
    for (ports) |p| {
        const id = try ids.draw(d);
        try frag.append(a, try scene.edit.placed(a, .port, p.at, p.o, p.name, id.text));
    }
    const raw = try selection.clip.encode(a, a, frag.items);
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
    const bytes = try format.write(e.gpa, &parsed);
    errdefer e.gpa.free(bytes);
    const locals = try pinsLocal(a, symbol);
    // A pin per name: two nets of one name at the boundary would share it, and merge.
    for (cuts, 0..) |c, i| for (cuts[0..i]) |o| if (std.mem.eql(u8, c.name, o.name)) {
        return refuse(e, "two nets are named {s}: name one apart first", .{c.name});
    };
    if (locals.len != cuts.len) return refuse(e, "a pin is outside the coordinate range", .{});
    const at = freeSpot(centre, locals, &outside) orelse {
        return refuse(e, "no place near the selection where the new pins touch nothing", .{});
    };
    const ops = try instanceOps(a, d, .{
        .sel = sel,
        .cuts = cuts,
        .locals = locals,
        .at = at,
        .outside = &outside,
        .cellref = try std.fmt.allocPrint(a, "./{s}", .{sub_stem}),
        .ids = &ids,
    });
    return .{ .file = target, .bytes = bytes, .ops = ops, .ports = cuts.len };
}

fn isSchematic(k: format.RecordKind) bool {
    return switch (k) {
        .inst, .wire, .label, .port, .noconn, .text, .shape => true,
        else => false,
    };
}

/// The symbol's pins: name and instance-local position.
const Local = struct { name: []const u8, at: Pt };

fn pinsLocal(a: Allocator, symbol: []const doc.RecordBuf) PlanError![]const Local {
    var out: std.ArrayList(Local) = .empty;
    for (symbol) |r| if (r.kind == .pin) {
        const x = format.parseCoord(r.fields[2]) catch continue;
        const y = format.parseCoord(r.fields[3]) catch continue;
        try out.append(a, .{ .name = r.fields[0], .at = .{ x, y } });
    };
    return out.items;
}

/// Splits the cell's connection geometry at `sel`: the nets the boundary cuts, and the
/// outside side.
fn crossings(
    a: Allocator,
    d: *const Document,
    cell: *const elab.CellState,
    sel: []const ObjKey,
) Allocator.Error!struct { []const Crossing, Side } {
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
        try side.segs.append(a, .{ .net = c, .a = p, .b = q });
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
    return .{ try cut(a, cell, &inside, &outside, dirs.items), outside };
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
) Allocator.Error![]const Crossing {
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

/// Whether a pin at `q` would connect to the outside geometry.
fn touchesAny(q: Pt, outside: *const Side) bool {
    for (outside.pts.items) |p| if (wiring.eql(p.at, q)) return true;
    for (outside.segs.items) |s| {
        if (wiring.eql(q, s.a) or wiring.eql(q, s.b) or wiring.onInterior(q, s.a, s.b)) return true;
    }
    return false;
}

/// The first place around `centre`, ring by ring, where no pin touches the outside.
fn freeSpot(centre: Pt, pins: []const Local, outside: *const Side) ?Pt {
    assert(RINGS > 0);
    const pitch = symbol_cmd.PITCH;
    var ring: i32 = 0;
    while (ring <= RINGS) : (ring += 1) {
        var i = -ring;
        while (i <= ring) : (i += 1) {
            var j = -ring;
            while (j <= ring) : (j += 1) {
                if (@max(@abs(i), @abs(j)) != ring) continue;
                const at: Pt = .{ centre[0] +| i * pitch, centre[1] +| j * pitch };
                const clear = for (pins) |p| {
                    if (touchesAny(.{ p.at[0] +| at[0], p.at[1] +| at[1] }, outside)) break false;
                } else true;
                if (clear) return at;
            }
        }
    }
    return null;
}

const Place = struct {
    sel: []const ObjKey,
    cuts: []const Crossing,
    locals: []const Local,
    at: Pt,
    outside: *const Side,
    cellref: []const u8,
    ids: *scene.edit.Ids,
};

/// The parent's transaction: the selection out, the instance in, each pin wired.
fn instanceOps(a: Allocator, d: *const Document, p: Place) Allocator.Error![]doc.Op {
    var ops: std.ArrayList(doc.Op) = .empty;
    try ops.appendSlice(a, try scene.edit.delete(a, d, p.sel));
    var taken: std.StringHashMapUnmanaged(void) = .empty;
    const name = try scene.edit.uniqueName(a, d, "X", &taken);
    const id = try p.ids.draw(d);
    const inst = try scene.edit.instance(a, p.cellref, p.at, .R0, name, id.text);
    try ops.append(a, .{ .insert = .{ .rec = inst } });
    // What a new wire must not touch unless it is of the same net.
    var pts: std.ArrayList(NetPt) = .empty;
    var segs: std.ArrayList(NetSeg) = .empty;
    try pts.appendSlice(a, p.outside.pts.items);
    try segs.appendSlice(a, p.outside.segs.items);
    for (p.cuts) |c| {
        try pts.append(a, .{ .net = c.net, .at = pinOf(p, c.name) });
        for (c.contacts) |q| try pts.append(a, .{ .net = c.net, .at = q });
    }
    const Label = struct { at: Pt, net: []const u8 };
    var labels: std.ArrayList(Label) = .empty;
    for (p.cuts) |c| {
        const q = pinOf(p, c.name);
        if (c.contacts.len == 0) try labels.append(a, .{ .at = q, .net = c.name });
        for (c.contacts) |t| {
            var buf: [3]Pt = undefined;
            const route = clearRoute(q, t, c.net, pts.items, segs.items, &buf) orelse {
                try labels.append(a, .{ .at = q, .net = c.name });
                try labels.append(a, .{ .at = t, .net = c.name });
                continue;
            };
            for (route[0 .. route.len - 1], route[1..]) |s, f| {
                try segs.append(a, .{ .net = c.net, .a = s, .b = f });
                try pts.append(a, .{ .net = c.net, .at = f });
            }
            try ops.appendSlice(a, (try scene.edit.wires(a, d, route, p.ids)).ops);
        }
    }
    std.mem.sort(Label, labels.items, {}, struct {
        fn lt(_: void, x: Label, y: Label) bool {
            if (!std.meta.eql(x.at, y.at)) return wiring.ptLess({}, x.at, y.at);
            return std.mem.lessThan(u8, x.net, y.net);
        }
    }.lt);
    for (labels.items, 0..) |l, i| {
        if (i > 0 and std.meta.eql(labels.items[i - 1].at, l.at) and
            std.mem.eql(u8, labels.items[i - 1].net, l.net)) continue;
        const lid = try p.ids.draw(d);
        const rec = try scene.edit.placed(a, .label, l.at, .R0, l.net, lid.text);
        try ops.append(a, .{ .insert = .{ .rec = rec } });
    }
    assert(ops.items.len > p.sel.len);
    return ops.items;
}

fn pinOf(p: Place, name: []const u8) Pt {
    for (p.locals) |l| if (std.mem.eql(u8, l.name, name)) {
        return .{ l.at[0] +| p.at[0], l.at[1] +| p.at[1] };
    };
    unreachable; // every crossing has its pin
}

/// An L wire (horizontal leg first, else vertical first) from pin `q` to contact `t` of net
/// `net` that touches nothing of another net; null when both shapes would.
fn clearRoute(
    q: Pt,
    t: Pt,
    net: u32,
    pts: []const NetPt,
    segs: []const NetSeg,
    buf: *[3]Pt,
) ?[]const Pt {
    assert(net != NO_COMP);
    for ([_]u8{ 1, 2 }) |mode| {
        const n = wiring.route(q, t, mode, buf);
        const path = buf[0..n];
        var clear = true;
        for (path[0 .. n - 1], path[1..]) |s, f| for (pts) |x| {
            if (x.net != net and wiring.onInterior(x.at, s, f)) clear = false;
        };
        if (n > 2) {
            const v = path[1];
            for (pts) |x| if (x.net != net and wiring.eql(x.at, v)) {
                clear = false;
            };
            for (segs) |s| if (s.net != net and (wiring.eql(v, s.a) or wiring.eql(v, s.b) or
                wiring.onInterior(v, s.a, s.b)))
            {
                clear = false;
            };
        }
        if (clear) return path;
    }
    return null;
}
