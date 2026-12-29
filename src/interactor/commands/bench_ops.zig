//! The cell panel's bench records (format rank 6): the field ops of code blocks (sources and
//! analyses), corners, configs, sweeps, Monte Carlo runs, outputs, specs and optimizers (repeated
//! lines as one text included), and the added and deleted records of a `.shbench`. Pure: a document
//! in, ops (in the caller's arena) or the refusal's words out. Allocation failure is the only
//! error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../../entity/doc/doc.zig");
const format = @import("../../entity/format/format.zig");
const run_entity = @import("../../entity/run/run.zig");
const pdk = @import("../pdk/pdk.zig");
const cell = @import("cell_ops.zig");
const Document = doc.Document;
const Op = doc.Op;
const Target = doc.Target;
const RecordBuf = doc.RecordBuf;
const TableId = doc.TableId;
const Err = Allocator.Error;
const Res = cell.Res;

/// Optimizer algorithms (format rank 6).
pub const ALGOS = [_][]const u8{ "nelder-mead", "random" };

/// The bench tables the panel edits (format rank 6).
pub const Bench = enum {
    code,
    corner,
    config,
    sweep,
    mc,
    output,
    spec,
    opt,

    /// The node id word of the table.
    pub fn word(b: Bench) []const u8 {
        return @tagName(b);
    }

    /// The table of the records.
    pub fn table(b: Bench) TableId {
        return switch (b) {
            .code => .codes,
            .corner => .corners,
            .config => .configs,
            .sweep => .sweeps,
            .mc => .montecarlos,
            .output => .outputs,
            .spec => .specs,
            .opt => .optimizes,
        };
    }

    /// The record kind.
    pub fn kind(b: Bench) format.RecordKind {
        return switch (b) {
            .code => .code,
            .corner => .corner,
            .config => .config,
            .sweep => .sweep,
            .mc => .montecarlo,
            .output => .output,
            .spec => .spec,
            .opt => .optimize,
        };
    }

    /// Parses the node id word.
    pub fn parse(w: []const u8) ?Bench {
        return std.meta.stringToEnum(Bench, w);
    }
};

/// The blocks a bench can be given: `(name, button, SPICE text)`, the text to change.
pub const CODE = [_][3][]const u8{
    .{ "sources", "Sources", "Vdd vdd 0 1.8" },
    .{ "op", "Operating point", ".op" },
    .{ "dc", "DC sweep", ".dc Vin 0 1.8 0.01" },
    .{ "ac", "AC", ".ac dec 10 1 1G" },
    .{ "tran", "Transient", ".tran 1n 1u" },
    .{ "noise", "Noise", ".noise v(out) Vin dec 10 1 1G" },
};

/// Fields that stand for all `key` lines of a record: the table, the field, the key, and how one
/// item is a line's values.
pub const LISTS = [_]struct { Bench, []const u8, []const u8, Split }{
    .{ .corner, "library", "lib", .last },
    .{ .corner, "include", "include", .whole },
    .{ .corner, "set", "set", .first },
    .{ .config, "cells", "cell", .last },
    .{ .config, "parts", "inst", .last },
};

/// How one item of a list field is a line's values: one, or two parted at the first or the last
/// blank (a path may hold blanks, the word after it none).
const Split = enum { whole, first, last };

/// The value of list field `key` of `rec`: its lines, `; ` between them.
pub fn listText(a: Allocator, rec: *const RecordBuf, key: []const u8) Err![]const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    for (rec.attrs) |at| {
        if (std.mem.eql(u8, at.key, key)) try parts.append(a, try std.mem.join(a, " ", at.values));
    }
    return std.mem.join(a, "; ", parts.items);
}

/// The points of sweep `rec` as its field shows them: `lin 0 1 5`.
pub fn pointsText(a: Allocator, rec: *const RecordBuf) Err![]const u8 {
    for (POINTS) |k| if (rec.findAttr(k)) |at| {
        return std.fmt.allocPrint(a, "{s} {s}", .{ k, try std.mem.join(a, " ", at.values) });
    };
    return "";
}
const POINTS = [3][]const u8{ "values", "lin", "log" };

