//! The cell settings panel's field ids and the `doc` ops each submitted field or button makes:
//! header, pin, param and impl fields, bodies, added, deleted and moved rows. One transaction per
//! field. The bench records' ops are `bench_ops.zig`'s, the port sync's `sync_ops.zig`'s. Pure: a
//! document in, ops (in the caller's arena) or the refusal's words out. Allocation failure is the
//! only error.
//!
//! Node ids carry their target: `cell.hdr.<key>`, `cell.pin.<r>.<attr>`,
//! `cell.param.<r>.<attr>`, `cell.impl.<r>.<attr>`, `cell.impl.<r>.format.<dialect>`,
//! `cell.impl.<r>.body`, `cell.<bench table>.<r>.<attr>` (`bench_ops.Bench`), `cell.vary.<r>.dist`
//! (row `r` of the docs blocks); a dropdown choice is the field id plus `=<value>`; buttons are
//! `cell.<section>.<r>.<action>`.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../../entity/doc/doc.zig");
const bench_ops = @import("bench_ops.zig");
const Document = doc.Document;
const Op = doc.Op;
const Target = doc.Target;
const RecordBuf = doc.RecordBuf;
const Err = Allocator.Error;

/// Pin directions (format rank 1).
pub const PIN_DIRS = [_][]const u8{ "in", "out", "inout" };
/// Pin signal domains; `analog` is the default and is written as no attribute.
pub const PIN_DOMAINS = [_][]const u8{ "analog", "digital", "real" };
/// Param kinds; `number` is the default and is written as no attribute.
pub const PARAM_KINDS = [_][]const u8{ "number", "int", "bool", "string", "choice" };
/// Param attributes the panel edits, in display order (`name` and `default` are fields).
pub const PARAM_ATTRS = [_][]const u8{
    "unit", "min", "max", "step", "grid", "choices", "computed", "doc",
};
/// Netlist dialects an impl can carry a `format` template for.
pub const DIALECTS = [_][]const u8{ "spice", "xyce", "cdl", "spectre", "verilog" };
/// Impl languages the panel can add, with the default impl name of each.
pub const ADD_LANGS = [_][2][]const u8{
    .{ "schematic", "sch" },
    .{ "spice", "spice" },
    .{ "veriloga", "va" },
    .{ "verilog", "verilog" },
};

/// The bench tables the panel edits.
pub const Bench = bench_ops.Bench;
/// See `bench_ops.ALGOS`.
pub const ALGOS = bench_ops.ALGOS;
/// See `bench_ops.CODE`.
pub const CODE = bench_ops.CODE;

/// A field of the panel, decoded from its node id.
pub const Field = union(enum) {
    header: []const u8,
    pin: struct { u32, []const u8 },
    param: struct { u32, []const u8 },
    impl: struct { u32, []const u8 },
    format: struct { u32, []const u8 },
    body: u32,
    bench: struct { Bench, u32, []const u8 },
    vary: u32,
};

/// A field and the dropdown choice its id carried.
pub const Parsed = struct { field: Field, choice: ?[]const u8 };

/// Decodes a field node id; null for an id that is not a panel field.
pub fn parseField(node: []const u8) ?Parsed {
    const eq = std.mem.indexOfScalar(u8, node, '=');
    const id = if (eq) |i| node[0..i] else node;
    const choice: ?[]const u8 = if (eq) |i| node[i + 1 ..] else null;
    assert(choice == null or choice.?.len < node.len);
    if (!std.mem.startsWith(u8, id, "cell.")) return null;
    var it = std.mem.splitScalar(u8, id["cell.".len..], '.');
    const section = it.next() orelse return null;
    if (std.mem.eql(u8, section, "hdr")) {
        const key = it.next() orelse return null;
        if (it.next() != null or key.len == 0) return null;
        return .{ .field = .{ .header = key }, .choice = choice };
    }
    const row = std.fmt.parseInt(u32, it.next() orelse return null, 10) catch return null;
    const what = it.rest();
    if (what.len == 0) return null;
    const f: Field = if (std.mem.eql(u8, section, "pin"))
        .{ .pin = .{ row, what } }
    else if (std.mem.eql(u8, section, "param"))
        .{ .param = .{ row, what } }
    else if (std.mem.eql(u8, section, "impl"))
        implField(row, what)
    else if (std.mem.eql(u8, section, "vary"))
        .{ .vary = row }
    else if (Bench.parse(section)) |b|
        .{ .bench = .{ b, row, what } }
    else
        return null;
    return .{ .field = f, .choice = choice };
}

