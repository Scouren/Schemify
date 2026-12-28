//! Metamorphic and determinism oracles:
//! - renaming an unlabeled net (re-id'ing its wire) changes only `net_<id>` names;
//! - output is byte-identical across runs, input file order and record order in a file;
//! - the fast template path and the expression path (`{(x)}`) render identical lines for random
//!   templates (here 48 splitmix64 draws). Not ported: hierarchical ≡ flat under spicecmp and
//!   `threads_change_nothing` (the Zig emitter is serial).
// tidy: allow-file(missing-assertion) tests: expect* are the checks
// tidy: allow-file(function-too-long) test bodies mirror the tests assert for assert
// tidy: allow-file(allocation-in-loop, missing-reserve) test fixtures, built once per test

const std = @import("std");
const testing = std.testing;
const common = @import("common.zig");
const netlist = @import("../netlist.zig");
const gpa = common.gpa;
const File = common.File;

/// The text of `top` in `d` for a project of `files` (caller frees).
fn textOf(files: []const File, top: []const u8, d: netlist.Dialect) ![]u8 {
    var pr = try common.Proj.init(files);
    defer pr.deinit();
    const k = for (files, 0..) |f, i| {
        if (std.mem.eql(u8, f[0], top)) break i;
    } else unreachable;
    return common.text(&pr, k, d);
}

test "renaming an unlabeled net keeps labeled names" {
    var files = try common.fixtures();
    defer common.freeFixtures(&files);
    const before = try textOf(&files, "tb.shbench", .ngspice);
    defer gpa.free(before);
    try testing.expect(common.has(before, "net_0w0001"));
    const ci = common.fixtureIndex("chain.shcomp");
    const chain = files[ci][1];
    for ([_][]const u8{ "zzzzzz", "000001", "0w0002", "k9m3x2" }) |new_id| {
        const renamed = try common.replace(chain, "0w0001", new_id);
        defer gpa.free(renamed);
        var fs = files;
        fs[ci] = .{ "chain.shcomp", renamed };
        const after = try textOf(&fs, "tb.shbench", .ngspice);
        defer gpa.free(after);
        var buf: [16]u8 = undefined;
        const back = try common.replace(
            after,
            try std.fmt.bufPrint(&buf, "net_{s}", .{new_id}),
            "net_0w0001",
        );
        defer gpa.free(back);
        try testing.expectEqualStrings(before, back);
    }
}

test "output is byte-identical across runs and input orders" {
    var files = try common.fixtures();
    defer common.freeFixtures(&files);
    var reversed = files;
    std.mem.reverse(File, &reversed);
    // Rank-3 records in reverse order inside the bench.
    const tb = files[common.fixtureIndex("tb.shbench")][1];
    const cut = std.mem.indexOf(u8, tb, "\ninst ").? + 1;
    const head = tb[0..cut];
    const rest = tb[cut..];
    const end = std.mem.indexOf(u8, rest, "\nvar ").? + 1;
    // tidy: allow(nested-growable) a test reshuffle of ~20 records
    var blocks: std.ArrayList(std.ArrayList(u8)) = .empty;
    defer {
        for (blocks.items) |*b| b.deinit(gpa);
        blocks.deinit(gpa);
    }
    var it = std.mem.splitScalar(u8, rest[0..end], '\n');
    while (it.next()) |l| {
        if (l.len == 0) continue;
        if (l[0] != ' ') try blocks.append(gpa, .empty);
        const last = &blocks.items[blocks.items.len - 1];
        try last.appendSlice(gpa, l);
        try last.append(gpa, '\n');
    }
    std.mem.reverse(std.ArrayList(u8), blocks.items);
    var shuffled_tb: std.ArrayList(u8) = .empty;
    defer shuffled_tb.deinit(gpa);
    try shuffled_tb.appendSlice(gpa, head);
    for (blocks.items) |b| try shuffled_tb.appendSlice(gpa, b.items);
    try shuffled_tb.append(gpa, '\n');
    try shuffled_tb.appendSlice(gpa, rest[end..]);
    var shuffled = files;
    shuffled[common.fixtureIndex("tb.shbench")] = .{ "tb.shbench", shuffled_tb.items };
    for ([_]netlist.Dialect{ .ngspice, .xyce, .cdl, .spectre }) |d| {
        const first = try textOf(&files, "tb.shbench", d);
        defer gpa.free(first);
        for ([_][]const File{ &files, &reversed, &shuffled }) |fs| {
            const t = try textOf(fs, "tb.shbench", d);
            defer gpa.free(t);
            try testing.expectEqualStrings(first, t);
        }
    }
}

/// splitmix64.
const Mix = struct {
    s: u64,
    fn next(m: *Mix) u64 {
        m.s +%= 0x9e37_79b9_7f4a_7c15;
        var z = m.s;
        z = (z ^ (z >> 30)) *% 0xbf58_476d_1ce4_e5b9;
        z = (z ^ (z >> 27)) *% 0x94d0_49bb_1331_11eb;
        return z ^ (z >> 31);
    }
    fn below(m: *Mix, n: u64) u64 {
        return m.next() % n;
    }
};

const IDENTS = [_][]const u8{ "name", "D", "G", "S", "B", "W", "L", "model", "pins", "cell" };

/// The ngspice text of the fixtures with nmos's spice format replaced by `template`.
fn renderWith(files: []const File, template: []const u8) ![]u8 {
    const ni = common.fixtureIndex("nmos.shprim");
    const nmos = files[ni][1];
    const q1 = try common.replace(template, "\\", "\\\\");
    defer gpa.free(q1);
    const quoted = try common.replace(q1, "\"", "\\\"");
    defer gpa.free(quoted);
    const at = std.mem.indexOf(u8, nmos, "  format spice ").?;
    const eol = at + std.mem.indexOfScalar(u8, nmos[at..], '\n').?;
    const t = try std.fmt.allocPrint(
        gpa,
        "{s}  format spice \"{s}\"{s}",
        .{ nmos[0..at], quoted, nmos[eol..] },
    );
    defer gpa.free(t);
    var fs: [common.fixture_names.len]File = undefined;
    @memcpy(&fs, files);
    fs[ni] = .{ "nmos.shprim", t };
    return textOf(&fs, "tb.shbench", .ngspice);
}

test "fast and expression template paths agree" {
    var files = try common.fixtures();
    defer common.freeFixtures(&files);
    var rng: Mix = .{ .s = 0x5eed };
    const alphabet = "abcdefghijklmnopqrstuvwxyz=( ";
    for (0..48) |_| {
        var bare: std.ArrayList(u8) = .empty;
        defer bare.deinit(gpa);
        var wrapped: std.ArrayList(u8) = .empty;
        defer wrapped.deinit(gpa);
        try bare.appendSlice(gpa, "M{name}");
        try wrapped.appendSlice(gpa, "M{(name)}");
        for (0..1 + rng.below(5)) |_| {
            var lit: [4]u8 = undefined;
            const n = rng.below(5);
            for (lit[0..n]) |*c| c.* = alphabet[rng.below(alphabet.len)];
            const id = IDENTS[rng.below(IDENTS.len)];
            try bare.print(gpa, "{s} {{{s}}}", .{ lit[0..n], id });
            try wrapped.print(gpa, "{s} {{({s})}}", .{ lit[0..n], id });
        }
        const x = try renderWith(&files, bare.items);
        defer gpa.free(x);
        const y = try renderWith(&files, wrapped.items);
        defer gpa.free(y);
        try testing.expectEqualStrings(x, y);
    }
}
