//! A Schemify cell as cktImg draws it: its drawn pins in card node order and its body box, in the
//! cell's own frame (x right, y down, the cell's origin). Every device of the deck gets its own
//! cell's symbol (`instances`, start.zig), so the engine's guess of the kind never picks the
//! geometry, and two cells sharing a model never share a symbol. One symbol unit is cktImg's 40 px:
//! its lengths are Schemify's.
//!
//! Pure: a cell's interface document in, a symbol out, in the caller's arena.
// tidy: allow-file(missing-reserve, allocation-in-loop) cold, arena-backed, a few pins a cell

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../../../entity/doc/doc.zig");
const format = @import("../../../entity/format/format.zig");
const json = @import("../../../entity/json/json.zig");
const orient = @import("orient.zig");
const P = orient.P;
const Out = std.ArrayList(u8);

/// cktImg's `unit`, the pin-to-pin length of a two-pin symbol: 40, so a Schemify length is
/// cktImg's px and a placement reads back with no scale.
pub const UNIT = 40;
/// Terminals one class may have (a hierarchical cell's ports included).
pub const PINS_MAX = 256;

/// A drawn pin: its name and its place in the symbol's own frame.
pub const Pin = struct { name: []const u8, at: P };

/// A cell as the engine draws it.
pub const Symbol = struct {
    /// The cell reference the instances name (`core:nmos4`, `./ota`).
    cellref: []const u8,
    /// Drawn pins in the card's node order.
    pins: []const Pin,
    /// The body box in the symbol's frame: x0, y0, x1, y1.
    box: [4]i32,
    /// What the device is (`classOf`), or null: the engine draws a block.
    class: ?Class = null,
};

/// What a primitive is, as cktImg's `devices` takes it, so a kit's device is drawn as the device it
/// is whatever backs its model (OSDI, a subcircuit, a binned card) and whatever its model is
/// called.
const Class = struct {
    /// cktImg's class word: `mos bjt jfet diode res cap ind`.
    cls: []const u8,
    /// `n`, `p`, or empty: the engine then reads it off the model.
    polarity: []const u8,
    /// One role a pin, in card order.
    roles: []const []const u8,
};

/// A class: the SPICE letter a `prefix` names it by, the `category` words that name it (the
/// xschem importer's device types), the pins it takes, and its roles in card order, each with
/// the pin names that mean it.
const Family = struct {
    cls: []const u8,
    letter: u8,
    words: []const []const u8,
    pins: [2]usize,
    roles: []const Role,
};
/// A role and the pin names that mean it.
const Role = struct { []const u8, []const []const u8 };

/// Two terminals with no roles to tell apart, and the body terminals a kit adds to them: in card
/// order, or where a pin's own name says so.
const two_roles = [_]Role{
    .{ "a", &.{} },
    .{ "b", &.{} },
    .{ "bulk", &.{ "bulk", "body", "sub", "substrate", "b" } },
    .{ "shield", &.{"shield"} },
};
const jfet_words = [_][]const u8{ "njfet", "pjfet" };
const families = [_]Family{
    .{ .cls = "mos", .letter = 'M', .pins = .{ 3, 5 }, .words = &.{ "nmos", "pmos" }, .roles = &.{
        .{ "drain", &.{ "d", "drain" } },
        .{ "gate", &.{ "g", "gate" } },
        .{ "source", &.{ "s", "source" } },
        .{ "bulk", &.{ "b", "bulk", "body" } },
        .{ "well", &.{ "sub", "substrate", "well", "nwell", "dnw" } },
    } },
    .{ .cls = "bjt", .letter = 'Q', .words = &.{ "npn", "pnp" }, .pins = .{ 3, 4 }, .roles = &.{
        .{ "collector", &.{ "c", "collector" } },
        .{ "base", &.{ "b", "base" } },
        .{ "emitter", &.{ "e", "emitter" } },
        .{ "substrate", &.{ "s", "sub", "substrate" } },
    } },
    .{ .cls = "jfet", .letter = 'J', .pins = .{ 3, 3 }, .words = &jfet_words, .roles = &.{
        .{ "drain", &.{ "d", "drain" } },
        .{ "gate", &.{ "g", "gate" } },
        .{ "source", &.{ "s", "source" } },
    } },
    .{ .cls = "diode", .letter = 'D', .words = &.{"diode"}, .pins = .{ 2, 2 }, .roles = &.{
        .{ "anode", &.{ "a", "anode", "p", "plus" } },
        .{ "cathode", &.{ "k", "c", "cathode", "n", "minus" } },
    } },
    .{
        .cls = "res",
        .letter = 'R',
        .words = &.{"resistor"},
        .pins = .{ 2, 3 },
        .roles = &two_roles,
    },
    .{
        .cls = "cap",
        .letter = 'C',
        .words = &.{"capacitor"},
        .pins = .{ 2, 4 },
        .roles = &two_roles,
    },
    .{
        .cls = "ind",
        .letter = 'L',
        .words = &.{"inductor"},
        .pins = .{ 2, 2 },
        .roles = &two_roles,
    },
};

