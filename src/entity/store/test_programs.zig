//! `programs.records` as a package may write it, the good and the hostile: what is refused names
//! its line, and one bad line refuses the file.
// tidy: allow-file(missing-assertion) tests: the expect* calls are the checks

const std = @import("std");
const programs = @import("programs.zig");

const t = std.testing;
const SHA = "0123456789abcdef0123456789abcdef0123456789abcdef0123456789abcdef";
const ARC = "archive linux any https://example.org/x " ++ SHA;
const BUILD = "build linux any https://example.org/x " ++ SHA;

const FAST =
    \\schemify 1 programs
    \\
    \\# a comment
    \\program fast
    \\  title "Fast SPICE"
    \\  group simulator
    \\  license MIT
    \\  release 2.1
    \\  program fastspice
    \\  grammar ngspice
    \\  args -b -r {raw} {netlist}
    \\  raw out.raw
    \\  raw_format spice3
    \\  archive linux x86_64 https://example.org/f.tar.gz
++ " " ++ SHA ++ " bytes 1000 bin fast/bin\n" ++
    "  build linux any https://example.org/s.tgz " ++ SHA ++ " script build.sh needs cc make\n" ++
    "  page windows any https://example.org/get\n";

fn refusal(a: std.mem.Allocator, src: []const u8, taken: []const []const u8) ![]const u8 {
    return switch (try programs.read(a, src, taken)) {
        .ok => error.Accepted,
        .err => |why| why,
    };
}

/// A file of one program whose last line is `line`.
fn with(a: std.mem.Allocator, line: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "schemify 1 programs\nprogram x\n  title X\n  group compiler\n" ++
        "  program x\n  release 1\n  {s}\n", .{line});
}

test "a simulator with its run words and a line per platform" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const rows = (try programs.read(arena.allocator(), FAST, &.{"ngspice"})).ok;
    try t.expectEqual(1, rows.len);
    const r = &rows[0];
    try t.expectEqualStrings("Fast SPICE", r.title);
    try t.expectEqualStrings("fastspice", r.sim.?.program);
    try t.expectEqualStrings("fast", r.sim.?.name);
    try t.expectEqual(3, r.ways.len);
    const own = r.way("linux", "x86_64").?;
    try t.expectEqual(programs.Method.archive, own.method);
    try t.expectEqualStrings("fast/bin", own.bin);
    try t.expectEqual(1000, own.bytes);
    const arm = r.way("linux", "aarch64").?; // the `any` line
    try t.expectEqualStrings("build.sh", arm.script);
    try t.expectEqual(2, arm.needs.len);
    try t.expectEqual(programs.Method.page, r.way("windows", "x86_64").?.method);
    try t.expectEqual(null, r.way("macos", "aarch64"));
}

test "hostile case 6: a program name another package owns" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for (programs.OURS) |name| {
        const src = try std.mem.replaceOwned(u8, a, FAST, "program fast\n", try std.fmt.allocPrint(
            a,
            "program {s}\n",
            .{name},
        ));
        const why = try refusal(a, src, &programs.OURS);
        try t.expect(std.mem.endsWith(u8, why, "is another package's"));
        try t.expect(std.mem.startsWith(u8, why, "programs.records:4: "));
    }
}

