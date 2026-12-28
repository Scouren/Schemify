//! # Immutable design inputs and content identity
//!
//! An artifact is an immutable byte sequence. A design revision is usually a
//! manifest of several artifacts: the schematic/layout, referenced cells,
//! parameter files, and other inputs that determine its meaning. A top-level
//! filename does not capture this closure. The backend adapter must export a
//! stable snapshot and enumerate every relevant dependency before hashing it.
//!
//! `Digest` identifies content with SHA-256. `Revision` adds a lineage-local ID
//! so two deliberate publications can remain distinct even when their bytes
//! match. `evidence.zig` binds verification to a revision and the independent
//! specification/environment/checker inputs. A digest identifies bytes; it does
//! not prove those bytes were produced by a trusted checker or are a valid design.
//!
//! `hashManifest` defines a small canonical format: a versioned domain marker,
//! an entry count, and sorted entries containing a framed path, content digest,
//! and byte length. Integers are unsigned 64-bit little-endian values. Length
//! framing prevents ambiguous concatenation such as ["ab", "c"] and
//! ["a", "bc"]. Strict path ordering makes the digest independent of directory
//! traversal order. Callers must sort before entering this allocation-free API.
//!
//! Paths are portable logical names, not authority to access the filesystem.
//! They are nonempty UTF-8 relative paths with '/' separators and no empty,
//! '.', or '..' components, backslash, colon, or NUL. Filesystem adapters still
//! enforce their own root, symlink, and snapshot rules; string validation does
//! not establish containment. Names are compared as exact UTF-8 bytes without
//! Unicode normalization. An adapter must choose one spelling consistently.
//!
//! All records own their fixed-size fields. Path/media-type slices are borrowed
//! and only valid while their caller-owned storage remains alive and immutable.
//! Hashing performs no I/O, allocations, or shared mutation. Artifact storage
//! must publish durable bytes before committing a metadata reference; hashing
//! alone provides neither persistence nor an atomic external transaction.
//!
//! ## Choosing the right dependency closure
//!
//! For a pre-layout experiment, the relevant design closure contains canonical
//! SPICE, behavioral views where selected, device dimensions, actual bias
//! bindings, and their includes. The full experiment also identifies models,
//! testbench, scenario, numerical settings, lowering, and measurement definitions
//! through `eda/experiment.zig`. Post-layout additionally needs the exact layout,
//! extraction settings, and extracted network. A hash cannot discover a missing
//! input; adapters must build these closures from what the backend really reads.
//!
//! A component notebook has its own document identity. Rewording a mathematical
//! explanation need not invalidate an unchanged electrical experiment, whereas
//! applying a different width through `eda/component.zig` changes the executable
//! parameters and therefore its inputs. Keep separate content identities for
//! separate meanings. Do not include every workspace file in every verification
//! key, and do not omit executable data merely because it is shown in a document.
//! The core completion gate uses exact target equality; reuse across broader
//! project revisions requires a trusted domain assessment, never relabeling an
//! old report. See `evidence.zig` for this distinction.
//!
//! Standard-library reference: https://ziglang.org/documentation/0.17.1/std/

const std = @import("std");
const ids = @import("ids.zig");

/// SHA-256 content identity. Its bytes are not a signature or authorization.
pub const Digest = struct {
    /// The 32 digest bytes in the SHA-256 algorithm's standard output order.
    bytes: [32]u8,

    /// Hashes exactly `input`; borrows it only until this function returns.
    pub fn hash(input: []const u8) Digest {
        var result: Digest = undefined;
        std.crypto.hash.sha2.Sha256.hash(input, &result.bytes, .{});
        return result;
    }

    /// Tests content identity. This comparison is not a secret-token check.
    pub fn eql(a: Digest, b: Digest) bool {
        return std.mem.eql(u8, &a.bytes, &b.bytes);
    }
};

/// One immutable publication in a design's lineage.
pub const Revision = struct {
    /// Durable identity assigned by the owning design/journal namespace.
    id: ids.RevisionId,
    /// Digest of the canonical manifest of this revision's complete inputs.
    manifest: Digest,

    /// Requires both publication identity and content identity to match.
    pub fn eql(a: Revision, b: Revision) bool {
        return a.id == b.id and a.manifest.eql(b.manifest);
    }
};

/// One logically named input in a design snapshot.
const ManifestEntry = struct {
    /// Borrowed canonical logical path, validated by `hashManifest`.
    path: []const u8,
    /// Hash of the complete bytes represented by this entry.
    content: Digest,
    /// Byte count of the content, included in the canonical manifest.
    byte_length: u64,
};

/// Canonicalization failures; no partial manifest digest is returned.
const ManifestError = error{
    /// A path violates the logical path grammar documented at file scope.
    InvalidPath,
    /// Adjacent entries name the same logical input.
    DuplicatePath,
    /// Entries are not sorted by ascending path bytes.
    UnsortedEntries,
};

