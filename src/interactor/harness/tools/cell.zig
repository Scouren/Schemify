//! A cell loaded for the netlist tools: in a harness and a project-relative cell path → the project
//! in the view asked for (`view.zig`: as staged, else from disk), elaborated and the cell read as
//! connectivity lines with its drawn records (`Loaded`), and the checks of lines against the pins
//! of the cells they name. The readers (`reads_find`, `draw_preview`) and the stage tool
//! (`netlist.zig`, `redraw.zig`) all stand on this file, so none imports the stage tool just to
//! open a cell.
//!
//! Contents: DEVICES_MAX, NEW_CELL, Loaded, Sibling, load, loadView, loadWith, readTop, cellOf,
//! pinsOf, checkLines.
// tidy: allow-file(missing-reserve, allocation-in-loop) cold, arena-backed, one call's lines

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const doc = @import("../../../entity/doc/doc.zig");
const format = @import("../../../entity/format/format.zig");
const elab = @import("../../../entity/elab/elab.zig");
const spines = @import("../../spines/spines.zig");
const platform = @import("../../platform/platform.zig");
const draw = @import("../../netlist/draw/draw.zig");
const call_mod = @import("call.zig");
const reply = @import("reply.zig");
const reads = @import("reads.zig");
const view = @import("view.zig");
const Harness = call_mod.Harness;
const lines = draw.lines;
const Out = std.ArrayList(u8);
const NONE = elab.names.NONE;

/// Devices one redraw draws in the foreground.
pub const DEVICES_MAX = 120;

/// The text of a cell that does not exist yet: its header and its one schematic impl.
pub const NEW_CELL = "schemify 1 shcomp\n\nimpl sch schematic\n";

/// A cell loaded and elaborated, as lines and drawn records.
pub const Loaded = struct {
    opened: spines.open.Opened,
    e: elab.Elab,
    cell: lines.Cell,
    sheet: draw.sheet.Sheet,

    pub fn deinit(l: *Loaded, gpa: Allocator) void {
        l.e.deinit(gpa);
        l.opened.deinit();
    }

    pub fn top(l: *const Loaded) *const doc.Document {
        return l.opened.project.doc(l.opened.top).?;
    }
};

/// A new cell the same call stages after the drawing: its project-relative path, the ports that a
/// cell instantiating it connects (`netlist.import`), and what else it holds by then (op lines).
pub const Sibling = struct {
    rel: []const u8,
    ports: []const lines.Pair = &.{},
    ops: []const u8 = "",
};

const Load = platform.Res(Loaded);

const CellRes = platform.Res(lines.Cell);

const PinsRes = platform.Res([]const lines.Pair);

/// `loadView` of the staged view.
pub fn load(h: *Harness, a: Allocator, rel: []const u8) Allocator.Error!Load {
    return loadView(h, a, rel, .staged);
}

/// Cell `rel` of the project in view `v`, elaborated, as lines.
pub fn loadView(h: *Harness, a: Allocator, rel: []const u8, v: view.View) Allocator.Error!Load {
    const extra = switch (try view.files(h, a, v, rel)) {
        .ok => |x| x,
        .err => |why| return .{ .err = why },
    };
    return loadIn(h, a, rel, extra, false);
}

/// Cell `rel` as staged, where a `.shcomp` that does not exist is an empty new cell (staged as a
/// new file when `stage` is done), and each of `siblings` is a cell of the private project too.
pub fn loadWith(
    h: *Harness,
    a: Allocator,
    rel: []const u8,
    siblings: []const Sibling,
) Allocator.Error!Load {
    const ctx = h.ports.ctx orelse return .{ .err = (try reply.notYet(a, "netlist")).err };
    const extra = switch (try view.files(h, a, .staged, rel)) {
        .ok => |x| x,
        .err => |why| return .{ .err = why },
    };
    const root = Io.Dir.cwd().realPathFileAlloc(ctx.io, h.ports.root, a) catch h.ports.root;
    assert(root.len > 0);
    var all: std.ArrayList(spines.load.Extra) = .empty;
    try all.appendSlice(a, extra);
    next: for (siblings) |sib| {
        const path = try platform.paths.absolute(a, root, sib.rel);
        // The editor has the staged cell itself.
        for (extra) |x| if (platform.paths.order(x.path, path) == .eq) continue :next;
        try all.append(a, .{ .path = path, .bytes = try siblingBytes(h, a, sib) });
    }
    return loadIn(h, a, rel, all.items, true);
}

