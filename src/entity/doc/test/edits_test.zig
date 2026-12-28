//! Stateful edit tests: random tx/undo/redo/stage/accept/ reject sequences against the naive model,
//! load(save) along the way; ops reported by `applied` replay to the same document; the change log
//! names every row write (a mirror of every table, followed only through the log, equals the
//! tables).

const std = @import("std");
const format = @import("../../format/format.zig");
const doc = @import("../doc.zig");
const common = @import("common.zig");
const Model = @import("model.zig").Model;
const gpa = common.gpa;
const Op = doc.Op;
const Outcome = doc.requests.Outcome;
const Edit = doc.requests.Edit;
const TableId = doc.TableId;

const REJECT = [_]doc.Code{ .E024, .E026, .E029, .E040, .E041, .E043 };

fn genOps(ar: std.mem.Allocator, m: *common.Mix, d: *const doc.Document) ![]Op {
    const n = 1 + m.below(3);
    const out = try ar.alloc(Op, n);
    for (out) |*o| o.* = try common.genOp(ar, m, d);
    return out;
}

fn stageTx(ops: []Op) Edit {
    return .{ .tx = .{ .label = "staged", .mode = .stage, .ops = ops } };
}

fn checkRejection(out: Outcome, accepted: bool) !void {
    switch (out) {
        .committed, .staged => try std.testing.expect(accepted),
        .rejected => |errs| {
            try std.testing.expect(!accepted);
            try std.testing.expect(errs.len > 0);
            for (errs) |e| try std.testing.expect(std.mem.indexOfScalar(
                doc.Code,
                &REJECT,
                e.code,
            ) != null);
        },
        else => return error.UnexpectedOutcome,
    }
}

const St = struct { id: u16, ops: []Op };

/// One stateful run: doc, the model, and the model's undo/redo stacks and stages.
const Run = struct {
    m: common.Mix,
    f: common.Fixture,
    model: Model,
    undo: std.ArrayList(Model) = .empty,
    redo: std.ArrayList(Model) = .empty,
    stages: std.ArrayList(St) = .empty,
    commits: u32 = 0,
    rejects: u32 = 0,

    fn commit(r: *Run, accepted: bool, before: Model) !void {
        const ar = r.f.ar();
        if (!accepted) return;
        try r.undo.append(ar, before);
        r.redo.clearRetainingCapacity();
    }

    fn txStep(r: *Run) !void {
        const ar = r.f.ar();
        const ops = try genOps(ar, &r.m, r.f.d());
        const before = try r.model.clone(ar);
        const accepted = try r.model.applyTx(ar, ops);
        try checkRejection(try r.f.run(try common.tx(ar, ops)), accepted);
        if (accepted) r.commits += 1 else r.rejects += 1;
        try r.commit(accepted, before);
    }

    fn undoStep(r: *Run, redo_it: bool) !void {
        const ar = r.f.ar();
        const from = if (redo_it) &r.redo else &r.undo;
        const to = if (redo_it) &r.undo else &r.redo;
        const o = try r.f.run(if (redo_it) .redo else .undo);
        if (from.pop()) |prev| {
            try std.testing.expect(o == (if (redo_it) Outcome.redone else Outcome.undone));
            try to.append(ar, r.model);
            r.model = prev;
        } else try std.testing.expect(o == .nothing);
    }

    fn stageStep(r: *Run) !void {
        const ar = r.f.ar();
        const ops = try genOps(ar, &r.m, r.f.d());
        var trial = try r.model.clone(ar);
        const accepted = try trial.applyTx(ar, ops);
        const out = try r.f.run(stageTx(try doc.ops.cloneOps(ar, ops)));
        try checkRejection(out, accepted);
        if (out != .staged) return;
        var pv = (try r.f.p.preview(gpa, ar, r.f.h, out.staged)).ok;
        defer pv.deinit(gpa);
        const t = try pv.canonical(gpa);
        defer gpa.free(t);
        try std.testing.expectEqualStrings(try trial.canonical(ar), t);
        try r.stages.append(ar, .{ .id = out.staged, .ops = ops });
    }

    fn acceptStep(r: *Run) !void {
        const ar = r.f.ar();
        if (r.stages.items.len == 0) return;
        const st = r.stages.orderedRemove(@intCast(r.m.below(r.stages.items.len)));
        const before = try r.model.clone(ar);
        const accepted = try r.model.applyTx(ar, st.ops);
        try checkRejection(try r.f.run(.{ .accept = st.id }), accepted);
        try r.commit(accepted, before);
        if (!accepted) try r.stages.append(ar, st);
    }

    fn rejectStep(r: *Run) !void {
        if (r.stages.items.len == 0) return;
        const st = r.stages.orderedRemove(@intCast(r.m.below(r.stages.items.len)));
        try std.testing.expect(try r.f.run(.{ .reject = st.id }) == .dropped);
    }

    fn check(r: *Run, step: usize) !void {
        const ar = r.f.ar();
        try std.testing.expectEqualStrings(try r.model.canonical(ar), try r.f.canon());
        const hl = r.f.p.historyLen(r.f.h);
        try std.testing.expectEqual(r.undo.items.len, hl[0]);
        try std.testing.expectEqual(r.redo.items.len, hl[1]);
        try std.testing.expectEqual(r.stages.items.len, r.f.p.stages(r.f.h).len);
        if (step % 16 != 0) return;
        const text = try r.f.canon();
        var g = try common.Fixture.open(text, "cell.shcomp");
        defer g.deinit();
        try std.testing.expectEqualStrings(text, try g.canon());
    }
};

