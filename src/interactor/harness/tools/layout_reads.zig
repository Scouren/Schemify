//! The layout reads the core answers itself: `layout.read` (a GDS summary: structures, layers,
//! bounding box, pins, shape count), `layout.report` (a check's result as the recomputes and the
//! Layout pane read it: `layout/report.zig` over the evidence the provider's answer was kept as)
//! and `layout.tools` (which package provides each layout capability). Facts and numbers only: no
//! kit path and no deck text reaches a reply.
// tidy: allow-file(allocation-in-loop, missing-reserve) cold, per call, in an arena

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const toolcenter = @import("../../../entity/toolcenter/toolcenter.zig");
const layout = @import("../../layout/layout.zig");
const call_mod = @import("call.zig");
const reply = @import("reply.zig");
const recompute = @import("recompute/recompute.zig");
const check_mod = @import("layout_check.zig");
const rl = @import("recompute/layout.zig");
const Harness = call_mod.Harness;
const Reply = call_mod.Reply;
const Args = toolcenter.Args;
const Obj = reply.Obj;
const Arr = reply.Arr;

fn files(h: *const Harness) layout.files.Files {
    return rl.files(h.ports.ctx.?.io, h.ports.root);
}

const fail = reply.fail;

/// `layout.read {block}`: the exported GDS summarised.
pub fn read(h: *Harness, a: Allocator, args: Args) Allocator.Error!Reply {
    if (h.ports.ctx == null) return fail(a, "layout.read: needs a project", .{});
    const b = switch (try recompute.load(h, a, args.str("block"), "G4")) {
        .ok => |x| x,
        .err => |e| return .{ .err = e },
    };
    const rel = try layout.runs.gdsRel(a, b.name, b.stem);
    const bytes = switch (try files(h).read(a, rel)) {
        .ok => |x| x,
        .err => return fail(a, "no layout of {s} yet: draw its GDS first", .{b.name}),
    };
    const i = switch (try layout.gds_info.info(a, bytes)) {
        .ok => |x| x,
        .err => |e| return fail(a, "layout.read: {s}: {s}", .{ rel, e }),
    };
    var o = try Obj.begin(a);
    try o.str("gds", rel);
    try o.num("cells", @floatFromInt(i.cells));
    try o.raw("names", try strs(a, i.names));
    try o.raw("tops", try strs(a, i.tops));
    var ls: Arr = .{ .a = a };
    for (i.layers) |l| {
        var ob = try Obj.begin(a);
        try ob.num("layer", @floatFromInt(l.layer.l));
        try ob.num("datatype", @floatFromInt(l.layer.d));
        try ob.num("shapes", @floatFromInt(l.shapes));
        try ls.push(try ob.end());
    }
    try o.raw("layers", try ls.end());
    try o.num("shapes", @floatFromInt(i.shapes));
    try o.boolean("cut", i.cut);
    try o.raw("bbox_um", try bbox(a, i.bbox_nm));
    var ps: Arr = .{ .a = a };
    for (i.labels) |l| {
        var ob = try Obj.begin(a);
        try ob.str("text", l.text);
        try ob.num("layer", @floatFromInt(l.layer.l));
        try ob.num("x_um", @as(f64, @floatFromInt(l.x)) * i.dbu_nm / 1000.0);
        try ob.num("y_um", @as(f64, @floatFromInt(l.y)) * i.dbu_nm / 1000.0);
        try ps.push(try ob.end());
    }
    try o.raw("pins", try ps.end());
    const over = try check_mod.overFoundry(h, a, bytes);
    try o.raw("over_foundry", over.json);
    try o.boolean("foundry_checked", over.checked);
    return .{ .done = try o.end() };
}

fn strs(a: Allocator, items: []const []const u8) Allocator.Error![]const u8 {
    return some(a, items, reply.LIST_MAX);
}

/// The first `limit` of `items` as a JSON array.
fn some(a: Allocator, items: []const []const u8, limit: usize) Allocator.Error![]const u8 {
    var r: Arr = .{ .a = a, .max = limit };
    for (items) |s| try r.pushStr(try label(a, s));
    return r.end();
}

/// `nm` (x0, y0, x1, y1) as a JSON array in um; null when there is none.
pub fn bbox(a: Allocator, nm: ?[4]i64) Allocator.Error![]const u8 {
    const v = nm orelse return "null";
    return std.fmt.allocPrint(a, "[{d},{d},{d},{d}]", .{
        @as(f64, @floatFromInt(v[0])) / 1000.0, @as(f64, @floatFromInt(v[1])) / 1000.0,
        @as(f64, @floatFromInt(v[2])) / 1000.0, @as(f64, @floatFromInt(v[3])) / 1000.0,
    });
}