/// The names of the bench's variables, which a sweep steps and a Monte Carlo run draws.
pub fn variables(a: Allocator, d: *const Document) Err![][]const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (d.doc_blocks.items(.kind), d.doc_blocks.items(.fields)) |k, f| {
        if (k == .@"var") try out.append(a, d.strings.get(f[0]));
    }
    return out.items;
}

/// The corners of the project's kit, its typical one first; none without a kit Schemify knows or
/// without its model library.
pub fn kitCorners(a: Allocator, p: *const doc.project.Project) Err![]const []const u8 {
    const map = p.techMap() orelse return &.{};
    for (p.manifest.sets) |s| {
        if (std.mem.eql(u8, s.name, "PDK_MODELS")) break;
    } else return &.{};
    return pdk.recipe.corners(a, pdk.recipe.recipe(map.pdk) orelse return &.{});
}

/// A corner of the kit's model library.
pub fn kitCorner(a: Allocator, name: []const u8) Err!RecordBuf {
    const rec = try RecordBuf.init(.corner).field(a, name);
    return rec.attr(a, "lib", &.{ "${PDK_MODELS}", name });
}

/// Ops setting attribute `attr` of bench record `row` of table `b` to `v`.
pub fn setOps(
    a: Allocator,
    d: *const Document,
    b: Bench,
    row: u32,
    attr: []const u8,
    v: []const u8,
) Err!Res {
    const rec = try cell.record(a, d, b.table(), row) orelse
        return cell.bad(a, "no such {s}", .{b.word()});
    assert(rec.kind == b.kind());
    const t: Target = .{ .kind = b.kind(), .key = rec.fields[0] };
    const is = std.mem.eql;
    switch (b) {
        .code => {
            if (is(u8, attr, "name")) {
                if (try cell.oneWord(a, v, "a block's name")) |r| return r;
                return cell.setField(a, t, rec, 0, v);
            }
            if (is(u8, attr, "text")) {
                if (is(u8, v, try std.mem.join(a, "\n", rec.verbatim))) return cell.ok(a, &.{});
                const new = try codeRecord(a, rec.fields[0], rec.fields[1], v);
                return cell.ok(a, &.{.{ .put = .{ .target = t, .rec = new } }});
            }
        },
        .output => {
            if (is(u8, attr, "name")) {
                if (try cell.oneWord(a, v, "an output name")) |r| return r;
                return cell.setField(a, t, rec, 0, v);
            }
            if (is(u8, attr, "expr")) {
                if (v.len == 0) return cell.bad(a, "an output needs an expression", .{});
                return cell.setField(a, t, rec, 1, v);
            }
            if (is(u8, attr, "unit")) return cell.attrOps(a, t, cell.attrOf(&rec, attr), attr, v);
        },
        .corner, .config, .sweep, .mc => return rangeOps(a, d, b, rec, attr, v),
        .spec => if (is(u8, attr, "min") or is(u8, attr, "max")) {
            return cell.attrOps(a, t, cell.attrOf(&rec, attr), attr, v);
        },
        .opt => return optOps(a, t, rec, attr, v),
    }
    return cell.bad(a, "{s} has no field {s}", .{ b.word(), attr });
}

/// The fields of what a run goes over.
fn rangeOps(
    a: Allocator,
    d: *const Document,
    b: Bench,
    rec: RecordBuf,
    attr: []const u8,
    v: []const u8,
) Err!Res {
    const is = std.mem.eql;
    const t: Target = .{ .kind = b.kind(), .key = rec.fields[0] };
    if (is(u8, attr, "name")) {
        if (try cell.oneWord(a, v, "a name")) |r| return r;
        const res = try cell.setField(a, t, rec, 0, v);
        const named = d.headerValue(b.word()) orelse return res;
        if (res.ops.len == 0 or !is(u8, named, rec.fields[0])) return res;
        // The bench's own corner or config keeps its record.
        const vals = try a.dupe([]const u8, &.{v});
        const h: Op = .{ .set_attr = .{ .target = .header, .key = b.word(), .values = vals } };
        return cell.ok(a, &.{ res.ops[0], h });
    }
    for (LISTS) |l| if (l[0] == b and is(u8, l[1], attr)) {
        return linesOps(a, t, rec, l[2], try items(a, v, l[3]) orelse
            return cell.bad(a, "{s}: write two words for each, `;` between them", .{attr}));
    };
    if (b == .sweep and is(u8, attr, "points")) return pointOps(a, t, rec, v);
    if (b == .sweep and is(u8, attr, "var")) {
        return cell.attrOps(a, t, cell.attrOf(&rec, attr), attr, v);
    }
    if (b == .corner and is(u8, attr, "temp")) {
        return cell.attrOps(a, t, cell.attrOf(&rec, attr), attr, v);
    }
    if (b == .mc and (is(u8, attr, "samples") or is(u8, attr, "seed"))) {
        const none = v.len == 0 and is(u8, attr, "seed");
        const n = if (none) 1 else std.fmt.parseInt(u64, v, 10) catch 0;
        if (n == 0) return cell.bad(a, "{s} must be a whole number over 0", .{attr});
        return cell.attrOps(a, t, cell.attrOf(&rec, attr), attr, v);
    }
    return cell.bad(a, "{s} has no field {s}", .{ b.word(), attr });
}

