//! The semantic oracle: every fixture document as top, for every dialect SPRack writes and
//! `schemify netlist` too, our builder script (its analyses appended, then `c.write`) runs through
//! the real `sprack` package, and tools/spicecmp compares the netlist SPRack wrote with the deck
//! for that dialect. Spectre has no SPICE oracle: its deck must run. Every case's outcome is pinned
//! in tests/fixtures/netlist/oracle.expected (`SCHEMIFY_BLESS=1` rewrites it), so a mismatch is
//! recorded and a change shows in review. Opt-in: needs `SCHEMIFY_SPRACK` (the dev shell exports
//! the flake's pin) and `SCHEMIFY_SPICECMP` (the binary built from tools/spicecmp); skips
//! otherwise.
// tidy: allow-file(missing-assertion) tests: expect* are the checks
// tidy: allow-file(function-too-long) the case loop reads top to bottom
// tidy: allow-file(allocation-in-loop, missing-reserve) test fixtures, built once per case

const std = @import("std");
const testing = std.testing;
const common = @import("common.zig");
const netlist = @import("../netlist.zig");
const core = @import("core.zig");
const gpa = common.gpa;
const List = std.ArrayList(u8);
const Dir = std.Io.Dir;

/// All 8 of the dialects.
const targets = [_]netlist.Dialect{
    .ngspice, .xyce, .cdl, .hspice, .ltspice, .spectre, .espice, .verilog,
};

/// Runs `argv` in `dir`; its exit code and stdout and stderr (caller frees both).
fn run(
    dir: Dir,
    argv: []const []const u8,
    env: ?*const std.process.Environ.Map,
) !struct { u8, []u8, []u8 } {
    const r = try std.process.run(
        gpa,
        testing.io,
        .{ .argv = argv, .cwd = .{ .dir = dir }, .environ_map = env },
    );
    const code: u8 = switch (r.term) {
        .exited => |c| c,
        else => 255,
    };
    return .{ code, r.stdout, r.stderr };
}

/// `text` without its first line (a title: free text both sides spell their own way).
fn body(text: []const u8) []const u8 {
    const nl = std.mem.indexOfScalar(u8, text, '\n') orelse return "";
    return text[nl + 1 ..];
}

/// The lines of `report` worth pinning: SPRack's error bullets, spicecmp's diff lines.
fn summary(out: *List, report: []const u8, keep: usize) !void {
    var it = std.mem.splitScalar(u8, report, '\n');
    var n: usize = 0;
    while (it.next()) |l| {
        const t = std.mem.trim(u8, l, " ");
        if (t.len == 0 or std.mem.startsWith(
            u8,
            t,
            "Traceback",
        ) or std.mem.startsWith(u8, t, "File ")) continue;
        const bullet = std.mem.startsWith(u8, t, "- ") or std.mem.startsWith(u8, t, "~ ") or
            std.mem.startsWith(u8, t, "+ ") or std.mem.indexOf(u8, t, "DIFFERENT") != null or
            std.mem.endsWith(u8, t, ":") or std.mem.indexOf(u8, t, "Error") != null;
        if (!bullet) continue;
        if (n == keep) {
            try out.appendSlice(gpa, "    …\n");
            return;
        }
        try out.print(gpa, "    {s}\n", .{t});
        n += 1;
    }
}

/// One case: its status lines into `out`.
fn case(
    out: *List,
    pr: *const common.Proj,
    k: usize,
    name: []const u8,
    target: netlist.Dialect,
    tools: struct { sprack: []const u8, spicecmp: []const u8 },
) !void {
    const source: netlist.Dialect = if (target == .spectre) .ngspice else target;
    // Spectre reads the ngspice rows; every other target its own (espice and Verilog too).
    var e = try common.elaborate(pr, k, source);
    defer e.deinit(gpa);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var s: netlist.Script = .{};
    defer s.deinit(gpa);
    var map: netlist.NameMap = .{};
    defer map.deinit(gpa);
    try netlist.emitScript(gpa, &arena, &e, .{ .source = source }, &s, &map);
    var deck: List = .empty;
    defer deck.deinit(gpa);
    try s.finish(gpa, "n.out", target.asStr(), &deck);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "deck.py", .data = deck.items });
    var env = try testing.environ.createMap(gpa);
    defer env.deinit();
    try env.put("PYTHONPATH", tools.sprack);
    const py = try run(tmp.dir, &.{ "python3", "deck.py" }, &env);
    defer gpa.free(py[1]);
    defer gpa.free(py[2]);
    try out.print(gpa, "{s} {s}: ", .{ name, target.asStr() });
    if (s.gaps.items.len > 0) {
        try out.print(gpa, "{d} gap(s); ", .{std.mem.count(u8, s.gaps.items, "\n")});
    }
    if (py[0] != 0) {
        try out.appendSlice(gpa, "the deck fails\n");
        return summary(out, py[2], 8);
    }
    if (target == .spectre) return out.appendSlice(gpa, "runs\n");
    const written = try tmp.dir.readFileAlloc(testing.io, "n.out", gpa, .limited(64 << 20));
    defer gpa.free(written);
    var me = try common.elaborate(pr, k, target);
    defer me.deinit(gpa);
    var main_deck = try common.emit(&me, target);
    defer main_deck.deinit();
    try tmp.dir.writeFile(
        testing.io,
        .{ .sub_path = "main.cir", .data = body(main_deck.text.items) },
    );
    if (target == .verilog) return verilogCase(out, main_deck.text.items, written, s.gaps.items);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "sprack.cir", .data = body(written) });
    const cmp = try run(tmp.dir, &.{ tools.spicecmp, "main.cir", "sprack.cir" }, null);
    defer gpa.free(cmp[1]);
    defer gpa.free(cmp[2]);
    if (cmp[0] == 0) {
        try out.appendSlice(gpa, "equal\n");
        return gapLines(out, s.gaps.items);
    }
    try out.print(gpa, "differs (spicecmp exit {d})\n", .{cmp[0]});
    try summary(out, cmp[1], 12);
    try summary(out, cmp[2], 4);
    try gapLines(out, s.gaps.items);
}