fn implField(row: u32, what: []const u8) Field {
    if (std.mem.eql(u8, what, "body")) return .{ .body = row };
    if (std.mem.startsWith(u8, what, "format.")) return .{ .format = .{ row, what[7..] } };
    return .{ .impl = .{ row, what } };
}

/// The row of a button id `cell.<section>.<r>.<action>`, if it is one.
pub fn buttonRow(node: []const u8, section: []const u8, action: []const u8) ?u32 {
    assert(section.len > 0);
    assert(action.len > 0);
    if (!std.mem.startsWith(u8, node, "cell.")) return null;
    var it = std.mem.splitScalar(u8, node["cell.".len..], '.');
    if (!std.mem.eql(u8, it.next() orelse return null, section)) return null;
    const row = it.next() orelse return null;
    if (!std.mem.eql(u8, it.next() orelse return null, action) or it.next() != null) return null;
    return std.fmt.parseInt(u32, row, 10) catch null;
}

/// Ops, or the words of a refusal (the document is untouched).
pub const Res = union(enum) { ops: []Op, err: []const u8 };

/// Wraps `ops` (copied into `a`).
pub fn ok(a: Allocator, ops: []const Op) Err!Res {
    return .{ .ops = try a.dupe(Op, ops) };
}

/// A refusal in words.
pub fn bad(a: Allocator, comptime f: []const u8, args: anytype) Err!Res {
    return .{ .err = try std.fmt.allocPrint(a, f, args) };
}

/// The record at `row` of a panel table, null past its end (a stale node id).
pub fn record(a: Allocator, d: *const Document, t: doc.TableId, row: u32) Err!?RecordBuf {
    if (row >= d.tableLen(t)) return null;
    const r = try d.record(a, .at(t, row));
    assert(r.fields.len > 0); // panel records are named
    return r;
}

/// The name (first field) of every row of `t`.
pub fn names(a: Allocator, d: *const Document, t: doc.TableId) Err![][]const u8 {
    const out = try a.alloc([]const u8, d.tableLen(t));
    for (out, 0..) |*n, r| n.* = (try d.record(a, .at(t, @intCast(r)))).fields[0];
    return out;
}

/// The value of the first `key` line of `rec`.
pub fn attrOf(rec: *const RecordBuf, key: []const u8) ?[]const u8 {
    const at = rec.findAttr(key) orelse return null;
    return if (at.values.len > 0) at.values[0] else null;
}

/// The row of impl `name`'s `body` record, if it has one.
pub fn bodyRow(a: Allocator, d: *const Document, name: []const u8) Err!?u32 {
    for (try names(a, d, .bodies), 0..) |n, r| if (std.mem.eql(u8, n, name)) return @intCast(r);
    return null;
}

/// The `body` text of impl `name` (empty when it has none).
pub fn bodyText(a: Allocator, d: *const Document, name: []const u8) Err![]const u8 {
    const row = try bodyRow(a, d, name) orelse return "";
    const rec = try d.record(a, .at(.bodies, row));
    return std.mem.join(a, "\n", rec.verbatim);
}

/// Set `key` to `v` on `t`; an empty value removes the line when present. No op when nothing
/// changes.
pub fn attrOps(a: Allocator, t: Target, cur: ?[]const u8, key: []const u8, v: []const u8) Err!Res {
    assert(key.len > 0);
    if (cur != null and std.mem.eql(u8, cur.?, v)) return ok(a, &.{});
    if (cur == null and v.len == 0) return ok(a, &.{});
    if (v.len == 0) return ok(a, &.{.{ .remove_attr = .{ .target = t, .key = key } }});
    const vals = try a.dupe([]const u8, &.{v});
    return ok(a, &.{.{ .set_attr = .{ .target = t, .key = key, .values = vals } }});
}

