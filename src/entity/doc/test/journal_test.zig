//! The journal: a crash at every request reproduces the document, depths, labels and dirtiness; a
//! torn tail recovers a prefix; discard keeps history; edits between save and saved stay
//! recoverable; a file changed outside replays the tail; drawn ids are journaled as applied; a long
//! journal compacts on save; garbage compaction leaves the document unchanged; `extend` joins the
//! last commit's record.

const std = @import("std");
const builtin = @import("builtin");
const format = @import("../../format/format.zig");
const doc = @import("../doc.zig");
const common = @import("common.zig");
const disk_mod = @import("disk.zig");
const gpa = common.gpa;
const Disk = disk_mod.Disk;
const Op = doc.Op;
const Outcome = doc.requests.Outcome;
const Project = doc.project.Project;

test "replay after a crash at every request equals the pre crash state" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var offers: u32 = 0;
    var saved_files: u32 = 0;
    var redo_states: u32 = 0;
    var unhashed_crashes: u32 = 0;
    for (0..24) |seed| {
        _ = arena.reset(.retain_capacity);
        const ar = arena.allocator();
        const snaps = try disk_mod.session(ar, seed, 70, true);
        for (snaps) |s| {
            var r = try disk_mod.reopen(s.disk);
            defer r.p.deinit(gpa);
            const unhashed = std.mem.indexOf(u8, s.disk.journal, "base xxxx") != null;
            try std.testing.expectEqual(unhashed, r.recovery == .diverged);
            unhashed_crashes += @intFromBool(unhashed);
            offers += @intFromBool(r.recovery == .offer);
            saved_files += @intFromBool(!std.mem.eql(u8, s.disk.file, common.SEED_DOC));
            redo_states += @intFromBool(s.history[1] > 0);
            try std.testing.expectEqualStrings(s.state, try disk_mod.canon(ar, &r.p, r.h));
            const want: [2]usize = if (unhashed) .{ s.history[0], 0 } else s.history;
            try std.testing.expectEqual(want, r.p.historyLen(r.h));
            var labels: std.ArrayList([]const u8) = .empty;
            defer labels.deinit(gpa);
            try r.p.undoLabels(gpa, r.h, &labels);
            try std.testing.expectEqual(s.labels.len, labels.items.len);
            for (s.labels, labels.items) |a, b| try std.testing.expectEqualStrings(a, b);
            try std.testing.expectEqual(s.dirty, r.p.isDirty(r.h));
            while (try common.runOn(&r.p, ar, r.h, .undo) == .undone) {}
            try std.testing.expectEqualStrings(common.SEED_DOC, try disk_mod.canon(ar, &r.p, r.h));
        }
    }
    try std.testing.expect(offers > 200);
    try std.testing.expect(saved_files > 200);
    try std.testing.expect(redo_states > 100);
    try std.testing.expect(unhashed_crashes > 10);
}

test "a torn journal tail recovers a prefix of the session" {
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    for (100..108) |seed| {
        _ = arena.reset(.retain_capacity);
        const ar = arena.allocator();
        const snaps = try disk_mod.session(ar, seed, 50, false);
        const full = snaps[snaps.len - 1].disk.journal;
        var m: common.Mix = .{ .s = seed };
        for (0..120) |_| {
            const cut = m.below(full.len + 1);
            var k: usize = 0;
            for (snaps, 0..) |s, i| if (s.disk.journal.len <= cut) {
                k = i;
            };
            var r = try disk_mod.reopen(.{ .file = common.SEED_DOC, .journal = full[0..cut] });
            defer r.p.deinit(gpa);
            const got = try disk_mod.canon(ar, &r.p, r.h);
            const ok = std.mem.eql(u8, got, snaps[k].state) or
                (k + 1 < snaps.len and std.mem.eql(u8, got, snaps[k + 1].state));
            try std.testing.expect(ok);
        }
    }
}

fn insWire(ar: std.mem.Allocator, id: []const u8, y: []const u8) !doc.requests.Edit {
    return common.tx(
        ar,
        &.{.{ .insert = .{ .rec = try common.rec(ar, .wire, &.{ id, "0", y, "10", y }) } }},
    );
}

fn saveTo(f: *common.Fixture, d: *Disk) ![]const u8 {
    const bytes = (try f.p.save(gpa, f.h)).?;
    defer gpa.free(bytes);
    d.file = try f.ar().dupe(u8, bytes);
    try f.p.saved(gpa, f.h, bytes);
    return d.file;
}