/// `layout.report {block, check, limit?}`: the last result of `check`, as the readers see it.
pub fn report(h: *Harness, a: Allocator, args: Args) Allocator.Error!Reply {
    if (h.ports.ctx == null) return fail(a, "layout.report: needs a project", .{});
    const check = args.str("check");
    const gate = if (std.mem.eql(u8, check, "drc") or std.mem.eql(u8, check, "erc")) "G3" else "G4";
    const b = switch (try recompute.load(h, a, args.str("block"), gate)) {
        .ok => |x| x,
        .err => |e| return .{ .err = e },
    };
    const r = try reportOf(&b, check, @intCast(args.int("limit", 50)));
    return .{ .done = r.json };
}

/// What the readers see of a check's result: the JSON and the verdict in it.
pub const Report = struct { json: []const u8, verdict: layout.report.Verdict };

/// `check`'s result on block `rc`: verdict, reasons and at most `limit` rows a list.
pub fn reportOf(rc: *const recompute.Rc, check: []const u8, limit: usize) Allocator.Error!Report {
    const a, const name, const stem = .{ rc.a, rc.name, rc.stem };
    assert(name.len > 0);
    var o = try Obj.begin(a);
    try o.str("check", check);
    const f = files(rc.h);
    var why: layout.report.Why = .{};
    if (std.mem.eql(u8, check, "drc") or std.mem.eql(u8, check, "erc")) {
        const r = if (check[0] == 'd')
            try layout.report.drc(a, f, name, stem)
        else
            try layout.report.erc(a, f, name, stem);
        why = r.why;
        if (r.got) |d| try rl.drcRows(a, &o, d, limit);
    } else if (std.mem.eql(u8, check, "lvs")) {
        const r = try rl.lvsRead(rc);
        why = r.why;
        if (r.got) |l| try lvsRows(a, &o, l, limit);
    } else {
        const r = try layout.report.coupling(a, f, name, stem);
        why = r.why;
        if (r.got) |c| {
            try rl.pexRows(&o, c);
            try parasiticRows(rc, &o, c, @min(limit, PEX_ROWS));
        }
    }
    const verdict = why.verdict();
    try o.str("verdict", @tagName(verdict));
    var ws: Arr = .{ .a = a, .max = limit };
    for (why.lines.items) |l| try ws.pushStr(try label(a, l));
    try o.raw("why", try ws.end());
    return .{ .json = try o.end(), .verdict = verdict };
}

/// An LVS result's members: what matched, the open nets, and each mismatch by its two sides.
fn lvsRows(a: Allocator, o: *Obj, l: layout.report.Lvs, limit: usize) Allocator.Error!void {
    assert(limit > 0);
    try o.str("report", l.report);
    try o.boolean("match", l.matched);
    const bad = l.property_errors;
    if (bad) |x| try o.boolean("property_errors", x) else try o.raw("property_errors", "null");
    try o.raw("open_nets", if (l.open_nets) |x| try some(a, x, limit) else "null");
    const text = try std.mem.join(a, "\n", l.mismatches);
    for ([_][2][]const u8{ .{ "nets", "Net:" }, .{ "devices", "Instance:" } }) |x| {
        const named = try layout.report.unmatched(a, text, x[1], limit);
        try o.raw(x[0], try some(a, named, limit));
    }
    var rows: Arr = .{ .a = a, .max = limit };
    for (l.mismatches) |m| {
        const s = layout.summary.sides(m);
        var ob = try Obj.begin(a);
        try ob.str("kind", s.kind);
        const named = [_]?[]const u8{ s.layout, s.schematic };
        for ([_][]const u8{ "layout", "schematic" }, named) |k, v| {
            if (v) |x| try ob.str(k, try label(a, x)) else try ob.raw(k, "null");
        }
        if (s.text.len > 0) try ob.str("text", try label(a, s.text));
        try rows.push(try ob.end());
    }
    try o.raw("mismatches", try rows.end());
}

/// Nets and pairs of an extraction a result shows at most, and the netlist it sums at most: this
/// runs on the frame (8 MiB of cards took 193 ms in ReleaseSafe, so 1 MiB is about 24 ms).
const PEX_ROWS: usize = 10;
const PEX_BYTES_MAX: usize = 1 << 20;
/// Bytes of one name or reason of a check's answer.
const LABEL_MAX: usize = 256;

/// A name or a reason out of a provider's answer (untrusted), as a reply carries it: its visible
/// characters, at most `LABEL_MAX` bytes of them.
pub fn label(a: Allocator, s: []const u8) Allocator.Error![]const u8 {
    const hidden = @import("../../../entity/harness/harness.zig").transcript.hidden;
    var out: std.ArrayList(u8) = .empty;
    try out.ensureTotalCapacity(a, @min(s.len, LABEL_MAX));
    const bytes = if (std.unicode.utf8ValidateSlice(s)) s else "?";
    var it: std.unicode.Utf8Iterator = .{ .bytes = bytes, .i = 0 };
    while (it.nextCodepointSlice()) |c| {
        if (out.items.len + c.len > LABEL_MAX) break;
        const cp = std.unicode.utf8Decode(c) catch continue;
        if (cp >= ' ' and cp != 0x7f and !hidden(cp)) out.appendSliceAssumeCapacity(c);
    }
    assert(out.items.len <= LABEL_MAX);
    return out.items;
}