/// The items of list text `v`, each split into its values; null when one has a value too few.
fn items(a: Allocator, v: []const u8, how: Split) Err!?[]const []const []const u8 {
    var out: std.ArrayList([]const []const u8) = .empty;
    var it = std.mem.tokenizeScalar(u8, v, ';');
    while (it.next()) |x0| {
        const x = std.mem.trim(u8, x0, " \t\r\n");
        if (x.len == 0) continue;
        const at = switch (how) {
            .whole => {
                try out.append(a, try a.dupe([]const u8, &.{x}));
                continue;
            },
            .first => std.mem.indexOfAny(u8, x, " \t"),
            .last => std.mem.lastIndexOfAny(u8, x, " \t"),
        } orelse return null;
        const rest = std.mem.trimStart(u8, x[at..], " \t");
        try out.append(a, try a.dupe([]const u8, &.{ std.mem.trimEnd(u8, x[0..at], " \t"), rest }));
    }
    return out.items;
}

/// The points of a sweep: `values <v>...`, `lin|log <from> <to> <count>`, or values alone.
fn pointOps(a: Allocator, t: Target, rec: RecordBuf, v: []const u8) Err!Res {
    var words: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeAny(u8, v, " \t\r\n");
    while (it.next()) |w| try words.append(a, w);
    if (words.items.len == 0) return cell.bad(a, "a sweep needs its points", .{});
    const k = for (POINTS, 0..) |p, k| {
        if (std.mem.eql(u8, p, words.items[0])) break k;
    } else null;
    const vals = words.items[if (k == null) 0 else 1..];
    const grid = k != null and k.? > 0;
    if (vals.len == 0 or (grid and vals.len != 3)) {
        return cell.bad(a, "points: write `values 1 2 5` or `lin <from> <to> <count>`", .{});
    }
    var shapes: [3]?[]const []const u8 = @splat(null);
    shapes[k orelse 0] = vals;
    switch (try run_entity.sweep.points(a, shapes)) {
        .ok => {},
        .err => |why| return cell.bad(a, "points: {s}", .{why}),
    }
    var new = rec;
    new.attrs = &.{};
    for (rec.attrs) |at| for (POINTS) |p| {
        if (std.mem.eql(u8, p, at.key)) break;
    } else {
        new = try new.attr(a, at.key, at.values);
    };
    new = try new.attr(a, POINTS[k orelse 0], vals);
    if (new.eql(&rec)) return cell.ok(a, &.{});
    return cell.ok(a, &.{.{ .put = .{ .target = t, .rec = new } }});
}

/// Ops making variable `row` of the bench's docs vary in Monte Carlo runs: `v` is its `dist` line.
pub fn distOps(a: Allocator, d: *const Document, row: u32, v: []const u8) Err!Res {
    const rec = try cell.record(a, d, .doc_blocks, row) orelse
        return cell.bad(a, "no such variable", .{});
    if (rec.kind != .@"var") return cell.bad(a, "no such variable", .{});
    var words: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeAny(u8, v, " \t\r\n");
    while (it.next()) |w| try words.append(a, w);
    const one = [_][]const []const u8{words.items};
    const t: Target = .{ .kind = .@"var", .key = rec.fields[0] };
    return linesOps(a, t, rec, "dist", if (words.items.len == 0) &.{} else &one);
}

