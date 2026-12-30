//! `netlist.import`: a SPICE file becomes staged Schemify cells. SPRack reads the file (the plugin
//! that provides `netlist.read`; this file never parses SPICE), and each `.subckt` is fed to
//! `netlist.stage` as a new cell: its devices as connectivity lines, its ports from the `.subckt`
//! card, its `*@` lines as hints, so symbols, pin geometry and records come from the redraw that
//! already exists. The top level (every card outside a `.subckt`) is staged verbatim as a
//! `code netlist spice` block of a new bench. Nothing is written: every file waits for the person
//! to Accept.
//!
//! Mapping (the core cells' pin names, `src/entity/doc/devices/`): R, C, L, V, I, D, Q, M to
//! `core:res cap ind vsource isource diode npn|pnp nmos4|pmos4`; X of a subcircuit of the file
//! to its cell; what has no cell (E, G, F, H, switches, a source's waveform, extra device
//! parameters) is left out and named in `gaps`. A MOS or BJT polarity is its `.model`'s, else
//! its model name's.
//!
//! Refusals, all before anything is staged: an existing `<name>.shcomp|shbench|shprim`, more
//! than `CARDS_MAX` device cards, a subcircuit cycle, no plugin providing `netlist.read`.
//! ponytail: subcircuits are staged leaves first, so one that fails leaves the earlier ones
//! staged (the person rejects them); nested `.subckt` and `.include` are not followed.
// tidy: allow-file(missing-reserve, allocation-in-loop) cold, arena-backed, one call's cards

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const json = @import("../../../entity/json/json.zig");
const toolcenter = @import("../../../entity/toolcenter/toolcenter.zig");
const platform = @import("../../platform/platform.zig");
const draw = @import("../../netlist/draw/draw.zig");
const call_mod = @import("call.zig");
const provider = @import("provider.zig");
const reply = @import("reply.zig");
const cell_mod = @import("cell.zig");
const nl = @import("netlist.zig");
const reads = @import("reads.zig");
const Harness = call_mod.Harness;
const Reply = call_mod.Reply;
const Args = toolcenter.Args;
const Tree = json.Tree;
const Node = json.Node;
const Out = std.ArrayList(u8);
const Pair = draw.lines.Pair;

/// Device cards one import takes (the original importer's limit).
pub const CARDS_MAX = 200;
const GAPS_MAX = 40;

fn fail(a: Allocator, comptime f: []const u8, args: anytype) Allocator.Error!Reply {
    return .{ .err = try std.fmt.allocPrint(a, "netlist.import: " ++ f, args) };
}

/// One `.subckt` read back: its ports, device lines, hints and the subcircuits it uses.
const Sub = struct {
    name: []const u8,
    ports: []const Pair,
    lines: []const []const u8,
    hints: []const []const u8,
    uses: []const []const u8,
    cards: u32,
};

/// A subcircuit's name and port names, which an `X` card needs from its master.
const Info = struct { name: []const u8, ports: []const []const u8 };

const Read = struct {
    subs: []const Sub,
    top: []const u8,
    cards: u32,
    gaps: []const []const u8,
};

