//! External changes: silent reload; a clean merge keeps local edits dirty and rebases undo
//! (undo-all reaches theirs); dropped local edits; edits below the save point; conflicts block
//! saves and edits until resolved per block; unreadable bytes change nothing; the journal after a
//! merge recovers the merged state.

const std = @import("std");
const format = @import("../../format/format.zig");
const doc = @import("../doc.zig");
const common = @import("common.zig");
const disk_mod = @import("disk.zig");
const gpa = common.gpa;
const Op = doc.Op;
const Outcome = doc.requests.Outcome;
const External = doc.sync.External;
const Allocator = std.mem.Allocator;

fn setAttr(
    ar: Allocator,
    id: []const u8,
    key: []const u8,
    values: []const []const u8,
) !doc.requests.Edit {
    return common.tx(ar, &.{try attrOp(ar, id, key, values)});
}

fn replace1(ar: Allocator, s: []const u8, a: []const u8, b: []const u8) ![]const u8 {
    const i = std.mem.indexOf(u8, s, a).?;
    return std.mem.concat(ar, u8, &.{ s[0..i], b, s[i + a.len ..] });
}

fn theirsW(ar: Allocator, ota: []const u8, v: []const u8) ![]const u8 {
    return replace1(
        ar,
        ota,
        "  name M2\n  W Wp\n",
        try std.fmt.allocPrint(ar, "  name M2\n  W {s}\n", .{v}),
    );
}

fn undoAll(f: *common.Fixture) !void {
    while (try f.run(.undo) == .undone) {}
}

fn ext(f: *common.Fixture, bytes: []const u8) !External {
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    defer diags.deinit(gpa);
    return f.p.externalChange(gpa, f.ar(), f.h, bytes, &diags);
}

fn merge(
    ar: Allocator,
    o: []const u8,
    a: []const u8,
    b: []const u8,
) !struct { text: []const u8, conflicts: u32 } {
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    const x = try format.parse(ar, o, &diags);
    const y = try format.parse(ar, a, &diags);
    const z = try format.parse(ar, b, &diags);
    var out: std.ArrayList(u8) = .empty;
    const n = try format.merge3(ar, &x, &y, &z, &out);
    return .{ .text = out.items, .conflicts = n };
}

const Ota = struct {
    text: []u8,
    fn load() !Ota {
        return .{ .text = try common.fixture("ota5t.shcomp") };
    }
    fn free(o: Ota) void {
        gpa.free(o.text);
    }
};

test "no local edits reload silently" {
    const ota = try Ota.load();
    defer ota.free();
    var f = try common.Fixture.open(ota.text, "ota5t.shcomp");
    defer f.deinit();
    const ar = f.ar();
    try std.testing.expect(try ext(&f, ota.text) == .unchanged);
    const theirs = try theirsW(ar, ota.text, "7");
    try std.testing.expect(try f.run(try setAttr(
        ar,
        "0gsrp0",
        "at",
        &.{ "0", "0", "R0" },
    )) == .committed);
    try std.testing.expect(try f.run(.undo) == .undone);
    try std.testing.expect(try ext(&f, theirs) == .reloaded);
    try std.testing.expectEqualStrings(theirs, try f.canon());
    try std.testing.expectEqual([2]usize{ 0, 0 }, f.p.historyLen(f.h));
    try std.testing.expect(!f.p.isDirty(f.h));
}

test "clean merge keeps local edits dirty and rebases undo" {
    const ota = try Ota.load();
    defer ota.free();
    var f = try common.Fixture.open(ota.text, "ota5t.shcomp");
    defer f.deinit();
    const ar = f.ar();
    try std.testing.expect(try f.run(try setAttr(
        ar,
        "0gsrp0",
        "at",
        &.{ "-70", "-300", "R0" },
    )) == .committed);
    try std.testing.expect(try f.run(try setAttr(ar, "4szjc8", "W", &.{"8"})) == .committed);
    const theirs = try theirsW(ar, ota.text, "7");
    const want = try merge(ar, ota.text, try f.canon(), theirs);
    try std.testing.expectEqual(0, want.conflicts);
    try std.testing.expectEqual(External{ .merged = 0 }, try ext(&f, theirs));
    try std.testing.expectEqualStrings(want.text, try f.canon());
    try std.testing.expect(f.p.isDirty(f.h));
    try std.testing.expectEqual([2]usize{ 2, 0 }, f.p.historyLen(f.h));
    try undoAll(&f);
    try std.testing.expectEqualStrings(theirs, try f.canon());
    try std.testing.expect(!f.p.isDirty(f.h));
    while (try f.run(.redo) == .redone) {}
    try std.testing.expectEqualStrings(want.text, try f.canon());
    const bytes = (try f.p.save(gpa, f.h)).?;
    defer gpa.free(bytes);
    try std.testing.expectEqualStrings(want.text, bytes);
    try f.p.saved(gpa, f.h, bytes);
    try std.testing.expect(!f.p.isDirty(f.h));
}

