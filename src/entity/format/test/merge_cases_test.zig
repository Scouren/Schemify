//! `merge3` oracles case by case: conflicts (same attribute, delete against modify, verbatim runs,
//! kind rules), id collisions and re-ids, graphics blocks, order merges, unknown records, and diff3
//! over verbatim lines.

const std = @import("std");
const Allocator = std.mem.Allocator;
const format = @import("../format.zig");
const common = @import("common.zig");

const gpa = std.testing.allocator;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;
const expectEqualStrings = std.testing.expectEqualStrings;
const Rng = common.Rng;
const INST = "schemify 1 shbench\n\ninst 0abc ./ota\n  at 0 0 R0\n  name X1\n  W 1\n";

/// One merge case over an arena.
const Case = struct {
    arena: std.heap.ArenaAllocator,

    fn init() Case {
        return .{ .arena = .init(gpa) };
    }

    fn deinit(c: *Case) void {
        c.arena.deinit();
    }

    fn ar(c: *Case) Allocator {
        return c.arena.allocator();
    }

    fn rep(c: *Case, t: []const u8, from: []const u8, to: []const u8) []const u8 {
        return std.mem.replaceOwned(u8, c.ar(), t, from, to) catch @panic("oom");
    }

    fn merge(c: *Case, o: []const u8, a: []const u8, b: []const u8) !common.Merged {
        var po = try common.parsed(c.ar(), o);
        var pa = try common.parsed(c.ar(), a);
        var pb = try common.parsed(c.ar(), b);
        return common.merged(c.ar(), &po, &pa, &pb);
    }
};

fn contains(hay: []const u8, needle: []const u8) bool {
    if (std.mem.indexOf(u8, hay, needle) != null) return true;
    std.debug.print("missing:\n{s}\nin:\n{s}\n", .{ needle, hay });
    return false;
}

test "same attribute changed differently conflicts" {
    var c: Case = .init();
    defer c.deinit();
    const m = try c.merge(INST, c.rep(INST, "W 1", "W 2"), c.rep(INST, "W 1", "W 3"));
    try expectEqual(@as(u32, 1), m.conflicts);
    const ours = "inst 0abc ./ota\n  at 0 0 R0\n  name X1\n  W 2\n";
    const theirs = "inst 0abc ./ota\n  at 0 0 R0\n  name X1\n  W 3\n";
    try expectEqualStrings(
        "schemify 1 shbench\n\n<<<<<<< ours\n" ++ ours ++ "=======\n" ++ theirs ++
            ">>>>>>> theirs\n",
        m.text,
    );
}

test "delete against modify conflicts" {
    var c: Case = .init();
    defer c.deinit();
    const deleted = "schemify 1 shbench\n";
    const moved = c.rep(INST, "at 0 0", "at 10 0");
    const m = try c.merge(INST, deleted, moved);
    try expectEqual(@as(u32, 1), m.conflicts);
    try expect(contains(m.text, "<<<<<<< ours\n=======\ninst 0abc"));
    const n = try c.merge(INST, moved, deleted);
    try expect(contains(n.text, "  W 1\n=======\n>>>>>>> theirs\n"));
}

test "colliding new ids re-id theirs and its references" {
    var c: Case = .init();
    defer c.deinit();
    const o = "schemify 1 shbench\n";
    const a = "schemify 1 shbench\n\nwire 7zzzzz 0 0 10 0\n";
    const b = "schemify 1 shbench\n\ninst 7zzzzz ./x\n  at 0 0 R0\n  name X1\n\n" ++
        "waive 1wv000 7zzzzz W\n  reason ok\n";
    const m = try c.merge(o, a, b);
    try expectEqual(@as(u32, 0), m.conflicts);
    var merged = try common.parsed(c.ar(), m.text);
    var inst: ?u32 = null;
    var waive: ?u32 = null;
    for (0..merged.recordCount()) |r| {
        if (merged.recordKind(@intCast(r)) == .inst) inst = @intCast(r);
        if (merged.recordKind(@intCast(r)) == .waive) waive = @intCast(r);
    }
    const new_id = merged.field(inst.?, 0).?;
    try expect(!std.mem.eql(u8, new_id, "7zzzzz"));
    try expectEqualStrings(new_id, merged.field(waive.?, 1).?);
    try expect(contains(m.text, "wire 7zzzzz"));
    const again = try c.merge(o, a, b);
    try expectEqualStrings(m.text, again.text);
    try expectEqualStrings(a, (try c.merge(o, a, a)).text);
}