/// The class of a cell whose header says `prefix` and `category` and whose pins are `pins`
/// (card order): by the prefix's letter, else by a category word; the polarity by the
/// category (`nmos`, `pnp`, ...); each pin's role by its name, else the class's next one.
/// A body terminal (bulk, substrate, well, shield) is never wired: the engine only names it.
/// Null when neither says a class, or the class cannot take that many pins: the engine draws
/// a block, every pin wired.
pub fn classOf(
    a: Allocator,
    prefix: ?[]const u8,
    category: ?[]const u8,
    pins: []const Pin,
) Allocator.Error!?Class {
    assert(pins.len <= PINS_MAX);
    // The type is the last word of a kit's own (`vertical_pnp`, `poly_resistor`).
    var words = std.mem.splitBackwardsScalar(u8, category orelse "", '_');
    const cat = words.first();
    const fam = for (&families) |*f| {
        const p = prefix orelse "";
        const by_letter = p.len == 1 and std.ascii.toUpper(p[0]) == f.letter;
        const by_word = for (f.words) |w| {
            if (std.ascii.eqlIgnoreCase(w, cat)) break true;
        } else false;
        if (by_letter or by_word) break f;
    } else return null;
    if (pins.len < fam.pins[0] or pins.len > fam.pins[1]) return null;
    var polarity: []const u8 = "";
    if (fam.words.len == 2) for (fam.words, [_][]const u8{ "n", "p" }) |w, pol| {
        if (std.ascii.eqlIgnoreCase(w, cat)) polarity = pol;
    };
    const roles = try a.alloc([]const u8, pins.len);
    // A two-pin capacitor's plate named B is no body: only as many roles as pins.
    const fam_roles = fam.roles[0..@min(pins.len, fam.roles.len)];
    var used: [5]bool = @splat(false);
    // By name, a role's names in order: beside a pin `sub`, a resistor's pin `B` is its second end.
    @memset(roles, "");
    for (fam_roles, 0..) |role, k| by_name: for (role[1]) |n| for (roles, pins) |*r, p| {
        if (r.len > 0 or !std.ascii.eqlIgnoreCase(n, p.name)) continue;
        r.* = role[0];
        used[k] = true;
        break :by_name;
    };
    for (roles) |*r| if (r.len == 0) for (fam_roles, 0..) |role, k| {
        if (used[k]) continue;
        r.* = role[0];
        used[k] = true;
        break;
    };
    assert(roles.len <= used.len);
    return .{ .cls = fam.cls, .polarity = polarity, .roles = roles };
}

/// Appends `c` as cktImg's device knowledge of a device with pins `pins`:
/// `{"cls", "polarity", "terminals", "roles"}`.
pub fn writeClass(
    a: Allocator,
    c: *const Class,
    pins: []const Pin,
    out: *Out,
) Allocator.Error!void {
    assert(c.roles.len == pins.len);
    try out.appendSlice(a, "{\"cls\":");
    try json.writeStr(c.cls, a, out);
    try out.appendSlice(a, ",\"polarity\":");
    try json.writeStr(c.polarity, a, out);
    try out.appendSlice(a, ",\"terminals\":[");
    for (pins, 0..) |p, i| {
        if (i > 0) try out.append(a, ',');
        try json.writeStr(p.name, a, out);
    }
    try out.appendSlice(a, "],\"roles\":[");
    for (c.roles, 0..) |r, i| {
        if (i > 0) try out.append(a, ',');
        try json.writeStr(r, a, out);
    }
    try out.appendSlice(a, "]}");
}

