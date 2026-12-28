//! A technology map file -> its rows, and one map row plus the core class symbol and the PDK cell's
//! interface -> the derived `tech:` cell (`derive`). The map owns one arena for its texts
//! (`deinit`). Failures are texts the user sees, written into the caller's `why` list with
//! `error.Invalid`. Capacity `CLASSES_MAX` rows.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const format = @import("../format/format.zig");
const document = @import("document.zig");
const tables = @import("tables.zig");
const record = @import("record.zig");
const Document = document.Document;
const RecordBuf = record.RecordBuf;
const Loc = tables.Loc;

/// A technology class and the core symbol it derives from.
const TechClass = struct { class: []const u8, core_symbol: []const u8 };

/// ponytail: MOS only; res, cap, diode, npn, pnp are one row each here once their core symbols
/// carry their class params.
const CLASSES = [_]TechClass{
    .{ .class = "nmos", .core_symbol = "nmos4" },
    .{ .class = "pmos", .core_symbol = "pmos4" },
};
/// The flavor words.
const FLAVORS = [_][]const u8{ "core", "io", "lvt", "hvt" };
/// Params every class symbol carries.
const CLASS_PARAMS = [_][]const u8{ "w", "l", "nf", "m", "flavor" };
/// Map rows.
const CLASSES_MAX: usize = 1 << 8;

/// Failure with a message in the caller's `why`.
pub const Error = Allocator.Error || error{Invalid};

/// The parsed technology map.
pub const TechMap = struct {
    pdk: []const u8 = "this technology",
    vdd: ?[]const u8 = null,
    simulator: ?[]const u8 = null,
    host: ?[]const u8 = null,
    models: ?[]const u8 = null,
    class: [][]const u8 = &.{},
    flavor: [][]const u8 = &.{},
    cell: [][]const u8 = &.{},
    /// CSR over `param_name`/`param_expr`: rows + 1 offsets.
    param_start: []u32 = &.{},
    param_name: [][]const u8 = &.{},
    param_expr: [][]const u8 = &.{},
    arena: std.heap.ArenaAllocator.State = .{},

    /// Frees the texts.
    pub fn deinit(m: *TechMap, gpa: Allocator) void {
        assert(m.class.len == m.cell.len);
        assert(m.param_start.len == m.class.len + 1);
        var a = m.arena.promote(gpa);
        a.deinit();
        m.* = undefined;
    }

    /// Parses a map file.
    pub fn parse(gpa: Allocator, bytes: []const u8, why: *std.ArrayList(u8)) Error!TechMap {
        var a: std.heap.ArenaAllocator = .init(gpa);
        errdefer a.deinit();
        const ar = a.allocator();
        var diags: std.ArrayList(format.Diagnostic) = .empty;
        var d = format.parse(ar, try ar.dupe(u8, bytes), &diags) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Invalid => return diagnosed(gpa, why, diags.items),
        };
        if (d.fileKind() != .techmap) {
            try why.print(gpa, "not a tech map (`{s}` file)", .{d.fileKind().asStr()});
            return error.Invalid;
        }
        assert(d.fileKind() == .techmap);
        var m: TechMap = .{};
        if (headerAttr(&d, "pdk")) |v| m.pdk = v;
        m.vdd = headerAttr(&d, "vdd");
        m.simulator = headerAttr(&d, "simulator");
        m.host = headerAttr(&d, "host");
        m.models = headerAttr(&d, "models");
        try readRows(gpa, ar, &d, &m, why);
        m.arena = a.state; // texts borrow the arena-parsed document: keep the arena
        assert(m.param_start.len == m.class.len + 1);
        return m;
    }

    /// Returns the row of (`class`, `flavor`).
    pub fn find(m: *const TechMap, class: []const u8, flavor: []const u8) ?usize {
        assert(m.class.len <= CLASSES_MAX);
        for (m.class, m.flavor, 0..) |c, f, i| {
            if (std.mem.eql(u8, c, class) and std.mem.eql(u8, f, flavor)) return i;
        }
        assert(m.class.len == m.flavor.len);
        return null;
    }

    /// Returns row `row`'s param range in `param_name`/`param_expr`.
    pub fn params(m: *const TechMap, row: usize) struct { start: u32, end: u32 } {
        assert(row < m.class.len);
        const s = m.param_start[row];
        const e = m.param_start[row + 1];
        assert(s <= e);
        return .{ .start = s, .end = e };
    }
};

