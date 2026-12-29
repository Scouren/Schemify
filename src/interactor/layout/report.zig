//! The readers of what the kit's decks wrote: the exported GDS, the decks' reports and the
//! extracted netlists in, verdicts, reasons and counts out. One implementation behind the agent's
//! `recompute.*` and the person's Layout pane, so both see the same verdicts. They read what the
//! person's tools wrote from the exported file, never the generator's in-memory layout.
//!
//! Where the files are (project-relative, `<b>` the block): the exported GDS
//! `.schemify/tools/layout/<b>/<stem>.gds` (else the newest `.gds` there); the provider's
//! result of each check in `.schemify/tools/<check>/<b>/result.json` (see `evidence.zig`).
//!
//! A result is stale (open) when the GDS changed since it ran: by hash for a stamped one, by
//! age for an unstamped one. Results hold numbers and design names only.
//! Every result and reason lives in the caller's arena.
// tidy: allow-file(allocation-in-loop, missing-reserve) cold, per run or report, in an arena

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const files = @import("files.zig");
pub const evidence = @import("evidence.zig");
const report_gds = @import("report_gds.zig");
const signoff = @import("signoff.zig");
const spice = @import("spice.zig");
const summary = @import("summary.zig");
const Files = files.Files;

/// Rows one list in a result holds (rules, nets, labels).
pub const LIST_MAX = signoff.LIST_MAX;
/// Pins `labels` checks at most (the harness's pin bound).
pub const PINS_MAX: usize = 256;

/// A reader's verdict: the condition holds, does not, or the evidence is missing or stale.
pub const Verdict = enum(u2) { pass, fail, open };

/// Why a check has no result to show: it has one; it never ran; the layout changed since it ran;
/// it ran and gave no verdict.
pub const Gone = enum(u2) { no, unrun, old, silent };

/// The reasons a reader collects (at most `4·LIST_MAX + PINS_MAX + 16`, in the order found)
/// and the verdict they add up to: any fail fails, else any open is open, else pass. A fail
/// or an open always has a line.
pub const Why = struct {
    lines: std.ArrayList([]const u8) = .empty,
    failed: bool = false,
    opened: bool = false,
    /// Why there is no result at all.
    gone: Gone = .no,

    /// A condition that does not hold.
    pub fn fail(w: *Why, a: Allocator, line: []const u8) Allocator.Error!void {
        assert(line.len > 0);
        assert(w.lines.items.len < 4 * LIST_MAX + PINS_MAX + 16);
        w.failed = true;
        try w.lines.append(a, line);
    }

    /// Evidence that is missing or stale.
    pub fn open(w: *Why, a: Allocator, line: []const u8) Allocator.Error!void {
        assert(line.len > 0);
        assert(w.lines.items.len < 4 * LIST_MAX + PINS_MAX + 16);
        w.opened = true;
        try w.lines.append(a, line);
    }

    /// The verdict so far.
    pub fn verdict(w: *const Why) Verdict {
        assert(!(w.failed or w.opened) or w.lines.items.len > 0);
        return if (w.failed) .fail else if (w.opened) .open else .pass;
    }
};

/// A reader's answer: the reasons, and the result when the files gave one.
pub fn Read(comptime T: type) type {
    return struct { why: Why, got: ?T };
}

/// The exported GDS's top-structure labels (at most `LIST_MAX`).
pub const Labels = struct { gds: []const u8, labels: []const report_gds.Label };
/// A DRC or ERC report's counts: violations in all, per rule by name (at most
/// `evidence.LIST_MAX` rules; Magic's report has the one rule `total`).
pub const Drc = struct {
    report: []const u8,
    total: u32,
    rules: []const evidence.Rule,
    by: By = .{},
};
/// The program that ran, and its own report ("": not said).
pub const By = struct { tool: []const u8 = "", report: []const u8 = "" };
/// An LVS comparison's verdict and its mismatch lines; `open_nets` and `property_errors` null
/// when the check did not report them.
pub const Lvs = struct {
    report: []const u8,
    matched: bool,
    property_errors: ?bool,
    open_nets: ?[]const []const u8,
    mismatches: []const []const u8 = &.{},
    /// Hex SHA-256 of the netlist it compared ("": not stamped).
    netlist: []const u8 = "",
    by: By = .{},
};
/// An extraction's capacitor cards, and the capacitance-only reference's when there is one.
pub const Coupling = struct { extraction: []const u8, caps: spice.Caps, conly: ?spice.Caps };