fn checkModel(seed: u64, steps: usize) !void {
    var r: Run = .{
        .m = .{ .s = seed },
        .f = try common.Fixture.open(common.SEED_DOC, "cell.shcomp"),
        .model = undefined,
    };
    defer r.f.deinit();
    r.model = try Model.fromDoc(r.f.ar(), r.f.d());
    const original = try r.f.canon();
    for (0..steps) |step| {
        switch (r.m.below(12)) {
            0...6 => try r.txStep(),
            7 => try r.undoStep(false),
            8 => try r.undoStep(true),
            9 => try r.stageStep(),
            10 => try r.acceptStep(),
            else => try r.rejectStep(),
        }
        try r.check(step);
    }
    try std.testing.expect(r.commits > steps / 8);
    try std.testing.expect(r.rejects > 0);
    const forward = try r.f.canon();
    const depth = r.undo.items.len;
    for (0..depth) |_| try std.testing.expect(try r.f.run(.undo) == .undone);
    try std.testing.expectEqualStrings(original, try r.f.canon());
    try std.testing.expect(try r.f.run(.undo) == .nothing);
    for (0..depth) |_| try std.testing.expect(try r.f.run(.redo) == .redone);
    try std.testing.expectEqualStrings(forward, try r.f.canon());
}

test "edits match the naive model" {
    var seeds: common.Mix = .{ .s = 0x5eed };
    for (0..24) |_| try checkModel(seeds.next(), 120);
}

fn randomEdit(
    ar: std.mem.Allocator,
    m: *common.Mix,
    d: *const doc.Document,
    stages: *std.ArrayList(u16),
) !Edit {
    return switch (m.below(10)) {
        0...4 => try common.tx(ar, try genOps(ar, m, d)),
        5 => .undo,
        6 => .redo,
        7 => stageTx(try doc.ops.cloneOps(ar, &.{try common.genOp(ar, m, d)})),
        8 => if (stages.items.len > 0)
            .{ .accept = stages.orderedRemove(0) }
        else
            .{ .reject = std.math.maxInt(u16) },
        else => .{ .reject = stages.pop() orelse std.math.maxInt(u16) },
    };
}

test "reported ops replay to the same document" {
    for (0..24) |seed| {
        var m: common.Mix = .{ .s = seed };
        var f = try common.Fixture.open(common.SEED_DOC, "cell.shcomp");
        defer f.deinit();
        var mirror = try common.Fixture.open(common.SEED_DOC, "cell.shcomp");
        defer mirror.deinit();
        const ar = f.ar();
        var stages: std.ArrayList(u16) = .empty;
        var changed: u32 = 0;
        var unchanged: u32 = 0;
        for (0..120) |_| {
            const e = try randomEdit(ar, &m, f.d(), &stages);
            const before = try f.canon();
            const out = try f.run(e);
            if (out == .staged) try stages.append(ar, out.staged);
            const after = try f.canon();
            const design = out == .committed or out == .undone or out == .redone;
            const ops = f.p.applied(f.h, out) orelse {
                try std.testing.expect(!design);
                try std.testing.expectEqualStrings(before, after);
                unchanged += 1;
                continue;
            };
            try std.testing.expect(design);
            try std.testing.expect(try mirror.run(try common.tx(ar, ops)) == .committed);
            try std.testing.expectEqualStrings(after, try mirror.canon());
            changed += 1;
        }
        try std.testing.expect(changed > 20);
        try std.testing.expect(unchanged > 0);
    }
}

