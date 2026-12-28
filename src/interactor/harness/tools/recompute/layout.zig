//! The layout recomputes (G3, G4, G5) as outcomes: the readers of `layout.report` (the same ones
//! the person's Layout pane shows) run over the project with the kit paths refused, their verdicts,
//! reasons and counts written as the recompute's result object.
// tidy: allow-file(allocation-in-loop, missing-reserve) cold, per call, in an arena

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const layout = @import("../../../layout/layout.zig");
const recompute = @import("recompute.zig");
const reach = @import("reach.zig");
const reply = @import("../reply.zig");
const layout_reads = @import("../layout_reads.zig");
const Rc = recompute.Rc;
const Why = recompute.Why;
const Obj = reply.Obj;
const Arr = reply.Arr;
const Outcome = recompute.Outcome;
const report = layout.report;

/// Project-relative kit roots the readers never read (`kits.zig`'s project roots).
const REFUSED = [_][]const u8{ ".schemify/pdks", ".schemify/pdk-manager/remote" };

/// The project's files with the kit roots refused.
pub fn files(io: std.Io, root: []const u8) layout.files.Files {
    return .{ .io = io, .root = root, .refused = &REFUSED };
}

fn filesOf(rc: *const Rc) layout.files.Files {
    return files(rc.io, rc.h.ports.root);
}

/// `recompute.labels`: the exported GDS's labels in its top structures, against the cell's
/// pins: every pin needs a label.
pub fn labels(rc: *const Rc) !Outcome {
    assert(rc.name.len > 0);
    assert(rc.stem.len > 0);
    const a = rc.a;
    const p = try pins(rc);
    const r = try report.labels(a, filesOf(rc), rc.name, rc.stem, p);
    var o = try Obj.begin(a);
    if (r.got) |l| {
        var rows: Arr = .{ .a = a };
        for (l.labels) |x| {
            var ob = try Obj.begin(a);
            try ob.str("text", x.text);
            try ob.num("layer", @floatFromInt(x.layer));
            try ob.num("texttype", @floatFromInt(x.texttype));
            try ob.num("x", @floatFromInt(x.x));
            try ob.num("y", @floatFromInt(x.y));
            try rows.push(try ob.end());
        }
        var ps: Arr = .{ .a = a };
        for (p) |x| try ps.pushStr(x);
        try o.str("gds", l.gds);
        try o.raw("labels", try rows.end());
        try o.raw("pins", try ps.end());
    }
    return outcome(rc, "recompute.labels", &r.why, try o.end());
}

/// A DRC or ERC result's members: its report, the violation count and at most `limit` rule rows,
/// each with the boxes it has (um, `evidence.AT_MAX`).
pub fn drcRows(a: Allocator, o: *Obj, d: report.Drc, limit: usize) Allocator.Error!void {
    try o.str("report", d.report);
    try o.num("violations", @floatFromInt(d.total));
    var rows: Arr = .{ .a = a, .max = limit };
    for (d.rules) |x| {
        var ob = try Obj.begin(a);
        try ob.str("rule", try layout_reads.label(a, x.name));
        try ob.num("count", @floatFromInt(x.n));
        var at: Arr = .{ .a = a };
        for (x.at) |b| try at.push(try layout_reads.bbox(a, .{ b[0], b[1], b[2], b[3] }));
        try ob.raw("at", try at.end());
        try rows.push(try ob.end());
    }
    try o.raw("rules", try rows.end());
    try o.str("at_unit", "um");
}

/// `recompute.drc`: the kit deck's report on the exported GDS, violations per rule name.
pub fn drc(rc: *const Rc) !Outcome {
    assert(rc.name.len > 0);
    assert(rc.stem.len > 0);
    const a = rc.a;
    const r = try report.drc(a, filesOf(rc), rc.name, rc.stem);
    var o = try Obj.begin(a);
    if (r.got) |d| try drcRows(a, &o, d, reply.LIST_MAX);
    return outcome(rc, "recompute.drc", &r.why, try o.end());
}