/// The op setting positional field `index` (0 or 1) of `t`'s record to `v`.
pub fn setField(a: Allocator, t: Target, rec: RecordBuf, index: u32, v: []const u8) Err!Res {
    assert(index <= 1); // the name or the first value
    const same = index < rec.fields.len and std.mem.eql(u8, rec.fields[index], v);
    if (same) return ok(a, &.{});
    return ok(a, &.{.{ .set_field = .{ .target = t, .index = index, .value = v } }});
}

/// The refusal when `v` is not one of `allowed`, else null.
pub fn oneOf(a: Allocator, v: []const u8, allowed: []const []const u8, what: []const u8) Err!?Res {
    assert(allowed.len > 0);
    for (allowed) |x| if (std.mem.eql(u8, x, v)) return null;
    return try bad(a, "{s} must be one of {s}", .{ what, try std.mem.join(a, ", ", allowed) });
}

/// The refusal when `v` is not one word, else null.
pub fn oneWord(a: Allocator, v: []const u8, what: []const u8) Err!?Res {
    assert(what.len > 0);
    if (v.len > 0 and std.mem.indexOfAny(u8, v, " \t\r\n") == null) return null;
    return try bad(a, "{s} must be one word", .{what});
}

/// Ops setting `field` of `d` to `value` (trimmed, but a body's end). `.ops` empty when
/// nothing changes.
pub fn setOps(a: Allocator, d: *const Document, field: Field, value: []const u8) Err!Res {
    const ws = " \t\r\n";
    // SPICE text keeps the indent of its first line.
    const text = field == .body or (field == .bench and field.bench[0] == .code);
    const v = if (text) std.mem.trimEnd(u8, value, ws) else std.mem.trim(u8, value, ws);
    assert(v.len <= value.len);
    switch (field) {
        .header => |key| return headerOps(a, d, key, v),
        .pin => |p| return pinOps(a, d, p[0], p[1], v),
        .param => |p| return paramOps(a, d, p[0], p[1], v),
        .impl => |p| {
            const rec = try record(a, d, .impls, p[0]) orelse return bad(a, "no such impl", .{});
            if (try oneOf(a, p[1], &.{ "model", "file" }, "impl field")) |r| return r;
            const t: Target = .{ .kind = .impl, .key = rec.fields[0] };
            return attrOps(a, t, attrOf(&rec, p[1]), p[1], v);
        },
        .format => |p| return formatOps(a, d, p[0], p[1], v),
        .body => |row| return bodyOps(a, d, row, v),
        .bench => |p| return bench_ops.setOps(a, d, p[0], p[1], p[2], v),
        .vary => |row| return bench_ops.distOps(a, d, row, v),
    }
}

fn headerOps(a: Allocator, d: *const Document, key: []const u8, v: []const u8) Err!Res {
    const allowed: []const []const u8 = switch (d.kind) {
        .shprim, .shcomp => &.{ "doc", "category", "prefix", "default" },
        .shbench => &.{ "doc", "category", "corner", "config" },
        else => return bad(a, "this file kind has no header attributes here", .{}),
    };
    if (try oneOf(a, key, allowed, "header attribute")) |r| return r;
    if (std.mem.eql(u8, key, "default") and v.len > 0) {
        const known = for (try names(a, d, .impls)) |n| {
            if (std.mem.eql(u8, n, v)) break true;
        } else false;
        if (!known) return bad(a, "no impl named {s}", .{v});
    }
    const letters = std.unicode.utf8CountCodepoints(v) catch 2;
    if (std.mem.eql(u8, key, "prefix") and letters > 1) return bad(a, "prefix is one letter", .{});
    return attrOps(a, Target.header, d.headerValue(key), key, v);
}