test "graphics merge as one block" {
    var c: Case = .init();
    defer c.deinit();
    const o = "schemify 1 shprim\n\npin A in 0 0\n\nimpl sp spice\n\nline 0 0 1 1\n\n" ++
        "rect 0 0 2 2\n";
    const a = c.rep(o, "line 0 0 1 1", "line 0 0 1 5");
    const b = c.rep(o, "rect 0 0 2 2", "rect 0 0 2 9");
    const pin = c.rep(o, "pin A in 0 0", "pin A in 5 5");
    try expectEqual(@as(u32, 0), (try c.merge(o, a, pin)).conflicts);
    try expectEqualStrings(a, (try c.merge(o, a, a)).text);
    const m = try c.merge(o, a, b);
    try expectEqual(@as(u32, 1), m.conflicts);
    try expect(
        contains(
            m.text,
            "<<<<<<< ours\nline 0 0 1 5\n\nrect 0 0 2 2\n=======\nline 0 0 1 1\n\n" ++
                "rect 0 0 2 9\n>>>>>>> theirs\n",
        ),
    );
}

test "concurrent named adds keep file order and commute" {
    var c: Case = .init();
    defer c.deinit();
    const o = "schemify 1 shprim\n\npin A in 0 0\npin Z in 0 9\n\nimpl sp spice\n";
    const a = c.rep(o, "pin Z", "pin M in 0 5\npin Z");
    const b = c.rep(o, "pin Z", "pin K in 0 4\npin Z");
    const ab = try c.merge(o, a, b);
    const ba = try c.merge(o, b, a);
    try expectEqual(@as(u32, 0), ab.conflicts);
    try expectEqualStrings(ab.text, ba.text);
    try expect(contains(ab.text, "pin A in 0 0\npin K in 0 4\npin M in 0 5\npin Z in 0 9\n"));
    const ra = "schemify 1 shprim\n\npin Z in 0 9\npin A in 0 0\n\nimpl sp spice\n";
    const rb = "schemify 1 shprim\n\nimpl sp spice\n\npin A in 0 0\npin Z in 0 9\n";
    try expectEqual(@as(u32, 1), (try c.merge(o, ra, rb)).conflicts);
    try expectEqualStrings(ra, (try c.merge(o, ra, o)).text);
}

test "concurrent param adds on one instance commute" {
    var c: Case = .init();
    defer c.deinit();
    const a = c.rep(INST, "  W 1\n", "  W 1\n  nf 2\n");
    const b = c.rep(INST, "  W 1\n", "  W 1\n  L 5\n");
    const ab = try c.merge(INST, a, b);
    try expectEqual(@as(u32, 0), ab.conflicts);
    try expectEqualStrings(ab.text, (try c.merge(INST, b, a)).text);
    try expect(std.mem.endsWith(u8, ab.text, "  W 1\n  L 5\n  nf 2\n"));
    const d = c.rep(INST, "  W 1\n", "  W 1\n  nf 3\n");
    try expectEqual(@as(u32, 1), (try c.merge(INST, a, d)).conflicts);
}

test "repeatable attributes merge per first value" {
    var c: Case = .init();
    defer c.deinit();
    const o = "schemify 1 shbench\n\ncorner tt\n  lib m.lib tt\n  set vdd 1.8\n";
    const m = try c.merge(
        o,
        c.rep(o, "set vdd 1.8", "set vdd 1.8\n  set temp 27"),
        c.rep(o, "set vdd 1.8", "set vdd 1.9"),
    );
    try expectEqual(@as(u32, 0), m.conflicts);
    try expect(std.mem.endsWith(u8, m.text, "  lib m.lib tt\n  set vdd 1.9\n  set temp 27\n"));
}

test "header, comments and eof merge" {
    var c: Case = .init();
    defer c.deinit();
    const o = "schemify 1 shbench\n  doc d\n\n# note\nwire 0abc 0 0 1 0\n\n# end\n";
    const a = c.rep(o, "doc d", "doc e");
    const b = c.rep(c.rep(o, "  doc d\n", "  doc d\n  category amp\n"), "# note", "# better note");
    const m = try c.merge(o, a, b);
    try expectEqual(@as(u32, 0), m.conflicts);
    try expectEqualStrings(
        "schemify 1 shbench\n  doc e\n  category amp\n\n# better note\nwire 0abc 0 0 1 0\n\n" ++
            "# end\n",
        m.text,
    );
    const n = try c.merge(o, c.rep(o, "# end", "# a"), c.rep(o, "# end", "# b"));
    try expectEqual(@as(u32, 1), n.conflicts);
    try expect(std.mem.endsWith(u8, n.text, "\n<<<<<<< ours\n# a\n=======\n# b\n>>>>>>> theirs\n"));
}

test "adjacent verbatim line changes conflict" {
    var c: Case = .init();
    defer c.deinit();
    const o = "schemify 1 shbench\n\ncode ctl spice\n  | .op\n  | .end\n";
    const a = c.rep(o, ".op", ".tran 1n 1u");
    const b = c.rep(o, ".end", ".endc");
    try expectEqualStrings(a, (try c.merge(o, a, o)).text);
    try expectEqual(@as(u32, 1), (try c.merge(o, a, b)).conflicts);
}

