//! `netlist.stage`'s topology path: the symbols of the cells the new netlist names → the
//! connectivity document (every device on a grid, a label of its net at each pin) committed on the
//! private project, elaborated, so SPRack's script of it is the requested netlist, then undone →
//! one drawing job with every device's own cell symbol and a start entry for every kept one, where
//! the document has it (the drawing cache first, then the plugin that provides the `draw` tool:
//! `draw_place.zig`) → the placement read back → the record diff → the original document with the
//! diff applied must elaborate to exactly the requested connectivity, or nothing is staged.
//!
//! ponytail: when the engine lets a pinned place go the card counts it; the fallback rungs (relay,
//! fresh) step 3 are not tried.
// tidy: allow-file(missing-reserve, allocation-in-loop) cold, arena-backed, one call's devices

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const doc = @import("../../../entity/doc/doc.zig");
const elab = @import("../../../entity/elab/elab.zig");
const netlist = @import("../../netlist/netlist.zig");
const spines = @import("../../spines/spines.zig");
const platform = @import("../../platform/platform.zig");
const draw = @import("../../netlist/draw/draw.zig");
const call_mod = @import("call.zig");
const place_mod = @import("draw_place.zig");
const cell_mod = @import("cell.zig");
const Harness = call_mod.Harness;
const Loaded = cell_mod.Loaded;
const lines = draw.lines;
const Out = std.ArrayList(u8);

/// Done, or why not.
pub const Res = union(enum) { ok, err: []const u8 };

/// The topology path. Appends the ops and the card text.
pub fn run(
    h: *Harness,
    a: Allocator,
    l: *Loaded,
    p: *const lines.Patched,
    keep: bool,
    ops: *Out,
    card: *Out,
) Allocator.Error!Res {
    assert(p.from.len == p.cell.lines.len);
    const syms = switch (try symbolsOf(a, l, p)) {
        .ok => |s| s,
        .err => |why| return .{ .err = why },
    };
    // A new port list rebuilds the cell's own symbol, in the same stage.
    var symbol: Out = .empty;
    if (!samePorts(l.cell.ports, p.cell.ports)) {
        try draw.symbol_gen.ops(a, l.top(), p.cell.ports, draw.symbol_gen.WIDTH, &symbol);
    }
    // New hints replace the code blocks' `*@` lines, in the deck and in the stage.
    if (!lines.sameLines(l.cell.hints, p.cell.hints)) {
        try draw.hints.ops(a, l.top(), p.cell.hints, &symbol);
    }
    var deck: Deck = .{ .symbol = symbol.items };
    defer deck.deinit(h.gpa);
    if (try deck.write(h, a, l, p, syms)) |why| return .{ .err = why };
    const stays = try a.dupe(draw.start.Stay, try staysOf(a, l, p, syms, deck.names));
    if (!keep) for (stays) |*s| {
        s.at = null; // laid out again: no place is kept
    };
    const by = draw.start.shift(stays);
    const placed = switch (try place_mod.place(h, a, deck.script.netlist.items, stays, by)) {
        .ok => |x| x,
        .err => |why| return .{ .err = why },
    };
    const ports = try a.alloc([]const u8, p.cell.ports.len);
    for (ports, p.cell.ports) |*o, pt| o.* = pt[0];
    const nets = try p.cell.nets(a);
    const got = switch (try draw.placement.read(a, placed.placement, stays, by, nets, ports)) {
        .ok => |d| d,
        .err => |why| return .{ .err = why },
    };
    const owners = switch (try ownersOf(a, l, p, &got, deck.names)) {
        .ok => |o| o,
        .err => |why| return .{ .err = why },
    };
    try ops.appendSlice(a, symbol.items);
    const sum = try draw.diff.ops(a, &l.sheet, &got, owners, ops);
    if (try draw.diff.quickOps(a, &l.sheet, &l.cell, p, ops, false)) |why| return .{ .err = why };
    // The drawing came back as it was: nothing to check or stage.
    if (ops.items.len == 0) return .ok;
    if (try check(h, a, l, p, ops.items)) |why| return .{ .err = why };
    const from_cache = if (placed.cached) "; from the drawing cache" else "";
    try card.print(a, "redrawn: {d} added, {d} removed, {d} existing devices moved, {d} pinned " ++
        "places not kept; wires {d} in, {d} out{s}", .{
        sum.added,    sum.removed,   sum.moved,  placed.let_go,
        sum.wires_in, sum.wires_out, from_cache,
    });
    return .ok;
}