fn optOps(a: Allocator, t: Target, rec: RecordBuf, attr: []const u8, v: []const u8) Err!Res {
    assert(rec.kind == .optimize);
    const is = std.mem.eql;
    if (is(u8, attr, "algo")) {
        if (try cell.oneOf(a, v, &ALGOS, "algo")) |r| return r;
        const shown = if (is(u8, v, "nelder-mead")) "" else v;
        return cell.attrOps(a, t, cell.attrOf(&rec, "algo"), "algo", shown);
    }
    if (is(u8, attr, "budget") or is(u8, attr, "seed")) {
        if (v.len > 0) _ = std.fmt.parseInt(u64, v, 10) catch {
            return cell.bad(a, "{s} must be a whole number", .{attr});
        };
        return cell.attrOps(a, t, cell.attrOf(&rec, attr), attr, v);
    }
    const key: []const u8 = if (is(u8, attr, "goals"))
        "goal"
    else if (is(u8, attr, "vary"))
        "vary"
    else if (is(u8, attr, "corners"))
        "corner"
    else if (is(u8, attr, "configs"))
        "config"
    else
        return cell.bad(a, "opt has no field {s}", .{attr});
    var lines: std.ArrayList([]const []const u8) = .empty;
    if (is(u8, key, "goal")) {
        if (try goals(a, v, &lines)) |r| return r;
    } else {
        var it = std.mem.tokenizeAny(u8, v, " \t\r\n");
        while (it.next()) |w| try lines.append(a, try a.dupe([]const u8, &.{w}));
    }
    return linesOps(a, t, rec, key, lines.items);
}

/// Parses an optimizer goal list `<output> min|max|target <expr> [weight <w>]; ...` into
/// `lines`; the refusal when one goal does not parse.
fn goals(a: Allocator, v: []const u8, lines: *std.ArrayList([]const []const u8)) Err!?Res {
    var it = std.mem.tokenizeScalar(u8, v, ';');
    while (it.next()) |g0| {
        const g = std.mem.trim(u8, g0, " \t\r\n");
        if (g.len == 0) continue;
        var ws: std.ArrayList([]const u8) = .empty;
        var words = std.mem.tokenizeAny(u8, g, " \t\r\n");
        while (words.next()) |w| try ws.append(a, w);
        if (!goalOk(ws.items)) {
            const want = "`<output> min|max|target <expr> [weight <w>]`";
            return try cell.bad(a, "goal `{s}`: expected {s}", .{ g, want });
        }
        try lines.append(a, ws.items);
    }
    return null;
}

fn goalOk(w: []const []const u8) bool {
    if (w.len < 2) return false;
    const is = std.mem.eql;
    if (is(u8, w[1], "min") or is(u8, w[1], "max")) {
        return w.len == 2 or (w.len == 4 and is(u8, w[2], "weight"));
    }
    if (is(u8, w[1], "target")) return w.len == 3 or (w.len == 5 and is(u8, w[3], "weight"));
    return false;
}

/// Ops replacing every `key` line of `rec` by one line per item. The record is written whole: two
/// lines may share their first value (two sections of one library, two goals on one output).
fn linesOps(
    a: Allocator,
    t: Target,
    rec: RecordBuf,
    key: []const u8,
    lines: []const []const []const u8,
) Err!Res {
    assert(key.len > 0);
    var new = rec;
    new.attrs = &.{};
    for (rec.attrs) |at| {
        if (!std.mem.eql(u8, at.key, key)) new = try new.attr(a, at.key, at.values);
    }
    for (lines) |vals| new = try new.attr(a, key, vals);
    if (new.eql(&rec)) return cell.ok(a, &.{});
    return cell.ok(a, &.{.{ .put = .{ .target = t, .rec = new } }});
}

/// A `code` record of `lang` holding `text`.
fn codeRecord(
    a: Allocator,
    name: []const u8,
    lang: []const u8,
    text: []const u8,
) Err!RecordBuf {
    var rec = try (try RecordBuf.init(.code).field(a, name)).field(a, lang);
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l| rec = try rec.verbatimLine(a, l);
    return rec;
}

