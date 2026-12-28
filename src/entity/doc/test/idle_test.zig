//! Idle work: the disk hash is taken in idle steps, not in the commit; a save or quit with idle
//! work pending writes the right bytes; a first journal's history is encoded in idle steps;
//! `openIndexed` reuses the index digest; a commit below the first save starts no journal.

const std = @import("std");
const builtin = @import("builtin");
const format = @import("../../format/format.zig");
const doc = @import("../doc.zig");
const common = @import("common.zig");
const disk_mod = @import("disk.zig");
const gpa = common.gpa;
const Op = doc.Op;
const Project = doc.project.Project;

fn varOp(ar: std.mem.Allocator, name: []const u8) !Op {
    return .{ .insert = .{ .rec = try common.rec(ar, .@"var", &.{ name, "1" }) } };
}

fn commitVar(p: *Project, ar: std.mem.Allocator, h: doc.open.DocHandle, name: []const u8) !void {
    try std.testing.expect(try common.runOn(
        p,
        ar,
        h,
        try common.tx(ar, &.{try varOp(ar, name)}),
    ) == .committed);
}

fn newProject() !Project {
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    defer diags.deinit(gpa);
    return Project.init(gpa, null, null, 7, &diags);
}

test "the disk hash is taken in idle steps not in the commit" {
    var b = try common.Fixture.open(common.SEED_DOC, "cell.shcomp");
    defer b.deinit();
    const ar = b.ar();
    try std.testing.expect(try disk_mod.settle(&b.p, b.h, 7) > 3);
    try std.testing.expect(!b.p.hashPending(b.h));
    try std.testing.expect(!b.p.idlePending(b.h));
    try commitVar(&b.p, ar, b.h, "q");
    try commitVar(&b.p, ar, b.h, "r");
    const want = (try b.p.takeJournal(gpa, b.h)).?;
    defer gpa.free(want.text);
    const sha = doc.index.hex(doc.index.sha256(common.SEED_DOC));
    try std.testing.expect(want.rewrite);
    try std.testing.expect(std.mem.indexOf(
        u8,
        want.text,
        try std.fmt.allocPrint(ar, "base {s}", .{&sha}),
    ) != null);
    var c = try common.Fixture.open(common.SEED_DOC, "cell.shcomp");
    defer c.deinit();
    _ = try c.p.idleStep(gpa, c.h, 7);
    try commitVar(&c.p, ar, c.h, "q");
    try std.testing.expect(c.p.hashPending(c.h));
    var d: disk_mod.Disk = .{ .file = common.SEED_DOC };
    try d.sync(ar, &c.p, c.h);
    try std.testing.expect(std.mem.indexOf(u8, d.journal, &sha) == null);
    try commitVar(&c.p, ar, c.h, "r");
    try d.sync(ar, &c.p, c.h);
    var r = try disk_mod.reopen(d);
    defer r.p.deinit(gpa);
    try std.testing.expectEqual(doc.open.Recovery{ .diverged = 2 }, r.recovery);
    try std.testing.expectEqualStrings(try c.canon(), try disk_mod.canon(ar, &r.p, r.h));
    try std.testing.expectEqual(c.p.historyLen(c.h), r.p.historyLen(r.h));
    _ = try disk_mod.settle(&c.p, c.h, 7);
    const got = (try c.p.takeJournal(gpa, c.h)).?;
    defer gpa.free(got.text);
    try std.testing.expect(got.rewrite);
    try std.testing.expectEqualStrings(want.text, got.text);
    d.journal = got.text;
    var r2 = try disk_mod.reopen(d);
    defer r2.p.deinit(gpa);
    try std.testing.expectEqual(doc.open.Recovery{ .offer = 2 }, r2.recovery);
    var p = try newProject();
    defer p.deinit(gpa);
    const new = try p.create(gpa, "", "fresh.shcomp", .shcomp);
    try std.testing.expect(!p.hashPending(new));
    try std.testing.expect(!p.idlePending(new));
}

