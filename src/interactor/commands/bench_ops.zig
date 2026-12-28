//! The cell panel's bench records (format rank 6): the field ops of code blocks (sources and
//! analyses), outputs, specs and optimizers (goals and line lists included), and the added and
//! deleted records of a `.shbench`. Pure: a document in, ops (in the caller's arena) or the
//! refusal's words out. Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../../entity/doc/doc.zig");
const format = @import("../../entity/format/format.zig");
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
            .output => .outputs,
            .spec => .specs,
            .opt => .optimizes,
        };
    }

    /// The record kind.
    pub fn kind(b: Bench) format.RecordKind {
        return switch (b) {
            .code => .code,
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
        .spec => if (is(u8, attr, "min") or is(u8, attr, "max")) {
            return cell.attrOps(a, t, cell.attrOf(&rec, attr), attr, v);
        },
        .opt => return optOps(a, t, rec, attr, v),
    }
    return cell.bad(a, "{s} has no field {s}", .{ b.word(), attr });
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
    var items: std.ArrayList([]const []const u8) = .empty;
    if (is(u8, key, "goal")) {
        if (try goals(a, v, &items)) |r| return r;
    } else {
        var it = std.mem.tokenizeAny(u8, v, " \t\r\n");
        while (it.next()) |w| try items.append(a, try a.dupe([]const u8, &.{w}));
    }
    return linesOps(a, t, rec, key, items.items);
}

/// Parses an optimizer goal list `<output> min|max|target <expr> [weight <w>]; ...` into
/// `items`; the refusal when one goal does not parse.
fn goals(a: Allocator, v: []const u8, items: *std.ArrayList([]const []const u8)) Err!?Res {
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
        try items.append(a, ws.items);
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

/// Ops replacing every `key` line of `t` by one line per item.
// ponytail: `set_attr` replaces a repeatable line by its first value, so items sharing a
// first value (two goals on one output) keep only the last; split the record if needed.
fn linesOps(
    a: Allocator,
    t: Target,
    rec: RecordBuf,
    key: []const u8,
    items: []const []const []const u8,
) Err!Res {
    assert(key.len > 0);
    var cur: std.ArrayList([]const []const u8) = .empty;
    for (rec.attrs) |at| if (std.mem.eql(u8, at.key, key)) try cur.append(a, at.values);
    var same = cur.items.len == items.len;
    if (same) for (cur.items, items) |x, y| {
        same = same and x.len == y.len;
        if (same) for (x, y) |p, q| {
            same = same and std.mem.eql(u8, p, q);
        };
    };
    if (same) return cell.ok(a, &.{});
    var ops: std.ArrayList(Op) = .empty;
    if (cur.items.len > 0) try ops.append(a, .{ .remove_attr = .{ .target = t, .key = key } });
    for (items) |vals| {
        const vs: [][]const u8 = @constCast(vals);
        try ops.append(a, .{ .set_attr = .{ .target = t, .key = key, .values = vs } });
    }
    return .{ .ops = ops.items };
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

/// Ops adding a bench record: the block `which` of `CODE`, an output `out<k>` = `0`, a spec for
/// the first output without one, or an optimizer `opt<k>`.
pub fn addOps(a: Allocator, d: *const Document, b: Bench, which: []const u8) Err!Res {
    if (d.kind != .shbench) {
        return cell.bad(a, "only a testbench has analyses, outputs, specs and optimizers", .{});
    }
    const have = try cell.names(a, d, b.table());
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
        .opt => try RecordBuf.init(.optimize).field(a, try cell.freeName(a, "opt", have)),
        .spec => blk: {
            const out = for (try cell.names(a, d, .outputs)) |o| {
                const has = for (have) |h| {
                    if (std.mem.eql(u8, h, o)) break true;
                } else false;
                if (!has) break o;
            } else {
                return cell.bad(a, "every output already has a spec (add an output first)", .{});
            };
            break :blk try RecordBuf.init(.spec).field(a, out);
        },
    };
    return cell.ok(a, &.{.{ .insert = .{ .rec = rec } }});
}

/// Ops deleting bench record `row` of table `b`; none for a stale row.
pub fn deleteOps(a: Allocator, d: *const Document, b: Bench, row: u32) Err![]Op {
    const rec = try cell.record(a, d, b.table(), row) orelse return &.{};
    return a.dupe(Op, &.{.{ .delete = .{ .kind = b.kind(), .key = rec.fields[0] } }});
}
