//! One listing outside a signed index: the `packages/<name>` file of the index repository (one
//! entry block, no header, no signature) → a checked `Entry`, and a local preview index → an
//! `Index` read without its signature, which the overlay shows but never installs from.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const signed = @import("../signed/signed.zig");
const store = @import("store.zig");
const Error = store.Error;
const Refused = store.Refused;

/// The key id of a preview index: no store key has it, so a preview never verifies.
pub const PREVIEW_KEY: u8 = 0;

/// The header `entryFile` wraps an entry block in; its lines are subtracted from every
/// error's line.
const HEAD = "schemify-index 1\nserial 1\npublished 2000-01-01\nexpires 9999-12-31\n";
const HEAD_LINES = 4;
const ZEROS: [128]u8 = @splat('0');
const ENTRY_MAX = store.TEXT_MAX / store.ENTRIES_MAX * 4;

comptime {
    assert(std.mem.count(u8, HEAD, "\n") == HEAD_LINES);
    assert(ENTRY_MAX == 16 << 10);
}

/// Reads a `packages/<name>` file: exactly one entry block, every line as the index holds
/// it, with errors numbered from the file's own first line.
pub fn entryFile(a: Allocator, text: []const u8, out: *Error) Refused!store.Entry {
    if (text.len > ENTRY_MAX or !std.mem.startsWith(u8, text, "entry ")) {
        return store.bad(out, 1, "entry <name>, at most 16 KiB");
    }
    const whole = try std.mem.concat(a, u8, &.{
        HEAD, text, "key 0\nsignature ", &ZEROS, "\n",
    });
    const p = store.parse(a, whole, out) catch |e| {
        if (e == error.Refused and out.* == .malformed) {
            out.malformed.line = @max(out.malformed.line -| HEAD_LINES, 1);
        }
        return e;
    };
    if (p.index.entries.len == 0) return store.bad(out, 1, "entry <name>");
    assert(p.index.key == PREVIEW_KEY);
    const entry = p.index.entries[0];
    assert(entry.releases.len > 0);
    // The parser read a block; anything after it (a second entry, a `revoked` line) is the
    // first line past the block.
    const block = try store.entryTextAlloc(a, &entry);
    if (!std.mem.eql(u8, block, text)) {
        const line: u32 = if (std.mem.startsWith(u8, text, block))
            @intCast(std.mem.count(u8, block, "\n") + 1)
        else
            1;
        return store.bad(out, line, "one entry block, nothing after it");
    }
    return entry;
}

/// A preview index listing `entries` (names ascending), signed by nobody: `PREVIEW_KEY`
/// and a zero signature, so only `readPreview` reads it.
pub fn previewText(a: Allocator, entries: []const store.Entry) Allocator.Error![]u8 {
    assert(entries.len > 0);
    assert(entries.len <= store.ENTRIES_MAX);
    for (entries[1..], entries[0 .. entries.len - 1]) |e, last| {
        assert(std.mem.order(u8, last.name, e.name) == .lt);
    }
    const index: store.Index = .{
        .serial = 1,
        .published_day = 0,
        .expires_day = signed.day_max,
        .entries = entries,
        .revoked = &.{},
        .key = PREVIEW_KEY,
    };
    var w: std.Io.Writer.Allocating = .init(a);
    store.body(&index, &w.writer) catch return error.OutOfMemory;
    w.writer.print("signature {s}\n", .{&ZEROS}) catch return error.OutOfMemory;
    return w.written();
}

/// Reads a preview index **without checking its signature** (`schemify plugin preview`
/// only); a text not keyed `PREVIEW_KEY` is refused, so a real index never enters
/// unchecked through this door.
pub fn readPreview(a: Allocator, text: []const u8, out: *Error) Refused!store.Index {
    if (text.len > store.TEXT_MAX) return store.bad(out, 1, "an index of at most 4 MiB");
    const p = try store.parse(a, text, out);
    assert(p.body.len < text.len);
    if (p.index.key != PREVIEW_KEY) return store.fail(out, .{ .unknown_key = p.index.key });
    assert(p.index.key == PREVIEW_KEY);
    return p.index;
}
