//! The per-project PDK store on disk: `.schemify/pdks/INSTALLS`, the version directories and their
//! `STATE`/`ROOT` files, which installs the manifest and the lockfile reference, and what
//! `pdk.remove`/`pdk.prune` may delete. Reads only the store's own small files, never a kit's.
//!
//! `Status` columns are parallel (`installs.len == complete.len`), ≤ `INSTALLS_MAX` rows.
//! Every text and row lives in the caller's arena.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const platform = @import("../platform/platform.zig");
const Res = platform.Res;
const Context = platform.Context;
const recipe_mod = @import("recipe.zig");
const remote = @import("remote.zig");
const RustLines = @import("../../abi/abi.zig").text.RustLines;
const manifest = @import("manifest.zig");
const project_file = @import("../spines/project_file.zig");

/// A `(family, version)` pair: one install.
pub const Fv = struct {
    family: []const u8,
    version: []const u8,

    pub fn eql(x: Fv, y: Fv) bool {
        return std.mem.eql(u8, x.family, y.family) and std.mem.eql(u8, x.version, y.version);
    }

    /// Tuple order: family, then version (Rust's `(String, String)` ordering).
    pub fn lessThan(_: void, x: Fv, y: Fv) bool {
        return switch (std.mem.order(u8, x.family, y.family)) {
            .lt => true,
            .gt => false,
            .eq => std.mem.order(u8, x.version, y.version) == .lt,
        };
    }
};

/// The store, relative to the manifest's directory.
pub const STORE = ".schemify/pdks";
/// The install index: one `<family> <version>` line per install started, sorted.
pub const INDEX = ".schemify/pdks/INSTALLS";
/// Most installs the index tracks.
pub const INSTALLS_MAX = 256;
/// Output lines a failed step keeps.
const TAIL_LINES = 6;

/// What the panel and the commands know about one project's PDKs.
pub const Status = struct {
    /// Installs from the index, sorted, ≤ `INSTALLS_MAX`.
    installs: []const Fv = &.{},
    /// Per install: its `STATE` trims to `ok`.
    complete: std.DynamicBitSetUnmanaged = .{},
    /// Versions the manifest uses, sorted.
    active: []const Fv = &.{},
    /// Versions the lockfile pins, sorted.
    locked: []const Fv = &.{},
    remotes: []const remote.Remote = &.{},
    /// The destinations this user trusts.
    trusted: []const []const u8 = &.{},
    /// Why a file did not read (a broken manifest, `pdks.remote`).
    problem: ?[]const u8 = null,

    /// Whether `fv` is an install whose `STATE` reads `ok`.
    pub fn isComplete(s: *const Status, fv: Fv) bool {
        assert(s.installs.len == s.complete.bit_length);
        for (s.installs, 0..) |x, i| if (x.eql(fv)) return s.complete.isSet(i);
        return false;
    }
};

/// Reads the project's PDK state at absolute `root` and the trust list in `state`.
/// A missing file is an empty table.
pub fn status(
    ctx: *const Context,
    a: Allocator,
    root: []const u8,
    state: ?[]const u8,
) Allocator.Error!Status {
    assert(root.len > 0);
    var s: Status = .{ .installs = try parseIndex(a, try readOr(ctx, a, root, INDEX)) };
    s.complete = try .initEmpty(a, s.installs.len);
    for (s.installs, 0..) |fv, i| {
        const rel = try std.fmt.allocPrint(a, "{s}/STATE", .{try versionDir(a, fv)});
        const st = std.mem.trim(u8, try readOr(ctx, a, root, rel), " \t\r\n\x0b\x0c");
        if (std.mem.eql(u8, st, "ok")) s.complete.set(i);
    }
    const got = try project_file.read(ctx.io, a, root);
    const m: []const u8 = if (got == .ok) got.ok orelse "" else "";
    if (got == .err) s.problem = got.err;
    const lock_path = try std.fs.path.join(a, &.{ root, "schemify.lock" });
    const lock: ?[]const u8 = switch (try platform.fs.read(ctx.io, a, lock_path)) {
        .ok => |b| b,
        .err => null,
    };
    switch (try references(a, m, lock)) {
        .ok => |r| {
            s.active = r.active;
            s.locked = r.locked;
        },
        .err => |e| if (m.len > 0) {
            s.problem = e;
        },
    }
    switch (try remote.parseRemotes(a, try readOr(ctx, a, root, remote.REMOTES))) {
        .ok => |r| s.remotes = r,
        .err => |e| s.problem = e,
    }
    if (state) |d| s.trusted = try remote.parseTrusted(a, try readOr(ctx, a, d, remote.TRUSTED));
    assert(s.installs.len == s.complete.bit_length);
    assert(s.installs.len <= INSTALLS_MAX);
    return s;
}