fn pinOps(a: Allocator, d: *const Document, row: u32, attr: []const u8, v: []const u8) Err!Res {
    assert(attr.len > 0);
    const rec = try record(a, d, .pins, row) orelse return bad(a, "no such pin", .{});
    const t: Target = .{ .kind = .pin, .key = rec.fields[0] };
    if (std.mem.eql(u8, attr, "name")) {
        if (try oneWord(a, v, "a pin name")) |r| return r;
        return setField(a, t, rec, 0, v);
    }
    if (std.mem.eql(u8, attr, "dir")) {
        if (try oneOf(a, v, &PIN_DIRS, "dir")) |r| return r;
        return setField(a, t, rec, 1, v);
    }
    if (std.mem.eql(u8, attr, "domain")) {
        if (try oneOf(a, v, &PIN_DOMAINS, "domain")) |r| return r;
        const shown = if (std.mem.eql(u8, v, "analog")) "" else v;
        return attrOps(a, t, attrOf(&rec, "domain"), "domain", shown);
    }
    return bad(a, "pin has no field {s}", .{attr});
}

fn paramOps(a: Allocator, d: *const Document, row: u32, attr: []const u8, v: []const u8) Err!Res {
    assert(attr.len > 0);
    const rec = try record(a, d, .params, row) orelse return bad(a, "no such parameter", .{});
    const t: Target = .{ .kind = .param, .key = rec.fields[0] };
    if (std.mem.eql(u8, attr, "name")) {
        if (try oneWord(a, v, "a parameter name")) |r| return r;
        return setField(a, t, rec, 0, v);
    }
    if (std.mem.eql(u8, attr, "default")) {
        if (v.len == 0) return bad(a, "a parameter needs a default", .{});
        return setField(a, t, rec, 1, v);
    }
    if (std.mem.eql(u8, attr, "kind")) {
        if (try oneOf(a, v, &PARAM_KINDS, "kind")) |r| return r;
        const shown = if (std.mem.eql(u8, v, "number")) "" else v;
        return attrOps(a, t, attrOf(&rec, "kind"), "kind", shown);
    }
    if (std.mem.eql(u8, attr, "choices")) return choicesOps(a, t, &rec, v);
    for (PARAM_ATTRS) |k| if (std.mem.eql(u8, k, attr)) return attrOps(a, t, attrOf(&rec, k), k, v);
    return bad(a, "parameter has no field {s}", .{attr});
}

/// `choices` is one line of words.
fn choicesOps(a: Allocator, t: Target, rec: *const RecordBuf, v: []const u8) Err!Res {
    assert(rec.kind == .param);
    const cur = if (rec.findAttr("choices")) |at| try std.mem.join(a, " ", at.values) else null;
    if (cur != null and std.mem.eql(u8, cur.?, v)) return ok(a, &.{});
    if (cur == null and v.len == 0) return ok(a, &.{});
    if (v.len == 0) return ok(a, &.{.{ .remove_attr = .{ .target = t, .key = "choices" } }});
    var vals: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeAny(u8, v, " \t\r\n");
    while (it.next()) |w| try vals.append(a, w);
    return ok(a, &.{.{ .set_attr = .{ .target = t, .key = "choices", .values = vals.items } }});
}

fn formatOps(a: Allocator, d: *const Document, row: u32, dia: []const u8, v: []const u8) Err!Res {
    const rec = try record(a, d, .impls, row) orelse return bad(a, "no such impl", .{});
    if (try oneOf(a, dia, &DIALECTS, "dialect")) |r| return r;
    const t: Target = .{ .kind = .impl, .key = rec.fields[0] };
    const cur: ?[]const u8 = for (rec.attrs) |at| {
        const mine = std.mem.eql(u8, at.key, "format") and at.values.len > 1;
        if (mine and std.mem.eql(u8, at.values[0], dia)) break at.values[1];
    } else null;
    if (cur != null and std.mem.eql(u8, cur.?, v)) return ok(a, &.{});
    if (cur == null and v.len == 0) return ok(a, &.{});
    if (v.len == 0) {
        return ok(a, &.{.{ .remove_attr = .{ .target = t, .key = "format", .first = dia } }});
    }
    const vals = try a.dupe([]const u8, &.{ dia, v });
    return ok(a, &.{.{ .set_attr = .{ .target = t, .key = "format", .values = vals } }});
}