/// `netlist.import {path}`.
pub fn run(h: *Harness, a: Allocator, args: Args) Allocator.Error!Reply {
    const rel = args.str("path");
    const ctx = h.ports.ctx orelse return fail(a, "no process context in this run", .{});
    const stage = h.ports.stage orelse return fail(a, "no editor to stage into", .{});
    const abs = switch (try reads.resolve(h, a, rel)) {
        .ok => |p| p,
        .err => |e| return .{ .err = e },
    };
    const got = switch (try readSpice(h, a, ctx.io, abs)) {
        .ok => |r| r,
        .err => |why| return fail(a, "{s}", .{why}),
    };
    const dir = std.fs.path.dirname(rel) orelse "";
    const file_stem = std.fs.path.stem(rel);
    const bench = try benchName(a, got.subs, file_stem);
    const has_top = hasCards(got.top);
    if (got.subs.len == 0 and !has_top) return fail(a, "{s}: nothing to import", .{rel});
    if (got.cards > CARDS_MAX) return fail(a, "{d} device cards: more than {d}; split the file", .{
        got.cards, CARDS_MAX,
    });
    if (try taken(h, a, ctx.io, dir, got.subs, bench, has_top)) |why| return fail(a, "{s}", .{why});
    const order = (try leavesFirst(a, got.subs)) orelse
        return fail(a, "the subcircuits instantiate each other in a cycle", .{});
    var staged: std.ArrayList([]const u8) = .empty;
    var gaps: std.ArrayList([]const u8) = .empty;
    try gaps.appendSlice(a, got.gaps[0..@min(got.gaps.len, GAPS_MAX)]);
    // Every drawing before the first stage: a call that has to come again for one left nothing.
    var siblings: std.ArrayList(cell_mod.Sibling) = .empty;
    const changes = try a.alloc(nl.Change, order.len);
    for (order, changes) |k, *c| {
        const sub = got.subs[k];
        const cell = try cellPath(a, dir, sub.name, ".shcomp");
        c.* = switch (try drawSub(h, a, sub, cell, siblings.items)) {
            .ok => |x| x,
            .err => |why| return fail(a, "{s}: {s}", .{ cell, why }),
        };
        try siblings.append(a, .{ .rel = cell, .ports = sub.ports });
    }
    for (order, siblings.items, changes) |k, sib, c| {
        const label = try std.fmt.allocPrint(a, "import {s}", .{got.subs[k].name});
        const r = try nl.staged(h, a, label, sib.rel, c.ops, c.card);
        const left = "{s}: {s} ({d} cells before it stay staged: reject them)";
        if (r == .err) return fail(a, left, .{ sib.rel, r.err, staged.items.len });
        try staged.append(a, sib.rel);
    }
    var bench_path: []const u8 = "";
    if (has_top) {
        bench_path = try cellPath(a, dir, bench, ".shbench");
        if (try stageBench(a, stage, bench_path, got.top)) |why| {
            return fail(a, "{s}: {s}", .{ bench_path, why });
        }
    }
    return .{ .done = try answer(a, staged.items, bench_path, gaps.items) };
}

/// The plugin's reading of the file, as `Read`.
const ReadRes = platform.Res(Read);

fn readSpice(h: *Harness, a: Allocator, io: Io, abs: []const u8) Allocator.Error!ReadRes {
    const door = h.ports.plugin orelse return .{ .err = "no plugin host is running" };
    const found = provider.find(h, "netlist.read") orelse return .{ .err = NO_READER };
    const dir_path = try std.fs.path.join(a, &.{ h.ports.root, ".schemify", "import" });
    Io.Dir.cwd().createDirPath(io, dir_path) catch |e|
        return .{ .err = try std.fmt.allocPrint(a, "{s}: {t}", .{ dir_path, e }) };
    const out_abs = try std.fs.path.join(a, &.{
        Io.Dir.cwd().realPathFileAlloc(io, dir_path, a) catch dir_path, "read.json",
    });
    var req: Out = .empty;
    try req.appendSlice(a, "{\"path\":");
    try json.writeStr(abs, a, &req);
    try req.appendSlice(a, ",\"from\":\"ngspice\",\"out_file\":");
    try json.writeStr(out_abs, a, &req);
    try req.append(a, '}');
    switch (try provider.call(h, a, door, found.package, found.tool.name, req.items)) {
        .ok => {},
        .err => |why| return .{ .err = try std.fmt.allocPrint(a, "netlist.import: {s}", .{why}) },
    }
    const text = Io.Dir.cwd().readFileAlloc(io, out_abs, a, .limited(64 << 20)) catch |e|
        return .{ .err = try std.fmt.allocPrint(a, "the reading of the file: {t}", .{e}) };
    return parse(a, text);
}

const NO_READER = "no plugin provides netlist.read (the built-in SPICE plugin is not running: packages.list)";