fn rowsOf(ar: std.mem.Allocator, d: *const doc.Document, t: TableId) !std.ArrayList(doc.RecordBuf) {
    var out: std.ArrayList(doc.RecordBuf) = .empty;
    for (0..d.tableLen(t)) |r| try out.append(ar, try d.record(ar, doc.Loc.at(t, @intCast(r))));
    return out;
}

fn idsOf(ar: std.mem.Allocator, d: *const doc.Document) !std.AutoHashMapUnmanaged(doc.ObjId, void) {
    var out: std.AutoHashMapUnmanaged(doc.ObjId, void) = .empty;
    var it = d.by_id.keyIterator();
    while (it.next()) |id| try out.put(ar, id.*, {});
    return out;
}

test "the change log names every row write" {
    var followed: u32 = 0;
    var deleted: u32 = 0;
    for (0..16) |seed| {
        var m: common.Mix = .{ .s = seed };
        var f = try common.Fixture.open(common.SEED_DOC, "cell.shcomp");
        defer f.deinit();
        const ar = f.ar();
        var mirror: [TableId.ALL.len]std.ArrayList(doc.RecordBuf) = undefined;
        for (TableId.ALL, &mirror) |t, *mi| mi.* = try rowsOf(ar, f.d(), t);
        var cursor = f.d().cursor();
        var stages: std.ArrayList(u16) = .empty;
        for (0..120) |_| {
            const e = try randomEdit(ar, &m, f.d(), &stages);
            const before = try idsOf(ar, f.d());
            const out = try f.run(e);
            if (out == .staged) try stages.append(ar, out.staged);
            const d = f.d();
            const list = d.changesSince(cursor).?;
            var gone: std.AutoHashMapUnmanaged(doc.ObjId, void) = .empty;
            for (list) |c| {
                const mi = &mirror[@backingInt(c.table)];
                const len = d.tableLen(c.table);
                while (mi.items.len < len) try mi.append(ar, doc.RecordBuf.init(.header));
                if (c.row < len) mi.items[c.row] = try d.record(ar, doc.Loc.at(c.table, c.row));
                switch (c.what) {
                    .deleted => try gone.put(ar, c.id, {}),
                    .content => _ = gone.remove(c.id),
                    .moved => {},
                }
            }
            for (TableId.ALL, &mirror) |t, *mi| {
                mi.shrinkRetainingCapacity(@min(mi.items.len, d.tableLen(t)));
                const want = try rowsOf(ar, d, t);
                try std.testing.expectEqual(want.items.len, mi.items.len);
                for (want.items, mi.items) |*w, *g| try std.testing.expect(w.eql(g));
            }
            const after = try idsOf(ar, d);
            var it = before.keyIterator();
            var left: u32 = 0;
            while (it.next()) |id| if (!after.contains(id.*)) {
                left += 1;
                try std.testing.expect(gone.contains(id.*));
            };
            var git = gone.keyIterator();
            while (git.next()) |id| try std.testing.expect(!after.contains(id.*));
            followed += @intFromBool(list.len > 0);
            deleted += left;
            cursor = d.cursor();
            try std.testing.expectEqual(0, d.changesSince(cursor).?.len);
        }
        // Origins are unique per project, so the other document is opened in the same project.
        var diags: std.ArrayList(format.Diagnostic) = .empty;
        defer diags.deinit(gpa);
        const other = try f.p.open(gpa, "", "other.shcomp", common.SEED_DOC, null, &diags);
        gpa.free(other.diags);
        try std.testing.expectEqual(null, f.d().changesSince(f.p.doc(other.handle).?.cursor()));
        var copy = try f.d().clone(gpa, f.p.origins.take());
        defer copy.deinit(gpa);
        try std.testing.expectEqual(null, copy.changesSince(cursor));
    }
    try std.testing.expect(followed > 400);
    try std.testing.expect(deleted > 50);
}

/// `text`'s ops staged whole only on `f`'s document; the outcome.
fn stageWhole(f: *common.Fixture, text: []const u8) !Outcome {
    const ops = (try doc.optext.opsFromText(f.ar(), text, .shcomp)).ok;
    return f.run(.{ .tx = .{ .label = "s", .mode = .stage, .ops = ops, .atomic = true } });
}