test "local edits that no longer apply are dropped and the merge still wins" {
    const ota = try Ota.load();
    defer ota.free();
    var f = try common.Fixture.open(ota.text, "ota5t.shcomp");
    defer f.deinit();
    const ar = f.ar();
    const w = try common.rec(ar, .wire, &.{ "aaaaaa", "0", "0", "10", "0" });
    try std.testing.expect(try f.run(try common.tx(
        ar,
        &.{.{ .insert = .{ .rec = w } }},
    )) == .committed);
    const raw = try replace1(ar, ota.text, "label 2ma7xe", "wire aaaaaa 0 5 10 5\n\nlabel 2ma7xe");
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    const theirs = try format.write(ar, &try format.parse(ar, raw, &diags));
    const want = try merge(ar, ota.text, try f.canon(), theirs);
    try std.testing.expectEqual(0, want.conflicts);
    try std.testing.expectEqual(External{ .merged = 1 }, try ext(&f, theirs));
    try std.testing.expectEqualStrings(want.text, try f.canon());
    try undoAll(&f);
    try std.testing.expectEqualStrings(theirs, try f.canon());
}

test "edits below the save point still rebase exactly" {
    const ota = try Ota.load();
    defer ota.free();
    var f = try common.Fixture.open(ota.text, "ota5t.shcomp");
    defer f.deinit();
    const ar = f.ar();
    try std.testing.expect(try f.run(try setAttr(ar, "0gsrp0", "L", &.{"2"})) == .committed);
    const saved = (try f.p.save(gpa, f.h)).?;
    defer gpa.free(saved);
    try f.p.saved(gpa, f.h, saved);
    try std.testing.expect(try f.run(.undo) == .undone);
    try std.testing.expect(try f.run(try setAttr(ar, "4tyd1p", "L", &.{"3"})) == .committed);
    const theirs = try replace1(ar, saved, "  name M2\n  W Wp\n", "  name M2\n  W 9\n");
    const want = try merge(ar, saved, try f.canon(), theirs);
    try std.testing.expectEqual(0, want.conflicts);
    try std.testing.expect(try ext(&f, theirs) == .merged);
    try std.testing.expectEqualStrings(want.text, try f.canon());
    try undoAll(&f);
    try std.testing.expectEqualStrings(theirs, try f.canon());
}

fn attrOp(ar: Allocator, id: []const u8, key: []const u8, values: []const []const u8) !Op {
    return .{ .set_attr = .{
        .target = .{ .kind = .inst, .key = id },
        .key = key,
        .values = try doc.record.dupeTexts(ar, values),
    } };
}

fn labelled(ar: Allocator, label: []const u8, op: Op) !doc.requests.Edit {
    return .{ .tx = .{ .label = label, .ops = try doc.ops.cloneOps(ar, &.{op}) } };
}

test "a rebase keeps the surviving local entries in order and drops only the failing one" {
    const ota = try Ota.load();
    defer ota.free();
    var f = try common.Fixture.open(ota.text, "ota5t.shcomp");
    defer f.deinit();
    const ar = f.ar();
    const del: Op = .{ .delete = .{ .kind = .wire, .key = "0d2k1m" } };
    const a = try labelled(ar, "A", try attrOp(ar, "0gsrp0", "at", &.{ "-70", "-300", "R0" }));
    const c = try labelled(ar, "C", try attrOp(ar, "0gsrp0", "nf", &.{"4"}));
    for ([_]doc.requests.Edit{ a, try labelled(ar, "B", del), c }) |e| {
        try std.testing.expect(try f.run(e) == .committed);
    }
    // Theirs removed the same wire: B cannot replay on their lineage, A and C can.
    const raw = try replace1(ar, ota.text, "wire 0d2k1m -40 -450 100 -450\n", "");
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    const theirs = try format.write(ar, &try format.parse(ar, raw, &diags));
    const want = try merge(ar, ota.text, try f.canon(), theirs);
    try std.testing.expectEqual(0, want.conflicts);
    try std.testing.expectEqual(External{ .merged = 1 }, try ext(&f, theirs));
    try std.testing.expectEqualStrings(want.text, try f.canon());
    var labels: std.ArrayList([]const u8) = .empty;
    try f.p.undoLabels(gpa, f.h, &labels);
    defer labels.deinit(gpa);
    try std.testing.expect(labels.items.len >= 2);
    try std.testing.expectEqualStrings("A", labels.items[0]);
    try std.testing.expectEqualStrings("C", labels.items[1]);
    try undoAll(&f);
    try std.testing.expectEqualStrings(theirs, try f.canon());
}