/// SPRack's JSON (`{circuit, top, gaps}`) as subcircuits and the top text.
fn parse(a: Allocator, text: []const u8) Allocator.Error!ReadRes {
    var t: Tree = .empty;
    const root = switch (try json.parse(&t, a, text)) {
        .ok => |n| n,
        .err => return .{ .err = "netlist.import: the reader's answer is not JSON" },
    };
    const circuit = t.get(root, "circuit") orelse return .{ .err = "netlist.import: the reader's answer has no circuit" };
    const stmts = t.get(circuit, "stmts") orelse return .{ .err = "the circuit has no statements" };
    var models: std.ArrayList([2][]const u8) = .empty;
    var subs: std.ArrayList(Sub) = .empty;
    var gaps: std.ArrayList([]const u8) = .empty;
    if (t.get(root, "gaps")) |g| for (t.items(g)) |n| if (t.asStr(n)) |s| try gaps.append(a, s);
    for (t.items(stmts)) |n| try noteModel(&t, a, n, &models);
    var infos: std.ArrayList(Info) = .empty;
    for (t.items(stmts)) |n| {
        if (!eql(str(&t, n, "kind"), "subckt")) continue;
        var names: std.ArrayList([]const u8) = .empty;
        if (t.get(n, "ports")) |ps| for (t.items(ps)) |x| if (t.asStr(x)) |v| try names.append(a, v);
        try infos.append(a, .{ .name = str(&t, n, "name") orelse "", .ports = names.items });
    }
    var cards: u32 = 0;
    for (t.items(stmts)) |n| {
        if (!eql(str(&t, n, "kind"), "subckt")) continue;
        const sub = try readSub(&t, a, n, models.items, infos.items, &gaps);
        cards += sub.cards;
        try subs.append(a, sub);
    }
    const top = if (t.get(root, "top")) |n| t.asStr(n) orelse "" else "";
    for (t.items(stmts)) |n| cards += @intFromBool(isDevice(str(&t, n, "kind")));
    return .{ .ok = .{ .subs = subs.items, .top = top, .cards = cards, .gaps = gaps.items } };
}

fn noteModel(
    t: *const Tree,
    a: Allocator,
    n: Node,
    out: *std.ArrayList([2][]const u8),
) Allocator.Error!void {
    if (eql(str(t, n, "kind"), "model")) {
        try out.append(a, .{ str(t, n, "name") orelse "", str(t, n, "polarity") orelse "" });
    }
    if (t.get(n, "body")) |body| for (t.items(body)) |m| try noteModel(t, a, m, out);
}

fn readSub(
    t: *const Tree,
    a: Allocator,
    n: Node,
    models: []const [2][]const u8,
    infos: []const Info,
    gaps: *std.ArrayList([]const u8),
) Allocator.Error!Sub {
    const name = str(t, n, "name") orelse "";
    var ports: std.ArrayList(Pair) = .empty;
    var port_names: std.ArrayList([]const u8) = .empty;
    if (t.get(n, "ports")) |ps| for (t.items(ps)) |p| if (t.asStr(p)) |s| {
        try ports.append(a, .{ s, portDir(s) });
        try port_names.append(a, s);
    };
    var lines: std.ArrayList([]const u8) = .empty;
    var hints: std.ArrayList([]const u8) = .empty;
    var uses: std.ArrayList([]const u8) = .empty;
    var cards: u32 = 0;
    const body = t.get(n, "body");
    for (if (body) |b| t.items(b) else &.{}) |m| {
        const kind = str(t, m, "kind") orelse "";
        if (eql(kind, "annotation")) {
            if (str(t, m, "text")) |x| try hints.append(a, try std.fmt.allocPrint(a, "*@ {s}", .{x}));
            continue;
        }
        const made = try deviceLine(t, a, m, models, infos, name, gaps);
        const line = made orelse continue;
        cards += 1;
        try lines.append(a, line);
        if (eql(kind, "instance")) try uses.append(a, str(t, m, "master") orelse "");
    }
    return .{
        .name = name,
        .ports = ports.items,
        .lines = lines.items,
        .hints = hints.items,
        .uses = uses.items,
        .cards = cards,
    };
}