const STACKED = "schemify 1 shcomp\n\nimpl sch schematic\n\n" ++
    "inst 000001 ./r\n  at 0 0 R0\n  name R1\n  w 1u\n";

test "a whole-only stage stands on the ones before it: accepted in order, rejected in reverse" {
    var f = try common.Fixture.open(STACKED, "x.shcomp");
    defer f.deinit();
    const ar = f.ar();
    const one = (try stageWhole(&f, "insert inst 000002 ./r\n  at 200 0 R0\n  name R2\n")).staged;
    // It changes what only the first stage has.
    const second = try stageWhole(&f, "set_attr inst 000002 w 3u\n");
    try std.testing.expect(second == .staged);
    const two = second.staged;
    try std.testing.expectEqualStrings(STACKED, try f.d().canonical(ar)); // neither is applied
    // The preview of the second is what accepting up to it gives.
    var pv = (try f.p.preview(gpa, ar, f.h, two)).ok;
    defer pv.deinit(gpa);
    const shown = try pv.canonical(ar);
    try std.testing.expect(std.mem.indexOf(u8, shown, "w 3u") != null);
    const bad = try stageWhole(&f, "set_attr inst 000009 w 3u\n");
    try std.testing.expect(bad == .rejected);
    // Out of order: refused, and nothing changed.
    try std.testing.expectEqual(Outcome{ .refused = .E043 }, try f.run(.{ .accept = two }));
    try std.testing.expectEqual(Outcome{ .refused = .E043 }, try f.run(.{ .reject = one }));
    try std.testing.expectEqual(@as(usize, 2), f.p.stages(f.h).len);
    try std.testing.expect(try f.run(.{ .accept = one }) == .committed);
    try std.testing.expect(try f.run(.{ .accept = two }) == .committed);
    try std.testing.expectEqualStrings(shown, try f.d().canonical(ar));
    // A plain stage (a plugin's) stands on nothing and is under nothing.
    const plain = (try doc.optext.opsFromText(ar, "set_attr inst 000001 w 9u\n", .shcomp)).ok;
    const p = (try f.run(.{ .tx = .{ .label = "p", .mode = .stage, .ops = plain } })).staged;
    const w = (try stageWhole(&f, "set_attr inst 000001 w 4u\n")).staged;
    try std.testing.expectEqual(Outcome.dropped, try f.run(.{ .reject = p }));
    try std.testing.expectEqual(Outcome.dropped, try f.run(.{ .reject = w }));
}

const BODY = "schemify 1 shprim\n\npin p inout 0 0\n\nimpl va veriloga\n\nbody va\n" ++
    "  | a\n  | b\n  | c\n  | d\n  | e\n";

/// The `body va` op `word` with `lines`, one letter each.
fn blockOp(ar: std.mem.Allocator, word: []const u8, lines: []const u8) ![]Op {
    var text: std.ArrayList(u8) = .empty;
    try text.print(ar, "{s} body va", .{word});
    if (lines.len > 0) try text.appendSlice(ar, " va");
    for (lines) |l| try text.print(ar, "\n  | {c}", .{l});
    try text.append(ar, '\n');
    return (try doc.optext.opsFromText(ar, text.items, .shprim)).ok;
}

/// The lines of the body, one letter each; `-` when there is none.
fn blockOf(f: *common.Fixture) ![]const u8 {
    const d = f.d();
    const loc = d.locate(.body, "va") orelse return "-";
    return std.mem.join(f.ar(), "", (try d.record(f.ar(), loc)).verbatim);
}

