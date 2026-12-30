//! `netlist.read` and `netlist.stage`: the agent reads a cell as connectivity lines and changes
//! connectivity, never geometry; cktImg redraws. Spine of `stage`: load the cell as staged
//! (`view.zig`: what the person has open and the stages that wait, so a second stage starts from
//! the first) and elaborate it → the lines → the patch, each line checked against its cell's pins →
//! classify → parameters or names only: ops, no layout → topology: `redraw.zig` → staged as one
//! change through `Ports.stage`, or nothing is.
//!
//! ponytail: a cell with bus pins is refused; `hints` cannot clear every hint (an empty list keeps
//! them); no foreground bound past `cell_mod.DEVICES_MAX`.
// tidy: allow-file(missing-reserve, allocation-in-loop) cold, arena-backed, one call's lines

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const json = @import("../../../entity/json/json.zig");
const platform = @import("../../platform/platform.zig");
const toolcenter = @import("../../../entity/toolcenter/toolcenter.zig");
const doc = @import("../../../entity/doc/doc.zig");
const elab = @import("../../../entity/elab/elab.zig");
const roles = @import("../../../entity/harness/harness.zig").roles;
const flat = @import("flat.zig");
const spines = @import("../../spines/spines.zig");
const draw = @import("../../netlist/draw/draw.zig");
const call_mod = @import("call.zig");
const reads = @import("reads.zig");
const gate_state = @import("gate_state.zig");
const cell_mod = @import("cell.zig");
const redraw = @import("redraw.zig");
const bench_read = @import("bench_read.zig");
const view = @import("view.zig");
const Harness = call_mod.Harness;
const Reply = call_mod.Reply;
const Args = toolcenter.Args;
const lines = draw.lines;
const Out = std.ArrayList(u8);
const NONE = elab.names.NONE;

/// `netlist.read`: the cell's ports and one line an instance; of a bench, what it measures too.
pub fn read(h: *Harness, a: Allocator, args: Args) Allocator.Error!Reply {
    const rel = args.str("cell");
    assert(rel.len > 0); // a required field
    var l = switch (try cell_mod.loadView(h, a, rel, view.of(args))) {
        .ok => |l| l,
        .err => |e| return .{ .err = e },
    };
    defer l.deinit(h.gpa);
    var out: Out = .empty;
    try out.appendSlice(a, "{\"cell\":");
    try json.writeStr(rel, a, &out);
    try view.fields(a, &out, &l.opened, &l.e);
    try out.appendSlice(a, ",\"ports\":[");
    var line: Out = .empty;
    for (l.cell.ports, 0..) |p, i| {
        if (i > 0) try out.append(a, ',');
        line.clearRetainingCapacity();
        try line.print(a, "{s}:{s}", .{ p[0], p[1] });
        try json.writeStr(line.items, a, &out);
    }
    try out.appendSlice(a, "],\"lines\":[");
    for (l.cell.lines, 0..) |*x, i| {
        if (i > 0) try out.append(a, ',');
        line.clearRetainingCapacity();
        try lines.write(a, x, &line);
        try json.writeStr(line.items, a, &out);
    }
    try out.appendSlice(a, "],\"hints\":[");
    for (l.cell.hints, 0..) |x, i| {
        if (i > 0) try out.append(a, ',');
        try json.writeStr(x, a, &out);
    }
    try out.append(a, ']');
    try bench_read.fields(h, a, l.top(), &out);
    try rolesOf(a, &l.e, &l.opened.project, &out);
    try out.append(a, '}');
    return .{ .done = out.items };
}

/// Devices whose role one read names.
const ROLES_MAX = 64;

/// Appends what each device is to the circuit (`"roles":{"M1":"diff_pair"}`), of those that have a
/// role: a name for a group of devices is what a model sizes by.
fn rolesOf(
    a: Allocator,
    e: *const elab.Elab,
    p: *const doc.project.Project,
    out: *std.ArrayList(u8),
) Allocator.Error!void {
    const f = try flat.of(a, e, p);
    var n: usize = 0;
    for (f.devs) |*d| {
        if (n == ROLES_MAX) break;
        var said: std.ArrayList(u8) = .empty;
        try roles.name(a, d.roles, &said);
        if (std.mem.eql(u8, said.items, "other")) continue;
        try out.appendSlice(a, if (n == 0) ",\"roles\":{" else ",");
        try json.writeStr(d.path, a, out);
        try out.append(a, ':');
        try json.writeStr(said.items, a, out);
        n += 1;
    }
    if (n > 0) try out.append(a, '}');
}

/// `netlist.stage`.
pub fn stage(h: *Harness, a: Allocator, args: Args) Allocator.Error!Reply {
    const patch: lines.Patch = .{
        .set = try strs(a, args, "set"),
        .remove = try strs(a, args, "remove"),
        .rename = try strs(a, args, "rename"),
        .ports = if (args.list("ports").len > 0) try strs(a, args, "ports") else null,
        .hints = if (args.list("hints").len > 0) try strs(a, args, "hints") else null,
    };
    const keep = std.mem.eql(u8, args.optStr("layout") orelse "keep", "keep");
    return stagePatch(h, a, args.str("cell"), patch, args.str("label"), keep);
}

