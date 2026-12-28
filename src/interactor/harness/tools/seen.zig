//! What the agent last read of each file, as a hash: a block of lines or a whole file it stages is
//! written from that. `note` after a read and after a stage of its own, `moved` before a stage. A
//! file it never read, or that nobody changed, has not moved.
//!
//! Of a design document only the blocks count (bodies, code, prose: the `|` lines): a device the
//! person moved is no reason to read a model again.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Harness = @import("call.zig").Harness;

/// The hash last read by absolute path (`gpa`-owned).
pub const Seen = std.StringHashMapUnmanaged(u64);

/// The agent knows `text` of the file at `abs`.
pub fn note(h: *Harness, abs: []const u8, text: []const u8) Allocator.Error!void {
    std.debug.assert(std.fs.path.isAbsolute(abs));
    const e = try h.seen.getOrPut(h.gpa, abs);
    if (!e.found_existing) {
        e.value_ptr.* = 0;
        e.key_ptr.* = h.gpa.dupe(u8, abs) catch |err| {
            _ = h.seen.remove(abs);
            return err;
        };
    }
    e.value_ptr.* = hashOf(abs, text);
}

/// Whether the file at `abs`, now `text`, is another than the agent read.
pub fn moved(h: *const Harness, abs: []const u8, text: []const u8) bool {
    const was = h.seen.get(abs) orelse return false;
    return was != hashOf(abs, text);
}

/// Forgets everything.
pub fn deinit(h: *Harness) void {
    var it = h.seen.keyIterator();
    while (it.next()) |k| h.gpa.free(k.*);
    h.seen.deinit(h.gpa);
}

fn hashOf(abs: []const u8, text: []const u8) u64 {
    const design = for ([_][]const u8{ ".shcomp", ".shbench", ".shprim" }) |x| {
        if (std.mem.endsWith(u8, abs, x)) break true;
    } else false;
    if (!design) return std.hash.Wyhash.hash(0, text);
    var h: std.hash.Wyhash = .init(0);
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |l| {
        const t = std.mem.trimStart(u8, l, " \t");
        if (!std.mem.startsWith(u8, t, "|")) continue;
        h.update(t);
        h.update("\n");
    }
    return h.final();
}

test "a design's blocks count, any other file counts whole" {
    const t = std.testing;
    const a = "schemify 1 shprim\nbody va\n  | x\n";
    try t.expectEqual(hashOf("/p/a.shprim", a), hashOf("/p/a.shprim", "pin p in 0 0\n" ++ a));
    try t.expect(hashOf("/p/a.shprim", a) != hashOf("/p/a.shprim", "body va\n  | y\n"));
    try t.expect(hashOf("/p/a.va", a) != hashOf("/p/a.va", "pin p in 0 0\n" ++ a));
}