const DEVICE_KINDS = [_][]const u8{
    "mosfet", "resistor", "capacitor", "inductor", "vsource", "isource", "diode", "bjt", "instance",
};

fn isDevice(kind: ?[]const u8) bool {
    const k = kind orelse return false;
    for (DEVICE_KINDS) |d| if (eql(k, d)) return true;
    return false;
}

/// `in`/`vin…` inputs, `out`/`vout…` outputs, the rest inout (the skill's net-name rules).
fn portDir(name: []const u8) []const u8 {
    var buf: [64]u8 = undefined;
    const low = std.ascii.lowerString(&buf, name[0..@min(name.len, buf.len)]);
    if (std.mem.startsWith(u8, low, "in") or std.mem.startsWith(u8, low, "vin")) return "in";
    if (std.mem.startsWith(u8, low, "out") or std.mem.startsWith(u8, low, "vout")) return "out";
    return "inout";
}

fn gap(a: Allocator, gaps: *std.ArrayList([]const u8), comptime f: []const u8, args: anytype) !void {
    if (gaps.items.len < GAPS_MAX) try gaps.append(a, try std.fmt.allocPrint(a, f, args));
}

/// The connectivity line of one statement, or null (named in `gaps`).
fn deviceLine(
    t: *const Tree,
    a: Allocator,
    n: Node,
    models: []const [2][]const u8,
    infos: []const Info,
    where: []const u8,
    gaps: *std.ArrayList([]const u8),
) Allocator.Error!?[]const u8 {
    const kind = str(t, n, "kind") orelse return null;
    const name = str(t, n, "name") orelse "?";
    if (eql(kind, "model") or eql(kind, "param") or eql(kind, "comment")) {
        try gap(a, gaps, "{s}: {s} `{s}` stays out of the cell", .{ where, kind, name });
        return null;
    }
    var out: Out = .empty;
    if (eql(kind, "resistor")) {
        try two(t, a, n, &out, "core:res", "r");
    } else if (eql(kind, "capacitor")) {
        try two(t, a, n, &out, "core:cap", "c");
    } else if (eql(kind, "inductor")) {
        try two(t, a, n, &out, "core:ind", "l");
    } else if (eql(kind, "vsource") or eql(kind, "isource")) {
        const cell = if (eql(kind, "vsource")) "core:vsource" else "core:isource";
        try two(t, a, n, &out, cell, "dc");
        try dropped(t, a, n, gaps, where, &.{ "kind", "line", "name", "pos", "neg", "dc" });
    } else if (eql(kind, "diode")) {
        try two(t, a, n, &out, "core:diode", null);
        try modelParam(t, a, n, &out);
    } else if (eql(kind, "bjt")) {
        const pol = polarity(models, str(t, n, "master") orelse "");
        try out.print(a, "{s} core:{s}", .{ name, if (pol == 'p') "pnp" else "npn" });
        try pins(t, a, n, &out, &.{ "c", "b", "e" }, &.{ "c", "b", "e" });
        try modelParam(t, a, n, &out);
        try dropped(t, a, n, gaps, where, &.{ "kind", "line", "name", "c", "b", "e", "master" });
    } else if (eql(kind, "mosfet")) {
        const pol = polarity(models, str(t, n, "master") orelse "");
        try out.print(a, "{s} core:{s}", .{ name, if (pol == 'p') "pmos4" else "nmos4" });
        try pins(t, a, n, &out, &.{ "d", "g", "s", "b" }, &.{ "d", "g", "s", "b" });
        try modelParam(t, a, n, &out);
        try mosParams(t, a, n, &out, gaps, where);
    } else if (eql(kind, "instance")) {
        return try instance(t, a, n, infos, where, gaps);
    } else {
        if (!isAnalysis(kind)) try gap(a, gaps, "{s}: {s} {s} has no cell: left out", .{ where, kind, name });
        return null;
    }
    return out.items;
}

