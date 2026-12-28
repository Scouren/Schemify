//! `merge3` oracles: `merge(O, A, O) == A`, `merge(O, O, B) == B`, non-conflicting edits commute,
//! model-based tests over random edit scripts against a naive model, totality on junk, and `diff`
//! reporting exactly the edited records. The proptest seeds become loops over seeds.

const std = @import("std");
const Allocator = std.mem.Allocator;
const format = @import("../format.zig");
const text = @import("../../text/text.zig");
const common = @import("common.zig");
const docgen = @import("docgen.zig");

const gpa = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const Rng = common.Rng;
const SEEDS = 1024;

const Param = struct { key: []const u8, value: []const u8 };

const Obj = union(enum) {
    inst: struct {
        cell: []const u8,
        x: i32,
        y: i32,
        orient: format.Orient,
        name: []const u8,
        params: []const Param,
    },
    wire: [4]i32,
    label: struct { x: i32, y: i32, net: []const u8 },

    fn eql(a: Obj, b: Obj) bool {
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        const s = std.mem.eql;
        switch (a) {
            .wire => |c| return std.mem.eql(i32, &c, &b.wire),
            .label => |l| return l.x == b.label.x and l.y == b.label.y and s(
                u8,
                l.net,
                b.label.net,
            ),
            .inst => |i| {
                const j = b.inst;
                if (!s(
                    u8,
                    i.cell,
                    j.cell,
                ) or i.x != j.x or i.y != j.y or i.orient != j.orient) return false;
                if (!s(u8, i.name, j.name) or i.params.len != j.params.len) return false;
                for (i.params, j.params) |p, q| {
                    if (!s(u8, p.key, q.key) or !s(u8, p.value, q.value)) return false;
                }
                return true;
            },
        }
    }
};

const Item = struct { id: []const u8, obj: Obj };

/// A bench as the oracle sees it: a header doc line and objects sorted by id.
const Model = struct {
    doc: []const u8,
    objs: std.ArrayList(Item) = .empty,

    fn find(m: *const Model, id: []const u8) ?usize {
        for (m.objs.items, 0..) |it, i| if (std.mem.eql(u8, it.id, id)) return i;
        return null;
    }

    fn insert(m: *Model, ar: Allocator, id: []const u8, obj: Obj) !void {
        if (m.find(id)) |i| {
            m.objs.items[i].obj = obj;
            return;
        }
        var at: usize = 0;
        while (at < m.objs.items.len and std.mem.lessThan(u8, m.objs.items[at].id, id)) at += 1;
        try m.objs.insert(ar, at, .{ .id = id, .obj = obj });
    }

    fn clone(m: *const Model, ar: Allocator) !Model {
        return .{ .doc = m.doc, .objs = try m.objs.clone(ar) };
    }
};

const Edit = union(enum) {
    move: struct { id: []const u8, x: i32, y: i32 },
    param: struct { id: []const u8, key: []const u8, value: []const u8 },
    insert: Item,
    delete: []const u8,
    rename: struct { id: []const u8, net: []const u8 },
    move_wire: struct { id: []const u8, c: [4]i32 },
    doc: []const u8,
};

fn apply(ar: Allocator, m: *Model, e: Edit) !void {
    switch (e) {
        .move => |v| if (m.find(v.id)) |i| if (m.objs.items[i].obj == .inst) {
            m.objs.items[i].obj.inst.x = v.x;
            m.objs.items[i].obj.inst.y = v.y;
        },
        .param => |v| if (m.find(v.id)) |i| if (m.objs.items[i].obj == .inst) {
            const inst = &m.objs.items[i].obj.inst;
            var params: std.ArrayList(Param) = .empty;
            try params.appendSlice(ar, inst.params);
            for (params.items) |*p| {
                if (std.mem.eql(u8, p.key, v.key)) {
                    p.value = v.value;
                    break;
                }
            } else try params.append(ar, .{ .key = v.key, .value = v.value });
            inst.params = params.items;
        },
        .insert => |v| try m.insert(ar, v.id, v.obj),
        .delete => |id| if (m.find(id)) |i| {
            _ = m.objs.orderedRemove(i);
        },
        .rename => |v| if (m.find(v.id)) |i| if (m.objs.items[i].obj == .label) {
            m.objs.items[i].obj.label.net = v.net;
        },
        .move_wire => |v| if (m.find(v.id)) |i| if (m.objs.items[i].obj == .wire) {
            m.objs.items[i].obj.wire = v.c;
        },
        .doc => |t| m.doc = t,
    }
}