/// The exported GDS's top labels, and every pin of `pins` matched by one (ASCII case
/// insensitive). O(P + L).
pub fn labels(
    a: Allocator,
    f: Files,
    block: []const u8,
    stem: []const u8,
    pins: []const []const u8,
) !Read(Labels) {
    assert(block.len > 0);
    assert(pins.len <= PINS_MAX);
    var why: Why = .{};
    const g = try exported(a, f, block, stem, &why) orelse return .{ .why = why, .got = null };
    var texts: std.StringHashMapUnmanaged(void) = .empty;
    for (g.labels) |l| try texts.put(a, try std.ascii.allocLowerString(a, l.text), {});
    for (pins) |p| {
        if (texts.contains(try std.ascii.allocLowerString(a, p))) continue;
        try why.fail(a, try std.fmt.allocPrint(a, "pin {s} has no label in {s}", .{ p, g.path }));
    }
    if (g.labels.len == 0)
        try why.fail(
            a,
            try std.fmt.allocPrint(a, "{s} has no labels in its top structure", .{g.path}),
        );
    const kept = g.labels[0..@min(g.labels.len, LIST_MAX)];
    return .{ .why = why, .got = .{ .gds = g.path, .labels = kept } };
}

/// The provider's DRC result on the exported GDS: violations per rule name.
pub fn drc(a: Allocator, f: Files, block: []const u8, stem: []const u8) !Read(Drc) {
    assert(block.len > 0);
    var why: Why = .{};
    const ev = try fresh(a, f, .drc, block, stem, &why) orelse return .{ .why = why, .got = null };
    return counted(a, &why, ev, "violations");
}

/// The provider's electrical-rule result on the exported GDS: issues per check.
pub fn erc(a: Allocator, f: Files, block: []const u8, stem: []const u8) !Read(Drc) {
    assert(block.len > 0);
    var why: Why = .{};
    const ev = try fresh(a, f, .erc, block, stem, &why) orelse return .{ .why = why, .got = null };
    return counted(a, &why, ev, "issues");
}

fn counted(a: Allocator, why: *Why, ev: Evidence, what: []const u8) !Read(Drc) {
    if (ev.r.clean == null) {
        why.gone = .silent;
        try why.open(a, try std.fmt.allocPrint(a, "{s}: the run gave no verdict: {s}", .{ ev.path, ev.r.why }));
        return .{ .why = why.*, .got = null };
    }
    const total = try failRules(a, why, ev.r.rules, what);
    if (ev.r.clean == false and total == 0) {
        try why.fail(a, try std.fmt.allocPrint(a, "{s}: the run is not clean", .{ev.path}));
    }
    if (total > 0) assert(why.verdict() == .fail);
    return .{ .why = why.*, .got = .{
        .report = ev.path,
        .total = total,
        .rules = ev.r.rules,
        .by = .{ .tool = ev.r.tool, .report = ev.r.report },
    } };
}

/// `{rule}: {n} {what}` fails for the first `LIST_MAX` rules with n > 0; the sum of all.
fn failRules(a: Allocator, why: *Why, rules: []const evidence.Rule, what: []const u8) !u32 {
    assert(rules.len <= std.math.maxInt(u32));
    assert(what.len > 0);
    var total: u32 = 0;
    var shown: usize = 0;
    for (rules) |r| {
        total +%= r.n;
        if (r.n == 0 or shown >= LIST_MAX) continue;
        shown += 1;
        try why.fail(a, try std.fmt.allocPrint(a, "{s}: {d} {s}", .{ r.name, r.n, what }));
    }
    return total;
}