/// Stages `patch` of cell `rel` (`change`).
pub fn stagePatch(
    h: *Harness,
    a: Allocator,
    rel: []const u8,
    patch: lines.Patch,
    label: []const u8,
    keep: bool,
) Allocator.Error!Reply {
    return switch (try change(h, a, rel, patch, keep, &.{})) {
        .ok => |c| staged(h, a, label, rel, c.ops, c.card),
        .err => |why| .{ .err = why },
    };
}

/// A checked change of a cell: the op lines, and what its card says.
pub const Change = struct { ops: []const u8, card: []const u8 };
pub const ChangeRes = platform.Res(Change);

/// `patch` of cell `rel`, checked and drawn; nothing is staged. `siblings` are cells staged with
/// it (`netlist.import`).
pub fn change(
    h: *Harness,
    a: Allocator,
    rel: []const u8,
    patch: lines.Patch,
    keep: bool,
    siblings: []const cell_mod.Sibling,
) Allocator.Error!ChangeRes {
    assert(rel.len > 0);
    var l = switch (try cell_mod.loadWith(h, a, rel, siblings)) {
        .ok => |l| l,
        .err => |e| return .{ .err = e },
    };
    defer l.deinit(h.gpa);
    if (patch.hints) |hs| if (try draw.hints.check(a, hs)) |why| return no(a, "{s}", .{why});
    const p = switch (try lines.apply(a, &l.cell, &patch)) {
        .ok => |p| p,
        .err => |e| return no(a, "{s}", .{e}),
    };
    if (try cell_mod.checkLines(a, &l, &p)) |why| return no(a, "{s}", .{why});
    var ops: Out = .empty;
    var card: Out = .empty;
    const kind = lines.classify(&l.cell, &p);
    if (!kind.contains(.topology) and keep) {
        if (try draw.diff.quickOps(a, &l.sheet, &l.cell, &p, &ops, true)) |why| {
            return no(a, "{s}", .{why});
        }
        try card.print(a, "{s} only; no redraw", .{quickWord(kind)});
    } else {
        if (patch.ports != null) if (try draw.symbol_gen.check(a, p.cell.ports)) |why| {
            return no(a, "{s}", .{why});
        };
        const gone = try removedPorts(a, &l.cell, &p.cell);
        if (try parentsUsing(h, a, &l, gone)) |why| return no(a, "{s}", .{why});
        if (p.cell.lines.len > cell_mod.DEVICES_MAX) return no(a, "{d} devices: more than a " ++
            "foreground redraw draws ({d})", .{ p.cell.lines.len, cell_mod.DEVICES_MAX });
        if (p.cell.lines.len == 0) return no(a, "the cell would have no instance left to " ++
            "draw: give at least one in `set`", .{});
        switch (try redraw.run(h, a, &l, &p, keep, &ops, &card)) {
            .ok => {},
            .err => |e| return no(a, "{s}", .{e}),
        }
    }
    return .{ .ok = .{ .ops = ops.items, .card = card.items } };
}

/// The cell's port names that `new` no longer has.
fn removedPorts(
    a: Allocator,
    old: *const lines.Cell,
    new: *const lines.Cell,
) Allocator.Error![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (old.ports) |o| {
        for (new.ports) |n| {
            if (std.mem.eql(u8, n[0], o[0])) break;
        } else try out.append(a, o[0]);
    }
    assert(out.items.len <= old.ports.len);
    return out.items;
}

/// The refusal when a cell of the project instantiates this one with a removed port connected:
/// `<port> is still connected in <cell> (<instance>)`. Every indexed cell holding an instance of it
/// is opened and elaborated; O(project) a call, and only when ports are removed.
fn parentsUsing(
    h: *Harness,
    a: Allocator,
    l: *cell_mod.Loaded,
    removed: []const []const u8,
) Allocator.Error!?[]const u8 {
    if (removed.len == 0) return null;
    assert(removed.len <= l.cell.ports.len);
    const me = l.e.cells.items[0].row;
    if (me == NONE) return null; // a top no library indexes has no parent
    const project = &l.opened.project;
    for (0..project.cells.rows.len) |r| {
        const row: u32 = @intCast(r);
        if (row == me or !(try instantiates(a, l, row, me))) continue;
        const ph = project.openHandle(row).?;
        var pe = switch (try spines.open.elaborateAll(h.gpa, &l.opened, ph, .{}, elab.no_funcs)) {
            .ok => |e| e,
            .err => continue, // a parent that does not elaborate connects nothing
        };
        defer pe.deinit(h.gpa);
        if (try connected(a, &pe, me, removed)) |why| return why;
    }
    return null;
}