/// The bytes of `dir/rel`, or "" when it does not read (lossy: Rust reads these as UTF-8
/// text with replacement; the grammars here accept only ASCII, so the bytes are kept).
pub fn readOr(
    ctx: *const Context,
    a: Allocator,
    dir: []const u8,
    rel: []const u8,
) Allocator.Error![]const u8 {
    assert(dir.len > 0);
    const p = try std.fs.path.join(a, &.{ dir, rel });
    return switch (try platform.fs.read(ctx.io, a, p)) {
        .ok => |b| b,
        .err => "",
    };
}

/// `.schemify/pdks/<family>/<version>`; both were checked by the caller.
pub fn versionDir(a: Allocator, fv: Fv) Allocator.Error![]const u8 {
    assert(recipe_mod.recipe(fv.family) != null);
    assert(recipe_mod.validVersion(fv.version));
    return std.fmt.allocPrint(a, STORE ++ "/{s}/{s}", .{ fv.family, fv.version });
}

/// Parses the install index (malformed lines, unknown families and repeats skipped); reads
/// ≤ `2 * INSTALLS_MAX` lines and keeps ≤ `INSTALLS_MAX` rows.
pub fn parseIndex(a: Allocator, src: []const u8) Allocator.Error![]const Fv {
    var rows: std.ArrayList(Fv) = .empty;
    var it = RustLines{ .rest = src };
    var n: usize = 0;
    while (it.next()) |line| : (n += 1) {
        if (n >= INSTALLS_MAX * 2) break;
        var w = std.mem.tokenizeAny(u8, line, " \t\r\x0b\x0c");
        const f = w.next() orelse continue;
        const v = w.next() orelse continue;
        if (w.next() != null) continue;
        const fv: Fv = .{ .family = f, .version = v };
        if (recipe_mod.recipe(f) == null or !recipe_mod.validVersion(v)) continue;
        if (indexOf(rows.items, fv) != null or rows.items.len >= INSTALLS_MAX) continue;
        try rows.append(a, fv);
    }
    assert(rows.items.len <= INSTALLS_MAX);
    return rows.items;
}

/// The install index text, sorted and de-duplicated.
pub fn writeIndex(a: Allocator, rows: []const Fv) Allocator.Error![]const u8 {
    const sorted = try sortedSet(a, rows);
    var t: std.ArrayList(u8) = .empty;
    for (sorted) |fv| try t.print(a, "{s} {s}\n", .{ fv.family, fv.version });
    assert(std.mem.count(u8, t.items, "\n") == sorted.len);
    return t.items;
}

fn sortedSet(a: Allocator, rows: []const Fv) Allocator.Error![]const Fv {
    const v = try a.dupe(Fv, rows);
    std.mem.sort(Fv, v, {}, Fv.lessThan);
    var n: usize = 0;
    for (v) |x| {
        if (n > 0 and v[n - 1].eql(x)) continue;
        v[n] = x;
        n += 1;
    }
    assert(n <= rows.len);
    return v[0..n];
}

/// The `(family, version)` a store path names (`…/.schemify/pdks/F/V/…`), if any.
pub fn storeVersion(path: []const u8) ?Fv {
    const key = ".schemify/pdks/";
    const at = std.mem.indexOf(u8, path, key) orelse return null;
    var seg = std.mem.splitScalar(u8, path[at + key.len ..], '/');
    const f = seg.next() orelse return null;
    const v = seg.next() orelse return null;
    if (recipe_mod.recipe(f) == null or !recipe_mod.validVersion(v)) return null;
    return .{ .family = f, .version = v };
}

/// Versions the manifest uses and the lockfile pins, each sorted and de-duplicated.
pub const Refs = struct { active: []const Fv, locked: []const Fv };

