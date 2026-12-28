//! The package lockfile: `schemify-pack.lock` ↔ `doc.library.Locked` rows (type, name, kind,
//! resolved, hash). Written sorted by (type, name) through the format writer, so the same packages
//! give the same bytes; an empty lock is no file. Rows of another type (`lib`) are kept untouched.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../../entity/doc/doc.zig");
const format = @import("../../entity/format/format.zig");
const pk = @import("packages.zig");
const platform = pk.platform;
const Res = pk.Res;

pub const Locked = doc.library.Locked;

/// Reads the lockfile at `path`; an unreadable file is an empty lock. A parse error is
/// `<path>: <first diagnostic as Rust Debug>`.
pub fn read(ctx: *const pk.Context, a: Allocator, path: []const u8) Allocator.Error!Res(Locked) {
    assert(path.len > 0);
    const bytes = switch (try platform.fs.read(ctx.io, a, path)) {
        .ok => |b| b,
        .err => return .{ .ok = .{} },
    };
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    const l = doc.library.parseLock(a, bytes, &diags) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{ .err = try std.fmt.allocPrint(
            a,
            "{s}: {s}",
            .{ path, try debugFirst(a, diags.items) },
        ) },
    };
    assert(l.rows.len <= std.math.maxInt(u32));
    return .{ .ok = l };
}

/// Rust's `{:?}` of `diagnostics.first()`: `None`, or
/// `Some(Diagnostic { code: E028, line: 1, col: 1, record: 4294967295, detail: "…" })`.
pub fn debugFirst(a: Allocator, diags: []const format.Diagnostic) Allocator.Error![]const u8 {
    if (diags.len == 0) return "None";
    const d = diags[0];
    assert(d.line >= 1);
    return std.fmt.allocPrint(
        a,
        "Some(Diagnostic {{ code: {s}, line: {d}, col: {d}, record: {d}, detail: \"{s}\" }})",
        .{ @tagName(d.code), d.line, d.col, d.record, d.detail },
    );
}

/// One package's lock row: its package kind, name, source kind word, resolution and hash.
pub const Row = struct {
    ty: pk.Kind,
    name: []const u8,
    kind: []const u8,
    resolved: []const u8,
    hash: []const u8,
};

/// Sets package `r.name`'s row (appended when missing; a row of another kind for the same
/// name is dropped first).
pub fn setRow(a: Allocator, l: *Locked, r: Row) Allocator.Error!void {
    assert(r.name.len > 0);
    assert(r.hash.len == 64);
    const ty = r.ty.word();
    if (findPackage(l, r.name)) |k| if (!std.mem.eql(u8, l.rows.items(.ty)[k], ty)) dropRow(l, k);
    try l.set(a, .{
        .ty = ty,
        .name = r.name,
        .kind = r.kind,
        .resolved = r.resolved,
        .hash = r.hash,
    });
    assert(l.find(ty, r.name) != null);
}

/// The row of package `name` whatever its kind.
pub fn findPackage(l: *const Locked, name: []const u8) ?usize {
    assert(name.len > 0);
    for (std.enums.values(pk.Kind)) |k| if (l.find(k.word(), name)) |r| return r;
    return null;
}

/// Keeps the rows for which `keep[r]` holds, in order.
pub fn select(l: *Locked, keep: []const bool) void {
    assert(keep.len == l.rows.len);
    var w: usize = 0;
    for (keep, 0..) |k, r| {
        if (!k) continue;
        l.rows.set(w, l.rows.get(r));
        w += 1;
    }
    l.rows.shrinkRetainingCapacity(w);
    assert(l.rows.len == w);
}

/// Drops row `r`.
pub fn dropRow(l: *Locked, r: usize) void {
    assert(r < l.rows.len);
    const before = l.rows.len;
    l.rows.orderedRemove(r);
    assert(l.rows.len + 1 == before);
}

/// Writes the lockfile sorted by (type, name); an empty lock deletes the file. Null, or the
/// error text.
pub fn write(
    ctx: *const pk.Context,
    a: Allocator,
    path: []const u8,
    l: *Locked,
) Allocator.Error!?[]const u8 {
    assert(path.len > 0);
    if (l.rows.len == 0) {
        std.Io.Dir.cwd().deleteFile(ctx.io, path) catch |e| switch (e) {
            error.FileNotFound => {},
            else => return platform.osText(e),
        };
        return null;
    }
    const text = try l.write(a);
    assert(std.mem.startsWith(u8, text, "schemify 1 lock\n"));
    return platform.fs.writeAtomic(ctx.io, a, path, text);
}