test "discarding recovery keeps history and rewrites the journal" {
    var f = try common.Fixture.open(common.SEED_DOC, "cell.shcomp");
    defer f.deinit();
    const ar = f.ar();
    var d: Disk = .{ .file = common.SEED_DOC };
    try std.testing.expect(try f.run(try insWire(ar, "aaaaaa", "0")) == .committed);
    const saved_bytes = try saveTo(&f, &d);
    try std.testing.expect(try f.run(try insWire(ar, "bbbbbb", "0")) == .committed);
    try d.sync(ar, &f.p, f.h);
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    defer diags.deinit(gpa);
    var p = try Project.init(gpa, null, null, 1, &diags);
    defer p.deinit(gpa);
    const o = try p.open(gpa, "", "cell.shcomp", d.file, d.journal, &diags);
    gpa.free(o.diags);
    try std.testing.expectEqual(doc.open.Recovery{ .offer = 1 }, o.recovery);
    try std.testing.expectEqual([2]usize{ 1, 0 }, p.historyLen(o.handle));
    try std.testing.expectError(error.E044, p.save(gpa, o.handle));
    try p.discardRecovery(gpa, o.handle);
    try std.testing.expectEqualStrings(saved_bytes, try disk_mod.canon(ar, &p, o.handle));
    try std.testing.expect(!p.isDirty(o.handle));
    const w = (try p.takeJournal(gpa, o.handle)).?;
    defer gpa.free(w.text);
    try std.testing.expect(w.rewrite);
    const again = try p.open(gpa, "", "again.shcomp", d.file, w.text, &diags);
    gpa.free(again.diags);
    try std.testing.expectEqual(doc.open.Recovery.none, again.recovery);
    try std.testing.expectEqual([2]usize{ 1, 0 }, p.historyLen(again.handle));
    try std.testing.expect(try common.runOn(&p, ar, again.handle, .undo) == .undone);
    try std.testing.expectEqualStrings(common.SEED_DOC, try disk_mod.canon(ar, &p, again.handle));
}

test "edits between save and saved stay dirty and recoverable" {
    for ([_]bool{ false, true }) |undo_below| {
        var f = try common.Fixture.open(common.SEED_DOC, "cell.shcomp");
        defer f.deinit();
        const ar = f.ar();
        var d: Disk = .{ .file = common.SEED_DOC };
        try std.testing.expect(try f.run(try insWire(ar, "aaaaaa", "0")) == .committed);
        const bytes = (try f.p.save(gpa, f.h)).?;
        defer gpa.free(bytes);
        if (undo_below) try std.testing.expect(try f.run(.undo) == .undone);
        try std.testing.expect(try f.run(try insWire(ar, "bbbbbb", "0")) == .committed);
        d.file = try ar.dupe(u8, bytes);
        try f.p.saved(gpa, f.h, bytes);
        try d.sync(ar, &f.p, f.h);
        try std.testing.expect(f.p.isDirty(f.h));
        var r = try disk_mod.reopen(d);
        defer r.p.deinit(gpa);
        try std.testing.expect(r.recovery == .offer);
        try std.testing.expectEqualStrings(try f.canon(), try disk_mod.canon(ar, &r.p, r.h));
        while (f.p.isDirty(f.h)) try std.testing.expect(try f.run(.undo) == .undone);
        try std.testing.expectEqualStrings(bytes, try f.canon());
    }
}

test "a file changed outside replays the tail onto it" {
    var f = try common.Fixture.open(common.SEED_DOC, "cell.shcomp");
    defer f.deinit();
    const ar = f.ar();
    var d: Disk = .{ .file = common.SEED_DOC };
    try std.testing.expect(try f.run(try insWire(ar, "aaaaaa", "0")) == .committed);
    try std.testing.expect(try f.run(try insWire(ar, "bbbbbb", "5")) == .committed);
    try d.sync(ar, &f.p, f.h);
    const external = common.SEED_DOC ++ "\nwire bbbbbb 0 9 10 9\n";
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    defer diags.deinit(gpa);
    var q = try Project.init(gpa, null, null, 1, &diags);
    defer q.deinit(gpa);
    const o = try q.open(gpa, "", "cell.shcomp", external, d.journal, &diags);
    gpa.free(o.diags);
    try std.testing.expectEqual(doc.open.Recovery{ .diverged = 2 }, o.recovery);
    const del: Op = .{ .delete = .{ .kind = .wire, .key = "bbbbbb" } };
    try std.testing.expectEqual(
        Outcome{ .refused = .E044 },
        try common.runOn(&q, ar, o.handle, try common.tx(ar, &.{del})),
    );
    try std.testing.expectEqual([2]u32{ 1, 1 }, try q.recover(gpa, o.handle));
    try std.testing.expectEqual(2, q.doc(o.handle).?.wires.len);
    try std.testing.expect(q.isDirty(o.handle));
    const w = (try q.takeJournal(gpa, o.handle)).?;
    defer gpa.free(w.text);
    try std.testing.expect(w.rewrite);
    const r = try q.open(gpa, "", "re.shcomp", external, w.text, &diags);
    gpa.free(r.diags);
    try std.testing.expectEqual(doc.open.Recovery{ .offer = 1 }, r.recovery);
}

