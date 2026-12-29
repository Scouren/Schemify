//! A library listing (`(relpath, bytes)` pairs the app read) -> the library's rows of the cell
//! index, its content hash and its lock status. Interfaces are the symbol ranks 0-2
//! (`parsePrefix`); a cell that does not parse is indexed without one and reported. Owns nothing;
//! `Cells` owns what is pushed.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const format = @import("../format/format.zig");
const library = @import("library.zig");
const strings_mod = @import("strings.zig");
const changes = @import("changes.zig");
const code_mod = @import("code.zig");
const document = @import("document.zig");
const Sha256 = std.crypto.hash.sha2.Sha256;
const Digest = library.Digest;
const FileKind = format.FileKind;

/// One file of a listing.
pub const File = struct { path: []const u8, bytes: []const u8 };

/// A finding about one file of a listing.
pub const PathDiag = struct { path: []const u8, diag: code_mod.Diag };

/// A file of library row `lib` that cannot be used, or the library itself (`rel` ""), and why, in
/// words for a person.
pub const Problem = struct { lib: u8, rel: []const u8 = "", why: []const u8 };

const SYMBOL_RANK: u8 = 2;

/// Returns the sha256 of `bytes`.
pub fn sha256(bytes: []const u8) Digest {
    var out: Digest = undefined;
    Sha256.hash(bytes, &out, .{});
    assert(out.len == 32);
    return out;
}

/// Returns the lowercase hex of a digest.
pub fn hex(d: Digest) [64]u8 {
    const out = std.fmt.bytesToHex(d, .lower);
    assert(out.len == 64);
    return out;
}

/// The listing's content hash: sha256 over `path ‖ 0x00 ‖ digest` for each file sorted by
/// path bytewise (asserts no path repeats).
pub fn contentHash(
    gpa: Allocator,
    files: []const File,
    digests: []const Digest,
) Allocator.Error!Digest {
    assert(files.len == digests.len);
    const order = try gpa.alloc(u32, files.len);
    defer gpa.free(order);
    for (order, 0..) |*o, i| o.* = @intCast(i);
    const S = struct {
        fn less(f: []const File, a: u32, b: u32) bool {
            return std.mem.order(u8, f[a].path, f[b].path) == .lt;
        }
    };
    std.mem.sort(u32, order, files, S.less);
    var h = Sha256.init(.{});
    for (order, 0..) |o, i| {
        if (i > 0) assert(!std.mem.eql(u8, files[order[i - 1]].path, files[o].path));
        h.update(files[o].path);
        h.update(&.{0});
        h.update(&digests[o]);
    }
    return h.finalResult();
}

/// Splits `relpath` into (dir, stem, kind); null for a non-cell extension or empty stem.
fn splitCellPath(relpath: []const u8) ?struct {
    dir: []const u8,
    stem: []const u8,
    kind: FileKind,
} {
    const slash = std.mem.lastIndexOfScalar(u8, relpath, '/');
    const dir = if (slash) |s| relpath[0..s] else "";
    const file = if (slash) |s| relpath[s + 1 ..] else relpath;
    const dot = std.mem.lastIndexOfScalar(u8, file, '.') orelse return null;
    const stem = file[0..dot];
    const ext = file[dot + 1 ..];
    const kind: FileKind = if (std.mem.eql(
        u8,
        ext,
        "shprim",
    )) .shprim else if (std.mem.eql(u8, ext, "shcomp")) .shcomp else if (std.mem.eql(
        u8,
        ext,
        "shbench",
    )) .shbench else return null;
    assert(std.mem.indexOfScalar(u8, stem, '/') == null);
    assert(stem.len + ext.len + 1 == file.len);
    if (stem.len == 0) return null;
    return .{ .dir = dir, .stem = stem, .kind = kind };
}

/// Replaces library `lib`'s rows of `cells` with the listing's cells; appends findings
/// (`E020` twins, the first parse error of a symbol) to `diags` (paths borrow `files`).
// tidy: allow(too-many-parameters) the index, its arena and origins are separate project fields
pub fn indexCells(
    gpa: Allocator,
    cells: *library.Cells,
    strings: *strings_mod.Strings,
    origins: *changes.Origins,
    lib: u8,
    files: []const File,
    digests: []const Digest,
    diags: *std.ArrayList(PathDiag),
) Allocator.Error!void {
    assert(files.len == digests.len);
    cells.retainNotLib(gpa, lib);
    // (dir, stem) -> the kinds listed so far (a bit per `FileKind`): the twin check is one
    // lookup, not a scan of every row of the library.
    var kinds: std.AutoHashMapUnmanaged(u64, u8) = .empty;
    defer kinds.deinit(gpa);
    try kinds.ensureTotalCapacity(gpa, @intCast(files.len));
    for (files, digests) |f, digest| {
        const sp = splitCellPath(f.path) orelse continue;
        assert(sp.stem.len > 0);
        const dir = try strings.intern(gpa, sp.dir);
        const stem = try strings.intern(gpa, sp.stem);
        const bit = @as(u8, 1) << @intCast(@backingInt(sp.kind));
        const key = (@as(u64, @backingInt(dir)) << 32) | @backingInt(stem);
        const seen = kinds.getOrPutAssumeCapacity(key);
        if (!seen.found_existing) seen.value_ptr.* = 0;
        if (seen.value_ptr.* & ~bit != 0) {
            // tidy: allow(allocation-in-loop) per clashing file: rare
            try diags.append(
                gpa,
                .{
                    .path = f.path,
                    .diag = .{
                        .code = .E020,
                        .line = 0,
                        .detail = "same cell stem with two kinds",
                    },
                },
            );
        }
        seen.value_ptr.* |= bit;
        var iface: ?document.Document = null;
        if (sp.kind != .shbench) iface = try interfaceOf(gpa, f, origins, diags);
        if (sp.kind == .shbench) assert(iface == null); // a bench has no symbol
        errdefer if (iface) |*i| i.deinit(gpa);
        const about = if (sp.kind == .shbench) try aboutBench(gpa, f.bytes, strings) else null;
        try cells.pushRow(
            gpa,
            .{
                .lib = lib,
                .dir = dir,
                .stem = stem,
                .kind = sp.kind,
                .hash = digest,
                .iface = iface,
                .about = about,
            },
        );
    }
    assert(cells.rows.len <= library.CELLS_MAX);
}