/// The extraction's nets with most capacitance and its pairs that couple most, at most `limit`
/// of each: fF, and the part of each net's total that a row is. A SPICE netlist only: an
/// extraction in another form (or a kit's, or none) adds nothing.
fn parasiticRows(
    rc: *const recompute.Rc,
    o: *Obj,
    c: layout.report.Coupling,
    limit: usize,
) Allocator.Error!void {
    assert(limit > 0);
    if (!std.mem.endsWith(u8, c.extraction, ".spice")) return;
    const a = rc.a;
    const text = try rc.text(c.extraction); // a project file, no kit's, or ""
    if (text.len > PEX_BYTES_MAX) {
        return o.str("parasitics", "not summed: the netlist is over 1 MiB");
    }
    const p = try layout.summary.parasitics(a, text);
    var nets: Arr = .{ .a = a, .max = limit };
    for (p.order[0..@min(p.order.len, limit)]) |i| {
        const n = p.nets[i];
        var ob = try Obj.begin(a);
        try ob.str("net", try label(a, n.net));
        try ob.num("ff", short(n.f * 1e15));
        try ob.num("coupling_pct", part(n.coupling_f, n.f));
        try nets.push(try ob.end());
    }
    var pairs: Arr = .{ .a = a, .max = limit };
    for (p.pairs[0..@min(p.pairs.len, limit)]) |x| {
        const u, const v = .{ p.nets[x.a], p.nets[x.b] };
        var ob = try Obj.begin(a);
        try ob.str("a", try label(a, u.net));
        try ob.str("b", try label(a, v.net));
        try ob.num("ff", short(x.f * 1e15));
        try ob.num("a_pct", part(x.f, u.f));
        try ob.num("b_pct", part(x.f, v.f));
        try pairs.push(try ob.end());
    }
    try o.raw("nets", try nets.end());
    try o.raw("pairs", try pairs.end());
}

/// `x` fF to a thousandth: an extraction is not better than that, and a row stays short.
fn short(x: f64) f64 {
    return @round(x * 1e3) / 1e3;
}

/// `x` as a percentage of `of`, to a tenth.
fn part(x: f64, of: f64) f64 {
    return if (of > 0) @round(x / of * 1e3) / 10 else 0;
}

/// `layout.tools`: which package provides each layout capability (null: none installed), and
/// per check the program that runs it now (null: none), the programs that can, found or not,
/// and the deck of the person's step (null: the kit's own).
pub fn tools(h: *Harness, a: Allocator) Allocator.Error!Reply {
    var o = try Obj.begin(a);
    for (toolcenter.row.CAPABILITIES) |cap| {
        const p = if (h.ports.dyn) |d| d.provider(cap) else null;
        if (p) |row| try o.str(cap, row.name) else try o.raw(cap, "null");
    }
    if (h.ports.ctx == null) return .{ .done = try o.end() };
    const at = try check_mod.where(h, a);
    var rows: Arr = .{ .a = a };
    for (std.enums.values(layout.evidence.Check)) |check| {
        const step = layout.setup.stepOf(at, check);
        var ob = try Obj.begin(a);
        try ob.str("check", @tagName(check));
        const runs = try layout.setup.toolWord(a, at, check, "");
        if (runs) |w| try ob.str("runs", w) else try ob.raw("runs", "null");
        var ps: Arr = .{ .a = a };
        if (step.tool.len > 0) try ps.push(try program(a, at, step.tool, step.host));
        for (try layout.setup.offers(a, at.table, layout.setup.roleOf(check))) |offer| {
            const picked = std.mem.eql(u8, offer.word, step.tool);
            if (!picked) try ps.push(try program(a, at, offer.word, ""));
        }
        try ob.raw("programs", try ps.end());
        if (step.deck.len > 0) try ob.str("deck", step.deck) else try ob.raw("deck", "null");
        try rows.push(try ob.end());
    }
    try o.raw("checks", try rows.end());
    return .{ .done = try o.end() };
}

/// Program `word` and whether it runs here (a step's program runs on its `host`).
fn program(
    a: Allocator,
    at: layout.setup.Where,
    word: []const u8,
    host: []const u8,
) Allocator.Error![]const u8 {
    var o = try Obj.begin(a);
    try o.str("program", word);
    if (host.len > 0) try o.str("host", host);
    try o.boolean("found", host.len > 0 or try layout.setup.installed(a, at, word));
    return o.end();
}
