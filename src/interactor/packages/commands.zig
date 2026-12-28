//! `clean`, `status` and `list`, and `main`, the `schemify pack` verb.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const pk = @import("packages.zig");
const platform = pk.platform;
const lock = pk.lock;
const builtin = pk.builtin;
const PackSpec = pk.PackSpec;
const Report = pk.Report;

/// The directory name `clean` keeps for a spec: a built-in's (its install lives under
/// `<pack>/<name>` here), any other non-path spec's name; null for a path spec.
fn keptName(spec: *const PackSpec) ?[]const u8 {
    assert(spec.name.len > 0);
    if (spec.source == .path) return null;
    if (builtin.builtinOf(spec)) |b| return b.name;
    if (spec.source == .builtin) return null;
    assert(spec.name.len > 0);
    return spec.name;
}

/// Deletes package directories no spec names and drops their lock rows; an empty lock
/// deletes the file.
pub fn clean(
    ctx: *const pk.Context,
    a: Allocator,
    specs: []const PackSpec,
    paths: *const pk.Paths,
) Allocator.Error!Report {
    assert(specs.len <= pk.PACKS_MAX);
    var report: Report = .{};
    var names: std.ArrayList([]const u8) = .empty;
    if (std.Io.Dir.cwd().openDir(ctx.io, paths.pack, .{ .iterate = true })) |d| {
        defer d.close(ctx.io);
        var it = d.iterate();
        while (it.next(ctx.io) catch null) |e| {
            if (e.kind == .directory) try names.append(a, try a.dupe(u8, e.name));
        }
    } else |_| {}
    std.mem.sortUnstable([]const u8, names.items, {}, lessThan);
    for (names.items) |name| {
        if (name[0] == '.' or listed(specs, name)) continue;
        const p = try std.fs.path.join(a, &.{ paths.pack, name });
        std.Io.Dir.cwd().deleteTree(ctx.io, p) catch |e| {
            try report.fail(a, name, platform.osText(e));
            continue;
        };
        try report.ok(a, name, "removed");
    }
    switch (try lock.read(ctx, a, paths.lock)) {
        .ok => |l0| {
            var l = l0;
            const keep = try a.alloc(bool, l.rows.len);
            for (keep, l.rows.items(.ty), l.rows.items(.name)) |*k, ty, n| {
                k.* = std.meta.stringToEnum(pk.Kind, ty) == null or namedNotBuiltin(specs, n);
            }
            lock.select(&l, keep);
            if (try lock.write(ctx, a, paths.lock, &l)) |e| try report.fail(a, pk.LOCKFILE, e);
        },
        .err => |e| try report.fail(a, pk.LOCKFILE, e),
    }
    assert(report.failed <= report.lines.items.len);
    return report;
}

fn lessThan(_: void, x: []const u8, y: []const u8) bool {
    assert(x.len > 0);
    assert(y.len > 0);
    return std.mem.lessThan(u8, x, y);
}

fn listed(specs: []const PackSpec, name: []const u8) bool {
    assert(specs.len <= pk.PACKS_MAX);
    assert(name.len > 0);
    for (specs) |*s| if (keptName(s)) |k| if (std.mem.eql(u8, k, name)) return true;
    return false;
}

fn namedNotBuiltin(specs: []const PackSpec, name: []const u8) bool {
    assert(specs.len <= pk.PACKS_MAX);
    assert(name.len > 0);
    for (specs) |*s| if (std.mem.eql(u8, s.name, name) and !pk.isBuiltin(s)) return true;
    return false;
}

