//! A simulated disk of file + journal exactly as the app writes them, seeded sessions,
//! crash-and-reopen, idle steps to completion. Everything lives in the caller's arena except the
//! projects reopened (caller deinits).

// tidy: allow-file(allocation-in-loop, missing-reserve, io-call-in-loop) small test inputs
const std = @import("std");
const Allocator = std.mem.Allocator;
const format = @import("../../format/format.zig");
const doc = @import("../doc.zig");
const common = @import("common.zig");
const gpa = common.gpa;
const Project = doc.project.Project;
const DocHandle = doc.open.DocHandle;

pub const Disk = struct {
    file: []const u8,
    journal: []const u8 = "",

    /// Writes what the project hands out (append or rewrite).
    pub fn sync(d: *Disk, ar: Allocator, p: *Project, h: DocHandle) !void {
        const w = (try p.takeJournal(gpa, h)) orelse return;
        defer gpa.free(w.text);
        d.journal = if (w.rewrite) try ar.dupe(u8, w.text) else try std.mem.concat(
            ar,
            u8,
            &.{ d.journal, w.text },
        );
    }
};

pub const Snap = struct {
    disk: Disk,
    state: []const u8,
    history: [2]usize,
    labels: []const []const u8,
    dirty: bool,
};

pub fn snap(ar: Allocator, p: *Project, h: DocHandle, disk: Disk) !Snap {
    var labels: std.ArrayList([]const u8) = .empty;
    var tmp: std.ArrayList([]const u8) = .empty;
    defer tmp.deinit(gpa);
    try p.undoLabels(gpa, h, &tmp);
    for (tmp.items) |l| try labels.append(ar, try ar.dupe(u8, l));
    const c = try p.doc(h).?.canonical(gpa);
    defer gpa.free(c);
    return .{
        .disk = disk,
        .state = try ar.dupe(u8, c),
        .history = p.historyLen(h),
        .labels = labels.items,
        .dirty = p.isDirty(h),
    };
}

/// A seeded session of edits, undo/redo, idle steps and (optionally) saves; one snapshot
/// per request (index 0 = after the open).
pub fn session(ar: Allocator, seed: u64, steps: usize, saves: bool) ![]Snap {
    std.debug.assert(steps > 0);
    var m: common.Mix = .{ .s = seed };
    var f = try common.Fixture.open(common.SEED_DOC, "cell.shcomp");
    defer f.deinit();
    var disk: Disk = .{ .file = common.SEED_DOC };
    var snaps: std.ArrayList(Snap) = .empty;
    try snaps.append(ar, try snap(ar, &f.p, f.h, disk));
    for (0..steps) |step| {
        if (m.below(3) == 0) _ = try f.p.idleStep(gpa, f.h, 1 + m.below(64));
        switch (m.below(10)) {
            0...5 => {
                const n = 1 + m.below(2);
                const ops = try ar.alloc(doc.Op, n);
                for (ops) |*o| o.* = try common.genOp(ar, &m, f.d());
                const label = try std.fmt.allocPrint(ar, "step {d}", .{step});
                _ = try f.run(.{ .tx = .{ .label = label, .ops = ops } });
            },
            6, 7 => _ = try f.run(.undo),
            8 => _ = try f.run(.redo),
            else => if (saves) {
                if (try f.p.save(gpa, f.h)) |bytes| {
                    defer gpa.free(bytes);
                    disk.file = try ar.dupe(u8, bytes);
                    try f.p.saved(gpa, f.h, bytes);
                }
            },
        }
        try disk.sync(ar, &f.p, f.h);
        try snaps.append(ar, try snap(ar, &f.p, f.h, disk));
    }
    return snaps.items;
}

const Reopened = struct { p: Project, h: DocHandle, recovery: doc.open.Recovery };

/// Opens the disk's file with its journal in a fresh project and recovers any offer.
pub fn reopen(disk: Disk) !Reopened {
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    defer diags.deinit(gpa);
    var p = try Project.init(gpa, null, null, 99, &diags);
    errdefer p.deinit(gpa);
    const j: ?[]const u8 = if (disk.journal.len > 0) disk.journal else null;
    const o = try p.open(gpa, "", "cell.shcomp", disk.file, j, &diags);
    gpa.free(o.diags);
    if (o.recovery != .none) _ = try p.recover(gpa, o.handle);
    return .{ .p = p, .h = o.handle, .recovery = o.recovery };
}

/// Runs idle steps until none is pending; returns how many.
pub fn settle(p: *Project, h: DocHandle, budget: usize) !usize {
    var steps: usize = 0;
    while (p.idlePending(h)) : (steps += 1) {
        _ = try p.idleStep(gpa, h, budget);
        std.debug.assert(steps < 1 << 20);
    }
    return steps;
}

pub fn canon(ar: Allocator, p: *const Project, h: DocHandle) ![]const u8 {
    const c = try p.doc(h).?.canonical(gpa);
    defer gpa.free(c);
    return ar.dupe(u8, c);
}
