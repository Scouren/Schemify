//! The notes' two remaining cases: each false pass of Analog Design caught by its recompute, and
//! the kit decks' DRC verdict on the exported file. The other two cases of that file are in
//! `test_recompute.zig`.
// tidy: allow-file(missing-assertion) tests: expect* are the checks
// tidy: allow-file(allocation-in-loop, missing-reserve) test fixtures

const std = @import("std");
const t = std.testing;
const Allocator = std.mem.Allocator;
const base = @import("test_recompute.zig");
const run_entity = @import("../../../../entity/run/run.zig");
const Fx = base.Fx;
const Jobs = run_entity.Jobs;
const Raw = base.Raw;
const TB = base.TB;
const has = base.has;
const raw = base.raw;
const mc = base.mc;
const constRaw = base.constRaw;

test "a run of staged edits is no evidence, whatever it measured; a read sees it" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const tt: run_entity.Select = .{ .corners = &.{"tt"} };
    try fx.saveRun("aaaa1", tt, constRaw(0.95));
    try t.expect(has(try fx.rc("recompute.bench", "G0"), "\"verdict\":\"fail\""));
    // The staged run passes and is newer: the verdict stays the saved design's.
    try fx.saveRun("aaaa2", tt, constRaw(0.6));
    try fx.write(".schemify/runs/aaaa2/view", "staged 0123abcd\n");
    try t.expect(has(try fx.rc("recompute.bench", "G0"), "v1m fails"));
    const a = fx.arena.allocator();
    const read = (try fx.h.call(a, "results.read", "{\"bench\":\"amp_tb.shbench\"}")).done;
    try t.expect(has(read, "\"run\":\"aaaa2\",\"view\":\"staged 0123abcd\""));
    try t.expect(has(read, "\"verdicts\":{\"pass\":1,\"fail\":0,\"unmeasured\":0}"));
    // Half a name that two runs share picks neither.
    const half = "{\"bench\":\"amp_tb.shbench\",\"run\":\"aaaa\"}";
    try t.expect(has((try fx.h.call(a, "results.read", half)).err, "more than one run"));
    // Only staged runs: open, and it says why.
    try fx.tmp.dir.deleteTree(t.io, ".schemify/runs/aaaa1");
    const none = try fx.rc("recompute.bench", "G0");
    try t.expect(has(none, "\"verdict\":\"open\""));
    try t.expect(has(none, "a run of staged edits is no evidence"));
}

/// A GDS stream: one structure `amp` with a boundary and one text per label.
fn gds(a: Allocator, labels: []const []const u8) ![]const u8 {
    var b: std.ArrayList(u8) = .empty;
    const date = be16(2000) ++ be16(1) ++ be16(1) ++ [_]u8{ 0, 0, 0, 0, 0, 0 };
    const stamp = date ++ date;
    const units = [_]u8{ 0x3e, 0x41, 0x89, 0x37, 0x4b, 0xc6, 0xa7, 0xf0, 0x39, 0x44, 0xb8, 0x2f, 0xa0, 0x9b, 0x5a, 0x54 };
    try rec(a, &b, 0x00, 0x02, &be16(600));
    try rec(a, &b, 0x01, 0x02, &stamp);
    try rec(a, &b, 0x02, 0x06, "lib");
    try rec(a, &b, 0x03, 0x05, &units);
    try rec(a, &b, 0x05, 0x02, &stamp);
    try rec(a, &b, 0x06, 0x06, "amp");
    try rec(a, &b, 0x08, 0x00, "");
    try rec(a, &b, 0x0d, 0x02, &be16(68));
    try rec(a, &b, 0x0e, 0x02, &be16(20));
    try rec(a, &b, 0x10, 0x03, &@as([40]u8, @splat(0)));
    try rec(a, &b, 0x11, 0x00, "");
    for (labels) |l| {
        try rec(a, &b, 0x0c, 0x00, "");
        try rec(a, &b, 0x0d, 0x02, &be16(68));
        try rec(a, &b, 0x16, 0x02, &be16(5));
        try rec(a, &b, 0x10, 0x03, &@as([8]u8, @splat(0)));
        try rec(a, &b, 0x19, 0x06, l);
        try rec(a, &b, 0x11, 0x00, "");
    }
    try rec(a, &b, 0x07, 0x00, "");
    try rec(a, &b, 0x04, 0x00, "");
    return b.items;
}