/// A symbol, or why the cell cannot be drawn.
pub const Read = union(enum) { ok: Symbol, err: []const u8 };

const empty_box: [4]i32 = .{
    std.math.maxInt(i32), std.math.maxInt(i32), std.math.minInt(i32), std.math.minInt(i32),
};

/// Reads `cell`'s symbol: its pins (file order, reordered by the `spice` format template's
/// `{pin}` fields; a repeated name is an alias and dropped), and the box of its graphics
/// (text left out) and pins.
pub fn fromDoc(a: Allocator, cell: *const doc.Document, cellref: []const u8) !Read {
    assert(cellref.len > 0);
    var pins: std.ArrayList(Pin) = .empty;
    var box = empty_box;
    for (0..cell.tableLen(.pins)) |r| {
        const rec = try cell.record(a, .at(.pins, @intCast(r)));
        if (rec.fields.len < 4) continue;
        const name = rec.fields[0];
        for (pins.items) |p| {
            if (std.mem.eql(u8, p.name, name)) break;
        } else {
            const x = whole(rec.fields[2]) orelse return refuse(a, cellref, "a pin off the grid");
            const y = whole(rec.fields[3]) orelse return refuse(a, cellref, "a pin off the grid");
            if (pins.items.len == PINS_MAX) return refuse(a, cellref, "too many pins");
            try pins.append(a, .{ .name = name, .at = .{ x, y } });
            grow(&box, x, y);
        }
    }
    if (pins.items.len == 0) return refuse(a, cellref, "no pin");
    for (0..cell.tableLen(.graphics)) |r| {
        const rec = try cell.record(a, .at(.graphics, @intCast(r)));
        boxOf(&box, rec.kind, rec.fields);
    }
    if (templateOf(a, cell)) |t| try order(a, pins.items, t);
    pinsOut(&box, pins.items);
    assert(box[0] <= box[2]);
    const prefix = cell.headerValue("prefix");
    const class = try classOf(a, prefix, cell.headerValue("category"), pins.items);
    return .{ .ok = .{ .cellref = cellref, .pins = pins.items, .box = box, .class = class } };
}

/// Appends `s` as cktImg's Symbol, `{"pins": [{"name", "x", "y"}], "box": [x0, y0, x1, y1]}`.
pub fn writeJson(a: Allocator, s: *const Symbol, out: *Out) Allocator.Error!void {
    assert(s.pins.len > 0);
    try out.appendSlice(a, "{\"pins\":[");
    for (s.pins, 0..) |p, i| {
        if (i > 0) try out.append(a, ',');
        try out.appendSlice(a, "{\"name\":");
        try json.writeStr(p.name, a, out);
        try out.print(a, ",\"x\":{d},\"y\":{d}}}", .{ p.at[0], p.at[1] });
    }
    try out.print(a, "],\"box\":[{d},{d},{d},{d}]}}", .{ s.box[0], s.box[1], s.box[2], s.box[3] });
}

fn refuse(a: Allocator, cellref: []const u8, why: []const u8) Allocator.Error!Read {
    const fix = "give it one, or use another cell";
    const text = "cell {s} has no symbol to draw ({s}): {s}";
    return .{ .err = try std.fmt.allocPrint(a, text, .{ cellref, why, fix }) };
}

fn whole(text: []const u8) ?i32 {
    return std.fmt.parseInt(i32, text, 10) catch null;
}

fn grow(box: *[4]i32, x: i32, y: i32) void {
    box[0] = @min(box[0], x);
    box[1] = @min(box[1], y);
    box[2] = @max(box[2], x);
    box[3] = @max(box[3], y);
}

fn num(s: []const u8) ?f64 {
    return std.fmt.parseFloat(f64, s) catch null;
}

fn growF(box: *[4]i32, x: f64, y: f64) void {
    grow(box, @intFromFloat(@floor(x)), @intFromFloat(@floor(y)));
    grow(box, @intFromFloat(@ceil(x)), @intFromFloat(@ceil(y)));
}