test "verbatim lines merge line by line" {
    var c: Case = .init();
    defer c.deinit();
    const o = "schemify 1 shbench\n\ncode ctl spice\n  | .op\n  | * keep\n  | .end\n";
    const a = c.rep(o, ".op", ".tran 1n 1u");
    const b = c.rep(o, ".end", ".endc");
    const m = try c.merge(o, a, b);
    try expectEqual(@as(u32, 0), m.conflicts);
    try expectEqualStrings(c.rep(a, ".end", ".endc"), m.text);
    try expectEqualStrings(m.text, (try c.merge(o, b, a)).text);
    const ins = c.rep(o, "  | .op\n", "  | .op\n  | .save all\n");
    const del = c.rep(o, "  | .end\n", "");
    const n = try c.merge(o, ins, del);
    try expectEqual(@as(u32, 0), n.conflicts);
    try expectEqualStrings(c.rep(ins, "  | .end\n", ""), n.text);
    try expectEqualStrings(a, (try c.merge(o, a, a)).text);
    try expectEqual(
        @as(u32, 1),
        (try c.merge(o, c.rep(o, "* keep", "* mine"), c.rep(o, "* keep", "* yours"))).conflicts,
    );
    const other = c.rep(o, "  | .op\n", "  | .op\n  | .save v(out)\n");
    try expectEqual(@as(u32, 1), (try c.merge(o, ins, other)).conflicts);
    const head = ins[0 .. ins.len - "  | .end\n".len];
    const both = try std.mem.concat(c.ar(), u8, &.{ head, "  | .print\n", "  | .end\n" });
    const p = try c.merge(o, ins, both);
    try expectEqual(@as(u32, 0), p.conflicts);
    try expectEqualStrings(both, p.text);
}

/// Edits a run of base lines (keep, delete, replace, insert before), writing fresh lines
/// `<tag><n>` that equal no base line and no line of the other side.
fn editLines(ar: Allocator, rng: *Rng, base: []const []const u8, tag: u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    var fresh: u32 = 0;
    for (base) |line| {
        switch (rng.below(6)) {
            0 => {},
            1 => {
                fresh += 1;
                try out.append(ar, try std.fmt.allocPrint(ar, "{c}{d}", .{ tag, fresh }));
            },
            2 => {
                fresh += 1;
                try out.append(ar, try std.fmt.allocPrint(ar, "{c}{d}", .{ tag, fresh }));
                try out.append(ar, line);
            },
            else => try out.append(ar, line),
        }
    }
    if (rng.chance(20)) {
        fresh += 1;
        try out.append(ar, try std.fmt.allocPrint(ar, "{c}{d}", .{ tag, fresh }));
    }
    return out.items;
}

fn proseDoc(ar: Allocator, lines: []const []const u8) ![]const u8 {
    var t: std.ArrayList(u8) = .empty;
    try t.appendSlice(ar, "schemify 1 shbench\n\nprose 0abc\n");
    for (lines) |l| try t.print(ar, "  | {s}\n", .{l});
    return t.items;
}

test "separated verbatim edits merge cleanly and commute" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    for (0..256) |seed| {
        _ = arena.reset(.retain_capacity);
        const ar = arena.allocator();
        var pick: Rng = .init(seed ^ 0xd1ff3);
        const n: usize = @intCast(1 + pick.below(39));
        const k: usize = @intCast(pick.below(40) % n);
        var rng: Rng = .init(seed);
        const base = try ar.alloc([]const u8, n);
        for (base, 0..) |*l, i| l.* = try std.fmt.allocPrint(ar, "o{d}", .{i});
        const ea = try editLines(ar, &rng, base[0..k], 'a');
        const eb = try editLines(ar, &rng, base[k + 1 ..], 'b');
        const join = struct {
            fn f(
                a: Allocator,
                head: []const []const u8,
                mid: []const u8,
                tail: []const []const u8,
            ) ![]const []const u8 {
                return std.mem.concat(a, []const u8, &.{ head, &.{mid}, tail });
            }
        }.f;
        var po = try common.parsed(ar, try proseDoc(ar, base));
        var pa = try common.parsed(ar, try proseDoc(ar, try join(ar, ea, base[k], base[k + 1 ..])));
        var pb = try common.parsed(ar, try proseDoc(ar, try join(ar, base[0..k], base[k], eb)));
        const m = try common.merged(ar, &po, &pa, &pb);
        try expectEqual(@as(u32, 0), m.conflicts);
        try expectEqualStrings(try proseDoc(ar, try join(ar, ea, base[k], eb)), m.text);
        try expectEqualStrings(m.text, (try common.merged(ar, &po, &pb, &pa)).text);
    }
}