fn isAnalysis(kind: []const u8) bool {
    for ([_][]const u8{ "tran", "ac", "dc", "op", "noise", "options", "temp", "ic", "nodeset" }) |k| {
        if (eql(kind, k)) return true;
    }
    return false;
}

/// `<name> <cell> p=<pos> n=<neg> [/ value=<v>]` for a two-pin card whose value is `field`.
fn two(
    t: *const Tree,
    a: Allocator,
    n: Node,
    out: *Out,
    cell: []const u8,
    field: ?[]const u8,
) Allocator.Error!void {
    try out.print(a, "{s} {s}", .{ str(t, n, "name") orelse "?", cell });
    try pins(t, a, n, out, &.{ "pos", "neg" }, &.{ "p", "n" });
    const v = str(t, n, field orelse return) orelse return;
    try out.appendSlice(a, " /");
    try draw.lines.pair(a, out, "value", v);
}

fn pins(
    t: *const Tree,
    a: Allocator,
    n: Node,
    out: *Out,
    keys: []const []const u8,
    pin_names: []const []const u8,
) Allocator.Error!void {
    assert(keys.len == pin_names.len);
    for (keys, pin_names) |k, p| try out.print(a, " {s}={s}", .{ p, str(t, n, k) orelse "?" });
}

/// ` / model=<master>` (or ` model=` after an earlier `/`): the line's parameter part.
fn modelParam(t: *const Tree, a: Allocator, n: Node, out: *Out) Allocator.Error!void {
    const m = str(t, n, "master") orelse return;
    const sep = if (std.mem.indexOf(u8, out.items, " / ") == null) " / " else " ";
    try out.print(a, "{s}model={s}", .{ sep, m });
}

/// `w`, `l` and `m` of a MOS card; any other parameter is named in `gaps`.
fn mosParams(
    t: *const Tree,
    a: Allocator,
    n: Node,
    out: *Out,
    gaps: *std.ArrayList([]const u8),
    where: []const u8,
) Allocator.Error!void {
    const ps = t.get(n, "params") orelse return;
    const pr = t.pairs(ps);
    var i: usize = 0;
    while (i + 1 < pr.len) : (i += 2) {
        const k = t.asStr(pr[i]) orelse continue;
        const v = t.asStr(pr[i + 1]) orelse {
            try gap(a, gaps, "{s}: {s} `{s}` is not a plain value: dropped", .{
                where, str(t, n, "name") orelse "?", k,
            });
            continue;
        };
        if (eql(k, "w") or eql(k, "l") or eql(k, "m")) {
            if (std.mem.indexOf(u8, out.items, " / ") == null) try out.appendSlice(a, " /");
            try draw.lines.pair(a, out, k, v);
        } else try gap(a, gaps, "{s}: {s} {s}={s} dropped", .{ where, str(t, n, "name") orelse "?", k, v });
    }
}

/// Names the fields of a card outside `known` (a waveform, an AC magnitude).
fn dropped(
    t: *const Tree,
    a: Allocator,
    n: Node,
    gaps: *std.ArrayList([]const u8),
    where: []const u8,
    known: []const []const u8,
) Allocator.Error!void {
    const pr = t.pairs(n);
    var i: usize = 0;
    while (i + 1 < pr.len) : (i += 2) {
        const k = t.asStr(pr[i]) orelse continue;
        const seen = for (known) |x| {
            if (eql(k, x)) break true;
        } else false;
        if (!seen) try gap(a, gaps, "{s}: {s} `{s}` dropped", .{ where, str(t, n, "name") orelse "?", k });
    }
}