test "fresh ids and snapped values are journaled as applied" {
    var f = try common.Fixture.open(common.SEED_DOC, "cell.shcomp");
    defer f.deinit();
    const ar = f.ar();
    const w = try common.rec(ar, .wire, &.{ doc.NEW_ID, "0", "0", "10", "0" });
    try std.testing.expect(try f.run(try common.tx(
        ar,
        &.{.{ .insert = .{ .rec = w } }},
    )) == .committed);
    const id = try f.d().wires.items(.id)[0].dupe(ar, &f.d().strings);
    try std.testing.expect(!std.mem.eql(u8, id, doc.NEW_ID));
    const j = (try f.p.takeJournal(gpa, f.h)).?;
    defer gpa.free(j.text);
    const want = try std.fmt.allocPrint(ar, "insert wire {s} 0 0 10 0", .{id});
    try std.testing.expect(std.mem.indexOf(u8, j.text, want) != null);
    var r = try disk_mod.reopen(.{ .file = common.SEED_DOC, .journal = j.text });
    defer r.p.deinit(gpa);
    try std.testing.expectEqualStrings(try f.canon(), try disk_mod.canon(ar, &r.p, r.h));
}

test "extend joins the last commit and its journal record" {
    var f = try common.Fixture.open(common.SEED_DOC, "cell.shcomp");
    defer f.deinit();
    const ar = f.ar();
    var d: Disk = .{ .file = common.SEED_DOC };
    const original = try f.canon();
    const V = struct {
        fn op(a: std.mem.Allocator, name: []const u8, v: []const u8) !Op {
            return .{ .insert = .{ .rec = try common.rec(a, .@"var", &.{ name, v }) } };
        }
    };
    const seq = (try f.run(try common.tx(ar, &.{try V.op(ar, "a", "1")}))).committed;
    try std.testing.expectEqual(
        Outcome{ .committed = seq },
        try f.run(.{ .extend = .{ .seq = seq, .ops = &.{try V.op(ar, "b", "2")} } }),
    );
    try d.sync(ar, &f.p, f.h);
    var words: usize = 0;
    var it = std.mem.splitScalar(u8, d.journal, '\n');
    while (it.next()) |l| {
        if (std.mem.startsWith(
            u8,
            l,
            "undo ",
        ) or std.mem.startsWith(u8, l, "redo ")) return error.UnexpectedRecord;
        if (std.mem.startsWith(u8, l, "tx ")) words += 1;
    }
    try std.testing.expectEqual(1, words);
    try std.testing.expectEqual([2]usize{ 1, 0 }, f.p.historyLen(f.h));
    const extended = try f.canon();
    try std.testing.expect(std.mem.indexOf(u8, extended, "var a 1") != null);
    try std.testing.expect(std.mem.indexOf(u8, extended, "var b 2") != null);
    var r1 = try disk_mod.reopen(d);
    defer r1.p.deinit(gpa);
    try std.testing.expectEqualStrings(extended, try disk_mod.canon(ar, &r1.p, r1.h));
    try std.testing.expectEqual(
        Outcome{ .committed = seq },
        try f.run(.{ .extend = .{ .seq = seq, .ops = &.{try V.op(ar, "c", "3")} } }),
    );
    try d.sync(ar, &f.p, f.h);
    var r2 = try disk_mod.reopen(d);
    defer r2.p.deinit(gpa);
    try std.testing.expectEqualStrings(try f.canon(), try disk_mod.canon(ar, &r2.p, r2.h));
    try std.testing.expect(try f.run(.undo) == .undone);
    try std.testing.expectEqualStrings(original, try f.canon());
    const refused: Outcome = .{ .refused = .E040 };
    try std.testing.expectEqual(
        refused,
        try f.run(.{ .extend = .{ .seq = seq, .ops = &.{try V.op(ar, "d", "4")} } }),
    );
    try std.testing.expect(try f.run(.redo) == .redone);
    try std.testing.expectEqual(
        refused,
        try f.run(.{ .extend = .{ .seq = seq + 1, .ops = &.{try V.op(ar, "d", "4")} } }),
    );
    try std.testing.expect(std.mem.indexOf(u8, try f.canon(), "var d") == null);
}