fn pendingSession(ota: []const u8, idle: bool) !common.Fixture {
    var f = try common.Fixture.open(ota, "ota5t.shcomp");
    errdefer f.deinit();
    var i: usize = 0;
    while (f.d().pool.dead < 1 << 17) : (i += 1) {
        _ = f.arena.reset(.retain_capacity);
        const ar = f.ar();
        const v = try std.fmt.allocPrint(ar, "{d}", .{i % 7});
        const op: Op = .{ .set_attr = .{
            .target = .{ .kind = .inst, .key = "0gsrp0" },
            .key = "W",
            .values = try doc.record.dupeTexts(ar, &.{v}),
        } };
        try std.testing.expect(try f.run(try common.tx(ar, &.{op})) == .committed);
        try std.testing.expect(i < 1 << 16);
    }
    try std.testing.expect(f.p.hashPending(f.h));
    if (idle) {
        _ = try disk_mod.settle(&f.p, f.h, 1 << 17);
        try std.testing.expectEqual(0, f.d().pool.dead);
    }
    return f;
}

test "a save or quit with idle work pending writes the right bytes" {
    if (builtin.mode == .debug) return error.SkipZigTest; // three long sessions; the ReleaseSafe run has it
    const ota = try common.fixture("ota5t.shcomp");
    defer gpa.free(ota);
    var lazy = try pendingSession(ota, true);
    defer lazy.deinit();
    var busy = try pendingSession(ota, false);
    defer busy.deinit();
    const a = (try lazy.p.save(gpa, lazy.h)).?;
    defer gpa.free(a);
    const b = (try busy.p.save(gpa, busy.h)).?;
    defer gpa.free(b);
    try std.testing.expectEqualStrings(a, b);
    var quit = try pendingSession(ota, false);
    defer quit.deinit();
    try quit.p.settleJournal(gpa, quit.h);
    const want = (try lazy.p.takeJournal(gpa, lazy.h)).?.text;
    defer gpa.free(want);
    const q = (try quit.p.takeJournal(gpa, quit.h)).?.text;
    defer gpa.free(q);
    try std.testing.expectEqualStrings(want, q);
    try lazy.p.saved(gpa, lazy.h, a);
    try busy.p.saved(gpa, busy.h, b);
    const ja = (try lazy.p.takeJournal(gpa, lazy.h)).?;
    defer gpa.free(ja.text);
    const jb = (try busy.p.takeJournal(gpa, busy.h)).?;
    defer gpa.free(jb.text);
    try std.testing.expect(!ja.rewrite);
    try std.testing.expect(jb.rewrite);
    const joined = try std.mem.concat(lazy.ar(), u8, &.{ want, ja.text });
    try std.testing.expectEqualStrings(joined, jb.text);
}

const FirstJournal = struct { file: []u8, journal: doc.sidecar.JournalWrite };

fn firstJournal(idle: bool) !FirstJournal {
    var p = try newProject();
    defer p.deinit(gpa);
    var a = std.heap.ArenaAllocator.init(gpa);
    defer a.deinit();
    const ar = a.allocator();
    const h = try p.create(gpa, "", "fresh.shcomp", .shcomp);
    for (0..300) |i| try commitVar(&p, ar, h, try std.fmt.allocPrint(ar, "v{d}", .{i}));
    const file = (try p.save(gpa, h)).?;
    errdefer gpa.free(file);
    try p.saved(gpa, h, file);
    if (idle) {
        try std.testing.expect(p.idlePending(h));
        try std.testing.expect(try disk_mod.settle(&p, h, 512) > 20);
    }
    try commitVar(&p, ar, h, "v300");
    if (!idle) try p.settleJournal(gpa, h);
    return .{ .file = file, .journal = (try p.takeJournal(gpa, h)).? };
}

