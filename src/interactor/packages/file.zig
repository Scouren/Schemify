//! Package files: `<name>-<x.y.z>.schemify-plugin`, a stored zip of `schemify.package` (every other
//! entry's sha256), `module.wasm`, `schemify.project` and the optional listing, README, icon and
//! CHANGELOG. `open` checks a file whole before anything is unpacked; `install` unpacks a pinned
//! file into its package directory through a staging directory, then writes the `.package-sha256`
//! mark.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const zip = @import("../../entity/zip/zip.zig");
const update = @import("../../entity/update/manifest.zig");
const pk = @import("packages.zig");
const platform = pk.platform;
const Res = pk.Res;

pub const LISTING = "listing";
pub const README = "README.md";
pub const CHANGELOG = "CHANGELOG.md";
pub const EXT = "schemify-plugin";
pub const PACKAGE = "schemify.package";
/// The largest package file, bytes.
pub const FILE_MAX: usize = 64 << 20;
const MODULE = "module.wasm";
const ICON = "icon.png";
/// The entries a package may hold besides `schemify.package`, in packing order.
const ENTRIES = [_][]const u8{ MODULE, pk.MANIFEST, LISTING, README, ICON, CHANGELOG };

/// An opened package file: its manifest's name and version, its entries (never
/// `schemify.package`), the module's requested grants and the listing's grant reasons.
pub const Package = struct {
    name: []const u8,
    version: []const u8,
    files: []const zip.Entry,
    requested: []const []const u8,
    reasons: []const [2][]const u8,
};

fn isEntry(e: []const u8) bool {
    assert(e.len < 1 << 32);
    assert(ENTRIES.len == 6);
    for (ENTRIES) |x| if (std.mem.eql(u8, x, e)) return true;
    return false;
}

/// Whether `v` is `x.y.z` of ASCII digits.
pub fn isVersion(v: []const u8) bool {
    assert(v.len < 1 << 32);
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, v, '.');
    while (it.next()) |p| : (n += 1) {
        if (p.len == 0) return false;
        for (p) |c| if (!std.ascii.isDigit(c)) return false;
    }
    assert(n >= 1);
    return n == 3;
}

fn find(entries: []const zip.Entry, name: []const u8) ?usize {
    assert(name.len > 0);
    assert(entries.len <= zip.ENTRIES_MAX);
    for (entries, 0..) |e, i| if (std.mem.eql(u8, e.name, name)) return i;
    return null;
}

/// Reads a package file whole, checking it in this order (size, zip, manifest, each listed entry's
/// sha256, no unlisted entry, the module, the project record).
pub fn open(a: Allocator, bytes: []const u8) Allocator.Error!Res(Package) {
    assert(FILE_MAX <= std.math.maxInt(u32));
    if (bytes.len > FILE_MAX) return .{ .err = "over 64 MiB" };
    var entries: std.ArrayList(zip.Entry) = .empty;
    if (try zip.read(a, bytes, FILE_MAX, &entries)) |e| {
        return .{ .err = try std.fmt.allocPrint(a, "not a package file: {f}", .{e}) };
    }
    const at = find(entries.items, PACKAGE) orelse return .{ .err = "no " ++ PACKAGE };
    const head = entries.swapRemove(at).bytes;
    if (!std.unicode.utf8ValidateSlice(head)) return .{ .err = PACKAGE ++ ": not UTF-8" };
    var lines = rustLines(head);
    if (!std.mem.eql(u8, lines.next() orelse "", "schemify-package 1")) {
        return .{ .err = PACKAGE ++ ":1: expected `schemify-package 1`" };
    }
    var name: []const u8 = "";
    var ver: []const u8 = "";
    var files: std.ArrayList(zip.Entry) = .empty;
    var n: usize = 2;
    while (lines.next()) |line| : (n += 1) {
        var w: [4][]const u8 = undefined;
        var k: usize = 0;
        var it = std.mem.splitScalar(u8, line, ' ');
        while (it.next()) |x| : (k += 1) {
            if (k < w.len) w[k] = x;
        }
        if (k == 2 and eql(w[0], "name") and name.len == 0) {
            name = w[1];
        } else if (k == 2 and eql(w[0], "version") and ver.len == 0 and isVersion(w[1])) {
            ver = w[1];
        } else if (k == 3 and eql(
            w[0],
            "file",
        ) and isEntry(w[2]) and find(files.items, w[2]) == null) {
            const i = find(entries.items, w[2]) orelse
                return .{ .err = try std.fmt.allocPrint(a, "{s}: listed but missing", .{w[2]}) };
            const e = entries.swapRemove(i);
            if (!eql(&pk.sha256Hex(e.bytes), w[1])) return .{ .err = try std.fmt.allocPrint(
                a,
                "{s}: its sha256 does not match the manifest (changed after packing)",
                .{w[2]},
            ) };
            try files.append(a, e);
        } else return .{ .err = try std.fmt.allocPrint(a, PACKAGE ++ ":{d}: `{s}`", .{ n, line }) };
    }
    if (entries.items.len > 0) return .{ .err = try std.fmt.allocPrint(
        a,
        "{s}: not listed in " ++ PACKAGE,
        .{entries.items[0].name},
    ) };
    assert(files.items.len <= ENTRIES.len);
    return finish(a, name, ver, files.items);
}

