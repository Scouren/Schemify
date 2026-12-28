//! The tests, and the goldens: every `annotate.cases` netlist scans, picks, splits into logical
//! lines and escapes; the plans and port matches of `annotate_plan.expected`.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;
const scan = @import("scan.zig");
const kit_lines = @import("kit_lines.zig");

const gpa = testing.allocator;

fn fixture(name: []const u8) ![]u8 {
    assert(name.len < 100);
    assert(name.len > 0);
    var buf: [128]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, "tests/fixtures/cli/{s}", .{name});
    return std.Io.Dir.cwd().readFileAlloc(testing.io, path, gpa, .limited(1 << 22));
}

fn esc(a: std.mem.Allocator, b: []const u8, out: *std.ArrayList(u8)) !void {
    assert(b.len < 1 << 24);
    assert(out.items.len <= out.capacity);
    for (b) |c| switch (c) {
        '\\' => try out.appendSlice(a, "\\\\"),
        '\n' => try out.appendSlice(a, "\\n"),
        '\r' => try out.appendSlice(a, "\\r"),
        '\t' => try out.appendSlice(a, "\\t"),
        0x20...0x5b, 0x5d...0x7e => try out.append(a, c),
        else => try out.print(a, "\\x{x:0>2}", .{c}),
    };
}

fn unesc(a: std.mem.Allocator, line: []const u8) ![]u8 {
    assert(line.len < 1 << 24);
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < line.len) : (i += 1) {
        if (line[i] != '\\') {
            try out.append(a, line[i]);
            continue;
        }
        i += 1;
        try out.append(a, switch (line[i]) {
            'n' => '\n',
            'r' => '\r',
            't' => '\t',
            'x' => x: {
                i += 2;
                break :x try std.fmt.parseInt(u8, line[i - 1 ..][0..2], 16);
            },
            else => line[i],
        });
    }
    assert(out.items.len <= line.len);
    return out.items;
}

test "scan reads subckts and calls and refuses what would leak" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const text = "* header\n.subckt inner a b\nR1 a b 1k\n.ends\n\n.SUBCKT Top x\n+ y\n" ++
        "X0 x y inner\nX1 x y sky130_fd_pr__nfet_01v8 w=1 l=0.15\nM2 x y 0 0 nch w=1\n" ++
        "C1 x 0 1f $ **FLOATING\n.ends Top\n";
    const s = (try scan.scan(a, text)).ok;
    try testing.expectEqual(2, s.subckts.len);
    try testing.expectEqualStrings("Top", s.subckts[1].name);
    try testing.expectEqual(6, s.subckts[1].line);
    try testing.expectEqualStrings(".SUBCKT", text[s.subckts[1].at..][0..7]);
    try testing.expectEqual(2, s.needs.len);
    try testing.expectEqualStrings("nch", s.needs[0]);
    try testing.expectEqualStrings("sky130_fd_pr__nfet_01v8", s.needs[1]);
    for ([_][2][]const u8{
        .{ "R1 a b 1k\n", "line 1: `R1` is outside every .subckt" },
        .{ ".subckt a x\n.ends\n.end\n", "line 3: .end would end" },
        .{ ".subckt a x\nR1 x 0 1\n", "line 1: .subckt without .ends" },
        .{ ".ends\n", "line 1: .ends without .subckt" },
        .{ "\n.subckt\n", "line 2: .subckt without a name" },
    }) |c| try testing.expect(std.mem.startsWith(u8, (try scan.scan(a, c[0])).err, c[1]));
}

test "ports match pins by name up to case; escape keeps the text" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const pins = &[_][]const u8{ "inp", "inn", "out", "vss" };
    try testing.expectEqual(null, try scan.matchPorts(a, pins, &.{ "OUT", "inn", "inp", "VSS" }));
    try testing.expectEqualStrings(
        "missing vss; extra VSUBS",
        (try scan.matchPorts(a, pins, &.{ "inp", "inn", "out", "VSUBS" })).?,
    );
    for ([_][2][]const u8{
        .{ "C1 a b 1f $ **FLOATING", "C1 a b 1f $ **FLOATING" },
        .{ "* ${HOME} $$", "* $${HOME} $$$" },
        .{ "$", "$" },
        .{ "$$$", "$$$$$" },
        .{ "plain", "plain" },
    }) |c| try testing.expectEqualStrings(c[1], try scan.escape(a, c[0]));
}