fn be16(v: u16) [2]u8 {
    return std.mem.toBytes(std.mem.nativeToBig(u16, v));
}

fn rec(a: Allocator, out: *std.ArrayList(u8), kind: u8, dtype: u8, data: []const u8) !void {
    try out.appendSlice(a, &be16(@intCast(data.len + data.len % 2 + 4)));
    try out.appendSlice(a, &.{ kind, dtype });
    try out.appendSlice(a, data);
    if (data.len % 2 == 1) try out.append(a, 0);
}

/// A 4-bit converter's bits for a coherent sine, `n` points, plus a `v(claim)` column.
fn adc(a: Allocator, n: usize, claim: f64) ![]const u8 {
    const rows = try a.alloc([]const f64, n);
    for (rows, 0..) |*r, i| {
        const s = @sin(std.math.tau * 7.0 * @as(f64, @floatFromInt(i)) / @as(f64, @floatFromInt(n)));
        const code: u32 = @intFromFloat(@round((s + 1.0) / 2.0 * 15.0));
        const row = try a.alloc(f64, 7);
        row[0] = @as(f64, @floatFromInt(i)) * 1e-6;
        row[1] = 0.6;
        row[2] = claim;
        for (0..4) |k| row[3 + k] = @floatFromInt((code >> @intCast(k)) & 1);
        r.* = row;
    }
    return raw(a, &.{ "v(out)", "v(claim)", "v(d0)", "v(d1)", "v(d2)", "v(d3)" }, rows);
}

fn adcRaw(comptime claim: f64) Raw {
    return struct {
        fn f(a: Allocator, _: *const Jobs, _: u32) anyerror![]const u8 {
            return adc(a, 1024, claim);
        }
    }.f;
}

/// A converter whose top bit has a sample that is no number.
fn nanRaw(a: Allocator, _: *const Jobs, _: u32) anyerror![]const u8 {
    const text = try adc(a, 1024, 24.0);
    const at = std.mem.lastIndexOf(u8, text, " 1\n") orelse std.mem.lastIndexOf(u8, text, " 0\n").?;
    return std.mem.concat(a, u8, &.{ text[0..at], " nan\n", text[at + 3 ..] });
}

fn is2(text: []const u8, verdict: []const u8) bool {
    var buf: [32]u8 = undefined;
    const want = std.fmt.bufPrint(&buf, "\"verdict\":\"{s}\"", .{verdict}) catch unreachable;
    return std.mem.indexOf(u8, text, want) != null;
}

fn is(text: []const u8, verdict: []const u8) bool {
    var buf: [32]u8 = undefined;
    const want = std.fmt.bufPrint(&buf, "\"verdict\":\"{s}\"", .{verdict}) catch unreachable;
    return has(text, want);
}