const Syms = struct {
    symbols: []const draw.symbols.Symbol,
    /// Each line's symbol.
    of: []const u32,
};
const SymsRes = platform.Res(Syms);

/// The symbols of every cell the new netlist names, one each.
pub fn symbolsOf(a: Allocator, l: *const Loaded, p: *const lines.Patched) Allocator.Error!SymsRes {
    const project = &l.opened.project;
    var syms: std.ArrayList(draw.symbols.Symbol) = .empty;
    const of = try a.alloc(u32, p.cell.lines.len);
    for (p.cell.lines, of) |x, *s| {
        s.* = for (syms.items, 0..) |y, k| {
            if (std.mem.eql(u8, y.cellref, x.cellref)) break @intCast(k);
        } else blk: {
            // tidy: allow(swallowed-error) `checkLines` resolved every line's cell
            const row = project.resolve(l.opened.top, x.cellref) catch unreachable;
            const iface = project.interface(row).?;
            const sym = switch (try draw.symbols.fromDoc(a, iface, x.cellref)) {
                .ok => |sym| sym,
                .err => |e| {
                    return .{ .err = try std.fmt.allocPrint(a, "{s}: {s}", .{ x.name, e }) };
                },
            };
            try syms.append(a, sym);
            break :blk @intCast(syms.items.len - 1);
        };
    }
    assert(syms.items.len <= of.len);
    return .{ .ok = .{ .symbols = syms.items, .of = of } };
}

/// SPRack's script of the requested netlist, and each line's device name in it.
pub const Deck = struct {
    script: netlist.Script = .{},
    /// The cell's rebuilt symbol and its new hints (op text), when they change; else empty.
    symbol: []const u8 = "",
    names: []const []const u8 = &.{},

    pub fn deinit(d: *Deck, gpa: Allocator) void {
        d.script.deinit(gpa);
    }

    /// The connectivity document committed, elaborated, scripted, undone.
    pub fn write(
        d: *Deck,
        h: *Harness,
        a: Allocator,
        l: *Loaded,
        p: *const lines.Patched,
        syms: Syms,
    ) Allocator.Error!?[]const u8 {
        assert(d.script.netlist.items.len == 0);
        var conn: Out = .empty;
        try conn.appendSlice(a, d.symbol);
        try connectivityOps(a, l, p, syms, &conn);
        if (try commit(h, a, l, conn.items, "netlist")) |why| return why;
        defer undoQuiet(h, a, l);
        var e = switch (try elaborate(h, l)) {
            .ok => |e| e,
            .err => |why| return why,
        };
        defer e.deinit(h.gpa);
        var scratch: std.heap.ArenaAllocator = .init(h.gpa);
        defer scratch.deinit();
        var map: netlist.NameMap = .{};
        defer map.deinit(h.gpa);
        try netlist.emitScript(h.gpa, &scratch, &e, .{ .source = .ngspice }, &d.script, &map);
        const names = try a.alloc([]const u8, p.cell.lines.len);
        var buf: Out = .empty;
        defer buf.deinit(h.gpa);
        for (p.cell.lines, names) |x, *n| {
            buf.clearRetainingCapacity();
            const path = try std.fmt.allocPrint(a, "/{s}", .{x.name});
            const found = map.instName(h.gpa, path, &buf) catch false;
            if (!found) return try std.fmt.allocPrint(a, "{s}: not in the netlist", .{x.name});
            n.* = try a.dupe(u8, buf.items);
        }
        d.names = names;
        return null;
    }
};