test "edit garbage is compacted without changing the document" {
    if (builtin.mode == .debug) return error.SkipZigTest; // 40,000 commits; the ReleaseSafe run has it
    const ota = try common.fixture("ota5t.shcomp");
    defer gpa.free(ota);
    var f = try common.Fixture.open(ota, "ota5t.shcomp");
    defer f.deinit();
    const COMMITS = 40_000;
    var in_commits: u32 = 0;
    var in_steps: u32 = 0;
    for (0..COMMITS) |i| {
        _ = f.arena.reset(.retain_capacity);
        const ar = f.ar();
        const v = try std.fmt.allocPrint(ar, "{d}", .{i % 7});
        const op: Op = .{ .set_attr = .{
            .target = .{ .kind = .inst, .key = "0gsrp0" },
            .key = "W",
            .values = try doc.record.dupeTexts(ar, &.{v}),
        } };
        const cursor = f.d().cursor();
        const dead = f.d().pool.dead;
        try std.testing.expect(try f.run(try common.tx(ar, &.{op})) == .committed);
        const compacted = f.d().pool.dead < dead;
        try std.testing.expectEqual(compacted, f.d().changesSince(cursor) == null);
        in_commits += @intFromBool(compacted);
        if (i < COMMITS / 4) {
            try std.testing.expect(!compacted);
            const c2 = f.d().cursor();
            const rebuilt = try f.p.idleStep(gpa, f.h, 1 << 17);
            const broke = f.d().changesSince(c2) == null;
            try std.testing.expectEqual(broke, rebuilt != null and rebuilt.?.eql(f.h));
            in_steps += @intFromBool(broke);
        }
        try std.testing.expect(f.d().pool.dead < 4 << 16);
    }
    try std.testing.expect(in_steps > 0);
    try std.testing.expect(in_commits > 0);
    const ar = f.ar();
    const expected = try std.mem.replaceOwned(
        u8,
        ar,
        ota,
        "  name M1\n  W Wp\n",
        try std.fmt.allocPrint(ar, "  name M1\n  W {d}\n", .{(COMMITS - 1) % 7}),
    );
    try std.testing.expectEqualStrings(expected, try f.canon());
    while (try f.run(.undo) == .undone) {}
    try std.testing.expectEqualStrings(ota, try f.canon());
}

fn syncList(p: *Project, h: doc.open.DocHandle, j: *std.ArrayList(u8)) !void {
    const w = (try p.takeJournal(gpa, h)) orelse return;
    defer gpa.free(w.text);
    if (w.rewrite) j.clearRetainingCapacity();
    try j.appendSlice(gpa, w.text);
}

test "a long journal is compacted on save" {
    if (builtin.mode == .debug) return error.SkipZigTest; // 65,537 commits; the ReleaseSafe run has it
    var f = try common.Fixture.open(common.SEED_DOC, "cell.shcomp");
    defer f.deinit();
    var j: std.ArrayList(u8) = .empty;
    defer j.deinit(gpa);
    const n = (1 << 16) + 1;
    for (0..n) |i| {
        _ = f.arena.reset(.retain_capacity);
        const ar = f.ar();
        const v = try std.fmt.allocPrint(ar, "{d}", .{i});
        const op: Op = .{ .set_attr = .{
            .target = .header,
            .key = "doc",
            .values = try doc.record.dupeTexts(ar, &.{v}),
        } };
        try std.testing.expect(try f.run(try common.tx(ar, &.{op})) == .committed);
        if (i % 4096 == 0) try syncList(&f.p, f.h, &j);
    }
    try syncList(&f.p, f.h, &j);
    try std.testing.expectEqual(1 << 16, f.p.historyLen(f.h)[0]);
    const before = j.items.len;
    var d: Disk = .{ .file = common.SEED_DOC };
    _ = try saveTo(&f, &d);
    try syncList(&f.p, f.h, &j);
    try std.testing.expect(j.items.len < before / 8);
    try std.testing.expectEqual([2]usize{ 1 << 12, 0 }, f.p.historyLen(f.h));
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    defer diags.deinit(gpa);
    var q = try Project.init(gpa, null, null, 1, &diags);
    defer q.deinit(gpa);
    const o = try q.open(gpa, "", "cell.shcomp", d.file, j.items, &diags);
    gpa.free(o.diags);
    try std.testing.expectEqual(doc.open.Recovery.none, o.recovery);
    try std.testing.expectEqual([2]usize{ 1 << 12, 0 }, q.historyLen(o.handle));
    try std.testing.expect(try common.runOn(&q, f.ar(), o.handle, .undo) == .undone);
    const want = try std.fmt.allocPrint(f.ar(), "{d}", .{n - 2});
    try std.testing.expectEqualStrings(want, q.doc(o.handle).?.headerValue("doc").?);
}