/// The LVS result of the block, open when its cell or a cell it reaches changed since LVS
/// started: the netlist it compared is written then, the result after it.
pub fn lvsRead(rc: *const Rc) !report.Read(report.Lvs) {
    const a = rc.a;
    var r = try report.lvs(a, filesOf(rc), rc.name, rc.stem);
    if (r.got == null) return r;
    const net = try layout.runs.lvsSchematicRel(a, rc.name, rc.stem);
    const made = try rc.mtime(net);
    const ended = try rc.mtime(try layout.evidence.rel(a, .lvs, rc.name));
    const cells = try reach.newest(rc, rc.cell);
    const current = made != null and ended != null and cells != null and
        cells.? <= made.? and made.? <= ended.?;
    const why = "the LVS result is not of the cell as saved now ({s} or a cell it reaches " ++
        "changed, or the netlist {s} is gone or newer): run layout.lvs again";
    if (!current) try r.why.open(a, try std.fmt.allocPrint(a, why, .{ rc.cell, net }));
    return r;
}

/// `recompute.lvs`: the kit's LVS verdict on the exported GDS (a unique match, no property
/// errors) and the open-net report of the netlist extracted from it.
pub fn lvs(rc: *const Rc) !Outcome {
    const a = rc.a;
    const r = try lvsRead(rc);
    var o = try Obj.begin(a);
    if (r.got) |l| {
        try o.str("report", l.report);
        try o.boolean("match", l.matched);
        const bad = l.property_errors;
        if (bad) |x| try o.boolean("property_errors", x) else try o.raw("property_errors", "null");
        if (l.open_nets) |nets| {
            var ns: Arr = .{ .a = a };
            for (nets) |n| try ns.pushStr(n);
            try o.raw("open_nets", try ns.end());
        } else try o.raw("open_nets", "null");
    }
    return outcome(rc, "recompute.lvs", &r.why, try o.end());
}

/// An extraction's members: its kind, the coupling and ground cards and their capacitance (fF).
pub fn pexRows(o: *Obj, x: report.Coupling) Allocator.Error!void {
    const c = x.caps;
    try o.str("extraction", x.extraction);
    try o.num("coupling_cards", @floatFromInt(c.coupling));
    try o.num("ground_cards", @floatFromInt(c.ground));
    try o.num("coupling_ff", c.coupling_f * 1e15);
    try o.num("ground_ff", c.ground_f * 1e15);
}

/// `recompute.coupling`: the coupling cards of the extraction counted, and its capacitance
/// compared with a capacitance-only extraction of the same layout.
pub fn coupling(rc: *const Rc) !Outcome {
    assert(rc.name.len > 0);
    assert(rc.stem.len > 0);
    const a = rc.a;
    const r = try report.coupling(a, filesOf(rc), rc.name, rc.stem);
    var o = try Obj.begin(a);
    if (r.got) |x| {
        const c = x.caps;
        const total = c.coupling_f + c.ground_f;
        try pexRows(&o, x);
        try o.num("coupling_share", if (total > 0) c.coupling_f / total else 0);
        if (x.conly) |k| {
            try o.num("conly_ground_ff", k.ground_f * 1e15);
            try o.num("conly_minus_ground_ff", (k.ground_f - c.ground_f) * 1e15);
        }
    }
    return outcome(rc, "recompute.coupling", &r.why, try o.end());
}

/// The reader's verdict and reasons as recompute `tool`'s outcome.
fn outcome(rc: *const Rc, tool: []const u8, w: *const report.Why, numbers: []const u8) !Outcome {
    var why: Why = .{ .failed = w.failed, .opened = w.opened };
    try why.lines.appendSlice(rc.a, w.lines.items);
    assert(why.verdict() == .pass or why.lines.items.len > 0);
    return rc.outcome(tool, &why, numbers);
}

/// The cell's pins (`pin <name> …` rows).
fn pins(rc: *const Rc) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, try rc.text(rc.cell), '\n');
    while (it.next()) |l| {
        if (out.items.len >= report.PINS_MAX) break;
        if (!std.mem.startsWith(u8, l, "pin ")) continue;
        var w = std.mem.tokenizeAny(u8, l[4..], &std.ascii.whitespace);
        try out.append(rc.a, w.next() orelse continue);
    }
    return out.items;
}