/// Widens `box` by one graphics record (stext and text are not body).
fn boxOf(box: *[4]i32, kind: format.RecordKind, f: []const []const u8) void {
    assert(kind != .unknown);
    switch (kind) {
        .line, .rect, .poly => {
            var i: usize = 0;
            while (i + 1 < f.len) : (i += 2) {
                growF(box, num(f[i]) orelse return, num(f[i + 1]) orelse return);
            }
        },
        .circle, .arc => if (f.len >= 3) {
            const cx = num(f[0]) orelse return;
            const cy = num(f[1]) orelse return;
            const r = num(f[2]) orelse return;
            growF(box, cx - r, cy - r);
            growF(box, cx + r, cy + r);
        },
        else => {},
    }
}

/// Pulls in the nearest edge of `box` to each pin strictly inside it (art that reaches past a
/// pin: an arc boxed as its whole circle, a finger mark past the gate): cktImg refuses a symbol
/// with a pin inside its box. Art past a pin is then outside the region wires keep clear of.
fn pinsOut(box: *[4]i32, pins: []const Pin) void {
    assert(pins.len > 0);
    for (pins) |p| {
        const x, const y = p.at;
        const gaps = [4]i32{ x - box[0], y - box[1], box[2] - x, box[3] - y };
        const least = std.mem.min(i32, &gaps);
        if (least <= 0) continue; // on the box or outside it
        const edge = std.mem.findScalar(i32, &gaps, least).?;
        box[edge] = if (edge % 2 == 0) x else y;
    }
    assert(box[0] <= box[2]);
    assert(box[1] <= box[3]);
}

/// The `spice` format template of the cell's impls, if any.
fn templateOf(a: Allocator, cell: *const doc.Document) ?[]const u8 {
    for (0..cell.tableLen(.impls)) |r| {
        const rec = cell.record(a, .at(.impls, @intCast(r))) catch return null;
        for (rec.attrs) |at| {
            if (!std.mem.eql(u8, at.key, "format") or at.values.len < 2) continue;
            if (std.mem.eql(u8, at.values[0], "spice")) return at.values[1];
        }
    }
    return null;
}

/// Sorts `pins` stably by where `{name}` first stands in `template`; a pin it never names
/// keeps its place after those it does.
fn order(a: Allocator, pins: []Pin, template: []const u8) Allocator.Error!void {
    assert(pins.len <= PINS_MAX);
    const key = try a.alloc(usize, pins.len);
    var field: Out = .empty;
    for (pins, key, 0..) |p, *k, i| {
        field.clearRetainingCapacity();
        try field.print(a, "{{{s}}}", .{p.name});
        k.* = std.mem.indexOf(u8, template, field.items) orelse (template.len + i);
    }
    const Ctx = struct {
        k: []usize,
        pub fn lessThan(c: @This(), x: usize, y: usize) bool {
            return c.k[x] < c.k[y];
        }
    };
    const idx = try a.alloc(usize, pins.len);
    for (idx, 0..) |*x, i| x.* = i;
    std.mem.sort(usize, idx, Ctx{ .k = key }, Ctx.lessThan);
    const copy = try a.dupe(Pin, pins);
    for (pins, idx) |*p, i| p.* = copy[i];
}

test "a core MOS: pins in card order, its box, as cktImg's symbol" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var why: Out = .empty;
    var d = try doc.Document.fromText(t.allocator, doc.core_lib.coreFile("nmos4").?, 1, &why);
    defer d.deinit(t.allocator);
    const s = (try fromDoc(a, &d, "core:nmos4")).ok;
    try t.expectEqual(@as(usize, 4), s.pins.len);
    try t.expectEqualStrings("d", s.pins[0].name);
    try t.expectEqualStrings("b", s.pins[3].name);
    try t.expectEqual([4]i32{ -20, -30, 20, 30 }, s.box);
    var out: Out = .empty;
    try writeJson(a, &s, &out);
    try t.expectEqualStrings("{\"pins\":[{\"name\":\"d\",\"x\":20,\"y\":-30}," ++
        "{\"name\":\"g\",\"x\":-20,\"y\":0},{\"name\":\"s\",\"x\":20,\"y\":30}," ++
        "{\"name\":\"b\",\"x\":20,\"y\":0}],\"box\":[-20,-30,20,30]}", out.items);
}