/// Every device with its cell's symbol, and the document's place of every kept one.
pub fn staysOf(
    a: Allocator,
    l: *const Loaded,
    p: *const lines.Patched,
    syms: Syms,
    names: []const []const u8,
) Allocator.Error![]const draw.start.Stay {
    assert(names.len == p.cell.lines.len);
    const stays = try a.alloc(draw.start.Stay, names.len);
    for (stays, p.from, syms.of, names) |*stay, f, s, n| {
        stay.* = .{ .dev = n, .sym = &syms.symbols[s] };
        const old = f orelse continue;
        const k = l.sheet.find(l.cell.lines[old].name) orelse continue;
        stay.at = .{ .p = l.sheet.insts[k].at, .o = l.sheet.insts[k].o };
    }
    return stays;
}

const OwnersRes = platform.Res([]const draw.diff.Owner);

/// Each drawn device's owner, by its deck name.
fn ownersOf(
    a: Allocator,
    l: *const Loaded,
    p: *const lines.Patched,
    got: *const draw.placement.Drawn,
    names: []const []const u8,
) Allocator.Error!OwnersRes {
    assert(names.len == p.cell.lines.len);
    const owners = try a.alloc(draw.diff.Owner, got.devs.len);
    for (got.devs, owners) |d, *o| {
        const li = for (names, 0..) |n, i| {
            if (std.ascii.eqlIgnoreCase(n, d.name)) break i;
        } else return .{ .err = try std.fmt.allocPrint(a, "the redraw drew {s}, not in the " ++
            "netlist", .{d.name}) };
        const x = p.cell.lines[li];
        o.* = if (p.from[li]) |old| .{ .kept = l.sheet.find(l.cell.lines[old].name).? } else .{
            .added = .{ .cellref = x.cellref, .name = x.name, .params = x.params },
        };
    }
    return .{ .ok = owners };
}

/// The ops that draw `p` with no geometry worth keeping: every instance on a grid far from
/// the drawing, a label of its net at each pin, a port record a port; the old wires,
/// labels and ports dropped.
fn connectivityOps(
    a: Allocator,
    l: *const Loaded,
    p: *const lines.Patched,
    syms: Syms,
    out: *Out,
) Allocator.Error!void {
    assert(syms.of.len == p.cell.lines.len);
    for (l.sheet.insts) |i| try out.print(a, "delete inst {s}\n", .{i.id});
    for (l.sheet.wires) |w| try out.print(a, "delete wire {s}\n", .{w.id});
    for (l.sheet.marks) |m| {
        try out.print(a, "delete {s} {s}\n", .{ if (m.port) "port" else "label", m.id });
    }
    const far = 1_000_000;
    for (p.cell.ports, 0..) |pt, k| {
        const y = far + @as(i32, @intCast(k)) * 100;
        try out.print(a, "insert port - {d} {d} R0 ", .{ far - 1000, y });
        try draw.diff.field(a, out, pt[0]);
        try out.append(a, '\n');
    }
    for (p.cell.lines, syms.of, 0..) |x, s, k| {
        const at: draw.orient.P = .{ far + @as(i32, @intCast(k)) * 1000, far };
        try out.appendSlice(a, "insert inst - ");
        try draw.diff.field(a, out, x.cellref);
        try out.print(a, "\n  at {d} {d} R0\n  name ", .{ at[0], at[1] });
        try draw.diff.field(a, out, x.name);
        for (x.params) |kv| {
            try out.print(a, "\n  {s} ", .{kv[0]});
            try draw.diff.field(a, out, kv[1]);
        }
        try out.append(a, '\n');
        for (syms.symbols[s].pins) |pin| {
            const net = x.net(pin.name) orelse continue;
            const xy = .{ at[0] + pin.at[0], at[1] + pin.at[1] };
            try out.print(a, "insert label - {d} {d} R0 ", xy);
            try draw.diff.field(a, out, net);
            try out.append(a, '\n');
        }
    }
}

/// The original document with `ops` applied elaborates to exactly `p`'s netlist.
fn check(
    h: *Harness,
    a: Allocator,
    l: *Loaded,
    p: *const lines.Patched,
    ops: []const u8,
) Allocator.Error!?[]const u8 {
    assert(ops.len > 0);
    if (try commit(h, a, l, ops, "check")) |why| return why;
    defer undoQuiet(h, a, l);
    var e = switch (try elaborate(h, l)) {
        .ok => |e| e,
        .err => |why| return why,
    };
    defer e.deinit(h.gpa);
    const sh = try draw.sheet.fromDoc(a, l.top());
    const now = switch (try cell_mod.cellOf(a, &e, l.top(), &sh)) {
        .ok => |x| x,
        .err => |why| return why,
    };
    const why = try differs(a, &p.cell, &now) orelse return null;
    return try std.fmt.allocPrint(a, "the redraw did not reproduce the netlist ({s})", .{why});
}