fn finish(
    a: Allocator,
    name: []const u8,
    ver: []const u8,
    files: []const zip.Entry,
) Allocator.Error!Res(Package) {
    assert(files.len <= ENTRIES.len);
    const module = find(files, MODULE) orelse return .{ .err = "no " ++ MODULE };
    if (!std.mem.startsWith(u8, files[module].bytes, "\x00asm")) {
        return .{ .err = MODULE ++ ": not a wasm module" };
    }
    const project = find(files, pk.MANIFEST) orelse return .{ .err = "no " ++ pk.MANIFEST };
    const rec = switch (try pk.locate_mod.pluginRecord(a, files[project].bytes)) {
        .ok => |r| r,
        .err => |e| return .{ .err = try std.fmt.allocPrint(a, pk.MANIFEST ++ ": {s}", .{e}) },
    };
    if (!eql(rec.name, name) or !eql(rec.path, MODULE) or ver.len == 0) {
        return .{ .err = try std.fmt.allocPrint(
            a,
            pk.MANIFEST ++ ": `plugin {s} path " ++ MODULE ++ "` and a version",
            .{name},
        ) };
    }
    const listing = if (find(files, LISTING)) |i| files[i].bytes else "";
    const reasons_ = try reasons(a, listing);
    assert(find(files, PACKAGE) == null);
    return .{ .ok = .{
        .name = name,
        .version = ver,
        .files = files,
        .requested = rec.requested,
        .reasons = reasons_,
    } };
}

fn eql(x: []const u8, y: []const u8) bool {
    assert(x.len < 1 << 32);
    assert(y.len < 1 << 32);
    return std.mem.eql(u8, x, y);
}

/// Rust's `str::lines`: split at `\n`, one trailing `\r` dropped, no last empty line.
pub fn rustLines(s: []const u8) LineIter {
    assert(s.len < 1 << 32);
    return .{ .rest = s };
}

const LineIter = struct {
    rest: ?[]const u8,

    pub fn next(it: *LineIter) ?[]const u8 {
        assert(it.rest == null or it.rest.?.len < 1 << 32);
        const r = it.rest orelse return null;
        if (r.len == 0) {
            it.rest = null;
            return null;
        }
        const i = std.mem.indexOfScalar(u8, r, '\n');
        const line = if (i) |k| r[0..k] else r;
        it.rest = if (i) |k| r[k + 1 ..] else null;
        assert(line.len <= r.len);
        return if (std.mem.endsWith(u8, line, "\r")) line[0 .. line.len - 1] else line;
    }
};

/// The listing's `grant <capability> <reason>` lines, in order.
pub fn reasons(a: Allocator, listing: []const u8) Allocator.Error![]const [2][]const u8 {
    assert(listing.len < 1 << 32);
    var out: std.ArrayList([2][]const u8) = .empty;
    var lines = rustLines(listing);
    while (lines.next()) |l| {
        if (!std.mem.startsWith(u8, l, "grant ")) continue;
        const rest = l["grant ".len..];
        const sp = std.mem.indexOfScalar(u8, rest, ' ') orelse continue;
        try out.append(a, .{ rest[0..sp], rest[sp + 1 ..] });
    }
    assert(out.items.len <= listing.len);
    return out.items;
}