test "a first journal encodes its history in idle steps" {
    const lazy = try firstJournal(true);
    defer gpa.free(lazy.file);
    defer gpa.free(lazy.journal.text);
    const busy = try firstJournal(false);
    defer gpa.free(busy.file);
    defer gpa.free(busy.journal.text);
    try std.testing.expect(lazy.journal.rewrite);
    try std.testing.expect(busy.journal.rewrite);
    try std.testing.expectEqualStrings(lazy.journal.text, busy.journal.text);
    var q = try newProject();
    defer q.deinit(gpa);
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    defer diags.deinit(gpa);
    const o = try q.open(gpa, "", "fresh.shcomp", lazy.file, lazy.journal.text, &diags);
    gpa.free(o.diags);
    try std.testing.expectEqual(doc.open.Recovery{ .offer = 1 }, o.recovery);
    try std.testing.expectEqual([2]usize{ 300, 0 }, q.historyLen(o.handle));
    _ = try q.recover(gpa, o.handle);
    var a = std.heap.ArenaAllocator.init(gpa);
    defer a.deinit();
    while (try common.runOn(&q, a.allocator(), o.handle, .undo) == .undone) {}
    try std.testing.expect(std.mem.indexOf(
        u8,
        try disk_mod.canon(a.allocator(), &q, o.handle),
        "var",
    ) == null);
}

test "open indexed matches the journal with the index digest" {
    var a = std.heap.ArenaAllocator.init(gpa);
    defer a.deinit();
    var offers: u32 = 0;
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    defer diags.deinit(gpa);
    var pd: std.ArrayList(doc.index.PathDiag) = .empty;
    defer pd.deinit(gpa);
    for (0..6) |seed| {
        const snaps = try disk_mod.session(a.allocator(), seed, 40, true);
        var i: usize = 0;
        while (i < snaps.len) : (i += 5) {
            const s = snaps[i];
            var p = try Project.init(gpa, null, null, 99, &diags);
            defer p.deinit(gpa);
            _ = try p.indexLibrary(
                gpa,
                "",
                ".",
                &.{.{ .path = "cell.shcomp", .bytes = s.disk.file }},
                &pd,
            );
            const j: ?[]const u8 = if (s.disk.journal.len > 0) s.disk.journal else null;
            const o = try p.openIndexed(
                gpa,
                "",
                "cell.shcomp",
                try gpa.dupe(u8, s.disk.file),
                j,
                &diags,
            );
            gpa.free(o.diags);
            try std.testing.expect(!p.hashPending(o.handle));
            var r = try disk_mod.reopen(s.disk);
            defer r.p.deinit(gpa);
            try std.testing.expectEqual(r.recovery, o.recovery);
            offers += @intFromBool(r.recovery == .offer);
        }
    }
    try std.testing.expect(offers > 0);
    var p = try newProject();
    defer p.deinit(gpa);
    const o = try p.openIndexed(
        gpa,
        "",
        "cell.shcomp",
        try gpa.dupe(u8, common.SEED_DOC),
        null,
        &diags,
    );
    gpa.free(o.diags);
    try std.testing.expect(p.hashPending(o.handle));
}

test "a commit below the first save starts no journal" {
    var p = try newProject();
    defer p.deinit(gpa);
    var a = std.heap.ArenaAllocator.init(gpa);
    defer a.deinit();
    const ar = a.allocator();
    const h = try p.create(gpa, "", "fresh.shcomp", .shcomp);
    try commitVar(&p, ar, h, "a");
    const s1 = (try p.save(gpa, h)).?;
    defer gpa.free(s1);
    try p.saved(gpa, h, s1);
    try std.testing.expect(try common.runOn(&p, ar, h, .undo) == .undone);
    try commitVar(&p, ar, h, "b");
    try std.testing.expectEqual(null, try p.takeJournal(gpa, h));
    try std.testing.expect(p.isDirty(h));
    const file = (try p.save(gpa, h)).?;
    defer gpa.free(file);
    try p.saved(gpa, h, file);
    try commitVar(&p, ar, h, "c");
    try p.settleJournal(gpa, h);
    const j = (try p.takeJournal(gpa, h)).?;
    defer gpa.free(j.text);
    try std.testing.expect(j.rewrite);
    var q = try newProject();
    defer q.deinit(gpa);
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    defer diags.deinit(gpa);
    const o = try q.open(gpa, "", "fresh.shcomp", file, j.text, &diags);
    gpa.free(o.diags);
    try std.testing.expectEqual(doc.open.Recovery{ .offer = 1 }, o.recovery);
    _ = try q.recover(gpa, o.handle);
    try std.testing.expectEqualStrings(
        try disk_mod.canon(ar, &p, h),
        try disk_mod.canon(ar, &q, o.handle),
    );
}