/// Cell `rel` of the project with `extra` in place of its files; `create`: a cell that does not
/// exist is an empty new one.
fn loadIn(
    h: *Harness,
    a: Allocator,
    rel: []const u8,
    extra: []const spines.load.Extra,
    create: bool,
) Allocator.Error!Load {
    const ctx = h.ports.ctx orelse return .{ .err = (try reply.notYet(a, "netlist")).err };
    const path = switch (try reads.resolve(h, a, rel)) {
        .ok => |p| p,
        .err => |e| return .{ .err = e },
    };
    const there = platform.fs.exists(ctx.io, path) or for (extra) |x| {
        if (platform.paths.order(x.path, path) == .eq) break true;
    } else false;
    const gone = "{s}: no such cell (doc.list shows the project's)";
    if (!there and !create) return .{ .err = try std.fmt.allocPrint(a, gone, .{rel}) };
    const root = Io.Dir.cwd().realPathFileAlloc(ctx.io, h.ports.root, a) catch h.ports.root;
    const c: spines.load.Ctx = .{ .io = ctx.io, .gpa = h.gpa, .a = a, .extra = extra };
    const fresh = !there and std.mem.endsWith(u8, rel, ".shcomp");
    const text: ?[]const u8 = if (fresh) NEW_CELL else null;
    var o = switch (try spines.open.openInText(c, root, root, path, 1, text)) {
        .ok => |o| o,
        .io, .design => |e| return .{ .err = try std.fmt.allocPrint(a, "{s}: {s}", .{ rel, e }) },
    };
    const got = try readTop(h, a, &o, rel);
    if (got == .err) o.deinit();
    return switch (got) {
        .ok => |x| .{ .ok = .{ .opened = o, .e = x.e, .cell = x.cell, .sheet = x.sheet } },
        .err => |why| .{ .err = why },
    };
}

/// A cell of an opened project: its elaboration, connectivity lines and drawn records.
pub const Top = struct {
    e: elab.Elab,
    cell: lines.Cell,
    sheet: draw.sheet.Sheet,
};

/// The top of `o` elaborated and read, or why it cannot be (`o` stays the caller's).
pub fn readTop(
    h: *Harness,
    a: Allocator,
    o: *spines.open.Opened,
    rel: []const u8,
) Allocator.Error!platform.Res(Top) {
    const funcs = h.ports.funcs orelse elab.no_funcs;
    var e = switch (try spines.open.elaborateAll(h.gpa, o, o.top, .{}, funcs)) {
        .ok => |e| e,
        .err => |why| return .{ .err = try std.fmt.allocPrint(a, "{s}: {s}", .{ rel, why }) },
    };
    const d = o.project.doc(o.top).?;
    const sh = try draw.sheet.fromDoc(a, d);
    switch (try cellOf(a, &e, d, &sh)) {
        .ok => |x| return .{ .ok = .{ .e = e, .cell = x, .sheet = sh } },
        .err => |why| {
            e.deinit(h.gpa);
            return .{ .err = try std.fmt.allocPrint(a, "{s}: {s}", .{ rel, why }) };
        },
    }
}

/// The top definition of `e` as lines: each emitted instance's pins (the target's pin
/// order, inherited pins after the ordinary ones) and the document's own cell reference
/// and overrides.
pub fn cellOf(
    a: Allocator,
    e: *const elab.Elab,
    d: *const doc.Document,
    sh: *const draw.sheet.Sheet,
) Allocator.Error!CellRes {
    if (e.top == NONE) return .{ .err = "not a cell with a schematic" };
    var ports: std.ArrayList(lines.Pair) = .empty;
    for (0..d.tableLen(.pins)) |r| {
        const f = (try d.record(a, .at(.pins, @intCast(r)))).fields;
        if (f.len >= 2) try ports.append(a, .{ f[0], f[1] });
    }
    var out: std.ArrayList(lines.Line) = .empty;
    const lo = e.defs.inst_start.items[e.top];
    const hi = e.defs.inst_start.items[e.top + 1];
    assert(lo <= hi);
    for (lo..hi) |i| {
        if (e.insts.ignore.items[i] != .no) continue;
        const name = e.names.get(e.insts.name.items[i]);
        const k = sh.find(name) orelse return .{ .err = try std.fmt.allocPrint(a, "instance " ++
            "{s}: an arrayed or generated instance; netlist.stage edits plain ones", .{name}) };
        const pins = switch (try pinsOf(a, e, i)) {
            .ok => |p| p,
            .err => |why| return .{ .err = why },
        };
        var params: std.ArrayList(lines.Pair) = .empty;
        for (sh.insts[k].params) |p| {
            try params.append(a, .{ p.key, try std.mem.join(a, " ", p.values) });
        }
        const cellref = sh.insts[k].cellref;
        const line: lines.Line =
            .{ .name = name, .cellref = cellref, .pins = pins, .params = params.items };
        try out.append(a, line);
    }
    const hints = try draw.hints.read(a, d);
    return .{ .ok = .{ .ports = ports.items, .lines = out.items, .hints = hints } };
}

