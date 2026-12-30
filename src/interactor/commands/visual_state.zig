//! The visual diff's state (`visual_cmd.zig` keeps it): what is compared (`Key`), what of it the
//! canvas shows (`View`), the plugins' older versions (`Compare`), and whether the diff is under
//! review or only colours over the document being drawn (`State.quiet`).
//!
//! Memory: the diff, its two documents and the comparisons are `gpa`-owned.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../../entity/doc/doc.zig");
const canvas = @import("../../entity/canvas/canvas.zig");
const OWN = @import("visual_compare.zig").OWN;

const Document = doc.Document;
const DocDiff = doc.docdiff.DocDiff;
const DocHandle = doc.open.DocHandle;

/// How long a pause in the edits of a big drawing is, ms.
const PAUSE_MS = 400;

/// What the canvas shows of the diff.
pub const View = enum(u8) {
    before,
    after,
    diff,

    /// A command suffix (`before`, `after`, `diff`).
    pub fn parse(word: []const u8) ?View {
        return std.meta.stringToEnum(View, word);
    }
};

/// What a diff was built from: equal keys, equal diff.
pub const Key = union(enum) {
    /// Stage `id` of `doc` at edit epoch `epoch`.
    stage: struct { doc: DocHandle, id: u16, epoch: u32 },
    /// Comparison `seq` of `doc` at edit epoch `epoch`.
    compare: struct { doc: DocHandle, seq: u32, epoch: u32 },

    /// The active working document against its disk revision.
    saved: struct { doc: DocHandle, epoch: u32, disk_epoch: u32 },

    pub fn same(a: ?Key, b: ?Key) bool {
        const x = a orelse return b == null;
        const y = b orelse return false;
        return switch (x) {
            .stage => |s| y == .stage and s.doc.eql(y.stage.doc) and s.id == y.stage.id and
                s.epoch == y.stage.epoch,
            .compare => |c| y == .compare and c.doc.eql(y.compare.doc) and
                c.seq == y.compare.seq and c.epoch == y.compare.epoch,
            .saved => |s| y == .saved and s.doc.eql(y.saved.doc) and
                s.epoch == y.saved.epoch and s.disk_epoch == y.saved.disk_epoch,
        };
    }

    /// The same stage or comparison, whatever the edit epoch (the view stays).
    pub fn sameTarget(a: ?Key, b: ?Key) bool {
        const x = a orelse return b == null;
        const y = b orelse return false;
        return switch (x) {
            .stage => |s| y == .stage and s.doc.eql(y.stage.doc) and s.id == y.stage.id,
            .compare => |c| y == .compare and c.doc.eql(y.compare.doc) and c.seq == y.compare.seq,
            .saved => |s| y == .saved and s.doc.eql(y.saved.doc),
        };
    }
};

/// One plugin's older version of an open document (`label`, `old` `gpa`-owned).
pub const Compare = struct { plugin: u32, doc: DocHandle, label: []u8, old: []u8, seq: u32 };

/// The visual diff under review and what it was built from.
pub const State = struct {
    /// What the diff was built from (null: nothing shown).
    key: ?Key = null,
    /// The banner text: the stage's label (`(k/N) label` with several), or the comparison's.
    label: std.ArrayList(u8) = .empty,
    /// The differences, old -> new.
    diff: DocDiff = .{},
    /// The old version the scene draws in `.before` (null: the open document).
    old: ?Document = null,
    /// The new version the scene draws otherwise (null: the open document).
    new: ?Document = null,
    /// What the canvas shows.
    view: View = .diff,
    /// Advances whenever the diff or the view changes (the scene follows it).
    generation: u32 = 0,
    /// The changes list is shown (`diff.list` toggles it).
    list_open: bool = false,
    /// Page of changed source lines shown in the changes list.
    source_page: usize = 0,
    /// Cell whose working version the person asked to review.
    review_saved: ?DocHandle = null,
    /// The staged edit under review: an index into the active document's stages.
    stage_pick: usize = 0,
    /// Scene object of each diff row, and the (scene, diff) generations it is for.
    objs: std.ArrayList(?u32) = .empty,
    objs_for: ?[2]u64 = null,
    /// What the scene shows now (`sceneKey`); null: the active document itself.
    drawn: ?u64 = null,
    compares: std.ArrayList(Compare) = .empty,
    compare_seq: u32 = 0,
    /// The changed objects' primitives recoloured (`visual_draw.tint`) and the colours it
    /// used, `(added, changed)` (the app sets them from the palette's diff layers).
    tint: canvas.Marks = .{},
    tint_colors: [2]u32 = .{ 0x5fbf6aff, 0xe5a33aff },
    /// The person's own comparison: (the active document, the cell compared with).
    peer: ?[2]DocHandle = null,
    /// The person asked for the bar of a plugin's comparison.
    bar: bool = false,
    /// A big drawing was edited since the diff, last at edit epoch `[0]`, `[1]` ms: its colours are
    /// gone until the person pauses.
    late: ?[2]u64 = null,
    /// The diff whose colours lie over the active document's own scene (`overlay`).
    over: ?u32 = null,

    /// Frees everything the state owns.
    pub fn deinit(s: *State, gpa: Allocator) void {
        s.diff.deinit(gpa);
        s.tint.deinit(gpa);
        if (s.old) |*d| d.deinit(gpa);
        if (s.new) |*d| d.deinit(gpa);
        s.label.deinit(gpa);
        s.objs.deinit(gpa);
        for (s.compares.items) |c| freeCompare(gpa, c);
        s.compares.deinit(gpa);
        s.* = undefined;
    }

    /// Takes the tint away (a fresh, unstamped table).
    pub fn clearTint(s: *State, gpa: Allocator) void {
        s.tint.deinit(gpa);
        s.tint = .{};
    }

    /// Whether the diff under review is a staged edit.
    pub fn isStage(s: *const State) bool {
        return if (s.key) |k| k == .stage else false;
    }

    /// Whether the comparison on show is a plugin's.
    pub fn theirs(s: *const State) bool {
        const k = s.key orelse return false;
        if (k != .compare) return false;
        for (s.compares.items) |c| if (c.seq == k.compare.seq) return c.plugin != OWN;
        return false;
    }

    /// Whether the diff is only colours over the document being drawn.
    pub fn quiet(s: *const State) bool {
        return !s.bar and s.theirs();
    }

    /// The `over` there is to be.
    pub fn wanted(s: *const State) ?u32 {
        return if (s.quiet() and s.late == null and s.diff.len() > 0) s.generation else null;
    }

    /// How long until a big drawing is compared again (ms), if it is to be.
    pub fn left(s: *const State, now_ms: u64) ?u32 {
        const at = (s.late orelse return null)[1];
        return @intCast(PAUSE_MS -| (now_ms -| at));
    }

    /// A `drawn` that is no scene's key (`sceneKey`): it is drawn again.
    pub const STALE = 3;
    comptime {
        assert(std.enums.values(View).len <= STALE);
    }

    /// The scene's key: the diff generation and the view.
    pub fn sceneKey(s: *const State) u64 {
        return (@as(u64, s.generation) << 2) | @backingInt(s.view);
    }
};

pub fn freeCompare(gpa: Allocator, c: Compare) void {
    gpa.free(c.label);
    gpa.free(c.old);
}