test "hostile case 7: platform lines a package may not write" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_][2][]const u8{
        .{ "archive linux any http://example.org/x " ++ SHA, "the address must be https" },
        .{ "archive linux any https://me:pw@example.org/x " ++ SHA, "the address must be https" },
        .{ "page linux any file:///etc/passwd", "the address must be https" },
        .{ "archive linux any https://example.org/x", "64 hex digits" },
        .{ "archive linux any https://example.org/x bin " ++ SHA, "64 hex digits" },
        .{ "archive linux any https://example.org/x " ++ SHA[1..], "64 hex digits" },
        .{ ARC ++ " bin ../../etc", "inside the archive" },
        .{ ARC ++ " bin /usr/bin", "inside the archive" },
        .{ ARC ++ " bin a//b", "inside the archive" },
        .{ ARC ++ " bin \"a\\\\..\\\\b\"", "inside the archive" },
        .{ BUILD, "`script`" },
        .{ BUILD ++ " script ../x.sh", "of the package" },
        .{ BUILD ++ " script x.sh needs /bin/sh", "not paths" },
        .{ "pip linux any script /lock", "of the package" },
        .{ "archive beos any https://example.org/x " ++ SHA, "the system is" },
        .{ "archive linux any https://example.org/x " ++ SHA ++ " run x.sh", "unknown word" },
        .{ "archive linux any https://example.org/x " ++ SHA ++ " bytes many", "`bytes`" },
        .{ "program ../x", "given twice" },
    };
    for (cases) |c| {
        const why = try refusal(a, try with(a, c[0]), &.{});
        if (std.mem.indexOf(u8, why, c[1]) == null) {
            std.debug.print("{s}\n  -> {s}\n", .{ c[0], why });
            return error.WrongRefusal;
        }
        try t.expect(std.mem.startsWith(u8, why, "programs.records:7: "));
    }
    const page = "page linux x86_64 https://example.org/a\n  ";
    const file = "archive linux x86_64 https://example.org/b " ++ SHA;
    // The maker's page may stand beside a way that installs, which is taken first.
    const rows = (try programs.read(a, try with(a, page ++ file), &.{})).ok;
    try t.expectEqual(.archive, rows[0].way("linux", "x86_64").?.method);
    const why = try refusal(a, try with(a, file ++ "\n  " ++ file), &.{});
    try t.expectEqualStrings("programs.records:8: two lines for one platform", why);
}

test "malformed files are refused whole, naming the line" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const head = "schemify 1 programs\n";
    const cases = [_][2][]const u8{
        .{ "", "programs.records:1: " },
        .{ "schemify 2 programs\n", "programs.records:1: " },
        .{ head ++ "programme x\n", "programs.records:2: " },
        .{ head ++ "program X\n", "a-z 0-9" },
        .{ head ++ "program a.b\n", "a-z 0-9" },
        .{ head ++ "  title X\n", "programs.records:2: " },
        .{ head ++ "program x\n  title X\n  group compiler\n", "no `program`" },
        .{ head ++ "program x\n  title X\n  group pdk\n", "`group` is" },
        .{ head ++ "program x\n  title X\n  group compiler\n  program /bin/sh\n", "on PATH" },
        .{ head ++ "program x\n  title X\n  group compiler\n  program x\n  evil 1\n", "unknown" },
        .{ head ++ "program x\n  title \"a\\nb\"\n", "control character" },
        .{ head ++ "program x\n  title \"open\n", "malformed value" },
        .{ head ++ "program x\n  title X\n  group simulator\n  program x\n" ++
            "  grammar ../g\n", "`grammar`" },
        .{ head ++ "program x\n  color red\n", "six hex digits" },
        .{ head ++ "program x\n  release ../1\n", "letters, digits" },
        .{ head ++ "program x\n  home javascript:x\n", "https" },
        .{ head ++ "\xff\n", "UTF-8" },
    };
    for (cases) |c| {
        const why = try refusal(a, c[0], &.{});
        if (std.mem.indexOf(u8, why, c[1]) == null) {
            std.debug.print("{s}\n  -> {s}\n", .{ c[0], why });
            return error.WrongRefusal;
        }
    }
    const twice = try with(a, "chips a\nprogram x\n  title X");
    const again = try refusal(a, twice, &.{});
    try t.expect(std.mem.indexOf(u8, again, "two programs of one name") != null);
    const big = try a.alloc(u8, programs.TEXT_MAX + 1);
    @memset(big, '#');
    try t.expect(std.mem.indexOf(u8, try refusal(a, big, &.{}), "256 KiB") != null);
}

test "a line says the site it comes from, whatever its method" {
    const W = programs.Way;
    const at: W = .{ .method = .archive, .os = .linux, .arch = .any, .url = "https://a.org/x.tgz" };
    try t.expectEqualStrings("a.org", at.site());
    const own: W = .{ .method = .file, .os = .linux, .arch = .any, .url = "file:///home/x" };
    try t.expectEqualStrings("", own.site());
    for (std.enums.values(programs.Method)) |m| {
        // A line with a lock file has no address of its own.
        const bare: W = .{ .method = m, .os = .linux, .arch = .any };
        try t.expectEqual(m.locked(), bare.site().len > 0);
    }
}