/// One line per spec: source word, locked resolution, state and grant notes; a package
/// that is not installed counts as failed.
pub fn status(
    ctx: *const pk.Context,
    a: Allocator,
    specs: []const PackSpec,
    paths: *const pk.Paths,
) Allocator.Error!Report {
    var report: Report = .{};
    const l = switch (try lock.read(ctx, a, paths.lock)) {
        .ok => |l| l,
        .err => |e| {
            try report.fail(a, pk.LOCKFILE, e);
            return report;
        },
    };
    for (specs) |*spec| {
        const found = try pk.locate(ctx, a, spec, paths);
        if (pk.isBuiltin(spec)) {
            switch (found) {
                .ok => |m| {
                    const v = m.builtin.?.version();
                    const what = try std.fmt.allocPrint(
                        a,
                        "builtin {s} ok{s}",
                        .{ v, try m.grantNotes(a) },
                    );
                    try report.ok(a, spec.name, what);
                },
                .err => |e| try report.fail(a, spec.name, e),
            }
            continue;
        }
        const row = lock.findPackage(&l, spec.name);
        const state: []const u8 = switch (found) {
            .err => "missing",
            .ok => |m| if (row) |r| blk: {
                const dir = try pk.locate_mod.packageDir(a, spec, paths);
                const hashed = try pk.locate_mod.lockFile(ctx, a, m.module.file, dir);
                const bytes = switch (try platform.fs.read(ctx.io, a, hashed)) {
                    .ok => |b| b,
                    .err => "",
                };
                const same = std.mem.eql(u8, &pk.sha256Hex(bytes), l.rows.items(.hash)[r]);
                break :blk try std.fmt.allocPrint(a, "{s}{s}", .{
                    if (same) "ok" else "changed", try m.grantNotes(a),
                });
            } else try std.fmt.allocPrint(a, "unlocked{s}", .{try m.grantNotes(a)}),
        };
        const resolved = if (row) |r| l.rows.items(.resolved)[r] else "-";
        try report.ok(a, spec.name, try std.fmt.allocPrint(a, "{s} {s} {s}", .{
            pk.word(spec.source), resolved, state,
        }));
        if (found == .err) report.failed += 1;
    }
    assert(report.lines.items.len == specs.len);
    assert(report.failed <= specs.len);
    return report;
}

/// One line per built-in (`on (project)`, `on`, `on (default)` or `off`), then one per
/// other spec with its source word. Reads no package directory.
pub fn list(a: Allocator, specs: []const PackSpec) Allocator.Error!Report {
    assert(specs.len <= pk.PACKS_MAX);
    var report: Report = .{};
    for (&builtin.TABLE) |*b| {
        var on: ?*const PackSpec = null;
        for (specs) |*s| if (builtin.builtinOf(s) == b) {
            on = s;
            break;
        };
        const by_spec = if (on) |s| (if (s.project) "on (project)" else "on") else null;
        const state = by_spec orelse if (isDefault(b.name)) "on (default)" else "off";
        try report.ok(
            a,
            b.name,
            try std.fmt.allocPrint(a, "built-in {s} {s}", .{ b.version(), state }),
        );
    }
    for (specs) |*s| {
        if (builtin.movedToStore(s)) {
            try report.ok(a, s.name, "moved: " ++ builtin.MOVED_NOTE);
        } else if (!pk.isBuiltin(s)) try report.ok(a, s.name, pk.word(s.source));
    }
    assert(report.lines.items.len >= builtin.TABLE.len);
    return report;
}

/// The commands that need the paths; `list` does not.
const Verb = enum { sync, update, restore, clean, status };

fn isDefault(name: []const u8) bool {
    assert(name.len > 0);
    assert(builtin.ON_BY_DEFAULT.len <= builtin.TABLE.len);
    for (builtin.ON_BY_DEFAULT) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

/// The `schemify pack <command>` verb: prints the report to `out` (usage and refusals to
/// `err`) and returns the exit code (0 ok, 1 a package failed, 2 usage or no paths).
// tidy: allow(too-many-parameters) the verb: context, arena, specs, paths, args, two writers
pub fn main(
    ctx: *const pk.Context,
    a: Allocator,
    specs: []const PackSpec,
    paths: pk.Res(pk.Paths),
    args: []const []const u8,
    out: *std.Io.Writer,
    err: *std.Io.Writer,
) (Allocator.Error || std.Io.Writer.Error)!u8 {
    assert(specs.len <= pk.PACKS_MAX);
    if (args.len != 1) {
        try err.writeAll("usage: schemify pack sync|update|restore|clean|status|list\n");
        return 2;
    }
    const cmd = args[0];
    const report = if (std.mem.eql(u8, cmd, "list")) try list(a, specs) else blk: {
        const p = switch (paths) {
            .ok => |p| p,
            .err => |e| {
                try err.print("schemify pack: {s}\n", .{e});
                return 2;
            },
        };
        const verb = std.meta.stringToEnum(Verb, cmd) orelse {
            try err.print("schemify pack: unknown command `{s}`\n", .{cmd});
            return 2;
        };
        break :blk switch (verb) {
            .sync => try pk.sync(ctx, a, specs, &p),
            .update => try pk.update(ctx, a, specs, &p),
            .restore => try pk.restore(ctx, a, specs, &p),
            .clean => try clean(ctx, a, specs, &p),
            .status => try status(ctx, a, specs, &p),
        };
    };
    for (report.lines.items) |line| try out.print("{s}\n", .{line});
    assert(report.failed <= report.lines.items.len);
    return @intFromBool(report.failed > 0);
}