fn caseLines(a: std.mem.Allocator, text: []const u8, got: *std.ArrayList(u8)) !void {
    assert(got.items.len <= got.capacity);
    assert(text.len < 1 << 22);
    switch (try scan.scan(a, text)) {
        .err => |e| {
            try got.appendSlice(a, "err ");
            try esc(a, e, got);
            try got.append(a, '\n');
        },
        .ok => |s| {
            var subs: std.ArrayList(u8) = .empty;
            for (s.subckts, 0..) |d, i| {
                const sep = if (i > 0) "," else "";
                try subs.print(a, "{s}{s}@{d}:{d}", .{ sep, d.name, d.at, d.line });
            }
            try got.appendSlice(a, "ok ");
            try esc(a, subs.items, got);
            try got.print(a, " needs={s}\n", .{try std.mem.join(a, ",", s.needs)});
            const first = if (s.subckts.len > 0)
                try std.ascii.allocUpperString(a, s.subckts[0].name)
            else
                "x";
            for ([_][]const u8{ first, "nope" }) |want| {
                try got.appendSlice(a, "  pick ");
                try esc(a, want, got);
                switch (try scan.pick(a, s, want)) {
                    .ok => |d| try got.print(a, " = {s}@{d}:{d}\n", .{ d.name, d.at, d.line }),
                    .err => |e| {
                        try got.appendSlice(a, " err ");
                        try esc(a, e, got);
                        try got.append(a, '\n');
                    },
                }
            }
        },
    }
    for (try scan.logical(a, text)) |l| {
        try got.print(a, "  L {d}:{d} ", .{ l.at, l.line });
        try esc(a, l.text, got);
        try got.append(a, '\n');
    }
    const ls = try scan.lines(a, text);
    for (ls) |*l| l.* = try scan.escape(a, l.*);
    try got.appendSlice(a, "  E ");
    try esc(a, try std.mem.join(a, "\n", ls), got);
    try got.append(a, '\n');
}

test "golden: scans, picks, logical lines and escapes equal the golden" {
    const cases = try fixture("annotate.cases");
    defer gpa.free(cases);
    const want = try fixture("annotate.expected");
    defer gpa.free(want);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var got: std.ArrayList(u8) = .empty;
    var it = std.mem.splitScalar(u8, cases[0 .. cases.len - 1], '\n');
    var n: u32 = 0;
    while (it.next()) |line| : (n += 1) try caseLines(a, try unesc(a, line), &got);
    try testing.expectEqual(325, n);
    try testing.expectEqualStrings(want, got.items);
}

test "golden: plans and port matches equal the golden" {
    const want = try fixture("annotate_plan.expected");
    defer gpa.free(want);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const S = []const []const u8;
    const plans = [_]struct { []const u8, []const u8, S, S, []const u8, S, []const u8 }{
        .{
            "dp",                                    "pex",
            &.{
                "a",
                "b",
            },
            &.{
                "A",
                "B",
            },
            "DP",                                    &.{"DP"},
            ".subckt dp a b\nR1 a b 1k\n.ends dp\n",
        },
        .{
            "dp",                                    "pex",
            &.{
                "a",
                "b",
            },
            &.{ "b", "a" },                          "dp",
            &.{
                "dp",
                "dp__pex",
            },
            ".subckt dp b a\nR1 a b 1k\n.ends dp\n",
        },
        .{
            "dp",                        "pex",
            &.{
                "a",
                "b",
            },
            &.{
                "a",
                "b",
            },
            "core",                      &.{"core"},
            ".subckt core a b\n.ends\n",
        },
        .{
            "dp",                      "post",
            &.{
                "inp",
                "inn",
                "out",
            },
            &.{ "OUT", "inn", "INP" }, "dp_layout",
            &.{ "dp_layout", "x" },    "* ${HOME} $$\r\n.subckt dp_layout OUT inn INP\n.ends",
        },
        .{ "c", "i", &.{}, &.{}, "c", &.{"c"}, "" },
        .{
            "c",                    "i", &.{"p"}, &.{"p"}, "C",
            &.{
                "C",
                "c__i",
                "c__i_",
                "c__i__",
            },
            ".subckt C p\n.ends\n",
        },
    };
    var got: std.ArrayList(u8) = .empty;
    for (plans) |c| {
        const p = try scan.plan(a, .{
            .stem = c[0],
            .imp = c[1],
            .pins = c[2],
            .ports = c[3],
            .pname = c[4],
            .defined = c[5],
            .text = c[6],
        });
        try got.print(
            a,
            "plan {s} format={s} wrapper={s}\n",
            .{
                c[0], try debugOpt(a, p.format),
                try debugOpt(
                    a,
                    p.wrapper,
                ),
            },
        );
        for (p.body) |b| {
            try got.appendSlice(a, "  | ");
            try esc(a, b, &got);
            try got.append(a, '\n');
        }
    }
    const matches = [_]struct { S, S }{
        .{ &.{ "inp", "inn", "out", "vss" }, &.{ "OUT", "inn", "inp", "VSS" } },
        .{ &.{ "inp", "inn", "out", "vss" }, &.{ "inp", "inn", "out", "VSUBS" } },
        .{ &.{ "inp", "inn", "out", "vss" }, &.{ "inp", "inn", "out" } },
        .{ &.{ "a", "A" }, &.{ "a", "b" } },
        .{ &.{ "a", "b" }, &.{ "B", "b" } },
        .{ &.{}, &.{ "x", "y" } },
        .{ &.{ "a", "b", "c" }, &.{} },
    };
    for (matches) |m| {
        if (try scan.matchPorts(a, m[0], m[1])) |e| {
            try got.print(a, "match err {s}\n", .{e});
        } else try got.appendSlice(a, "match ok\n");
    }
    try testing.expect(std.mem.startsWith(u8, want, got.items));
}