fn instance(
    t: *const Tree,
    a: Allocator,
    n: Node,
    infos: []const Info,
    where: []const u8,
    gaps: *std.ArrayList([]const u8),
) Allocator.Error!?[]const u8 {
    const name = str(t, n, "name") orelse "?";
    const master = str(t, n, "master") orelse "";
    const info = for (infos) |i| {
        if (eql(i.name, master)) break i;
    } else {
        try gap(a, gaps, "{s}: {s}: subcircuit `{s}` is not defined in the file", .{ where, name, master });
        return null;
    };
    const nodes = if (t.get(n, "nodes")) |x| t.items(x) else &.{};
    if (nodes.len != info.ports.len) {
        const f = "{s}: {s}: {d} nodes for the {d} ports of `{s}`";
        try gap(a, gaps, f, .{ where, name, nodes.len, info.ports.len, master });
        return null;
    }
    var out: Out = .empty;
    try out.print(a, "{s} ./{s}", .{ name, master });
    for (info.ports, nodes) |port, x| try out.print(a, " {s}={s}", .{ port, t.asStr(x) orelse "?" });
    return out.items;
}

/// The polarity letter of model `master` (`n`, `p`: its `.model`'s first letter), else from its
/// name (`p…`, `pmos`, `pfet`, `pch` are `p`).
fn polarity(models: []const [2][]const u8, master: []const u8) u8 {
    for (models) |m| if (eql(m[0], master) and m[1].len > 0) return std.ascii.toLower(m[1][0]);
    var buf: [64]u8 = undefined;
    const low = std.ascii.lowerString(&buf, master[0..@min(master.len, buf.len)]);
    const p = std.mem.startsWith(u8, low, "p") or std.mem.indexOf(u8, low, "pmos") != null or
        std.mem.indexOf(u8, low, "pfet") != null or std.mem.indexOf(u8, low, "pch") != null;
    return if (p) 'p' else 'n';
}

fn str(t: *const Tree, n: Node, key: []const u8) ?[]const u8 {
    const x = t.get(n, key) orelse return null;
    return t.asStr(x);
}

fn eql(a: ?[]const u8, b: []const u8) bool {
    return if (a) |x| std.mem.eql(u8, x, b) else false;
}

/// The bench's name: the file's, or `<file>_2` when a subcircuit has it.
fn benchName(a: Allocator, subs: []const Sub, stem: []const u8) Allocator.Error![]const u8 {
    for (subs) |sb| if (eql(sb.name, stem)) return try std.fmt.allocPrint(a, "{s}_2", .{stem});
    return stem;
}

/// Whether the top text holds a card: a line that is not blank, a comment or `.end`.
fn hasCards(top: []const u8) bool {
    var it = std.mem.splitScalar(u8, top, '\n');
    while (it.next()) |l| {
        const x = std.mem.trim(u8, l, " \t\r");
        if (x.len == 0 or x[0] == '*') continue;
        if (std.ascii.eqlIgnoreCase(x, ".end")) continue;
        return true;
    }
    return false;
}

fn cellPath(a: Allocator, dir: []const u8, stem: []const u8, ext: []const u8) Allocator.Error![]const u8 {
    const file = try std.fmt.allocPrint(a, "{s}{s}", .{ stem, ext });
    return if (dir.len == 0) file else try std.fs.path.join(a, &.{ dir, file });
}

/// The refusal when an output exists (a cell, bench or primitive of that name), or a name
/// cannot be a file; null when all are free.
fn taken(
    h: *Harness,
    a: Allocator,
    io: Io,
    dir: []const u8,
    subs: []const Sub,
    bench: []const u8,
    has_top: bool,
) Allocator.Error!?[]const u8 {
    for (subs) |sb| if (!validStem(sb.name)) {
        return try std.fmt.allocPrint(a, "subcircuit `{s}` cannot be a file name", .{sb.name});
    };
    const root = Io.Dir.cwd().realPathFileAlloc(io, h.ports.root, a) catch h.ports.root;
    for (0..subs.len + 1) |k| {
        if (k == subs.len and !has_top) break;
        const stem = if (k < subs.len) subs[k].name else bench;
        for ([_][]const u8{ ".shcomp", ".shbench", ".shprim" }) |ext| {
            const rel = try cellPath(a, dir, stem, ext);
            if (platform.fs.exists(io, try std.fs.path.join(a, &.{ root, rel }))) {
                return try std.fmt.allocPrint(a, "{s} exists: nothing is written (rename or delete it)", .{rel});
            }
        }
    }
    return null;
}