/// The provider's LVS verdict on the exported GDS: a unique match, no open net in the
/// extraction and no property error. One it did not report is open, never a pass.
pub fn lvs(a: Allocator, f: Files, block: []const u8, stem: []const u8) !Read(Lvs) {
    assert(block.len > 0);
    assert(stem.len > 0);
    var why: Why = .{};
    const ev = try fresh(a, f, .lvs, block, stem, &why) orelse return .{ .why = why, .got = null };
    if (ev.r.clean == null) {
        why.gone = .silent;
        try why.open(a, try std.fmt.allocPrint(a, "{s}: the run gave no verdict: {s}", .{ ev.path, ev.r.why }));
        return .{ .why = why, .got = null };
    }
    const matched = ev.r.clean.?;
    if (!matched) {
        try why.fail(a, try std.fmt.allocPrint(a, "{s}: the netlists do not match uniquely", .{ev.path}));
        for (ev.r.mismatches[0..@min(ev.r.mismatches.len, 8)]) |m| try why.fail(a, m);
    }
    const absent = "{s}: the check did not report {s}: run layout.lvs with another tool, or " ++
        "update the checks plugin";
    if (ev.r.property_errors) |bad| {
        const why_ = "{s}: device properties differ";
        if (bad) try why.fail(a, try std.fmt.allocPrint(a, why_, .{ev.path}));
    } else try why.open(a, try std.fmt.allocPrint(a, absent, .{ ev.path, "property_errors" }));
    if (ev.r.opens == null) {
        try why.open(a, try std.fmt.allocPrint(a, absent, .{ ev.path, "open nets (opens)" }));
    }
    const opens: []const []const u8 = ev.r.opens orelse &.{};
    for (opens[0..@min(opens.len, 8)]) |n| try why.fail(a, try std.fmt.allocPrint(
        a,
        "open net {s}: LVS passes it, the chip does not",
        .{n},
    ));
    return .{ .why = why, .got = .{
        .report = ev.path,
        .matched = matched,
        .property_errors = ev.r.property_errors,
        .open_nets = ev.r.opens,
        .mismatches = ev.r.mismatches,
        .netlist = ev.r.netlist_sha256,
        .by = .{ .tool = ev.r.tool, .report = ev.r.report },
    } };
}

/// The provider's extraction result: the coupling cards counted, and its capacitance next to
/// the capacitance-only extraction of the same layout: coupling lumped to ground fails.
pub fn coupling(a: Allocator, f: Files, block: []const u8, stem: []const u8) !Read(Coupling) {
    assert(block.len > 0);
    assert(f.root.len > 0);
    var why: Why = .{};
    const ev = try fresh(a, f, .pex, block, stem, &why) orelse return .{ .why = why, .got = null };
    const path, const r = .{ ev.path, ev.r };
    const caps = r.caps orelse {
        try why.open(a, try std.fmt.allocPrint(a, "{s}: no capacitances in the extraction: {s}", .{ path, r.why }));
        return .{ .why = why, .got = null };
    };
    if (caps.coupling == 0) try why.fail(a, try std.fmt.allocPrint(
        a,
        "{s}: no coupling cards: the extraction lumped coupling into capacitance to ground",
        .{path},
    ));
    if (r.conly) |k| {
        if (k.coupling > 0) try why.fail(a, try std.fmt.allocPrint(
            a,
            "{s}: the capacitance-only reference has {d} coupling cards",
            .{ path, k.coupling },
        ));
    } else try why.open(a, try std.fmt.allocPrint(
        a,
        "{s}: no capacitance-only extraction to compare against",
        .{path},
    ));
    const main = if (r.netlist.len > 0) r.netlist else path;
    return .{ .why = why, .got = .{ .extraction = main, .caps = caps, .conly = r.conly } };
}

/// The nets Netgen's report pairs with nothing (`Net: x | (no matching net)`), first seen
/// first, at most `LIST_MAX`, over at most `4·LIST_MAX` such lines.
pub fn mismatched(a: Allocator, report_text: []const u8) Allocator.Error![]const []const u8 {
    return unmatched(a, report_text, "Net:", LIST_MAX);
}

/// As `mismatched`, at most `max` of the rows led by `word` (`Net:`, or `Instance:` for devices:
/// `Instance: x | (no matching instance)`).
pub fn unmatched(
    a: Allocator,
    report_text: []const u8,
    word: []const u8,
    max: usize,
) Allocator.Error![]const []const u8 {
    assert(report_text.len <= std.math.maxInt(u32));
    var out: std.ArrayList([]const u8) = .empty;
    var it = @import("../../entity/text/text.zig").lines.lines(report_text);
    var rows: usize = 0;
    while (it.next()) |line| {
        if (std.mem.indexOf(u8, line, "no matching") == null) continue;
        if (rows >= 4 * max) break;
        rows += 1;
        var sides = std.mem.splitScalar(u8, line, '|');
        while (sides.next()) |side| {
            const s = @import("../../entity/text/text.zig").unicode.trim(side);
            if (!std.mem.startsWith(u8, s, word)) continue;
            const w = try spice.words(a, s[word.len..]);
            if (w.len == 0 or out.items.len >= max or has(out.items, w[0])) continue;
            try out.append(a, w[0]);
        }
    }
    assert(out.items.len <= max);
    return out.items;
}

