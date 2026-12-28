//! Interoperate as a store-installed package (the package at Interoperate's root, copied to
//! `tests/fixtures/plugins/interop/package`; child `schemify-interop plugin`) through the bridge,
//! as the agent and the PDK store reach it. Not installed: no `interop.*` tool exists, the store's
//! capabilities have no provider, nothing starts. Installed with `spawn:schemify-interop`: the
//! declared tools are package rows, `interop.virtuoso_export` writes the `.sfyx` and its report
//! into the project, and `pdk.fetch` streams the progress of a stand-in `ciel`. Skips unless
//! `schemify-interop` is on PATH and has the `plugin` subcommand.
// tidy: allow-file(missing-assertion) tests: the expect* calls are the checks
// tidy: allow-file(function-too-long) one fixture and its checks per test

const std = @import("std");
const packages = @import("../../packages/packages.zig");
const platform = @import("../../platform/platform.zig");
const toolcenter = @import("../../../entity/toolcenter/toolcenter.zig");
const bridge = @import("bridge.zig");
const jobs = @import("jobs.zig");

const t = std.testing;
const gpa = t.allocator;
const cwd = std.Io.Dir.cwd();
const FIX = "tests/fixtures/plugins/interop/inverter";

fn copyTree(a: std.mem.Allocator, from: []const u8, to: []const u8) !void {
    var d = try cwd.openDir(t.io, from, .{ .iterate = true });
    defer d.close(t.io);
    var walk = try d.walk(a);
    defer walk.deinit(t.io);
    while (try walk.next(t.io)) |e| {
        if (e.kind != .file) continue;
        const bytes = try d.readFileAlloc(t.io, e.path, a, .limited(1 << 20));
        const dest = try std.fs.path.join(a, &.{ to, e.path });
        try cwd.createDirPath(t.io, std.fs.path.dirname(dest).?);
        try cwd.writeFile(t.io, .{ .sub_path = dest, .data = bytes });
    }
}

const Seen = struct {
    lines: u32 = 0,
    fn call(ctx: ?*anyopaque, line: []const u8) void {
        const s: *Seen = @ptrCast(@alignCast(ctx.?));
        if (std.mem.startsWith(u8, line, "fake ciel step")) s.lines += 1;
    }
};