test "a primitive's class: by prefix or category, polarity by category, roles by pin name" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Fake = struct {
        fn pins(comptime names: []const []const u8) [names.len]Pin {
            var out: [names.len]Pin = undefined;
            for (&out, names) |*o, n| o.* = .{ .name = n, .at = .{ 0, 0 } };
            return out;
        }
    };
    // A kit's FET behind a subcircuit (sky130 as imported): its category is its polarity.
    const fet = Fake.pins(&.{ "D", "G", "S", "B" });
    const n = (try classOf(a, "M", "nmos", &fet)).?;
    try t.expectEqualStrings("mos", n.cls);
    try t.expectEqualStrings("n", n.polarity);
    const mos_roles: []const []const u8 = &.{ "drain", "gate", "source", "bulk" };
    try t.expectEqualDeep(mos_roles, n.roles);
    // A Verilog-A FinFET (ASAP7 as generated): a MOSFET by its prefix, polarity left open.
    try t.expectEqualStrings("", (try classOf(a, "M", "semiconductor", &fet)).?.polarity);
    // An X cell whose category says what it is; pins in any order, found by name.
    const q = Fake.pins(&.{ "B", "E", "C" });
    const bjt = (try classOf(a, "X", "pnp", &q)).?;
    try t.expectEqualStrings("p", bjt.polarity);
    try t.expectEqualDeep(@as([]const []const u8, &.{ "base", "emitter", "collector" }), bjt.roles);
    // Names that say nothing take the class's card order.
    const m = Fake.pins(&.{ "t1", "t2", "t3", "t4" });
    const order_roles = (try classOf(a, "M", null, &m)).?.roles;
    try t.expectEqualDeep(n.roles, order_roles);
    // Body terminals: by name where the name says so, else in card order.
    const res = (try classOf(a, "R", "poly_resistor", &Fake.pins(&.{ "M", "B", "P" }))).?;
    try t.expectEqualDeep(@as([]const []const u8, &.{ "a", "bulk", "b" }), res.roles);
    inline for (.{ "SUB", "body", "bulk" }) |body| {
        const ab = (try classOf(a, "R", null, &Fake.pins(&.{ "A", "B", body }))).?;
        try t.expectEqualDeep(@as([]const []const u8, &.{ "a", "b", "bulk" }), ab.roles);
    }
    const npn = (try classOf(a, "Q", "npn", &Fake.pins(&.{ "c", "b", "e", "s" }))).?;
    try t.expectEqualStrings("substrate", npn.roles[3]);
    const iso = (try classOf(a, "M", "nmos", &Fake.pins(&.{ "D", "G", "S", "B", "sub" }))).?;
    try t.expectEqualStrings("well", iso.roles[4]);
    // gf180's MOS capacitor: two plates, one named B. Its bipolars: the type is the last word.
    const cap = (try classOf(a, "C", "moscap", &Fake.pins(&.{ "G", "B" }))).?;
    try t.expectEqualDeep(@as([]const []const u8, &.{ "a", "b" }), cap.roles);
    const vert = (try classOf(a, "Q", "vertical_pnp", &Fake.pins(&.{ "C", "B", "E" }))).?;
    try t.expectEqualStrings("p", vert.polarity);
    // More pins than the class takes, a logic cell: blocks.
    try t.expect(try classOf(a, "R", null, &Fake.pins(&.{ "a", "b", "c", "d" })) == null);
    try t.expect(try classOf(a, "x", "primitive", &Fake.pins(&.{ "A", "Y" })) == null);
    try t.expect(try classOf(a, null, null, &Fake.pins(&.{ "A", "Y" })) == null);
}

test "a pin inside the art's box pulls the nearest edge in (sky130's MIM cap, its _nf FETs)" {
    const t = std.testing;
    var cap = [4]i32{ -22, -30, 22, 45 }; // an arc, boxed as its whole circle
    pinsOut(&cap, &.{ .{ .name = "c0", .at = .{ 0, -30 } }, .{ .name = "c1", .at = .{ 0, 30 } } });
    try t.expectEqual([4]i32{ -22, -30, 22, 30 }, cap);
    var fet = [4]i32{ -23, -30, 20, 30 }; // a mark past the gate
    pinsOut(&fet, &.{ .{ .name = "G", .at = .{ -20, 0 } }, .{ .name = "D", .at = .{ 20, -30 } } });
    try t.expectEqual([4]i32{ -20, -30, 20, 30 }, fet);
}
