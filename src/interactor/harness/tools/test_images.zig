//! `doc.image`, `waves.image` and `ui.screenshot` over the tool door, on the fixture project
//! of `test_ui.zig` (`Fx`): each answers with a file under `.schemify/images/` that decodes as
//! a PNG of the asked size with something drawn in it.
// tidy: allow-file(missing-assertion) tests: expect* are the checks
// tidy: allow-file(allocation-in-loop, missing-reserve) test fixtures, built once per case

const std = @import("std");
const t = std.testing;
const raster = @import("../../../presenter/raster/raster.zig");
const Fx = @import("test_ui.zig").Fx;

/// Reads the PNG the reply `got` names, checks its size and returns its RGBA pixels.
fn decoded(f: *Fx, got: []const u8, w: u32, h: u32) ![]u8 {
    const a = f.arena.allocator();
    const at = std.mem.indexOf(u8, got, "\"path\":\"").? + 8;
    const path = got[at..][0..std.mem.indexOfScalar(u8, got[at..], '"').?];
    try t.expect(std.mem.startsWith(u8, path, ".schemify/images/"));
    const bytes = try f.tmp.dir.readFileAlloc(t.io, path, a, .limited(4 << 20));
    const info = try raster.reader.info(bytes);
    try t.expectEqual([2]u32{ w, h }, .{ info.w, info.h });
    const fmt = "\"width\":{d},\"height\":{d},\"bytes\":{d}";
    const sized = try std.fmt.allocPrint(a, fmt, .{ w, h, bytes.len });
    try t.expect(std.mem.indexOf(u8, got, sized) != null);
    return raster.reader.decodeForTest(a, bytes);
}

fn lit(px: []const u8) usize {
    var n: usize = 0;
    for (0..px.len / 4) |i| n += @intFromBool(px[i * 4] | px[i * 4 + 1] | px[i * 4 + 2] != 0);
    return n;
}

test "doc.image draws the cell as the editor does, at the asked size" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const got = try f.ok("doc.image", "{\"cell\":\"amp.shcomp\",\"width\":320,\"height\":240}");
    try t.expect(std.mem.indexOf(u8, got, "doc-amp_shcomp-schematic.png") != null);
    try t.expect(lit(try decoded(&f, got, 320, 240)) > 200);
    const sym = try f.ok("doc.image", "{\"cell\":\"amp.shcomp\",\"view\":\"symbol\"}");
    try t.expect(lit(try decoded(&f, sym, 1024, 768)) > 0);
    const out = try f.bad("doc.image", "{\"cell\":\"../amp.shcomp\"}");
    try t.expect(std.mem.indexOf(u8, out, "outside the project") != null);
}

const RAW = "Title: t\nDate: d\nPlotname: Transient Analysis\nFlags: real\n" ++
    "No. Variables: 3\nNo. Points: 3\nVariables:\n\t0\ttime\ttime\n" ++
    "\t1\tv(out)\tvoltage\n\t2\tv(in)\tvoltage\nValues:\n 0\t0.0\n\t0.0\n\t1.0\n" ++
    " 1\t1.0e-3\n\t0.5\n\t1.0\n 2\t2.0e-3\n\t1.0\n\t1.0\n";

test "waves.image plots the named vectors of a saved run" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const args = "{\"bench\":\"tb.shbench\",\"vectors\":[\"v(out)\",\"v(in)\"]," ++
        "\"width\":400,\"height\":240}";
    try t.expect(std.mem.indexOf(u8, try f.bad("waves.image", args), "no saved run") != null);
    const run = ".schemify/runs/r1";
    try f.tmp.dir.createDirPath(t.io, run ++ "/0");
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = run ++ "/bench", .data = "tb\n" });
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = run ++ "/results", .data = "x\n" });
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = run ++ "/0/out.raw", .data = RAW });
    const got = try f.ok("waves.image", args);
    const px = try decoded(&f, got, 400, 240);
    var cyan: usize = 0;
    for (0..400 * 240) |i| {
        const c = px[i * 4 ..][0..3];
        cyan += @intFromBool(c[0] < 40 and c[1] > 150 and c[2] > 200);
    }
    try t.expect(cyan > 100); // v(out), the first trace
    const x = "{\"bench\":\"tb.shbench\",\"vectors\":[\"v(x)\"]}";
    try t.expect(std.mem.indexOf(u8, try f.bad("waves.image", x), "no vector `v(x)`") != null);
}

var window = [_]u32{ 0xff00_00ff, 0xff00_ff00, 0xffff_0000, 0xff10_2030 };

fn pixels(_: *anyopaque) ?raster.Pixels {
    return .{ .data = &window, .width = 2, .height = 2, .stride = 2, .bgra = true };
}

test "ui.screenshot saves the window's frame; without a window it says so" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    f.h.ports.unattended = .yes; // a leaves row asks the person first
    const none = try f.bad("ui.screenshot", "{}");
    try t.expect(std.mem.indexOf(u8, none, "needs the editor's window") != null);
    f.ui.grab = .{ .ctx = &f, .pixels = pixels };
    const px = try decoded(&f, try f.ok("ui.screenshot", "{}"), 2, 2);
    // bgra8 words: 0xAARRGGBB, so 0xff0000ff is blue.
    try t.expectEqualSlices(u8, &.{ 0, 0, 255, 255, 0, 255, 0, 255 }, px[0..8]);
    try t.expectEqualSlices(u8, &.{ 255, 0, 0, 255, 0x10, 0x20, 0x30, 255 }, px[8..16]);
}