/// Appends the parse diagnostics to `why`; returns `error.Invalid` (or OOM).
fn diagnosed(gpa: Allocator, why: *std.ArrayList(u8), diags: []const format.Diagnostic) Error {
    var w = std.Io.Writer.Allocating.fromArrayList(gpa, why);
    defer why.* = w.toArrayList();
    format.formatAll(diags, &w.writer) catch return error.OutOfMemory;
    return error.Invalid;
}

fn headerAttr(d: *const format.Document, key: []const u8) ?[]const u8 {
    const a = d.findAttr(0, key) orelse return null;
    return d.attrValue(a, 0);
}

fn readRows(
    gpa: Allocator,
    ar: Allocator,
    d: *const format.Document,
    m: *TechMap,
    why: *std.ArrayList(u8),
) Error!void {
    var class: std.ArrayList([]const u8) = .empty;
    var flavor: std.ArrayList([]const u8) = .empty;
    var cell: std.ArrayList([]const u8) = .empty;
    try class.ensureTotalCapacity(ar, d.recordCount());
    try flavor.ensureTotalCapacity(ar, d.recordCount());
    try cell.ensureTotalCapacity(ar, d.recordCount());
    // tidy: allow(missing-reserve) params per class row are not known up front
    var start: std.ArrayList(u32) = .empty;
    // tidy: allow(missing-reserve) params per class row are not known up front
    var name: std.ArrayList([]const u8) = .empty;
    // tidy: allow(missing-reserve) params per class row are not known up front
    var expr: std.ArrayList([]const u8) = .empty;
    try start.append(ar, 0);
    for (1..d.recordCount()) |ri| {
        const r: u32 = @intCast(ri);
        const f = d.fieldTexts(r);
        assert(f.len() == 2);
        if (!inList(&FLAVORS, f.get(1))) {
            try why.print(
                gpa,
                "class {s} {s}: flavor must be one of core io lvt hvt",
                .{ f.get(0), f.get(1) },
            );
            return error.Invalid;
        }
        if (class.items.len >= CLASSES_MAX) {
            try why.print(gpa, "more than {d} class rows", .{CLASSES_MAX});
            return error.Invalid;
        }
        class.appendAssumeCapacity(f.get(0));
        flavor.appendAssumeCapacity(f.get(1));
        cell.appendAssumeCapacity(d.attrValue(d.findAttr(r, "cell").?, 0).?); // required
        const range = d.attrs(r);
        for (range.start..range.end) |ai| {
            const a: u32 = @intCast(ai);
            if (!std.mem.eql(u8, d.attrKey(a), "param")) continue;
            const v = d.attrValues(a);
            assert(v.len() == 2);
            try name.append(ar, v.get(0));
            try expr.append(ar, v.get(1));
        }
        try start.append(ar, @intCast(name.items.len));
    }
    m.class = class.items;
    m.flavor = flavor.items;
    m.cell = cell.items;
    m.param_start = start.items;
    m.param_name = name.items;
    m.param_expr = expr.items;
    assert(m.cell.len == m.flavor.len);
}

fn inList(list: []const []const u8, s: []const u8) bool {
    assert(list.len < 64);
    for (list) |x| if (std.mem.eql(u8, x, s)) return true;
    return false;
}

/// Returns the core symbol stem of `class`.
pub fn coreSymbol(class: []const u8) ?[]const u8 {
    assert(CLASSES.len == 2);
    for (CLASSES) |c| if (std.mem.eql(u8, c.class, class)) return c.core_symbol;
    return null;
}