/// The pane's LVS rows of a report: a Calibre-style report's counts, else Netgen's table.
pub fn lvsCounts(a: Allocator, report_text: []const u8) Allocator.Error![]const summary.LvsRow {
    if (try signoff.calibreLvs(a, report_text)) |c| return c.rows;
    return summary.lvsRows(a, report_text);
}

/// Per-net capacitance of extraction file `rel` with text `body`: a SPEF's or DSPF's nets,
/// else the SPICE capacitor cards summed per net.
pub fn netCapsOf(
    a: Allocator,
    rel: []const u8,
    body: []const u8,
) Allocator.Error![]const summary.NetCap {
    assert(rel.len > 0);
    assert(body.len <= std.math.maxInt(u32));
    if (!signoff.isExtraction(rel)) return summary.netCaps(a, body);
    const nets = (try signoff.extraction(a, body)).nets;
    const out = try a.alloc(summary.NetCap, nets.len);
    for (out, nets) |*o, n| o.* = .{ .net = n.net, .f = n.f };
    return out;
}

// ---- private ----

const Gds = struct { path: []const u8, bytes: []const u8, labels: []const report_gds.Label };

/// The exported GDS, read; its absence (open) or a bad file (fail) added to `why`.
fn exported(a: Allocator, f: Files, block: []const u8, stem: []const u8, why: *Why) !?Gds {
    assert(block.len > 0);
    assert(stem.len > 0);
    const dir = try std.fmt.allocPrint(a, ".schemify/tools/layout/{s}", .{block});
    const named = try std.fmt.allocPrint(a, "{s}/{s}.gds", .{ dir, stem });
    const path = if (try f.mtime(a, named) != null)
        named
    else if (try f.newest(a, dir, &.{".gds"})) |p| p else {
        try why.open(a, try std.fmt.allocPrint(a, "no exported GDS ({s})", .{named}));
        return null;
    };
    const bytes = switch (try f.read(a, path)) {
        .ok => |b| b,
        .err => |e| {
            try why.fail(a, try std.fmt.allocPrint(a, "{s}: {s}", .{ path, e }));
            return null;
        },
    };
    var got: std.ArrayList(report_gds.Label) = .empty;
    if (try report_gds.read(a, bytes, &got)) |e| {
        try why.fail(a, try std.fmt.allocPrint(a, "{s}: {s}", .{ path, e }));
        return null;
    }
    return .{ .path = path, .bytes = bytes, .labels = got.items };
}

const Evidence = struct { path: []const u8, r: evidence.Result };

/// `check`'s evidence on `block`, parsed; its absence or staleness (of another GDS than the
/// exported one; without a stamp, older than it) added to `why`.
fn fresh(
    a: Allocator,
    f: Files,
    check: evidence.Check,
    block: []const u8,
    stem: []const u8,
    why: *Why,
) !?Evidence {
    assert(block.len > 0);
    why.gone = .unrun;
    const g = try exported(a, f, block, stem, why) orelse return null;
    const path = try evidence.rel(a, check, block);
    const et = try f.mtime(a, path) orelse {
        try why.open(a, try std.fmt.allocPrint(a, "{s}: no run of the {t} check yet", .{ path, check }));
        return null;
    };
    const r = try evidence.parse(a, try f.text(a, path)) orelse {
        try why.fail(a, try std.fmt.allocPrint(a, "{s}: not a check result", .{path}));
        return null;
    };
    const gt = try f.mtime(a, g.path);
    const stale = if (r.gds_sha256.len > 0)
        !std.mem.eql(u8, r.gds_sha256, &evidence.hashOf(g.bytes))
    else
        gt != null and et < gt.?;
    why.gone = if (stale) .old else .no;
    if (stale) {
        try why.open(a, try std.fmt.allocPrint(
            a,
            "{s} is older than {s}: run the check on the exported file",
            .{ path, g.path },
        ));
        return null;
    }
    return .{ .path = path, .r = r };
}

fn has(xs: []const []const u8, x: []const u8) bool {
    for (xs) |y| if (std.mem.eql(u8, x, y)) return true;
    return false;
}