/// Instance `i`'s pins and the nets elaboration connects them to.
pub fn pinsOf(a: Allocator, e: *const elab.Elab, i: usize) Allocator.Error!PinsRes {
    const ci = switch (e.insts.target.items[i]) {
        .def => |x| e.defs.cell.items[x],
        .leaf => |x| e.impls.cell.items[x],
    };
    const f = &e.cells.items[ci];
    const starts = e.insts.conn_start.items;
    const conn = e.insts.conn.items[starts[i]..starts[i + 1]];
    var pins: std.ArrayList(lines.Pair) = .empty;
    var inherited: u32 = f.bits_total;
    for (f.pin_name.items, 0..) |pn, p| {
        if (f.pin_alias.items[p] != NONE) continue;
        const bits = f.pin_bit_start.items[p + 1] - f.pin_bit_start.items[p];
        if (bits != 1) return .{ .err = try std.fmt.allocPrint(a, "pin {s} is a bus; " ++
            "netlist.stage edits scalar pins", .{e.names.get(pn)}) };
        const at = if (f.pin_off.items[p] != NONE) f.pin_off.items[p] else blk: {
            inherited += 1;
            break :blk inherited - 1;
        };
        const net = if (at < conn.len and conn[at] != NONE) e.names.get(conn[at]) else "?";
        try pins.append(a, .{ e.names.get(pn), net });
    }
    assert(pins.items.len <= f.pin_name.items.len);
    return .{ .ok = pins.items };
}

/// Every line names a cell that resolves, with exactly its pins.
pub fn checkLines(a: Allocator, l: *const Loaded, p: *const lines.Patched) Allocator.Error!?[]const u8 {
    const project = &l.opened.project;
    assert(p.from.len == p.cell.lines.len);
    for (p.cell.lines) |x| {
        const row = project.resolve(l.opened.top, x.cellref) catch return try std.fmt.allocPrint(
            a,
            "{s}: no cell {s} (doc.list lists them; pdk.devices gives a library's devices and their pins)",
            .{ x.name, x.cellref },
        );
        const iface = project.interface(row) orelse
            return try std.fmt.allocPrint(a, "{s}: cell {s} is not loaded", .{ x.name, x.cellref });
        const want = try pinNames(a, iface);
        for (want) |w| if (x.net(w) == null) return try std.fmt.allocPrint(a, "{s}: pin {s} " ++
            "of {s} is not connected; give {s}=<net>", .{ x.name, w, x.cellref, w });
        if (x.pins.len != want.len) return try std.fmt.allocPrint(a, "{s}: {s} has pins {s}", .{
            x.name, x.cellref, try std.mem.join(a, " ", want),
        });
    }
    return null;
}

// ---- private ----

/// The text of sibling `s`: an empty cell with the generated symbol of its ports, after its ops.
fn siblingBytes(h: *Harness, a: Allocator, s: Sibling) Allocator.Error![]const u8 {
    var why: Out = .empty;
    var d = doc.Document.fromText(h.gpa, NEW_CELL, 1, &why) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return NEW_CELL, // the fixed text always parses
    };
    defer d.deinit(h.gpa);
    var ops: Out = .empty;
    const width = draw.symbol_gen.WIDTH;
    if (s.ports.len > 0) try draw.symbol_gen.ops(a, &d, s.ports, width, &ops);
    try ops.appendSlice(a, s.ops);
    const decoded = switch (try doc.optext.opsFromText(a, ops.items, .shcomp)) {
        .ok => |x| x,
        .err => return NEW_CELL,
    };
    var rng: format.IdRng = .init(7);
    _ = try doc.edit.apply(&d, h.gpa, a, decoded, .{}, &rng);
    return d.canonical(a);
}

/// A cell's distinct pin names in file order.
fn pinNames(a: Allocator, iface: *const doc.Document) Allocator.Error![]const []const u8 {
    var want: std.ArrayList([]const u8) = .empty;
    for (0..iface.tableLen(.pins)) |r| {
        const f = (try iface.record(a, .at(.pins, @intCast(r)))).fields;
        if (f.len == 0) continue;
        for (want.items) |w| {
            if (std.mem.eql(u8, w, f[0])) break;
        } else try want.append(a, f[0]);
    }
    return want.items;
}