test "what is changed in a block while a stage of it waits is kept, or asked about once" {
    const Case = struct {
        stages: []const []const u8,
        mine: []const u8,
        /// The first Accept's lines ("": refused, and nothing changed), and the last one's.
        first: []const u8,
        last: []const u8,
    };
    for ([_]Case{
        .{ .stages = &.{"abcdX"}, .mine = "", .first = "abcdX", .last = "abcdX" },
        .{ .stages = &.{"abcdX"}, .mine = "Mbcde", .first = "MbcdX", .last = "MbcdX" },
        .{ .stages = &.{"abcdX"}, .mine = "abcdX", .first = "abcdX", .last = "abcdX" },
        .{ .stages = &.{"aXcde"}, .mine = "aMcde", .first = "", .last = "aXcde" },
        // Asked about line b, the person gives that one: e is theirs still.
        .{ .stages = &.{"aXcde"}, .mine = "aMcdN", .first = "", .last = "aXcdN" },
        .{ .stages = &.{"-"}, .mine = "aMcde", .first = "", .last = "-" },
        .{ .stages = &.{"-"}, .mine = "", .first = "-", .last = "-" },
        // The second stands on the first.
        .{ .stages = &.{ "abXde", "abXdY" }, .mine = "Mbcde", .first = "MbXde", .last = "MbXdY" },
    }) |case| for ([_]bool{ true, false }) |atomic| {
        if (!atomic and case.stages.len > 1) continue; // they do not stand on each other
        var f = try common.Fixture.open(BODY, "x.shprim");
        defer f.deinit();
        const ar = f.ar();
        var ids: [2]u16 = undefined;
        for (case.stages, ids[0..case.stages.len]) |lines, *id| {
            const gone = std.mem.eql(u8, lines, "-");
            const ops = try blockOp(ar, if (gone) "delete" else "put", if (gone) "" else lines);
            id.* = (try f.run(.{
                .tx = .{ .label = "s", .mode = .stage, .ops = ops, .atomic = atomic },
            })).staged;
        }
        const mine = case.mine.len > 0;
        if (mine) {
            const ops = try blockOp(ar, "put", case.mine);
            const out = try f.run(.{ .tx = .{ .label = "m", .ops = ops } });
            try std.testing.expect(out == .committed);
        }
        const before = try blockOf(&f);
        const picked = [_]doc.ops.Target{.{ .kind = .body, .key = "va" }};
        const edit: Edit = if (atomic)
            .{ .accept = ids[0] }
        else
            .{ .accept_part = .{ .id = ids[0], .picked = &picked } };
        const one = try f.run(edit);
        if (case.first.len == 0) {
            try std.testing.expectEqualStrings("va", one.moved.key);
            try std.testing.expectEqual(.body, one.moved.kind);
            try std.testing.expectEqualStrings(before, try blockOf(&f));
            try std.testing.expect(try f.run(edit) == .committed); // asked once
        } else {
            try std.testing.expect(one == .committed);
            try std.testing.expectEqualStrings(case.first, try blockOf(&f));
        }
        for (ids[1..case.stages.len]) |id| {
            try std.testing.expect(try f.run(.{ .accept = id }) == .committed);
        }
        try std.testing.expectEqualStrings(case.last, try blockOf(&f));
        // Undone, the person's own lines are there again.
        for (case.stages) |_| try std.testing.expect(try f.run(.undo) == .undone);
        try std.testing.expectEqualStrings(before, try blockOf(&f));
    };
}

test "of two blocks one merges and one clashes: the clash is asked about, the merge is kept" {
    const two = "schemify 1 shprim\n  default va\n\npin p inout 0 0\n\nimpl va veriloga\n" ++
        "impl vb veriloga\n\nbody va\n  | a\n  | b\n  | c\nbody vb\n  | d\n";
    var f = try common.Fixture.open(two, "x.shprim");
    defer f.deinit();
    const ar = f.ar();
    const theirs = "put body va va\n  | a\n  | b\n  | C\nput body vb vb\n  | D\n";
    const ops = (try doc.optext.opsFromText(ar, theirs, .shprim)).ok;
    const id = (try f.run(stageTx(ops))).staged;
    const mine = "put body va va\n  | A\n  | b\n  | c\nput body vb vb\n  | x\n";
    const own = (try doc.optext.opsFromText(ar, mine, .shprim)).ok;
    try std.testing.expect(try f.run(.{ .tx = .{ .label = "m", .ops = own } }) == .committed);
    try std.testing.expectEqualStrings("vb", (try f.run(.{ .accept = id })).moved.key);
    // Changed again before the second Accept, it asks again.
    const more = (try doc.optext.opsFromText(ar, "put body vb vb\n  | y\n", .shprim)).ok;
    try std.testing.expect(try f.run(.{ .tx = .{ .label = "m", .ops = more } }) == .committed);
    try std.testing.expectEqualStrings("vb", (try f.run(.{ .accept = id })).moved.key);
    try std.testing.expect(try f.run(.{ .accept = id }) == .committed);
    try std.testing.expectEqualStrings("AbC", try blockOf(&f));
}