/// Ops replacing impl `row`'s body with `text` (blank deletes the body record).
fn bodyOps(a: Allocator, d: *const Document, row: u32, text: []const u8) Err!Res {
    const im = try record(a, d, .impls, row) orelse return bad(a, "no such impl", .{});
    const name = im.fields[0];
    assert(name.len > 0); // impls are named
    if (im.fields.len > 1 and std.mem.eql(u8, im.fields[1], "schematic")) {
        return bad(a, "a schematic impl has no body", .{});
    }
    const have = try bodyRow(a, d, name);
    const blank = std.mem.trim(u8, text, " \t\r\n").len == 0;
    if (have != null and std.mem.eql(u8, try bodyText(a, d, name), text)) return ok(a, &.{});
    if (have == null and blank) return ok(a, &.{});
    const t: Target = .{ .kind = .body, .key = name };
    if (blank) return ok(a, &.{.{ .delete = t }});
    var rec = try RecordBuf.init(.body).field(a, name);
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l| rec = try rec.verbatimLine(a, l);
    if (have != null) return ok(a, &.{.{ .put = .{ .target = t, .rec = rec } }});
    return ok(a, &.{.{ .insert = .{ .rec = rec } }});
}

/// The first `base<k>` (k from 1) no name of `have` takes.
pub fn freeName(a: Allocator, base: []const u8, have: []const []const u8) Err![]const u8 {
    assert(base.len > 0);
    var k: usize = 1;
    while (k <= have.len + 1) : (k += 1) { // n names leave one of n + 1 free
        const n = try std.fmt.allocPrint(a, "{s}{d}", .{ base, k });
        const taken = for (have) |h| {
            if (std.mem.eql(u8, h, n)) break true;
        } else false;
        if (!taken) return n;
    }
    unreachable;
}

/// Ops adding a parameter `p<k>` (the first free `k`) with default `0`.
pub fn addParamOps(a: Allocator, d: *const Document) Err![]Op {
    const name = try freeName(a, "p", try names(a, d, .params));
    const rec = try (try RecordBuf.init(.param).field(a, name)).field(a, "0");
    return a.dupe(Op, &.{.{ .insert = .{ .rec = rec } }});
}

/// Ops adding an impl of `lang` (named per `ADD_LANGS`, uniquified). A second impl also sets
/// the header `default` to the first (E025).
pub fn addImplOps(a: Allocator, d: *const Document, lang: []const u8) Err!Res {
    const base = for (ADD_LANGS) |l| {
        if (std.mem.eql(u8, l[0], lang)) break l[1];
    } else return bad(a, "unknown impl language {s}", .{lang});
    assert(d.kind != .project);
    const have = try names(a, d, .impls);
    var has_sch = false;
    for (0..have.len) |r| {
        const rec = try d.record(a, .at(.impls, @intCast(r)));
        has_sch = has_sch or (rec.fields.len > 1 and std.mem.eql(u8, rec.fields[1], "schematic"));
    }
    const sch = std.mem.eql(u8, lang, "schematic");
    switch (d.kind) {
        .shprim => if (sch) return bad(a, "a primitive has no schematic", .{}),
        .shcomp => if (sch and has_sch) return bad(a, "a component has exactly one schematic", .{}),
        else => return bad(a, "this file kind has no impls", .{}),
    }
    var name: []const u8 = base;
    var k: usize = 2;
    while (k <= have.len + 2) : (k += 1) {
        const taken = for (have) |h| {
            if (std.mem.eql(u8, h, name)) break true;
        } else false;
        if (!taken) break;
        name = try std.fmt.allocPrint(a, "{s}{d}", .{ base, k });
    }
    var ops: std.ArrayList(Op) = .empty;
    const rec = try (try RecordBuf.init(.impl).field(a, name)).field(a, lang);
    try ops.append(a, .{ .insert = .{ .rec = rec } });
    if (have.len == 1 and d.headerValue("default") == null) {
        const vals = try a.dupe([]const u8, &.{have[0]});
        const t = Target.header;
        try ops.append(a, .{ .set_attr = .{ .target = t, .key = "default", .values = vals } });
    }
    return .{ .ops = ops.items };
}