/// Builds the document an editor would save for `m`.
fn render(ar: Allocator, m: *const Model) ![]const u8 {
    var d = try format.Document.init(ar, .shbench);
    _ = try d.pushAttr(ar, "doc");
    try d.pushValue(ar, m.doc);
    for (m.objs.items) |it| switch (it.obj) {
        .inst => |i| {
            _ = try d.beginRecord(ar, .inst);
            try d.pushField(ar, it.id);
            try d.pushField(ar, i.cell);
            _ = try d.pushAttr(ar, "at");
            try d.pushValueCoord(ar, i.x);
            try d.pushValueCoord(ar, i.y);
            try d.pushValue(ar, i.orient.asStr());
            _ = try d.pushAttr(ar, "name");
            try d.pushValue(ar, i.name);
            for (i.params) |p| {
                _ = try d.pushAttr(ar, p.key);
                try d.pushValue(ar, p.value);
            }
        },
        .wire => |c| {
            _ = try d.beginRecord(ar, .wire);
            try d.pushField(ar, it.id);
            for (c) |v| try d.pushFieldCoord(ar, v);
        },
        .label => |l| {
            _ = try d.beginRecord(ar, .label);
            try d.pushField(ar, it.id);
            try d.pushFieldCoord(ar, l.x);
            try d.pushFieldCoord(ar, l.y);
            try d.pushField(ar, "R0");
            try d.pushField(ar, l.net);
        },
    };
    return common.written(ar, &d);
}

fn grid(rng: *Rng) i32 {
    return (@as(i32, @intCast(rng.below(100))) - 50) * 10_000;
}

fn newObj(ar: Allocator, rng: *Rng) !Obj {
    switch (rng.below(3)) {
        0 => {
            var params: std.ArrayList(Param) = .empty;
            try params.append(
                ar,
                .{ .key = "W", .value = try std.fmt.allocPrint(ar, "{d}u", .{rng.below(9) + 1}) },
            );
            if (rng.chance(50)) try params.append(ar, .{ .key = "L", .value = "0.5" });
            const cell = rng.word(&.{ "sky130:nfet_01v8", "./ota5t" });
            const x = grid(rng);
            const y = grid(rng);
            const name = try std.fmt.allocPrint(ar, "X{d}", .{rng.below(1000)});
            return .{ .inst = .{
                .cell = cell,
                .x = x,
                .y = y,
                .orient = .R0,
                .name = name,
                .params = params.items,
            } };
        },
        1 => {
            const x = grid(rng);
            const y = grid(rng);
            return .{ .wire = .{ x, y, x + 10_000 * (@as(i32, @intCast(rng.below(9))) + 1), y } };
        },
        else => {
            const x = grid(rng);
            const y = grid(rng);
            return .{ .label = .{ .x = x, .y = y, .net = try std.fmt.allocPrint(
                ar,
                "n{d}",
                .{rng.below(50)},
            ) } };
        },
    }
}

/// An edit of one object that touches only `unit`: 0 = geometry/name, 1 = params.
fn editOf(ar: Allocator, rng: *Rng, id: []const u8, o: Obj, unit: u64) !Edit {
    switch (o) {
        .inst => |i| {
            if (unit == 0) return .{ .move = .{ .id = id, .x = grid(rng), .y = grid(rng) } };
            const key = if (rng.chance(50)) i.params[0].key else rng.word(&.{ "nf", "m", "model" });
            return .{ .param = .{ .id = id, .key = key, .value = try std.fmt.allocPrint(
                ar,
                "{d}",
                .{rng.below(100)},
            ) } };
        },
        .wire => |c| return .{ .move_wire = .{
            .id = id,
            .c = .{ c[0], c[1] + 10_000, c[2], c[3] + 10_000 },
        } },
        .label => return .{ .rename = .{ .id = id, .net = try std.fmt.allocPrint(
            ar,
            "net{d}",
            .{rng.below(50)},
        ) } },
    }
}

const Scenario = struct { o: Model, a: []const Edit, b: []const Edit };

