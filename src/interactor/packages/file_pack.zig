//! Packing a plugin folder into a package file: the same folder always gives the same bytes, and
//! the result is re-opened with `file.open` before it is returned.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const zip = @import("../../entity/zip/zip.zig");
const pk = @import("packages.zig");
const file = pk.file;
const platform = pk.platform;
const Res = pk.Res;

/// A packed file: its name (`<name>-<version>.schemify-plugin`) and bytes.
const Packed = struct { name: []const u8, bytes: []const u8 };

/// Packs the plugin in `dir` at `version_arg`, else its CHANGELOG version.
pub fn packDir(
    ctx: *const pk.Context,
    a: Allocator,
    dir: []const u8,
    version_arg: ?[]const u8,
) Allocator.Error!Res(Packed) {
    assert(dir.len > 0);
    const m = switch (try pk.manifest(ctx, a, dir)) {
        .ok => |m| m,
        .err => |e| return .{ .err = e },
    };
    if (m.theme != null) {
        return .{ .err = "a package file holds a plugin; a theme is published as a git release" };
    }
    if (m.folder) return .{
        .err = "a package file holds one module; this plugin needs its folder (a child, a skill " ++
            "or Python): share it as a git repository",
    };
    const wasm = switch (try platform.fs.read(ctx.io, a, m.module)) {
        .ok => |b| b,
        .err => |e| return .{ .err = try std.fmt.allocPrint(a, "{s} (build it first)", .{e}) },
    };
    const version = switch (try versionOf(ctx, a, dir, version_arg)) {
        .ok => |v| v,
        .err => |e| return .{ .err = e },
    };
    const from = try pk.sheets.manifestPath(ctx, a, dir);
    const project = switch (try pk.sheets.read(ctx, a, .plugin, from)) {
        .ok => |b| try rewriteProject(a, b),
        .err => |e| return .{ .err = e },
    };
    var files: std.ArrayList(zip.Entry) = .empty;
    try files.append(a, .{ .name = "module.wasm", .bytes = wasm });
    try files.append(a, .{ .name = pk.MANIFEST, .bytes = project });
    const listing = try readIn(ctx, a, dir, file.LISTING);
    if (listing == .ok) try files.append(a, .{ .name = file.LISTING, .bytes = listing.ok });
    const icon = iconOf(if (listing == .ok) listing.ok else "");
    for ([_][2][]const u8{
        .{ file.README, file.README },
        .{ "icon.png", icon },
        .{ file.CHANGELOG, file.CHANGELOG },
    }) |ef| switch (try readIn(ctx, a, dir, ef[1])) {
        .ok => |b| try files.append(a, .{ .name = ef[0], .bytes = b }),
        .err => {},
    };
    var head: std.ArrayList(u8) = .empty;
    try head.print(a, "schemify-package 1\nname {s}\nversion {s}\n", .{ m.name, version });
    for (files.items) |f| try head.print(a, "file {s} {s}\n", .{ &pk.sha256Hex(f.bytes), f.name });
    try files.insert(a, 0, .{ .name = file.PACKAGE, .bytes = head.items });
    var out: std.ArrayList(u8) = .empty;
    if (try zip.write(a, files.items, &out)) |e| {
        return .{ .err = try std.fmt.allocPrint(a, "{f}", .{e}) };
    }
    const back = switch (try file.open(a, out.items)) {
        .ok => |p| p,
        .err => |e| return .{ .err = e },
    };
    assert(std.mem.eql(u8, back.name, m.name));
    assert(std.mem.eql(u8, back.version, version));
    const name = try std.fmt.allocPrint(a, "{s}-{s}." ++ file.EXT, .{ m.name, version });
    return .{ .ok = .{ .name = name, .bytes = out.items } };
}

fn readIn(
    ctx: *const pk.Context,
    a: Allocator,
    dir: []const u8,
    rel: []const u8,
) Allocator.Error!Res([]u8) {
    assert(dir.len > 0);
    assert(rel.len > 0);
    return platform.fs.read(ctx.io, a, try std.fs.path.join(a, &.{ dir, rel }));
}

fn versionOf(
    ctx: *const pk.Context,
    a: Allocator,
    dir: []const u8,
    arg: ?[]const u8,
) Allocator.Error!Res([]const u8) {
    assert(dir.len > 0);
    assert(dir.len > 0);
    const v = if (arg) |v| v else switch (try readIn(ctx, a, dir, file.CHANGELOG)) {
        .ok => |c| if (file.version(c)) |v|
            try std.fmt.allocPrint(a, "{f}", .{v})
        else
            return .{ .err = "CHANGELOG.md: no `## x.y.z` heading" },
        .err => return .{ .err = "no CHANGELOG.md: give --version x.y.z" },
    };
    if (!file.isVersion(v)) return .{
        .err = try std.fmt.allocPrint(a, "version `{s}` is not x.y.z", .{v}),
    };
    assert(v.len >= 5);
    return .{ .ok = v };
}

/// The listing's `icon <file>` line, else `icon.png`.
fn iconOf(listing: []const u8) []const u8 {
    assert(listing.len < 1 << 32);
    var lines = file.rustLines(listing);
    while (lines.next()) |l| if (std.mem.startsWith(u8, l, "icon ")) return l[5..];
    return "icon.png";
}

/// Every line that is the four words `plugin <n> path <any>` becomes
/// `plugin <n> path module.wasm`; lines end with `\n`.
fn rewriteProject(a: Allocator, text: []const u8) Allocator.Error![]const u8 {
    assert(text.len < 1 << 32);
    var out: std.ArrayList(u8) = .empty;
    var lines = file.rustLines(text);
    while (lines.next()) |l| {
        var w: [5][]const u8 = undefined;
        var n: usize = 0;
        var it = std.mem.tokenizeAny(u8, l, " \t\r\x0b\x0c");
        while (it.next()) |x| : (n += 1) {
            if (n < w.len) w[n] = x;
        }
        if (n == 4 and std.mem.eql(u8, w[0], "plugin") and std.mem.eql(u8, w[2], "path")) {
            try out.print(a, "plugin {s} path module.wasm\n", .{w[1]});
        } else try out.print(a, "{s}\n", .{l});
    }
    assert(out.items.len == 0 or out.items[out.items.len - 1] == '\n');
    return out.items;
}