/// The references of a manifest's `lib` records and a lockfile's `locked` rows.
pub fn references(a: Allocator, m: []const u8, lock: ?[]const u8) Allocator.Error!Res(Refs) {
    var active: std.ArrayList(Fv) = .empty;
    var locked: std.ArrayList(Fv) = .empty;
    const mb = switch (try split(a, m, "the project file", "project")) {
        .ok => |b| b,
        .err => |e| return .{ .err = e },
    };
    for (mb) |*b| if (std.mem.eql(u8, b.word, "lib")) {
        if (storeVersion(b.field(2))) |fv| try active.append(a, fv);
    };
    if (lock) |l| {
        const lb = switch (try split(a, l, "schemify.lock", "lock")) {
            .ok => |b| b,
            .err => |e| return .{ .err = e },
        };
        for (lb) |*b| if (std.mem.eql(u8, b.word, "locked")) {
            if (b.fields.len > 3) if (storeVersion(b.fields[3])) |fv| try locked.append(a, fv);
        };
    }
    const r: Refs = .{
        .active = try sortedSet(a, active.items),
        .locked = try sortedSet(a, locked.items),
    };
    assert(r.active.len <= active.items.len);
    return .{ .ok = r };
}

fn split(
    a: Allocator,
    bytes: []const u8,
    what: []const u8,
    kind: []const u8,
) Allocator.Error!Res([]const manifest.Block) {
    if (!std.unicode.utf8ValidateSlice(bytes))
        return .{ .err = try std.fmt.allocPrint(a, "{s}: not UTF-8", .{what}) };
    return switch (try manifest.blocks(a, bytes, kind)) {
        .ok => |b| .{ .ok = b.blocks },
        .err => |e| .{ .err = try std.fmt.allocPrint(a, "{s}: {s}", .{ what, e }) },
    };
}

/// Why `pdk.remove F V` is refused, or null.
pub fn removeRefusal(fv: Fv, active: []const Fv, locked: []const Fv) ?[]const u8 {
    if (indexOf(active, fv) != null) return "active in this project: use another version first";
    if (indexOf(locked, fv) != null) return "pinned by schemify.lock";
    return null;
}

/// Indices of `installs` that `pdk.prune` removes: every install neither active nor locked.
pub fn prunePlan(
    a: Allocator,
    installs: []const Fv,
    active: []const Fv,
    locked: []const Fv,
) Allocator.Error![]const u32 {
    var plan: std.ArrayList(u32) = .empty;
    for (installs, 0..) |fv, i| if (removeRefusal(fv, active, locked) == null) {
        try plan.append(a, @intCast(i));
    };
    for (plan.items) |i| assert(indexOf(active, installs[i]) == null);
    return plan.items;
}

/// The last `TAIL_LINES` non-blank lines of a program's output, each cut to 160 chars.
pub fn tail(a: Allocator, bytes: []const u8) Allocator.Error![]const []const u8 {
    var all: std.ArrayList([]const u8) = .empty;
    var it = RustLines{ .rest = bytes };
    while (it.next()) |l| {
        if (std.mem.trim(u8, l, " \t\r\n\x0b\x0c").len == 0) continue;
        try all.append(a, try cutChars(a, l, 160));
    }
    const from = all.items.len -| TAIL_LINES;
    const out = all.items[from..];
    assert(out.len <= TAIL_LINES);
    return out;
}

/// The first `max` chars of `l`, read as lossy UTF-8 (each invalid byte is U+FFFD).
fn cutChars(a: Allocator, l: []const u8, max: usize) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    var chars: usize = 0;
    while (i < l.len and chars < max) : (chars += 1) {
        const n = std.unicode.utf8ByteSequenceLength(l[i]) catch 0;
        if (n > 0 and i + n <= l.len and std.unicode.utf8ValidateSlice(l[i .. i + n])) {
            try out.appendSlice(a, l[i .. i + n]);
            i += n;
        } else {
            try out.appendSlice(a, "\u{FFFD}");
            i += 1;
        }
    }
    assert(chars <= max);
    return out.items;
}

/// The position of `fv` in `rows`, or null.
pub fn indexOf(rows: []const Fv, fv: Fv) ?usize {
    for (rows, 0..) |x, i| if (x.eql(fv)) return i;
    return null;
}