/// The version of a CHANGELOG: the first `## ` line's first word, `[`/`]` trimmed and a
/// leading `v` dropped, as `x.y.z`. Only the first `## ` line but `[Unreleased]` is tried.
pub fn version(changelog: []const u8) ?update.Version {
    assert(changelog.len < 1 << 32);
    var lines = rustLines(changelog);
    const head = while (lines.next()) |l| {
        const next = std.mem.startsWith(u8, l, "## [Unreleased]") or std.mem.startsWith(u8, l, "## Unreleased");
        if (std.mem.startsWith(u8, l, "## ") and !next) break l[3..];
    } else return null;
    var it = std.mem.tokenizeAny(u8, head, " \t\r\x0b\x0c");
    var w = std.mem.trim(u8, it.next() orelse return null, "[]");
    if (std.mem.startsWith(u8, w, "v")) w = w[1..];
    return update.Version.parse(w);
}

/// Unpacks `pkg` into `dir` through `<parent>/.<name>.incoming`, replacing what was there.
pub fn unpack(
    ctx: *const pk.Context,
    a: Allocator,
    pkg: *const Package,
    dir: []const u8,
) Allocator.Error!?[]const u8 {
    assert(dir.len > 0);
    assert(pkg.files.len <= ENTRIES.len);
    const cwd = std.Io.Dir.cwd();
    const parent = std.fs.path.dirname(dir) orelse unreachable;
    const tmp = try std.fmt.allocPrint(
        a,
        "{s}/.{s}.incoming",
        .{ parent, std.fs.path.basename(dir) },
    );
    // tidy: allow(swallowed-error) a stale staging directory may not exist
    cwd.deleteTree(ctx.io, tmp) catch {};
    cwd.createDirPath(ctx.io, tmp) catch |e| return try platform.fail(a, tmp, e);
    for (pkg.files) |f| {
        assert(isEntry(f.name));
        const p = try std.fs.path.join(a, &.{ tmp, f.name });
        cwd.writeFile(ctx.io, .{ .sub_path = p, .data = f.bytes }) catch |e|
            return try platform.fail(a, f.name, e);
    }
    // tidy: allow(swallowed-error) the old package may not exist
    cwd.deleteTree(ctx.io, dir) catch {};
    cwd.rename(tmp, cwd, dir, ctx.io) catch |e| return try platform.fail(a, dir, e);
    assert(pk.locate_mod.isFile(ctx, try std.fs.path.join(a, &.{ dir, pk.MANIFEST })));
    return null;
}

/// Installs the package file at `path` pinned to `want` as `name` into `dir`:
/// `(resolved, what)` = (the path, `ok` or `unpacked <version>`).
pub fn install(
    ctx: *const pk.Context,
    a: Allocator,
    path: []const u8,
    want: []const u8,
    name: []const u8,
    dir: []const u8,
) Allocator.Error!Res([2][]const u8) {
    assert(path.len > 0);
    assert(name.len > 0);
    assert(path.len > 0);
    assert(want.len == 64);
    const mark = try std.fs.path.join(a, &.{ dir, ".package-sha256" });
    switch (try platform.fs.read(ctx.io, a, mark)) {
        .ok => |m| if (eql(m, want)) return .{ .ok = .{ path, "ok" } },
        .err => {},
    }
    const bytes = switch (try platform.fs.read(ctx.io, a, path)) {
        .ok => |b| b,
        .err => |e| return .{ .err = e },
    };
    const got = pk.sha256Hex(bytes);
    if (!eql(&got, want)) return .{ .err = try std.fmt.allocPrint(
        a,
        "{s}: sha256 {s} is not the pinned {s}; nothing installed",
        .{ path, got[0..12], want[0..12] },
    ) };
    const pkg = switch (try open(a, bytes)) {
        .ok => |p| p,
        .err => |e| return .{ .err = try std.fmt.allocPrint(a, "{s}: {s}", .{ path, e }) },
    };
    if (!eql(pkg.name, name)) {
        return .{ .err = try std.fmt.allocPrint(a, "{s}: holds `{s}`", .{ path, pkg.name }) };
    }
    if (try unpack(ctx, a, &pkg, dir)) |e| return .{ .err = e };
    std.Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = mark, .data = want }) catch |e|
        return .{ .err = platform.osText(e) };
    return .{ .ok = .{ path, try std.fmt.allocPrint(a, "unpacked {s}", .{pkg.version}) } };
}