/// A base model and two edit scripts that never touch the same conflict unit.
fn scenario(ar: Allocator, seed: u64) !Scenario {
    var rng: Rng = .init(seed);
    var used: common.Set = .empty;
    var o: Model = .{ .doc = "bench" };
    for (0..rng.below(25)) |_| {
        const id = try common.newId(ar, &rng, &used);
        try o.insert(ar, id, try newObj(ar, &rng));
    }
    var a: std.ArrayList(Edit) = .empty;
    var b: std.ArrayList(Edit) = .empty;
    for (o.objs.items) |it| {
        switch (rng.below(7)) {
            0, 1 => {},
            2, 3 => {
                const unit = rng.below(2);
                const e = try editOf(ar, &rng, it.id, it.obj, unit);
                try (if (rng.chance(50)) &a else &b).append(ar, e);
            },
            4 => try (if (rng.chance(50)) &a else &b).append(ar, .{ .delete = it.id }),
            else => |n| if (n == 5 and it.obj == .inst) {
                try a.append(ar, try editOf(ar, &rng, it.id, it.obj, 0));
                try b.append(ar, try editOf(ar, &rng, it.id, it.obj, 1));
            } else {
                const e: Edit = if (rng.chance(50)) .{ .delete = it.id } else try editOf(
                    ar,
                    &rng,
                    it.id,
                    it.obj,
                    0,
                );
                try a.append(ar, e);
                try b.append(ar, e);
            },
        }
    }
    for ([_]*std.ArrayList(Edit){ &a, &b }) |side| {
        for (0..rng.below(4)) |_| {
            const id = try common.newId(ar, &rng, &used);
            try side.append(ar, .{ .insert = .{ .id = id, .obj = try newObj(ar, &rng) } });
        }
    }
    switch (rng.below(4)) {
        0 => try a.append(ar, .{ .doc = "ours" }),
        1 => try b.append(ar, .{ .doc = "theirs" }),
        else => {},
    }
    return .{ .o = o, .a = a.items, .b = b.items };
}

fn applied(ar: Allocator, m: *const Model, edits: []const Edit) !Model {
    var out = try m.clone(ar);
    for (edits) |e| try apply(ar, &out, e);
    return out;
}

test "clean merge matches the naive model" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    for (0..SEEDS) |seed| {
        _ = arena.reset(.retain_capacity);
        const ar = arena.allocator();
        const s = try scenario(ar, seed);
        const ma = try applied(ar, &s.o, s.a);
        const mb = try applied(ar, &s.o, s.b);
        const expected = try render(ar, &try applied(ar, &ma, s.b));
        var po = try common.parsed(ar, try render(ar, &s.o));
        var pa = try common.parsed(ar, try render(ar, &ma));
        var pb = try common.parsed(ar, try render(ar, &mb));
        const ab = try common.merged(ar, &po, &pa, &pb);
        errdefer std.debug.print("seed {d}:\n{s}\n", .{ seed, ab.text });
        try expectEqual(@as(u32, 0), ab.conflicts);
        try expectEqualStrings(expected, ab.text);
        const ba = try common.merged(ar, &po, &pb, &pa);
        try expectEqualStrings(ab.text, ba.text);
    }
}

test "merge with an unchanged side is the other side" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    for (0..SEEDS) |seed| {
        _ = arena.reset(.retain_capacity);
        const ar = arena.allocator();
        var rng: Rng = .init(seed);
        const kind: format.FileKind = if (seed % 2 == 0) .shcomp else .shbench;
        var go = try docgen.genDoc(ar, &rng, kind);
        var ga = try docgen.genDoc(ar, &rng, kind);
        const to = try common.written(ar, &go);
        const ta = try common.written(ar, &ga);
        var o = try common.parsed(ar, to);
        var a = try common.parsed(ar, ta);
        const triples = [_][3]*const format.Document{
            .{ &o, &a, &o },
            .{ &o, &o, &a },
            .{ &o, &a, &a },
            .{ &a, &a, &a },
        };
        for (triples) |t| {
            const m = try common.merged(ar, t[0], t[1], t[2]);
            try expectEqual(@as(u32, 0), m.conflicts);
            try expectEqualStrings(ta, m.text);
        }
    }
}

fn isCharBoundary(t: []const u8, i: usize) bool {
    return i == t.len or (i < t.len and (t[i] < 0x80 or t[i] >= 0xc0));
}