test "a clean merge that breaks kind rules conflicts on the interface" {
    var c: Case = .init();
    defer c.deinit();
    const o = "schemify 1 shcomp\n\npin A in 0 0\n\nimpl sch schematic\n";
    const a = c.rep(o, "impl sch", "impl main");
    const b = c.rep(o, "impl sch", "impl top");
    const m = try c.merge(o, a, b);
    try expectEqual(@as(u32, 1), m.conflicts);
    try expectEqualStrings(
        "schemify 1 shcomp\n\n<<<<<<< ours\npin A in 0 0\n\nimpl main schematic\n=======\n" ++
            "pin A in 0 0\n\nimpl top schematic\n>>>>>>> theirs\n",
        m.text,
    );
    try expectEqual(@as(u32, 1), (try c.merge(o, b, a)).conflicts);
    const p = "schemify 1 shprim\n\npin A in 0 0\npin B out 1 0\n\nimpl s spice\n";
    const pa = c.rep(p, "pin A in 0 0\n", "");
    const pb = c.rep(p, "pin B out 1 0\n", "");
    const n = try c.merge(p, pa, pb);
    try expectEqual(@as(u32, 1), n.conflicts);
    try expect(contains(n.text, "<<<<<<< ours\npin B out 1 0\n"));
    const pc = c.rep(p, "pin B out 1 0\n", "pin B out 1 0\npin C out 2 0\n");
    const q = try c.merge(p, pa, pc);
    try expectEqual(@as(u32, 0), q.conflicts);
    _ = try common.parsed(c.ar(), q.text);
}

test "unknown records merge in newer versions" {
    var c: Case = .init();
    defer c.deinit();
    const o = "schemify 2 shbench\n\ninst 0abc ./x\n  at 0 0 R0\n  name X1\n\nhologram h1 1\n";
    const a = c.rep(o, "hologram h1 1", "hologram h1 2");
    const b = c.rep(
        c.rep(o, "name X1", "name X2"),
        "hologram h1 1\n",
        "hologram h1 1\n\nhologram h2 0\n",
    );
    const m = try c.merge(o, a, b);
    try expectEqual(@as(u32, 0), m.conflicts);
    try expect(std.mem.endsWith(u8, m.text, "  name X2\n\nhologram h1 2\nhologram h2 0\n"));
}

test "duplicate ids merge by occurrence" {
    var c: Case = .init();
    defer c.deinit();
    const o = "schemify 1 shbench\n\nwire 0abc 0 0 1 0\n\nlabel 0abc 0 0 R0 n\n";
    const a = c.rep(o, "R0 n", "R0 m");
    const m = try c.merge(o, a, o);
    try expectEqual(@as(u32, 0), m.conflicts);
    try expectEqualStrings(a, m.text);
}

test "an added id duplicated in theirs is re-ided once" {
    var c: Case = .init();
    defer c.deinit();
    const o = "schemify 1 shbench\n";
    const a = "schemify 1 shbench\n\nwire 0abc 0 0 1 0\n";
    const b = "schemify 1 shbench\n\nwire 0abc 0 0 2 0\n\nlabel 0abc 0 0 R0 n\n";
    const m = try c.merge(o, a, b);
    try expectEqual(@as(u32, 0), m.conflicts);
    var merged = try common.parsed(c.ar(), m.text);
    try expectEqual(@as(u32, 4), merged.recordCount());
    try expectEqual(@as(usize, 1), merged.getWarnings().len);
    try expect(contains(m.text, "wire 0abc 0 0 1 0\n"));
    try expect(std.mem.indexOf(u8, m.text, "label 0abc") == null);
}

test "diff names changed attribute keys" {
    var c: Case = .init();
    defer c.deinit();
    var pa = try common.parsed(
        c.ar(),
        "schemify 1 shbench\n\ninst 0abc ./ota\n  at 0 0 R0\n  name X1\n  W 1\n  L 2\n",
    );
    var pb = try common.parsed(
        c.ar(),
        "schemify 1 shbench\n\ninst 0abc ./ota\n  at 0 0 R0\n  name X1\n  W 3\n  nf 2\n",
    );
    var d = try format.diff(c.ar(), &pa, &pb);
    try expectEqual(@as(usize, 1), d.changes.items.len);
    const ch = d.changes.items[0];
    try expectEqual(format.ChangeKind.changed, ch.kind);
    try expectEqual(format.Parts.ATTRS, ch.parts);
    const keys = d.changeKeys(ch);
    try expectEqual(@as(usize, 3), keys.len);
    for ([_][]const u8{ "L", "W", "nf" }, keys) |w, k| try expectEqualStrings(w, k);
}
