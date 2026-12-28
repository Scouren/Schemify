//! `netlist.draw`: a look at a drawing before `netlist.stage`, and what became of each hint. A cell
//! is drawn fresh (no kept places) with Schemify's own symbols, as the redraw draws it, with the
//! call's `hints` in place of the cell's own; a SPICE file is drawn bare with the engine's symbols.
//! The drawing plugin (`draw_place.zig`) places it and writes the picture; the answer is
//! `{svg, report}` (the engine's report: `findings`, `notes`, `outcome` per hint, `read_back`).
//! ponytail: the picture is an SVG file, not an image block (no rasteriser here), and the call runs
//! in the foreground like a redraw (`cell.DEVICES_MAX`); the long-task form step 6.
// tidy: allow-file(missing-reserve, allocation-in-loop) cold, arena-backed, one call's lines

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const json = @import("../../../entity/json/json.zig");
const toolcenter = @import("../../../entity/toolcenter/toolcenter.zig");
const draw = @import("../../netlist/draw/draw.zig");
const platform = @import("../../platform/platform.zig");
const call_mod = @import("call.zig");
const cell_mod = @import("cell.zig");
const nl = @import("netlist.zig");
const reads = @import("reads.zig");
const redraw = @import("redraw.zig");
const place = @import("draw_place.zig");
const Harness = call_mod.Harness;
const Reply = call_mod.Reply;
const Args = toolcenter.Args;
const lines = draw.lines;

fn fail(a: Allocator, comptime f: []const u8, args: anytype) Allocator.Error!Reply {
    return .{ .err = try std.fmt.allocPrint(a, "netlist.draw: " ++ f, args) };
}

/// `netlist.draw {cell | path, hints?}`.
pub fn run(h: *Harness, a: Allocator, args: Args) Allocator.Error!Reply {
    const cell = args.optStr("cell");
    const path = args.optStr("path");
    if ((cell == null) == (path == null)) return fail(a, "give a `cell` or a `path`, not both", .{});
    const hints = try nl.strs(a, args, "hints");
    if (try draw.hints.check(a, hints)) |why| return fail(a, "{s}", .{why});
    if (h.ports.ctx == null) return fail(a, "no process context in this run", .{});
    const got = if (cell) |rel| try ofCell(h, a, rel, hints) else try ofFile(h, a, path.?, hints);
    const report = switch (got) {
        .ok => |r| r,
        .err => |why| return fail(a, "{s}", .{why}),
    };
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "{\"svg\":");
    try json.writeStr(place.SVG, a, &out);
    try out.appendSlice(a, ",\"report\":");
    try out.appendSlice(a, if (report.len > 0) report else "null");
    try out.append(a, '}');
    return .{ .done = out.items };
}

const Res = platform.Res([]const u8);

/// A cell, drawn fresh with its own symbols; `hints` replace its `*@` lines when given.
fn ofCell(h: *Harness, a: Allocator, rel: []const u8, hints: []const []const u8) Allocator.Error!Res {
    var l = switch (try cell_mod.load(h, a, rel)) {
        .ok => |l| l,
        .err => |e| return .{ .err = e },
    };
    defer l.deinit(h.gpa);
    const patch: lines.Patch = .{ .hints = if (hints.len > 0) hints else null };
    const p = switch (try lines.apply(a, &l.cell, &patch)) {
        .ok => |p| p,
        .err => |e| return .{ .err = e },
    };
    if (try cell_mod.checkLines(a, &l, &p)) |why| return .{ .err = why };
    if (p.cell.lines.len == 0) return .{ .err = "the cell has no instance to draw" };
    if (p.cell.lines.len > cell_mod.DEVICES_MAX) {
        const why = "{d} devices: more than a foreground drawing draws ({d})";
        const n = p.cell.lines.len;
        return .{ .err = try std.fmt.allocPrint(a, why, .{ n, cell_mod.DEVICES_MAX }) };
    }
    const syms = switch (try redraw.symbolsOf(a, &l, &p)) {
        .ok => |s| s,
        .err => |why| return .{ .err = why },
    };
    var deck: redraw.Deck = .{};
    defer deck.deinit(h.gpa);
    if (try deck.write(h, a, &l, &p, syms)) |why| return .{ .err = why };
    const stays = try a.dupe(draw.start.Stay, try redraw.staysOf(a, &l, &p, syms, deck.names));
    for (stays) |*s| s.at = null; // a fresh drawing: no place is kept
    var set: std.ArrayList(u8) = .empty;
    try draw.start.writeSymbols(a, stays, &set);
    return switch (try place.preview(h, a, deck.script.netlist.items, .{ set.items, "{\"devices\":[]}\n" })) {
        .ok => |r| .{ .ok = r },
        .err => |why| .{ .err = why },
    };
}

/// A SPICE file of the project, drawn bare: SPRack reads it (its `*@` lines are hints) and
/// the call's `hints` go in before its `.end`.
fn ofFile(h: *Harness, a: Allocator, rel: []const u8, hints: []const []const u8) Allocator.Error!Res {
    const file = switch (try reads.resolve(h, a, rel)) {
        .ok => |f| f,
        .err => |e| return .{ .err = e },
    };
    var py: std.ArrayList(u8) = .empty;
    try py.appendSlice(a, "import sprack\ntext = open(");
    try json.writeStr(file, a, &py);
    try py.appendSlice(a, ").read().splitlines()\n");
    // A file that starts with a directive (`.subckt`) has no title line: SPICE would take the
    // directive as one.
    try py.appendSlice(a, "first = next((x.strip() for x in text if x.strip()), '')\n" ++
        "if first.startswith('.') and not first.lower().startswith('.title'): text[:0] = ['* drawn']\nhints = [");
    for (hints) |x| {
        try json.writeStr(x, a, &py);
        try py.append(a, ',');
    }
    try py.appendSlice(a, "]\nend = [i for i, x in enumerate(text) if x.strip().lower() == '.end']\n" ++
        "at = end[-1] if end else len(text)\ntext[at:at] = hints\n" ++
        "c = sprack.read('\\n'.join(text) + '\\n', 'ngspice')\n");
    return switch (try place.preview(h, a, py.items, null)) {
        .ok => |r| .{ .ok = r },
        .err => |why| .{ .err = why },
    };
}