test "every false pass of the notes is caught" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const a = fx.arena.allocator();
    // 1. Coupling lumped into capacitance to ground.
    try fx.write(".schemify/tools/layout/amp/amp.gds", try gds(a, &.{ "in", "out" }));
    const lumped = "{\"clean\":null,\"caps\":{\"coupling\":0,\"ground\":2,\"coupling_f\":0,\"ground_f\":3e-15}," ++
        "\"conly_caps\":{\"coupling\":0,\"ground\":2,\"coupling_f\":0,\"ground_f\":3e-15}}";
    try fx.write(".schemify/tools/pex/amp/result.json", lumped);
    const lump = try fx.rc("recompute.coupling", "G5");
    try t.expect(is(lump, "fail") and has(lump, "no coupling cards"));
    try fx.write(".schemify/tools/pex/amp/result.json", try std.mem.replaceOwned(
        u8,
        a,
        lumped[0..],
        "\"caps\":{\"coupling\":0,\"ground\":2,\"coupling_f\":0,\"ground_f\":3e-15}",
        "\"caps\":{\"coupling\":1,\"ground\":1,\"coupling_f\":1e-15,\"ground_f\":2e-15}",
    ));
    try t.expect(is(try fx.rc("recompute.coupling", "G5"), "pass"));
    // 3. A GDS exported without port labels (and 2 needs the GDS too).
    try fx.write(".schemify/tools/layout/amp/amp.gds", try gds(a, &.{}));
    const bare = try fx.rc("recompute.labels", "G4");
    try t.expect(is(bare, "fail") and has(bare, "pin in has no label"));
    try fx.write(".schemify/tools/layout/amp/amp.gds", try gds(a, &.{ "in", "out" }));
    try t.expect(is(try fx.rc("recompute.labels", "G4"), "pass"));
    // 2. LVS passes with an unconnected net.
    try fx.write(".schemify/tools/lvs/amp/result.json", "{\"clean\":true,\"mismatches\":[],\"opens\":[\"float\"]}");
    const open = try fx.rc("recompute.lvs", "G4");
    try t.expect(is(open, "fail") and has(open, "open net float"));
    // 4. A reported number that differs from the re-measured one.
    try fx.saveRun("r1", mc("mc"), constRaw(0.6));
    const results = try fx.tmp.dir.readFileAlloc(t.io, ".schemify/runs/r1/results", a, .limited(1 << 20));
    try fx.write(".schemify/runs/r1/results", try std.mem.replaceOwned(u8, a, results, "value v1m 0.6", "value v1m 0.61"));
    const lie = try fx.rc("recompute.bench", "G1");
    try t.expect(is(lie, "fail") and has(lie, "the run reports 0.61, its raw file gives 0.6"));
    // 5. Performance met by post-processing fitted to the result: the bench's sndr reads
    //    80 dB, the chip's nominal-binary bits give about 26 dB.
    const tb = try std.mem.replaceOwned(u8, a, TB, "output v1m", "output sndr \"at(v(claim), 1m)\"\noutput v1m");
    try fx.write("amp_tb.shbench", tb);
    try fx.saveRun("r2", .{}, adcRaw(80.0));
    const fitted = try fx.rc("recompute.sndr", "G5");
    try t.expect(is(fitted, "fail") and has(fitted, "post-processing the chip does not have"));
    try fx.saveRun("r3", .{}, adcRaw(24.0));
    try t.expect(is(try fx.rc("recompute.sndr", "G5"), "pass"));
    try fx.saveRun("r4", .{}, nanRaw);
    const nan = try fx.rc("recompute.sndr", "G5");
    try t.expect(!is2(nan, "pass") and has(nan, "samples that are no number"));
    // 6. A frozen bench edited to pass.
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(tb, &digest, .{});
    const gates = try std.fmt.allocPrint(
        a,
        "gates 1\nblock amp amp.shcomp\nbench amp amp_tb.shbench {x}\n",
        .{&digest},
    );
    try fx.write(".schemify/tools/flow/gates.records", gates);
    try t.expect(is(try fx.rc("recompute.freeze", "G5"), "pass"));
    try fx.write("amp_tb.shbench", try std.mem.replaceOwned(u8, a, tb, "min 0.3", "min 0.1"));
    const edited = try fx.rc("recompute.freeze", "G5");
    try t.expect(is(edited, "fail") and has(edited, "amp_tb.shbench changed"));
}

test "the provider's DRC evidence decides DRC on the exported file" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const a = fx.arena.allocator();
    const report = ".schemify/tools/drc/amp/result.json";
    try t.expect(is(try fx.rc("recompute.drc", "G3"), "open")); // no GDS yet
    try fx.write(".schemify/tools/layout/amp/amp.gds", try gds(a, &.{ "in", "out" }));
    try t.expect(is(try fx.rc("recompute.drc", "G3"), "open")); // no result yet
    try fx.write(report, "{\"clean\":false,\"by_rule\":{\"m1.2\":1},\"markers_total\":1}");
    const dirty = try fx.rc("recompute.drc", "G3");
    try t.expect(is(dirty, "fail") and has(dirty, "m1.2: 1 violations"));
    const clean = "{\"clean\":true,\"by_rule\":{}}";
    try fx.write(report, clean);
    try t.expect(is(try fx.rc("recompute.drc", "G3"), "pass"));
    // No verdict (the program was missing) is open, never a pass.
    try fx.write(report, "{\"clean\":null,\"why\":\"magic is not on PATH\"}");
    try t.expect(is(try fx.rc("recompute.drc", "G3"), "open"));
    // A report older than the exported GDS is stale.
    try fx.write(report, clean);
    const later = std.Io.Timestamp.now(t.io, .real);
    try fx.tmp.dir.setTimestamps(t.io, ".schemify/tools/layout/amp/amp.gds", .{
        .modify_timestamp = .{ .new = .{ .nanoseconds = later.nanoseconds + 60 * std.time.ns_per_s } },
    });
    const stale = try fx.rc("recompute.drc", "G3");
    try t.expect(is(stale, "open") and has(stale, "older than"));
}