fn interfaceOf(
    gpa: Allocator,
    f: File,
    origins: *changes.Origins,
    diags: *std.ArrayList(PathDiag),
) Allocator.Error!?document.Document {
    var pd: std.ArrayList(format.Diagnostic) = .empty;
    defer pd.deinit(gpa);
    var model = format.parsePrefix(gpa, f.bytes, SYMBOL_RANK, &pd) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Invalid => {
            assert(pd.items.len > 0); // a failed parse names its first error
            const d = pd.items[0];
            try diags.append(
                gpa,
                .{
                    .path = f.path,
                    .diag = .{ .code = .fromFormat(d.code), .line = d.line, .detail = d.detail },
                },
            );
            return null;
        },
    };
    defer model.deinit(gpa);
    const doc = try document.Document.fromFormat(gpa, &model, origins.take(), null);
    assert(doc.instances.len == 0);
    return doc;
}

/// The `doc` of a bench's header; null when it has none or does not parse.
fn aboutBench(
    gpa: Allocator,
    bytes: []const u8,
    strings: *strings_mod.Strings,
) Allocator.Error!?strings_mod.Sym {
    var pd: std.ArrayList(format.Diagnostic) = .empty;
    defer pd.deinit(gpa);
    var head = format.parsePrefix(gpa, bytes, 0, &pd) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Invalid => return null, // opening it says what is wrong
    };
    defer head.deinit(gpa);
    const at = head.findAttr(0, "doc") orelse return null;
    return try strings.intern(gpa, head.attrValue(at, 0) orelse return null);
}

/// Returns library `name`'s lock status for content hash `hash`.
pub fn lockStatus(lock: *const library.Locked, name: []const u8, hash: Digest) library.LockStatus {
    assert(name.len > 0);
    const h = hex(hash);
    assert(h.len == 2 * hash.len);
    const r = lock.find("lib", name) orelse return .unlocked;
    const locked = lock.rows.items(.hash)[r];
    if (std.mem.eql(u8, locked, &h)) return .match;
    return .{ .mismatch = locked };
}

test "content hash ignores listing order but not names" {
    const gpa = std.testing.allocator;
    const a = [_]File{
        .{ .path = "a.shcomp", .bytes = "x" },
        .{ .path = "b.shprim", .bytes = "y" },
    };
    const b = [_]File{
        .{ .path = "b.shprim", .bytes = "y" },
        .{ .path = "a.shcomp", .bytes = "x" },
    };
    const c = [_]File{
        .{ .path = "a.shcomp", .bytes = "y" },
        .{ .path = "b.shprim", .bytes = "x" },
    };
    const H = struct {
        fn h(fs: []const File) !Digest {
            var d: [2]Digest = undefined;
            for (fs, 0..) |f, i| d[i] = sha256(f.bytes);
            return contentHash(gpa, fs, &d);
        }
    };
    try std.testing.expectEqual(try H.h(&a), try H.h(&b));
    try std.testing.expect(!std.mem.eql(u8, &try H.h(&a), &try H.h(&c)));
}

test "paths split into dir stem kind" {
    const p = splitCellPath("lib/ota5t.shcomp").?;
    try std.testing.expectEqualStrings("lib", p.dir);
    try std.testing.expectEqualStrings("ota5t", p.stem);
    try std.testing.expectEqual(FileKind.shcomp, p.kind);
    const q = splitCellPath("x.shbench").?;
    try std.testing.expectEqualStrings("", q.dir);
    try std.testing.expectEqual(FileKind.shbench, q.kind);
    try std.testing.expectEqual(null, splitCellPath("README.md"));
    try std.testing.expectEqual(null, splitCellPath(".shprim"));
}

test "sha256 matches NIST vectors and incremental equals one-shot" {
    const abc = hex(sha256("abc"));
    try std.testing.expectEqualStrings(
        "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad",
        &abc,
    );
    const e = hex(sha256(""));
    try std.testing.expectEqualStrings(
        "e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855",
        &e,
    );
    const long = "abcdbcdecdefdefgefghfghighijhijkijkljklmklmnlmnomnopnopq";
    try std.testing.expectEqualStrings(
        "248d6a61d20638b8e5c026930c3e6039a33ce45964ff2167f6ecedd419db06c1",
        &hex(sha256(long)),
    );
    const one = sha256(long);
    for (0..long.len + 1) |split| {
        var h = Sha256.init(.{});
        h.update(long[0..split]);
        h.update(long[split..]);
        try std.testing.expectEqual(one, h.finalResult());
    }
}