/// Rust's `{:?}` of an `Option<String>` (the test texts need no escapes).
fn debugOpt(a: std.mem.Allocator, o: ?[]const u8) ![]const u8 {
    assert(o == null or o.?.len > 0);
    assert(o == null or std.mem.indexOfAny(u8, o.?, "\"\\") == null);
    return if (o) |s| std.fmt.allocPrint(a, "Some(\"{s}\")", .{s}) else "None";
}

test "a kit file's names and pulls follow its sections" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const lib = "* kit\n.lib tt\n.include \"corners/tt.spice\"\n.endl tt\n.lib ff\n" ++
        ".include \"ff.spice\"\n.endl ff\n.lib mc\n.lib 'lib.spice' tt\n.model mcx nmos\n" ++
        ".endl\n.subckt outside a\n.ends\n";
    var names: std.ArrayList([]const u8) = .empty;
    var pulls: std.ArrayList(kit_lines.Pull) = .empty;
    try kit_lines.file(a, lib, "TT", &names, &pulls);
    try testing.expectEqual(0, names.items.len);
    try testing.expectEqual(1, pulls.items.len);
    try testing.expectEqualStrings("corners/tt.spice", pulls.items[0].path);
    names.clearRetainingCapacity();
    pulls.clearRetainingCapacity();
    try kit_lines.file(a, lib, "mc", &names, &pulls);
    try testing.expectEqualStrings("lib.spice", pulls.items[0].path);
    try testing.expectEqualStrings("tt", pulls.items[0].section.?);
    try testing.expectEqualStrings("mcx", names.items[0]);
    names.clearRetainingCapacity();
    try kit_lines.file(a, ".model nch.3 nmos\n", null, &names, &pulls);
    try testing.expectEqualStrings("nch", names.items[0]);
    try testing.expectEqualStrings("nch.3", names.items[1]);
}

/// The obvious `scan.logical`: every `+` line re-joins onto the previous line's text at once.
fn logicalPairwise(a: std.mem.Allocator, text: []const u8) ![]scan.Logical {
    assert(text.len < 1 << 24);
    const ws = &std.ascii.whitespace;
    var out: std.ArrayList(scan.Logical) = .empty;
    var at: usize = 0;
    var k: u32 = 0;
    while (at < text.len) : (k += 1) {
        const end = if (std.mem.indexOfScalarPos(u8, text, at, '\n')) |i| i + 1 else text.len;
        const start = at;
        at = end;
        var line = std.mem.trimStart(u8, text[start..end], ws);
        const cut = std.mem.indexOfAny(u8, line, ";$") orelse line.len;
        line = std.mem.trimEnd(u8, line[0..cut], ws);
        if (line.len == 0 or line[0] == '*') continue;
        if (line[0] == '+' and out.items.len > 0) {
            const prev = &out.items[out.items.len - 1];
            prev.text = try std.fmt.allocPrint(a, "{s} {s}", .{ prev.text, line[1..] });
        } else try out.append(a, .{ .at = @intCast(start), .line = k + 1, .text = line });
    }
    return out.items;
}

test "logical lines join like the line-by-line version over random continuation runs" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const pieces = [_][]const u8{
        "R1 a b 1k\n",
        "+ c d\n",
        "+e\n",
        "  + f ; tail\n",
        "+ g $ tail\n",
        "+\n",
        "* note\n",
        "\n",
        "   \n",
        ".subckt x a b\n",
        "M1 d g s b nmos\r\n",
        "+ w=1u",
    };
    var prng: std.Random.DefaultPrng = .init(0x5eed);
    const rng = prng.random();
    var text: std.ArrayList(u8) = .empty;
    for (0..200) |_| {
        text.clearRetainingCapacity();
        for (0..rng.uintLessThan(usize, 12)) |_| {
            try text.appendSlice(a, pieces[rng.uintLessThan(usize, pieces.len)]);
        }
        const want = try logicalPairwise(a, text.items);
        const got = try scan.logical(a, text.items);
        try testing.expectEqual(want.len, got.len);
        for (want, got) |w, g| {
            try testing.expectEqual(w.at, g.at);
            try testing.expectEqual(w.line, g.line);
            try testing.expectEqualStrings(w.text, g.text);
        }
    }
}