/// Derives the `.shprim` of map row `row` from the core class symbol and the PDK cell's interface.
/// `origin` is the new document's log origin.
// tidy: allow(too-many-parameters) the derive(map, row, core, pdk) + gpa, origin, why
pub fn derive(
    gpa: Allocator,
    origin: u64,
    m: *const TechMap,
    row: usize,
    core: *const Document,
    pdk: *const Document,
    why: *std.ArrayList(u8),
) Error!Document {
    assert(row < m.class.len);
    assert(coreSymbol(m.class[row]) != null);
    var a: std.heap.ArenaAllocator = .init(gpa);
    defer a.deinit();
    const ar = a.allocator();
    const class = m.class[row];
    const flavor = m.flavor[row];
    const cell = m.cell[row];
    var d = try format.Document.init(ar, .shprim);
    const header = try pdk.headerRecord(ar);
    for (header.attrs) |at| {
        if (std.mem.eql(u8, at.key, "doc")) continue;
        _ = try d.pushAttr(ar, at.key);
        for (at.values) |v| try d.pushValue(ar, v);
    }
    _ = try d.pushAttr(ar, "doc");
    try d.pushValue(
        ar,
        try std.fmt.allocPrint(ar, "tech:{s} ({s}) of {s}: {s}", .{ class, flavor, m.pdk, cell }),
    );
    const core_pins = try rowsOf(ar, core, .pins);
    for (try rowsOf(ar, pdk, .pins)) |*p| {
        const c = findPin(core_pins, p.fields[0]) orelse {
            try why.print(
                gpa,
                "{s} pin `{s}` has no `{s}` class pin",
                .{ cell, p.fields[0], class },
            );
            return error.Invalid;
        };
        p.fields[2] = c.fields[2];
        p.fields[3] = c.fields[3];
        try push(ar, &d, p);
    }
    if (d.recordCount() - 1 != core_pins.len) {
        try why.print(
            gpa,
            "{s} lacks a pin of the `{s}` class ({d} pins expected)",
            .{ cell, class, core_pins.len },
        );
        return error.Invalid;
    }
    try pushParams(gpa, ar, &d, m, row, core, pdk, why);
    for (try rowsOf(ar, pdk, .impls)) |*i| try push(ar, &d, i);
    for (try rowsOf(ar, core, .graphics)) |*g| try push(ar, &d, g);
    const text = try format.write(ar, &d);
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    var parsed = format.parse(ar, text, &diags) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Invalid => {
            try why.print(gpa, "derived cell does not parse: ", .{});
            return diagnosed(gpa, why, diags.items);
        },
    };
    const out = try Document.fromFormat(gpa, &parsed, origin, null);
    assert(out.kind == .shprim);
    assert(out.pins.len == core_pins.len);
    return out;
}

// tidy: allow(too-many-parameters) the derive inputs plus the output document
fn pushParams(
    gpa: Allocator,
    ar: Allocator,
    d: *format.Document,
    m: *const TechMap,
    row: usize,
    core: *const Document,
    pdk: *const Document,
    why: *std.ArrayList(u8),
) Error!void {
    assert(row < m.class.len);
    const cell = m.cell[row];
    const pr = m.params(row);
    assert(pr.start <= pr.end);
    const core_params = try rowsOf(ar, core, .params);
    const pdk_params = try rowsOf(ar, pdk, .params);
    for (pr.start..pr.end) |k| {
        if (findParam(pdk_params, m.param_name[k]) == null) {
            try why.print(gpa, "map param `{s}` is not a param of {s}", .{ m.param_name[k], cell });
            return error.Invalid;
        }
    }
    for (pdk_params) |pp| {
        var p = try pp.clone(ar);
        const name = p.fields[0];
        var expr: ?[]const u8 = null;
        for (pr.start..pr.end) |k| if (std.mem.eql(u8, m.param_name[k], name)) {
            expr = m.param_expr[k];
            break;
        };
        if (inList(&CLASS_PARAMS, name)) {
            if (expr) |e| if (!std.mem.eql(u8, std.mem.trim(u8, e, &std.ascii.whitespace), name)) {
                try why.print(
                    gpa,
                    "{s} param `{s}` is a class param: map it as `param {s} {s}` or not at all",
                    .{ cell, name, name, name },
                );
                return error.Invalid;
            };
            p.fields[1] = (try classDefault(ar, core_params, name, m.flavor[row])).fields[1];
        } else if (expr) |e| {
            p.fields[1] = e;
            var kept: std.ArrayList(record.Attr) = .empty;
            try kept.ensureTotalCapacity(ar, p.attrs.len + 1);
            for (p.attrs) |at| {
                if (!std.mem.eql(u8, at.key, "computed")) kept.appendAssumeCapacity(at);
            }
            const computed = try record.dupeTexts(ar, &.{e});
            kept.appendAssumeCapacity(.{ .key = "computed", .values = computed });
            p.attrs = kept.items;
        }
        try push(ar, d, &p);
    }
    for (CLASS_PARAMS) |name| {
        if (findParam(pdk_params, name) == null) try push(
            ar,
            d,
            &try classDefault(ar, core_params, name, m.flavor[row]),
        );
    }
}