test "interop plugin: export through the agent's tool path, pdk.fetch as a job with progress" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var env = try t.environ.createMap(a);
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const exe = platform.process.onPath(t.io, &buf, "schemify-interop", env.get("PATH"));
    if (std.mem.indexOfScalar(u8, exe, '/') == null) return error.SkipZigTest;
    // The package as the store installs it, and a stand-in ciel first on PATH.
    const pkg = try std.fs.path.join(a, &.{ base, "pack", "interop" });
    try copyTree(a, "tests/fixtures/plugins/interop/package", pkg);
    const fake = try std.fs.path.join(a, &.{ base, "fake" });
    try cwd.createDirPath(t.io, fake);
    const ciel = try std.fs.path.join(a, &.{ fake, "ciel" });
    try cwd.writeFile(t.io, .{ .sub_path = ciel, .data = "#!/bin/sh\n" ++
        "echo 'fake ciel step one' >&2; sleep 0.3; echo 'fake ciel step two' >&2; sleep 0.3\n" ++
        "echo 1111111111111111111111111111111111111111\n" });
    _ = try std.process.run(a, t.io, .{ .argv = &.{ "chmod", "+x", ciel } });
    try env.put("PATH", try std.fmt.allocPrint(a, "{s}:{s}", .{ fake, env.get("PATH").? }));
    const root = try std.fs.path.join(a, &.{ base, "proj" });
    try copyTree(a, FIX, root);

    const ctx: platform.Context = .{ .io = t.io, .gpa = gpa, .environ = &env };
    const b = try bridge.Bridge.create(gpa);
    defer b.destroy();
    var notes: std.ArrayList([]const u8) = .empty;
    const paths: packages.Paths = .{ .pack = "/nonexistent", .lock = "/nonexistent", .git = "git" };
    var spec: packages.PackSpec = .{ .name = "interop", .source = .{ .path = pkg } };
    // Not consented: it runs a program, so it does not start, and offers nothing.
    const off: bridge.Bridge.Sources = .{ .specs = &.{spec}, .paths = &paths, .notes = &notes };
    try t.expectEqual(@as(u32, 0), try b.enableProcesses(&ctx, a, root, off));
    try t.expect(std.mem.indexOf(u8, notes.items[0], "spawn:schemify-interop") != null);
    try t.expect(b.dyn().find("interop.virtuoso_export") == null);
    try t.expect(b.dyn().provider("pdk.fetch") == null);
    // Consented: it starts.
    spec.grant = &.{ "spawn:schemify-interop", "read_project", "write_project", "network" };
    notes = .empty;
    const on: bridge.Bridge.Sources = .{ .specs = &.{spec}, .paths = &paths, .notes = &notes };
    const n = try b.enableProcesses(&ctx, a, root, on);
    if (n != 1) {
        // No `plugin` subcommand (an older schemify-interop exits at once), or it cannot start
        // here: nothing to test against.
        for (notes.items) |note| std.debug.print("skipped: {s}\n", .{note});
        return error.SkipZigTest;
    }
    for ([_][]const u8{
        "interop.virtuoso_export", "interop.virtuoso_import", "interop.xschem_export",
        "interop.xschem_import",   "interop.install_skill",   "interop.virtuoso_pull",
        "interop.virtuoso_push",   "pdk.fetch",               "pdk.models",
        "pdk.scan",                "pdk.remote_models",
    }) |tool| try t.expect(b.dyn().find(tool) != null);
    // The PDK store asks by capability: each is provided by one row of this plugin.
    for (toolcenter.row.CAPABILITIES) |cap| {
        if (!std.mem.startsWith(u8, cap, "pdk.")) continue;
        try t.expect(b.dyn().provider(cap) != null);
    }
    try t.expect(b.dyn().find("pdk.fetch").?.long);

    const args = "{\"bench\":\"demo/tb_inv\",\"out\":\"export/tb_inv.sfyx\"}";
    const done = (try b.toolCall(a, 0, "interop.virtuoso_export", args)).ok;
    try t.expect(std.mem.indexOf(u8, done, "export/tb_inv.report.md") != null);
    for ([_][]const u8{ "export/tb_inv.sfyx", "export/tb_inv.report.md" }) |f| {
        _ = try cwd.statFile(t.io, try std.fs.path.join(a, &.{ root, f }), .{});
    }
    const bad = (try b.toolCall(a, 0, "interop.virtuoso_export", "{\"bench\":\"nope\",\"out\":\"x.sfyx\"}")).err;
    try t.expect(std.mem.indexOf(u8, bad, "exit") != null);

    var seen: Seen = .{};
    const fetched = try jobs.run(b.procs.?, b.dyn(), a, "pdk.fetch", "{\"action\":\"ls-remote\",\"family\":\"sky130\"}", .{ .ctx = &seen, .call = Seen.call });
    try t.expect(std.mem.indexOf(u8, fetched.ok, "1111111111111111111111111111111111111111") != null);
    try t.expect(seen.lines >= 1);
    // pdk.scan answers through a file: its status is the scan's, its output is in `out_file`.
    const scan = try jobs.run(b.procs.?, b.dyn(), a, "pdk.scan", "{\"action\":\"remote_script\"," ++
        "\"out_file\":\".schemify/scan/script.sh\"}", .{});
    // A plugin pinned before `pdk.scan` answers "no such tool": the rest has nothing to check.
    if (scan == .err and std.mem.indexOf(u8, scan.err, "no such tool") != null) return error.SkipZigTest;
    const script = scan.ok;
    try t.expect(std.mem.indexOf(u8, script, "\"status\":0") != null);
    _ = try cwd.statFile(t.io, try std.fs.path.join(a, &.{ root, ".schemify/scan/script.sh" }), .{});
}