/// Ops deleting param `row`; none for a stale row.
pub fn deleteParamOps(a: Allocator, d: *const Document, row: u32) Err![]Op {
    const rec = try record(a, d, .params, row) orelse return &.{};
    return a.dupe(Op, &.{.{ .delete = .{ .kind = .param, .key = rec.fields[0] } }});
}

/// Ops deleting impl `row` with its body; a header `default` naming it moves to the first
/// remaining impl, or goes when at most one impl remains. None for a stale row.
pub fn deleteImplOps(a: Allocator, d: *const Document, row: u32) Err![]Op {
    const rec = try record(a, d, .impls, row) orelse return &.{};
    const name = rec.fields[0];
    var ops: std.ArrayList(Op) = .empty;
    try ops.append(a, .{ .delete = .{ .kind = .impl, .key = name } });
    if (try bodyRow(a, d, name) != null) {
        try ops.append(a, .{ .delete = .{ .kind = .body, .key = name } });
    }
    var rest: std.ArrayList([]const u8) = .empty;
    for (try names(a, d, .impls)) |n| if (!std.mem.eql(u8, n, name)) try rest.append(a, n);
    const default = d.headerValue("default") orelse return ops.items;
    if (rest.items.len > 1 and !std.mem.eql(u8, default, name)) return ops.items;
    if (rest.items.len > 1) {
        const vals = try a.dupe([]const u8, &.{rest.items[0]});
        const t = Target.header;
        try ops.append(a, .{ .set_attr = .{ .target = t, .key = "default", .values = vals } });
    } else {
        const t = Target.header;
        try ops.append(a, .{ .remove_attr = .{ .target = t, .key = "default" } });
    }
    assert(ops.items.len <= 3); // impl, body, header default
    return ops.items;
}

/// Ops moving pin `row` one place in port order; none at an end or for a stale row.
pub fn movePinOps(a: Allocator, d: *const Document, row: u32, later: bool) Err![]Op {
    const n: u32 = @intCast(d.pins.len);
    const to = if (later) row + 1 else std.math.sub(u32, row, 1) catch return &.{};
    if (to >= n or row >= n) return &.{};
    const rec = try record(a, d, .pins, row) orelse return &.{};
    const t: Target = .{ .kind = .pin, .key = rec.fields[0] };
    return a.dupe(Op, &.{.{ .reorder = .{ .target = t, .to = to } }});
}

test "field ids decode" {
    const t = std.testing;
    try t.expectEqualStrings("prefix", parseField("cell.hdr.prefix").?.field.header);
    const pin = parseField("cell.pin.3.dir=out").?;
    try t.expectEqual(@as(u32, 3), pin.field.pin[0]);
    try t.expectEqualStrings("out", pin.choice.?);
    try t.expectEqualStrings("spectre", parseField("cell.impl.1.format.spectre").?.field.format[1]);
    try t.expectEqual(@as(u32, 2), parseField("cell.impl.2.body").?.field.body);
    const bad_ids = [_][]const u8{
        "docs.b.1", "cell.pin.x.dir", "cell.hdr.", "cell.hdr.a.b", "cell.foo.1.x", "cell.pin.1",
    };
    for (bad_ids) |id| try t.expect(parseField(id) == null);
    try t.expectEqual(@as(?u32, 4), buttonRow("cell.pin.4.up", "pin", "up"));
    try t.expectEqual(@as(?u32, null), buttonRow("cell.pin.4.up", "pin", "down"));
}