/// Body of `merge is total`; returns whether all three sides parsed.
fn mergeIsTotalBody(ar: Allocator, seed: u64, junk: []const u8) !bool {
    var rng: Rng = .init(seed);
    const kind: format.FileKind = if (seed % 2 == 0) .shcomp else .shbench;
    var texts: [3][]const u8 = undefined;
    for (&texts) |*t| {
        var d = try docgen.genDoc(ar, &rng, kind);
        t.* = try common.written(ar, &d);
    }
    // Sometimes splice junk into one side; duplicate a wire (same id, W001) in another.
    if (seed % 3 == 0) {
        var at: usize = @intCast(rng.below(texts[1].len));
        while (at > 0 and !isCharBoundary(texts[1], at)) at -= 1;
        var lossy: std.ArrayList(u8) = .empty;
        try text.utf8.appendLossy(ar, junk, &lossy);
        texts[1] = try std.mem.concat(ar, u8, &.{ texts[1][0..at], lossy.items, texts[1][at..] });
    }
    var it = text.lines.lines(texts[2]);
    while (it.next()) |line| {
        if (!std.mem.startsWith(u8, line, "wire ")) continue;
        const pos = std.mem.indexOf(u8, texts[2], line).?;
        const end = pos + line.len;
        texts[2] = try std.mem.concat(ar, u8, &.{ texts[2][0..end], "\n", line, texts[2][end..] });
        break;
    }
    var docs: [3]format.Document = undefined;
    for (texts, &docs) |t, *d| d.* = (try common.tryParse(ar, t)) orelse return false;
    const o = &docs[0];
    const a = &docs[1];
    const b = &docs[2];
    const m = try common.merged(ar, o, a, b);
    try expectEqual(m.conflicts > 0, std.mem.indexOf(u8, m.text, "\n=======\n") != null);
    try expectEqualStrings(try common.written(ar, a), (try common.merged(ar, o, a, o)).text);
    try expectEqualStrings(try common.written(ar, b), (try common.merged(ar, o, o, b)).text);
    var d = try format.diff(ar, a, a);
    try expectEqual(@as(usize, 0), d.changes.items.len);
    d.deinit(ar);
    return true;
}

test "merge is total and not vacuous" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var parsed_all: usize = 0;
    for (0..SEEDS) |seed| {
        _ = arena.reset(.retain_capacity);
        const ar = arena.allocator();
        var junk_rng: Rng = .init(seed ^ 0x77);
        const junk = try ar.alloc(u8, @intCast(junk_rng.below(24)));
        for (junk) |*j| j.* = @truncate(junk_rng.next());
        parsed_all += @intFromBool(try mergeIsTotalBody(ar, seed, junk));
    }
    try expect(parsed_all >= SEEDS / 4);
}

fn sortedIds(ar: Allocator, ids: *std.ArrayList([]const u8)) []const []const u8 {
    _ = ar;
    std.mem.sort([]const u8, ids.items, {}, struct {
        fn less(_: void, x: []const u8, y: []const u8) bool {
            return std.mem.lessThan(u8, x, y);
        }
    }.less);
    return ids.items;
}

fn expectSameIds(want: []const []const u8, got: []const []const u8) !void {
    try expectEqual(want.len, got.len);
    for (want, got) |w, g| try expectEqualStrings(w, g);
}

test "diff reports exactly the edited records" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    for (0..SEEDS) |seed| {
        _ = arena.reset(.retain_capacity);
        const ar = arena.allocator();
        const s = try scenario(ar, seed);
        const ma = try applied(ar, &s.o, s.a);
        var po = try common.parsed(ar, try render(ar, &s.o));
        var pa = try common.parsed(ar, try render(ar, &ma));
        var d = try format.diff(ar, &po, &pa);
        var want: [3]std.ArrayList([]const u8) = .{ .empty, .empty, .empty };
        const changed = &want[@backingInt(format.ChangeKind.changed)];
        for (ma.objs.items) |it| {
            if (s.o.find(it.id)) |i| {
                if (!s.o.objs.items[i].obj.eql(it.obj)) try changed.append(ar, it.id);
            } else try want[@backingInt(format.ChangeKind.added)].append(ar, it.id);
        }
        for (s.o.objs.items) |it| {
            if (ma.find(it.id) == null) try want[@backingInt(format.ChangeKind.removed)].append(
                ar,
                it.id,
            );
        }
        var got: [3]std.ArrayList([]const u8) = .{ .empty, .empty, .empty };
        for (d.changes.items) |c| {
            if (c.a == 0 or c.b == 0) continue;
            const id = if (c.b != format.NONE) pa.field(c.b, 0).? else po.field(c.a, 0).?;
            try got[@backingInt(c.kind)].append(ar, id);
        }
        for (&want, &got) |*w, *g| try expectSameIds(sortedIds(ar, w), sortedIds(ar, g));
        var self = try format.diff(ar, &pa, &pa);
        try expectEqual(@as(usize, 0), self.changes.items.len);
        self.deinit(ar);
        d.deinit(ar);
    }
}