/// Commits op text on the private project; the refusal, or null.
fn commit(
    h: *Harness,
    a: Allocator,
    l: *Loaded,
    text: []const u8,
    what: []const u8,
) Allocator.Error!?[]const u8 {
    assert(what.len > 0);
    const decoded = switch (try doc.optext.opsFromText(a, text, .shcomp)) {
        .ok => |o| o,
        .err => |errs| return try opError(a, what, errs[0]),
    };
    var outs: std.ArrayList(doc.requests.Outcome) = .empty;
    defer outs.deinit(h.gpa);
    const tx: doc.Transaction = .{ .label = what, .ops = decoded };
    const req: doc.requests.EditRequest = .{ .doc = l.opened.top, .edit = .{ .tx = tx } };
    try doc.requests.applyEdits(&l.opened.project, h.gpa, a, &.{req}, &outs);
    return switch (outs.items[0]) {
        .committed => null,
        .rejected => |errs| try opError(a, what, errs[0]),
        else => |o| try std.fmt.allocPrint(a, "{s} ops: {t}", .{ what, o }),
    };
}

fn opError(a: Allocator, what: []const u8, e: doc.OpError) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(a, "{s} ops: op {d}: {s}", .{ what, e.op, e.code.asStr() });
}

fn samePorts(x: []const lines.Pair, y: []const lines.Pair) bool {
    if (x.len != y.len) return false;
    for (x, y) |p, q| {
        if (!std.mem.eql(u8, p[0], q[0]) or !std.mem.eql(u8, p[1], q[1])) return false;
    }
    return true;
}

/// `undo` where the private project is dropped after the call anyway.
fn undoQuiet(h: *Harness, a: Allocator, l: *Loaded) void {
    // tidy: allow(swallowed-error) out of memory here leaves only the private project edited
    undo(h, a, l) catch {};
}

fn elaborate(h: *Harness, l: *Loaded) Allocator.Error!platform.Res(elab.Elab) {
    return spines.open.elaborateAll(h.gpa, &l.opened, l.opened.top, .{}, h.ports.funcs orelse elab.no_funcs);
}

fn undo(h: *Harness, a: Allocator, l: *Loaded) Allocator.Error!void {
    var outs: std.ArrayList(doc.requests.Outcome) = .empty;
    defer outs.deinit(h.gpa);
    const req: doc.requests.EditRequest = .{ .doc = l.opened.top, .edit = .undo };
    try doc.requests.applyEdits(&l.opened.project, h.gpa, a, &.{req}, &outs);
    assert(outs.items[0] == .undone);
}

/// Why `got` is not `want` (instances, their cells, the net on each pin), or null.
fn differs(
    a: Allocator,
    want: *const lines.Cell,
    got: *const lines.Cell,
) Allocator.Error!?[]const u8 {
    assert(want.lines.len <= lines.LINES_MAX);
    const p = std.fmt.allocPrint;
    if (!samePorts(want.ports, got.ports)) return "the ports differ";
    if (!lines.sameLines(want.hints, got.hints)) return "the hints differ";
    if (want.lines.len != got.lines.len) {
        return try p(a, "{d} instances, not {d}", .{ got.lines.len, want.lines.len });
    }
    for (want.lines) |w| {
        const gi = got.find(w.name) orelse return try p(a, "{s} is missing", .{w.name});
        const g = got.lines[gi];
        if (!std.mem.eql(u8, g.cellref, w.cellref)) {
            return try p(a, "{s} is a {s}", .{ w.name, g.cellref });
        }
        for (w.pins) |pin| {
            const n = g.net(pin[0]) orelse "?";
            if (std.mem.eql(u8, n, pin[1])) continue;
            return try p(a, "{s}.{s} is on {s}, not {s}", .{ w.name, pin[0], n, pin[1] });
        }
    }
    return null;
}
