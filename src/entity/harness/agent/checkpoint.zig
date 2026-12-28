//! A turn's checkpoint and restore: at a turn's start the app snapshots, per open document, its
//! undo depth and its stage ids; Restore then asks for the reverts that take back what the agent
//! did in the turn and nothing the person did. Per document: every stage newer than the checkpoint
//! is rejected; on top of the undo stack, the agent's entries (label ending in `AGENT_MARK`) are
//! undone down to the first entry the person made, which stops the undo; entries below it are
//! counted (`manual`, `agent_kept`), never undone.
//!
//! Pure: the app reads its documents into `Doc` rows and applies the `Request`s as edit
//! requests. Requests are only reverts (undo, reject). Memory in the caller's `a`.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

/// The suffix of an undo entry the agent's staged change made when accepted.
pub const AGENT_MARK = " (agent)";
/// Documents one checkpoint holds (the editor's open-document cap).
pub const DOCS_MAX = 256;

/// One open document now: its handle, undo labels oldest first, open stage ids.
pub const Doc = struct { handle: u32, labels: []const []const u8, stages: []const u16 };

/// One document at the checkpoint.
const Then = struct { handle: u32, depth: usize, stages: []const u16 };

/// The documents as a turn found them.
pub const Checkpoint = struct {
    docs: []const Then,
    /// The tool door's undo journal length when the turn began (`tools/undo.zig`): Restore
    /// also reverts the settings and accepted files after it. The app sets it after `take`.
    mark: usize = 0,

    /// Snapshots `docs` (copied into `a`).
    pub fn take(a: Allocator, docs: []const Doc) Allocator.Error!Checkpoint {
        assert(docs.len <= DOCS_MAX);
        const out = try a.alloc(Then, docs.len);
        for (docs, out) |d, *o| o.* = .{
            .handle = d.handle,
            .depth = d.labels.len,
            .stages = try a.dupe(u16, d.stages),
        };
        return .{ .docs = out };
    }

    /// The reverts that take back the turn's agent work in `now` (module header).
    pub fn restore(cp: *const Checkpoint, a: Allocator, now: []const Doc) Allocator.Error!Restore {
        assert(now.len <= DOCS_MAX);
        var out: Restore = .{};
        var reqs: std.ArrayList(Request) = .empty;
        for (now) |d| {
            const then = for (cp.docs) |t| {
                if (t.handle == d.handle) break t;
            } else null;
            const old: []const u16 = if (then) |t| t.stages else &.{};
            // Newest first: the agent's stages stand on each other.
            var i = d.stages.len;
            while (i > 0) : (i -= 1) {
                const s = d.stages[i - 1];
                if (std.mem.indexOfScalar(u16, old, s) != null) continue;
                try reqs.append(a, .{ .doc = d.handle, .edit = .{ .reject = s } });
            }
            const t = then orelse continue;
            const newer = d.labels[@min(t.depth, d.labels.len)..];
            var top: usize = 0;
            while (top < newer.len and agent(newer[newer.len - 1 - top])) top += 1;
            const below = newer[0 .. newer.len - top];
            for (below) |l| {
                if (agent(l)) out.agent_kept += 1 else out.manual += 1;
            }
            for (0..top) |_| try reqs.append(a, .{ .doc = d.handle, .edit = .undo });
            assert(below.len == 0 or !agent(below[below.len - 1])); // stops at the person's
        }
        out.requests = reqs.items;
        return out;
    }
};

/// One revert the app applies.
pub const Request = struct { doc: u32, edit: union(enum) { undo, reject: u16 } };

/// What Restore asks the app to apply, and what it kept.
pub const Restore = struct {
    requests: []const Request = &.{},
    /// The person's own entries newer than the checkpoint, kept.
    manual: u32 = 0,
    /// The agent's entries below a person's entry, kept (the undo stops there).
    agent_kept: u32 = 0,
};

fn agent(label: []const u8) bool {
    return std.mem.endsWith(u8, label, AGENT_MARK);
}

// As data: what the agent staged goes, what the person typed stays.
test "a restore never undoes the person's own edits" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = [_][]const u8{"open"};
    const cp = try Checkpoint.take(a, &.{.{ .handle = 1, .labels = &base, .stages = &.{} }});
    // The agent's accepted stage, the person's edit, the agent's accepted stage again.
    const now = [_][]const u8{ "open", "R up (agent)", "edit C", "R more (agent)" };
    const r = try cp.restore(a, &.{.{ .handle = 1, .labels = &now, .stages = &.{} }});
    try std.testing.expectEqual(@as(usize, 1), r.requests.len);
    try std.testing.expectEqual(@as(u32, 1), r.manual);
    try std.testing.expectEqual(@as(u32, 1), r.agent_kept);
    try std.testing.expect(r.requests[0].edit == .undo);
    // A turn with only agent work restores whole: an undo and a reject.
    const kept = [_][]const u8{ "open", "R up (agent)", "edit C" };
    const cp2 = try Checkpoint.take(a, &.{.{ .handle = 1, .labels = &kept, .stages = &.{} }});
    const after = [_][]const u8{ "open", "R up (agent)", "edit C", "R down (agent)" };
    const r2 = try cp2.restore(a, &.{.{ .handle = 1, .labels = &after, .stages = &.{4} }});
    try std.testing.expectEqual(@as(usize, 2), r2.requests.len);
    try std.testing.expectEqual(@as(u16, 4), r2.requests[0].edit.reject);
    try std.testing.expect(r2.requests[1].edit == .undo);
    try std.testing.expectEqual(@as(u32, 0), r2.manual + r2.agent_kept);
    // A document opened in the turn (a new file staged): its stages are rejected.
    const r3 = try cp2.restore(a, &.{.{ .handle = 9, .labels = &.{}, .stages = &.{1} }});
    try std.testing.expectEqual(@as(u16, 1), r3.requests[0].edit.reject);
    // Stages that stand on each other are rejected newest first.
    const r4 = try cp2.restore(a, &.{.{ .handle = 9, .labels = &.{}, .stages = &.{ 1, 2 } }});
    try std.testing.expectEqual(@as(u16, 2), r4.requests[0].edit.reject);
    try std.testing.expectEqual(@as(u16, 1), r4.requests[1].edit.reject);
}