fn validStem(s: []const u8) bool {
    return s.len > 0 and std.mem.indexOfAny(u8, s, "/:\\ ") == null and s[0] != '.';
}

/// Indexes of `subs`, each after the subcircuits it instantiates; null on a cycle.
fn leavesFirst(a: Allocator, subs: []const Sub) Allocator.Error!?[]const usize {
    var order: std.ArrayList(usize) = .empty;
    const state = try a.alloc(u8, subs.len); // 0 new, 1 on the path, 2 done
    @memset(state, 0);
    for (0..subs.len) |k| if (!try visit(a, subs, k, state, &order, 0)) return null;
    assert(order.items.len == subs.len);
    return order.items;
}

fn visit(
    a: Allocator,
    subs: []const Sub,
    k: usize,
    state: []u8,
    order: *std.ArrayList(usize),
    depth: usize,
) Allocator.Error!bool {
    if (state[k] == 2) return true;
    if (state[k] == 1 or depth > subs.len) return false;
    state[k] = 1;
    for (subs[k].uses) |u| {
        const at = for (subs, 0..) |sb, i| {
            if (eql(sb.name, u)) break i;
        } else continue;
        if (!try visit(a, subs, at, state, order, depth + 1)) return false;
    }
    state[k] = 2;
    try order.append(a, k);
    return true;
}

/// One subcircuit as cell `cell`, through `netlist.stage`'s own path.
fn drawSub(
    h: *Harness,
    a: Allocator,
    sub: Sub,
    cell: []const u8,
    siblings: []const cell_mod.Sibling,
) Allocator.Error!nl.ChangeRes {
    if (sub.lines.len == 0) return .{ .err = "it has no device card to draw" };
    if (sub.ports.len == 0) return .{ .err = "it has no port" };
    const ports = try a.alloc([]const u8, sub.ports.len);
    for (ports, sub.ports) |*o, p| o.* = try std.fmt.allocPrint(a, "{s}:{s}", .{ p[0], p[1] });
    const hints = if (sub.hints.len > 0) sub.hints else null;
    const patch: draw.lines.Patch = .{ .set = sub.lines, .ports = ports, .hints = hints };
    return nl.change(h, a, cell, patch, true, siblings);
}

/// Stages the top level as a new bench holding it in a `code netlist spice` block.
fn stageBench(a: Allocator, stage: @import("ports.zig").Stage, cell: []const u8, top: []const u8) Allocator.Error!?[]const u8 {
    var ops: Out = .empty;
    try ops.appendSlice(a, "insert code netlist spice\n");
    var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, top, " \t\r\n"), '\n');
    while (it.next()) |l| try ops.print(a, "  | {s}\n", .{std.mem.trimEnd(u8, l, "\r")});
    return stage.run(stage.ctx, cell, ops.items, "import the top level (agent)");
}

fn answer(a: Allocator, cells: []const []const u8, bench: []const u8, gaps: []const []const u8) Allocator.Error![]const u8 {
    var out: Out = .empty;
    try out.appendSlice(a, "{\"staged\":");
    try reply.writeStrs(a, &out, cells);
    try out.appendSlice(a, ",\"bench\":");
    if (bench.len > 0) try json.writeStr(bench, a, &out) else try out.appendSlice(a, "null");
    try out.appendSlice(a, ",\"gaps\":");
    try reply.writeStrs(a, &out, gaps);
    try out.append(a, '}');
    return out.items;
}

test "a reader answer that is empty, cut short or has no circuit is refused" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_][]const u8{ "", "{\"circuit\":{\"stmts\":[", "{}" }) |text| {
        try std.testing.expect((try parse(arena.allocator(), text)) == .err);
    }
}