/// Hashes a sorted manifest without allocating, changing inputs, or doing I/O.
///
/// Empty manifests have a defined digest, but a domain task may reject them.
/// A caller must separately establish that entries include every dependency.
/// Validation completes before hashing, so input errors return no result.
pub fn hashManifest(entries: []const ManifestEntry) ManifestError!Digest {
    for (entries, 0..) |entry, i| {
        if (!validPath(entry.path)) return error.InvalidPath;
        if (i != 0) {
            switch (std.mem.order(u8, entries[i - 1].path, entry.path)) {
                .lt => {},
                .eq => return error.DuplicatePath,
                .gt => return error.UnsortedEntries,
            }
        }
    }

    var hasher = std.crypto.hash.sha2.Sha256.init(.{});
    hasher.update("eda-harness/manifest/v1\x00");
    hashU64(&hasher, @intCast(entries.len));
    for (entries) |entry| {
        hashU64(&hasher, @intCast(entry.path.len));
        hasher.update(entry.path);
        hasher.update(&entry.content.bytes);
        hashU64(&hasher, entry.byte_length);
    }
    var result: Digest = undefined;
    hasher.final(&result.bytes);
    return result;
}

fn hashU64(hasher: *std.crypto.hash.sha2.Sha256, value: u64) void {
    var bytes: [8]u8 = undefined;
    for (&bytes, 0..) |*byte, i| {
        const shift: u6 = @intCast(i * 8);
        byte.* = @truncate(value >> shift);
    }
    hasher.update(&bytes);
}

fn validPath(path: []const u8) bool {
    if (path.len == 0 or !std.unicode.utf8ValidateSlice(path)) return false;
    if (std.mem.indexOfAny(u8, path, "\\:\x00") != null) return false;
    var parts = std.mem.splitScalar(u8, path, '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, ".."))
            return false;
    }
    return true;
}

test "manifest binds dependency content and length" {
    const original = [_]ManifestEntry{
        .{ .path = "cells/mirror", .content = Digest.hash("cell"), .byte_length = 4 },
        .{ .path = "top/layout", .content = Digest.hash("layout"), .byte_length = 6 },
    };
    const first = try hashManifest(&original);
    try std.testing.expect(first.eql(try hashManifest(&original)));

    var changed = original;
    changed[0].content = Digest.hash("edited cell");
    try std.testing.expect(!first.eql(try hashManifest(&changed)));

    changed = original;
    changed[0].byte_length += 1;
    try std.testing.expect(!first.eql(try hashManifest(&changed)));
}

test "manifest v1 canonical encoding has a stable digest" {
    // Independently derived from the file-level byte-format definition. This
    // fixture protects persisted content identities from accidental format drift.
    const entries = [_]ManifestEntry{
        .{ .path = "a", .content = Digest.hash("x"), .byte_length = 1 },
    };
    const expected = [_]u8{
        0xf6, 0x2f, 0x6a, 0xf6, 0x2c, 0x51, 0xc3, 0x20,
        0xa6, 0x3a, 0x55, 0x5a, 0x07, 0x93, 0x38, 0x47,
        0x5f, 0xcf, 0x66, 0x38, 0x80, 0x60, 0xaf, 0x17,
        0x95, 0x9f, 0x67, 0x0f, 0xde, 0x61, 0x77, 0xa2,
    };
    const actual = try hashManifest(&entries);
    try std.testing.expectEqualSlices(u8, &expected, &actual.bytes);
}

test "manifest rejects ambiguous or noncanonical paths" {
    const digest = Digest.hash("data");
    const bad_paths = [_][]const u8{
        "",     "/abs",    "../escape", "a/../b", "a//b", "a/", "a/./b",
        "a\\b", "C:drive", "a\x00b",    "\xff",
    };
    for (bad_paths) |path| {
        const entries = [_]ManifestEntry{.{ .path = path, .content = digest, .byte_length = 4 }};
        try std.testing.expectError(error.InvalidPath, hashManifest(&entries));
    }
    const repeated = [_]ManifestEntry{
        .{ .path = "a", .content = digest, .byte_length = 4 },
        .{ .path = "a", .content = digest, .byte_length = 4 },
    };
    try std.testing.expectError(error.DuplicatePath, hashManifest(&repeated));
    const unsorted = [_]ManifestEntry{
        .{ .path = "b", .content = digest, .byte_length = 4 },
        .{ .path = "a", .content = digest, .byte_length = 4 },
    };
    try std.testing.expectError(error.UnsortedEntries, hashManifest(&unsorted));
}

test "revision identity is stronger than content equality" {
    const a: Revision = .{ .id = @fromBackingInt(1), .manifest = Digest.hash("same") };
    const b: Revision = .{ .id = @fromBackingInt(2), .manifest = a.manifest };
    try std.testing.expect(!a.eql(b));
}