fn findAttr(d: *const doc.Document, name: []const u8, key: []const u8) []const u8 {
    const s = &d.strings;
    for (d.instances.items(.name), d.instances.items(.attrs)) |n, sp| {
        if (!std.mem.eql(u8, s.get(n), name)) continue;
        return s.get(d.pool.findAttr(s, sp, key).?[0]);
    }
    unreachable;
}

test "conflicts block saves and edits until resolved per block" {
    const ota = try Ota.load();
    defer ota.free();
    for (0..3) |which| {
        var f = try common.Fixture.open(ota.text, "ota5t.shcomp");
        defer f.deinit();
        const ar = f.ar();
        try std.testing.expect(try f.run(try setAttr(ar, "1j446r", "W", &.{"5"})) == .committed);
        try std.testing.expect(try f.run(try setAttr(ar, "0gsrp0", "nf", &.{"4"})) == .committed);
        const theirs = try theirsW(ar, ota.text, "7");
        try std.testing.expectEqual(External{ .conflict = 1 }, try ext(&f, theirs));
        const blocks = f.p.conflicts(f.h).?;
        try std.testing.expect(std.mem.indexOf(u8, blocks[0].ours, "W 5") != null);
        try std.testing.expect(std.mem.indexOf(u8, blocks[0].theirs, "W 7") != null);
        try std.testing.expectError(error.E044, f.p.save(gpa, f.h));
        const del: Op = .{ .delete = .{ .kind = .wire, .key = "0d2k1m" } };
        try std.testing.expectEqual(
            Outcome{ .refused = .E044 },
            try f.run(try common.tx(ar, &.{del})),
        );
        try std.testing.expectEqual(Outcome{ .refused = .E044 }, try f.run(.undo));
        try std.testing.expectError(error.E044, ext(&f, ota.text));
        var diags: std.ArrayList(format.Diagnostic) = .empty;
        defer diags.deinit(gpa);
        try std.testing.expectError(error.E043, f.p.resolveConflicts(gpa, f.h, &.{}, &diags));
        const choice: doc.sync.Choice = switch (which) {
            0 => .ours,
            1 => .theirs,
            else => .{ .text = try replace1(ar, blocks[0].theirs, "W 7", "W 6") },
        };
        const want_w = [_][]const u8{ "5", "7", "6" };
        try std.testing.expect(try f.p.resolveConflicts(gpa, f.h, &.{choice}, &diags) == .merged);
        try std.testing.expect(f.p.conflicts(f.h) == null);
        try std.testing.expectEqualStrings(want_w[which], findAttr(f.d(), "M2", "W"));
        try std.testing.expectEqualStrings("4", findAttr(f.d(), "M1", "nf"));
        const b = (try f.p.save(gpa, f.h)).?;
        gpa.free(b);
        try undoAll(&f);
        try std.testing.expectEqualStrings(theirs, try f.canon());
    }
}

test "unreadable external bytes change nothing" {
    const ota = try Ota.load();
    defer ota.free();
    var f = try common.Fixture.open(ota.text, "ota5t.shcomp");
    defer f.deinit();
    const ar = f.ar();
    try std.testing.expect(try f.run(try setAttr(ar, "1j446r", "W", &.{"5"})) == .committed);
    const before = try f.canon();
    const broken = try std.mem.concat(ar, u8, &.{ ota.text, "<<<<<<< ours\n" });
    try std.testing.expect(try ext(&f, broken) == .unreadable);
    try std.testing.expectEqualStrings(before, try f.canon());
    try std.testing.expectEqual([2]usize{ 1, 0 }, f.p.historyLen(f.h));
}

test "the journal after a merge recovers the merged state" {
    const ota = try Ota.load();
    defer ota.free();
    var f = try common.Fixture.open(ota.text, "ota5t.shcomp");
    defer f.deinit();
    const ar = f.ar();
    try std.testing.expect(try f.run(try setAttr(
        ar,
        "0gsrp0",
        "at",
        &.{ "-70", "-300", "R0" },
    )) == .committed);
    const theirs = try theirsW(ar, ota.text, "7");
    try std.testing.expect(try ext(&f, theirs) == .merged);
    const merged = try f.canon();
    const w = (try f.p.takeJournal(gpa, f.h)).?;
    defer gpa.free(w.text);
    try std.testing.expect(w.rewrite);
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    defer diags.deinit(gpa);
    var q = try doc.project.Project.init(gpa, null, null, 1, &diags);
    defer q.deinit(gpa);
    const o = try q.open(gpa, "", "ota5t.shcomp", theirs, w.text, &diags);
    gpa.free(o.diags);
    try std.testing.expectEqual(doc.open.Recovery{ .offer = 1 }, o.recovery);
    _ = try q.recover(gpa, o.handle);
    try std.testing.expectEqualStrings(merged, try disk_mod.canon(ar, &q, o.handle));
}