/// Whether cell `row` (opened here) holds an instance of cell `me`.
fn instantiates(a: Allocator, l: *cell_mod.Loaded, row: u32, me: u32) Allocator.Error!bool {
    const project = &l.opened.project;
    const iface = project.interface(row) orelse return false;
    if (iface.kind != .shcomp and iface.kind != .shbench) return false;
    if (try l.opened.openRow(row)) |_| return false; // unreadable: no instance to see
    const ph = project.openHandle(row) orelse return false;
    const sh = try draw.sheet.fromDoc(a, project.doc(ph).?);
    for (sh.insts) |i| {
        const target = project.resolve(ph, i.cellref) catch continue;
        if (target == me) return true;
    }
    return false;
}

/// The first removed port an instance of `me` in `pe`'s top connects, as the refusal.
fn connected(
    a: Allocator,
    pe: *const elab.Elab,
    me: u32,
    removed: []const []const u8,
) Allocator.Error!?[]const u8 {
    if (pe.top == NONE) return null;
    assert(removed.len > 0);
    const lo = pe.defs.inst_start.items[pe.top];
    const hi = pe.defs.inst_start.items[pe.top + 1];
    for (lo..hi) |i| {
        const ci = switch (pe.insts.target.items[i]) {
            .def => |x| pe.defs.cell.items[x],
            .leaf => |x| pe.impls.cell.items[x],
        };
        if (pe.cells.items[ci].row != me) continue;
        const pins = switch (try cell_mod.pinsOf(a, pe, i)) {
            .ok => |p| p,
            .err => continue,
        };
        for (pins) |pin| for (removed) |gone| {
            if (!std.mem.eql(u8, pin[0], gone) or !joined(pe, pin[1])) continue;
            const parent = pe.names.get(pe.cells.items[0].cell);
            const inst = pe.names.get(pe.insts.name.items[i]);
            return try std.fmt.allocPrint(a, "port {s} is still connected in {s} ({s}): " ++
                "disconnect it there first", .{ gone, parent, inst });
        };
    }
    return null;
}

/// Whether net `name` of `pe`'s top joins something: a name the person gave it (a label,
/// a port, a global), or two pins at least. An unconnected pin's net is auto-named
/// `net_<id>` and touches that pin alone.
fn joined(pe: *const elab.Elab, name: []const u8) bool {
    if (std.mem.eql(u8, name, "?")) return false;
    if (!std.mem.startsWith(u8, name, "net_")) return true;
    const id = pe.names.find(name) orelse return false;
    const lo = pe.defs.inst_start.items[pe.top];
    const hi = pe.defs.inst_start.items[pe.top + 1];
    const starts = pe.insts.conn_start.items;
    var n: u32 = 0;
    for (pe.insts.conn.items[starts[lo]..starts[hi]]) |c| n += @intFromBool(c == id);
    return n >= 2;
}

fn quickWord(k: lines.Kind) []const u8 {
    if (k.contains(.params) and k.contains(.names)) return "parameters and names";
    return if (k.contains(.names)) "names" else "parameters";
}

/// Stages `ops` through the port and answers the card.
pub fn staged(
    h: *Harness,
    a: Allocator,
    why_label: []const u8,
    rel: []const u8,
    ops: []const u8,
    card: []const u8,
) Allocator.Error!Reply {
    if (ops.len == 0) return .{ .done = "{\"staged\":false,\"why\":\"the netlist is unchanged\"}" };
    const port = h.ports.stage orelse return fail(a, "staging needs the editor's stage port, " ++
        "not wired in this run; the checked change was {d} op lines", .{lineCount(ops)});
    const label = try gate_state.label(h, a, rel, why_label);
    // One document, however its path is written.
    const at = try reads.tidy(a, rel);
    if (try port.run(port.ctx, at, ops, label)) |why| return fail(a, "{s}", .{why});
    var out: Out = .empty;
    try out.appendSlice(a, "{\"staged\":true,\"cell\":");
    try json.writeStr(rel, a, &out);
    try out.appendSlice(a, ",\"change\":");
    try json.writeStr(card, a, &out);
    try out.appendSlice(a, try gate_state.frozenNote(h, a, rel));
    try out.append(a, '}');
    assert(out.items.len > card.len);
    return .{ .done = out.items };
}

fn lineCount(text: []const u8) usize {
    return std.mem.count(u8, text, "\n");
}

fn fail(a: Allocator, comptime f: []const u8, args: anytype) Allocator.Error!Reply {
    return .{ .err = (try no(a, f, args)).err };
}

fn no(a: Allocator, comptime f: []const u8, args: anytype) Allocator.Error!ChangeRes {
    return .{ .err = try std.fmt.allocPrint(a, "netlist.stage: " ++ f, args) };
}

pub fn strs(a: Allocator, args: Args, name: []const u8) Allocator.Error![]const []const u8 {
    const items = args.list(name);
    const out = try a.alloc([]const u8, items.len);
    for (out, items) |*o, n| o.* = args.tree.asStr(n) orelse "";
    return out;
}
