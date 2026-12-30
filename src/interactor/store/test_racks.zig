//! The programs the app ships (`config/programs.lua` of the Simulators and Layout pages) against
//! the tables they came from, field by field, so the two cannot drift while both are there:
//! `config.programs.PROGRAMS` (how a program is found) and
//! `run.tools.builtins` (how a simulator runs).
// tidy: allow-file(missing-assertion) tests: the expect* calls are the checks

const std = @import("std");
const store = @import("../../entity/store/store.zig");
const config = @import("../../entity/config/config.zig");
const run = @import("../run/run.zig");
const platform = @import("../platform/platform.zig");
const shipped = @import("../platform/shipped.zig");
const sheets = @import("../packages/packages.zig").sheets;

const t = std.testing;
const programs = store.programs;

const FILES = [_][]const u8{
    "simulators_plugin/config/programs.lua",
    "checks_plugin/config/programs.lua",
};
/// Rows of the table no page offers: programs of the system.
const NOT_OFFERED = [_][]const u8{ "git", "interop" };

fn rows(a: std.mem.Allocator, name: []const u8) ![]const programs.Row {
    const file = try shipped.path(a, name);
    var env: std.process.Environ.Map = .init(a);
    const ctx: platform.Context = .{ .io = t.io, .gpa = a, .environ = &env };
    const src = switch (try sheets.read(&ctx, a, .programs, file)) {
        .ok => |x| x,
        .err => |why| {
            std.debug.print("{s}\n", .{why});
            return error.Refused;
        },
    };
    switch (try programs.read(a, src, &.{})) {
        .ok => |r| return r,
        .err => |why| {
            std.debug.print("{s}: {s}\n", .{ file, why });
            return error.Refused;
        },
    }
}

fn find(list: []const programs.Row, id: []const u8) ?*const programs.Row {
    for (list) |*r| if (std.mem.eql(u8, r.id, id)) return r;
    return null;
}

test "the Racks' programs hold the old table's data" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const both = [_][]const programs.Row{ try rows(a, FILES[0]), try rows(a, FILES[1]) };
    const all = try std.mem.concat(a, programs.Row, &both);
    for (&config.programs.PROGRAMS) |*p| {
        const left_out = for (NOT_OFFERED) |n| {
            if (std.mem.eql(u8, n, p.kind.word())) break true;
        } else false;
        const got = find(all, p.kind.word()) orelse {
            try t.expect(left_out);
            continue;
        };
        try t.expect(!left_out);
        try t.expectEqualStrings(p.name, got.title);
        try t.expectEqualStrings(p.binary, got.program);
        try t.expectEqualDeep(p.also, got.also);
        try t.expectEqualStrings(@tagName(p.group), @tagName(got.group));
        try t.expectEqualStrings(p.version_flag orelse "", got.probe);
        try t.expectEqualStrings(p.no_ssh orelse "", got.here);
        try t.expectEqualStrings(p.no_download orelse "", got.bring);
    }
}

test "the simulators run as the built-in rows say" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ours = try rows(a, FILES[0]);
    for (run.tools.builtins) |want| {
        var d = (find(ours, want.name) orelse return error.Missing).sim.?;
        // Words a file may leave out: the reader's own defaults.
        try t.expectEqualDeep(@as([]const []const u8, &.{ want.name, "spice" }), d.format_words);
        d.format_words = want.format_words;
        d.code_words = want.code_words;
        try t.expectEqualDeep(want, d);
    }
}

test "what the Racks offer is reserved, pinned and complete" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const reserved = struct {
        fn f(id: []const u8) bool {
            for (programs.OURS) |o| if (std.mem.eql(u8, o, id)) return true;
            return false;
        }
    }.f;
    for (config.table.SimKind.ALL) |k| try t.expect(reserved(k.word()));
    for (FILES) |file| for (try rows(a, file)) |*r| {
        try t.expect(reserved(r.id));
        try t.expect(r.license.len > 0 and r.summary.len > 0 and r.home.len > 0);
        for (r.ways) |w| {
            if (w.method != .page) try t.expect(w.bytes > 0);
            if (w.script.len == 0) continue;
            const home = sheets.rootOf(try shipped.path(a, file));
            const script = try std.fs.path.join(a, &.{ home, w.script });
            _ = try std.Io.Dir.cwd().statFile(t.io, script, .{});
        }
    };
}