/// spicecmp reads no Verilog: the two texts compare with `//` comments dropped, whitespace
/// runs collapsed (an escaped name keeps its one trailing space), and each module's
/// statements (`;`-ended) sorted, since their order means nothing; modules keep their order.
fn normalized(text: []const u8) ![]u8 {
    var flat: List = .empty;
    defer flat.deinit(gpa);
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        const l = if (std.mem.indexOf(u8, raw, "//")) |i| raw[0..i] else raw;
        var words = std.mem.tokenizeAny(u8, l, " \t\r");
        while (words.next()) |w| {
            try flat.appendSlice(gpa, w);
            try flat.append(gpa, ' ');
        }
    }
    var out: List = .empty;
    var mods = std.mem.splitSequence(u8, flat.items, "endmodule ");
    while (mods.next()) |m| {
        if (m.len == 0) continue;
        var stmts: std.ArrayList([]const u8) = .empty;
        defer stmts.deinit(gpa);
        var st = std.mem.splitScalar(u8, m, ';');
        const head = st.next().?; // `module name (ports)`
        while (st.next()) |s| if (std.mem.trim(u8, s, " ").len > 0) try stmts.append(
            gpa,
            std.mem.trim(u8, s, " "),
        );
        std.mem.sort([]const u8, stmts.items, {}, netlist.dialect.lessStr);
        try out.appendSlice(gpa, std.mem.trim(u8, head, " "));
        for (stmts.items) |s| try out.print(gpa, "; {s}", .{s});
        try out.appendSlice(gpa, "; endmodule\n");
    }
    return out.toOwnedSlice(gpa);
}

fn verilogCase(out: *List, main_text: []const u8, written: []const u8, gaps: []const u8) !void {
    const x = try normalized(main_text);
    defer gpa.free(x);
    const y = try normalized(written);
    defer gpa.free(y);
    if (std.mem.eql(u8, x, y)) {
        try out.appendSlice(gpa, "equal (normalized text)\n");
        return gapLines(out, gaps);
    }
    try out.appendSlice(gpa, "differs (normalized text)\n");
    try out.print(gpa, "    main:   {s}\n    sprack: {s}\n", .{ x, y });
    try gapLines(out, gaps);
}

fn gapLines(out: *List, gaps: []const u8) !void {
    var it = std.mem.splitScalar(u8, gaps, '\n');
    while (it.next()) |l| if (l.len > 0) try out.print(gpa, "    gap: {s}\n", .{l});
}

test "SPRack's netlist from our script equals the golden deck (spicecmp)" {
    const sprack = testing.environ.getPosix("SCHEMIFY_SPRACK") orelse return error.SkipZigTest;
    const spicecmp = testing.environ.getPosix("SCHEMIFY_SPICECMP") orelse return error.SkipZigTest;
    var files = try common.fixtures();
    defer common.freeFixtures(&files);
    var pr = try common.Proj.init(&files);
    defer pr.deinit();
    var out: List = .empty;
    defer out.deinit(gpa);
    for (0..common.fixture_names.len) |k| for (targets) |t| {
        try case(
            &out,
            &pr,
            k,
            common.fixture_names[k],
            t,
            .{ .sprack = sprack, .spicecmp = spicecmp },
        );
    };
    // The bundled core library: every core device in one bench (test/core.zig).
    const b = try core.bench(&core.devices);
    defer gpa.free(b);
    var cp = try core.project(b);
    defer cp.deinit();
    for (targets) |t| {
        try case(
            &out,
            &cp,
            core.top(&cp),
            "core_tb",
            t,
            .{ .sprack = sprack, .spicecmp = spicecmp },
        );
    }
    const path = "tests/fixtures/netlist/oracle.expected";
    if (testing.environ.getPosix("SCHEMIFY_BLESS") != null) {
        try Dir.cwd().writeFile(testing.io, .{ .sub_path = path, .data = out.items });
        return;
    }
    const want = try common.readFixture("oracle.expected");
    defer gpa.free(want);
    try testing.expectEqualStrings(want, out.items);
}