/// Ops adding a bench record: the block `which` of `CODE`, the kit's corner or the output's spec
/// `which` names, else a first free name.
pub fn addOps(a: Allocator, d: *const Document, b: Bench, which: []const u8) Err!Res {
    if (d.kind != .shbench) {
        return cell.bad(a, "only a testbench has analyses, outputs, specs and optimizers", .{});
    }
    const have = try cell.names(a, d, b.table());
    if (b != .code and which.len > 0) for (have) |h| {
        if (std.mem.eql(u8, h, which)) return cell.bad(a, "it has {s} already", .{which});
    };
    const rec: RecordBuf = switch (b) {
        .code => blk: {
            const c = for (CODE) |c| {
                if (std.mem.eql(u8, c[0], which)) break c;
            } else return cell.bad(a, "a bench has no block `{s}` to add", .{which});
            const taken = for (have) |h| {
                if (std.mem.eql(u8, h, c[0])) break true;
            } else false;
            const name = if (taken) try cell.freeName(a, c[0], have) else c[0];
            break :blk try codeRecord(a, name, "spice", c[2]);
        },
        .output => blk: {
            const r = try RecordBuf.init(.output).field(a, try cell.freeName(a, "out", have));
            break :blk try r.field(a, "0");
        },
        .corner => if (which.len > 0)
            try kitCorner(a, which)
        else
            try RecordBuf.init(.corner).field(a, try cell.freeName(a, "corner", have)),
        .config => try RecordBuf.init(.config).field(a, try cell.freeName(a, "config", have)),
        .sweep => blk: {
            const vars = try variables(a, d);
            if (vars.len == 0) {
                const how = "a sweep steps a variable: + Var on the Docs page adds one";
                return cell.bad(a, how, .{});
            }
            const r = try RecordBuf.init(.sweep).field(a, try cell.freeName(a, "sweep", have));
            const over = try r.attr(a, "var", &.{vars[0]});
            break :blk try over.attr(a, "lin", &.{ "0", "1", "5" });
        },
        .mc => blk: {
            const name = try cell.freeName(a, "mc", have);
            const r = try RecordBuf.init(.montecarlo).field(a, name);
            break :blk try r.attr(a, "samples", &.{"20"});
        },
        .opt => try RecordBuf.init(.optimize).field(a, try cell.freeName(a, "opt", have)),
        .spec => blk: {
            const free = try unspecified(a, d);
            const full = "every output has a spec: add an output first";
            if (free.len == 0) return cell.bad(a, full, .{});
            break :blk try RecordBuf.init(.spec).field(a, if (which.len > 0) which else free[0]);
        },
    };
    const add: Op = .{ .insert = .{ .rec = rec } };
    // The first corner or config is the bench's own: what one job of it runs with.
    const first = (b == .corner or b == .config) and have.len == 0;
    if (!first or d.headerValue(b.word()) != null) return cell.ok(a, &.{add});
    const vals = try a.dupe([]const u8, &.{rec.fields[0]});
    const h: Op = .{ .set_attr = .{ .target = .header, .key = b.word(), .values = vals } };
    return cell.ok(a, &.{ add, h });
}

/// The outputs without a spec.
pub fn unspecified(a: Allocator, d: *const Document) Err![][]const u8 {
    const specs = try cell.names(a, d, .specs);
    var out: std.ArrayList([]const u8) = .empty;
    for (try cell.names(a, d, .outputs)) |o| {
        for (specs) |s| {
            if (std.mem.eql(u8, s, o)) break;
        } else try out.append(a, o);
    }
    return out.items;
}

/// Ops deleting bench record `row` of table `b`; none for a stale row.
pub fn deleteOps(a: Allocator, d: *const Document, b: Bench, row: u32) Err![]Op {
    const rec = try cell.record(a, d, b.table(), row) orelse return &.{};
    const gone: Op = .{ .delete = .{ .kind = b.kind(), .key = rec.fields[0] } };
    const own = (b == .corner or b == .config) and
        std.mem.eql(u8, d.headerValue(b.word()) orelse "", rec.fields[0]);
    if (!own) return a.dupe(Op, &.{gone});
    return a.dupe(Op, &.{ gone, .{ .remove_attr = .{ .target = .header, .key = b.word() } } });
}