fn classDefault(
    ar: Allocator,
    core_params: []const RecordBuf,
    name: []const u8,
    flavor: []const u8,
) Allocator.Error!RecordBuf {
    if (findParam(core_params, name)) |p| return p.*;
    assert(inList(&CLASS_PARAMS, name)); // only a class param has a built-in default
    assert(flavor.len > 0);
    var r = try RecordBuf.init(.param).field(ar, name);
    if (std.mem.eql(u8, name, "flavor")) {
        r = try r.field(ar, flavor);
        r = try r.attr(ar, "kind", &.{"choice"});
        r = try r.attr(ar, "choices", &FLAVORS);
        return r.attr(ar, "doc", &.{"technology flavor (pdk spec §5)"});
    }
    r = try r.field(ar, "1");
    return r.attr(ar, "doc", &.{"fingers"});
}

fn findPin(pins: []const RecordBuf, name: []const u8) ?*const RecordBuf {
    for (pins) |*c| if (std.ascii.eqlIgnoreCase(c.fields[0], name)) return c;
    return null;
}

fn findParam(params: []const RecordBuf, name: []const u8) ?*const RecordBuf {
    for (params) |*p| if (std.mem.eql(u8, p.fields[0], name)) return p;
    return null;
}

fn rowsOf(ar: Allocator, doc: *const Document, t: tables.TableId) Allocator.Error![]RecordBuf {
    const out = try ar.alloc(RecordBuf, doc.tableLen(t));
    for (out, 0..) |*r, i| r.* = try (try doc.record(ar, Loc.at(t, @intCast(i)))).clone(ar);
    assert(out.len == doc.tableLen(t));
    return out;
}

fn push(ar: Allocator, d: *format.Document, rec: *const RecordBuf) Allocator.Error!void {
    assert(rec.kind != .unknown);
    const before = d.recordCount();
    _ = try d.beginRecord(ar, rec.kind);
    for (rec.fields) |f| try d.pushField(ar, f);
    for (rec.attrs) |a| {
        _ = try d.pushAttr(ar, a.key);
        for (a.values) |v| try d.pushValue(ar, v);
    }
    for (rec.verbatim) |v| try d.pushVerbatim(ar, v);
    assert(d.recordCount() == before + 1);
}

test "map rows and params" {
    const gpa = std.testing.allocator;
    var why: std.ArrayList(u8) = .empty;
    defer why.deinit(gpa);
    var m = try TechMap.parse(
        gpa,

        \\schemify 1 techmap
        \\  pdk sky130
        \\  vdd 1.8
        \\
        \\class nmos core
        \\  cell s:n
        \\  param W w/1u
        \\  param L l/1u
        \\class pmos core
        \\  cell s:p
        \\
    ,
        &why,
    );
    defer m.deinit(gpa);
    try std.testing.expectEqualStrings("sky130", m.pdk);
    try std.testing.expectEqualStrings("1.8", m.vdd.?);
    try std.testing.expectEqual(null, m.simulator);
    try std.testing.expectEqual(1, m.find("pmos", "core").?);
    try std.testing.expectEqual(null, m.find("pmos", "lvt"));
    const p0 = m.params(0);
    try std.testing.expectEqual(2, p0.end - p0.start);
    try std.testing.expectEqualStrings("W", m.param_name[p0.start]);
    try std.testing.expectEqualStrings("l/1u", m.param_expr[p0.start + 1]);
    try std.testing.expectEqual(0, m.params(1).end - m.params(1).start);
    try std.testing.expectError(
        error.Invalid,
        TechMap.parse(gpa, "schemify 1 techmap\nclass nmos svt\n  cell s:n\n", &why),
    );
    try std.testing.expect(std.mem.indexOf(u8, why.items, "flavor") != null);
    why.clearRetainingCapacity();
    try std.testing.expectError(error.Invalid, TechMap.parse(gpa, "schemify 1 lock\n", &why));
    try std.testing.expect(std.mem.indexOf(u8, why.items, "not a tech map") != null);
    try std.testing.expectEqualStrings("pmos4", coreSymbol("pmos").?);
    try std.testing.expectEqual(null, coreSymbol("res"));
    var pinned = try TechMap.parse(gpa, "schemify 1 techmap\n  pdk x\n  simulator spectre\n", &why);
    defer pinned.deinit(gpa);
    try std.testing.expectEqualStrings("spectre", pinned.simulator.?);
}
