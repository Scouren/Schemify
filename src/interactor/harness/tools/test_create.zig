//! A new design file staged by `edit.stage`, and the tools reading what the editor holds: a new
//! file waits as an ordinary stage with nothing on disk; Accept writes it (frame step 13); Reject
//! leaves no file; every refused path is an error that writes nothing; an accepted edit not yet
//! saved is what `doc.read` sees.
//!
//! `edit.stage` refuses drawn records (pins, ports, instances), so the new files here carry `var`
//! and bench records; a drawn new cell is `netlist.stage`'s (`test_netlist.zig`).
// tidy: allow-file(missing-assertion) tests: expect* are the checks
// tidy: allow-file(allocation-in-loop, missing-reserve) test fixtures

const std = @import("std");
const t = std.testing;
const doc = @import("../../../entity/doc/doc.zig");
const editor = @import("../../commands/editor.zig");
const ui = @import("test_ui.zig");
pub const Fx = ui.Fx;

/// The platform writer's stand-in: each save lands at once, its outcome at the next take.
const Sync = struct {
    pub const Ticket = enum(u64) { _ };
    pub const Saved = struct { ticket: Ticket, bytes: []u8, err: ?[]const u8 };
    done: std.ArrayList(Saved) = .empty,
    next: u64 = 0,

    fn deinit(w: *Sync) void {
        for (w.done.items) |s| t.allocator.free(s.bytes);
        w.done.deinit(t.allocator);
    }

    pub fn save(w: *Sync, path: []const u8, bytes: []u8) std.mem.Allocator.Error!Ticket {
        var err: ?[]const u8 = null;
        std.Io.Dir.cwd().writeFile(t.io, .{ .sub_path = path, .data = bytes }) catch |e| {
            err = try std.fmt.allocPrint(t.allocator, "{s}: {t}", .{ path, e });
        };
        const tk: Ticket = @fromBackingInt(@intCast(w.next));
        w.next += 1;
        try w.done.append(t.allocator, .{ .ticket = tk, .bytes = bytes, .err = err });
        return tk;
    }

    pub fn takeSaved(w: *Sync) ?Saved {
        if (w.done.items.len == 0) return null;
        return w.done.orderedRemove(0);
    }

    pub fn write(_: *Sync, path: []const u8, bytes: []u8) std.mem.Allocator.Error!?[]const u8 {
        defer t.allocator.free(bytes);
        std.Io.Dir.cwd().writeFile(t.io, .{ .sub_path = path, .data = bytes }) catch |e|
            return try std.fmt.allocPrint(t.allocator, "{s}: {t}", .{ path, e });
        return null;
    }

    pub fn append(w: *Sync, path: []const u8, bytes: []u8) std.mem.Allocator.Error!?[]const u8 {
        return w.write(path, bytes);
    }
};

fn stageNew(f: *Fx, path: []const u8, ops: []const u8) ![]const u8 {
    const args = try std.fmt.allocPrint(
        f.arena.allocator(),
        "{{\"path\":\"{s}\",\"ops\":\"{s}\",\"label\":\"a new file\"}}",
        .{ path, ops },
    );
    return f.ok("edit.stage", args);
}

pub fn handleOf(f: *Fx, rel: []const u8) !?doc.open.DocHandle {
    const abs = try std.fs.path.join(f.arena.allocator(), &.{ f.root, rel });
    return f.e.session.docs.handleOf(&f.e.project, abs);
}

fn readFile(f: *Fx, rel: []const u8) ![]const u8 {
    return f.tmp.dir.readFileAlloc(t.io, rel, f.arena.allocator(), .limited(1 << 20));
}

pub fn exists(f: *Fx, rel: []const u8) bool {
    f.tmp.dir.access(t.io, rel, .{}) catch return false;
    return true;
}

/// The person's verdict on the only stage of `rel`, then frame step 13 and the saves it queues.
pub fn verdict(f: *Fx, rel: []const u8, accept: bool) !void {
    const hd = (try handleOf(f, rel)).?;
    const stages = doc.requests.stages(&f.e.project, hd);
    try t.expectEqual(@as(usize, 1), stages.len);
    const id = stages[0].id;
    const edit: doc.requests.Edit = if (accept) .{ .accept = id } else .{ .reject = id };
    try editor.apply.pushReq(&f.e, &f.reqs, hd, edit);
    _ = try editor.apply.applyReqs(&f.e, &f.reqs);
    var w: Sync = .{};
    defer w.deinit();
    for (0..3) |_| {
        _ = try editor.saving.settleCreated(&f.e);
        try editor.saving.pump(&f.e, t.io, &w);
        _ = try editor.frame.step(&f.e, .{}, 2); // applies the saved jobs, freeing them
    }
}

test "a staged new file waits unwritten, and Accept writes it" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const staged = try stageNew(&f, "new.shbench", "insert var X 1\\n");
    try t.expect(std.mem.indexOf(u8, staged, "\"staged\":true") != null);
    const hd = (try handleOf(&f, "new.shbench")).?;
    try t.expectEqual(@as(usize, 1), doc.requests.stages(&f.e.project, hd).len);
    try t.expect(!exists(&f, "new.shbench")); // nothing written before Accept
    const shown = try f.ok("edit.show", "{\"path\":\"new.shbench\"}");
    try t.expect(std.mem.indexOf(u8, shown, "insert var X 1") != null);
    try verdict(&f, "new.shbench", true);
    const text = try readFile(&f, "new.shbench");
    try t.expect(std.mem.startsWith(u8, text, "schemify 1 shbench\n"));
    try t.expect(std.mem.indexOf(u8, text, "var X 1") != null);
    // A sibling of the same stem in the directory is refused (E020), nothing staged.
    const sibling = "{\"path\":\"new.shcomp\",\"ops\":\"insert var X 1\\n\",\"label\":\"x\"}";
    const dup = try f.bad("edit.stage", sibling);
    try t.expect(std.mem.indexOf(u8, dup, "E020") != null);
}

test "Reject leaves no file and no journal" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    _ = try stageNew(&f, "gone.shbench", "insert var X 1\\n");
    try verdict(&f, "gone.shbench", false);
    try t.expect(!exists(&f, "gone.shbench"));
    try t.expect(!exists(&f, ".schemify/journal/gone.shbench.journal"));
    try t.expect((try handleOf(&f, "gone.shbench")) == null); // the document is closed
}

test "a stage that fails validation creates nothing" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    // A set_field on a record the new file lacks: the transaction never stages.
    const bad_ops = "{\"path\":\"bad.shbench\",\"ops\":\"set_field var W 1 2u\",\"label\":\"x\"}";
    const e = try f.bad("edit.stage", bad_ops);
    try t.expect(e.len > 0);
    _ = try editor.saving.settleCreated(&f.e);
    try t.expect(!exists(&f, "bad.shbench"));
    try t.expect((try handleOf(&f, "bad.shbench")) == null);
}

test "every refused new path is an error that writes nothing" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "stray.shprim", .data = "not a schemify file\n" });
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "tb.shbench", .data = "schemify 1 shbench\n" });
    const refused = [_][2][]const u8{
        .{ "/tmp/abs.shcomp", "project-relative" },
        .{ "../up.shcomp", "outside the project" },
        .{ "sub/../dots.shcomp", "`..`" },
        .{ "./dot.shcomp", "`..`" },
        .{ ".schemify/hid.shcomp", ".schemify" },
        .{ "notes.txt", ".shcomp, .shbench, .shprim" },
        .{ "1bad.shcomp", "not a cell name" },
        .{ "nodir/x.shcomp", "no such directory" },
        .{ "tb.shcomp", "E020" },
        .{ "stray.shprim", "stray.shprim" },
    };
    for (refused) |r| {
        const args = try std.fmt.allocPrint(
            f.arena.allocator(),
            "{{\"path\":\"{s}\",\"ops\":\"insert var X 1\\n\",\"label\":\"x\"}}",
            .{r[0]},
        );
        const e = try f.bad("edit.stage", args);
        if (std.mem.indexOf(u8, e, r[1]) == null) {
            std.debug.print("{s}: `{s}` not in: {s}\n", .{ r[0], r[1], e });
            return error.TestExpectedEqual;
        }
    }
    _ = try editor.saving.settleCreated(&f.e);
    const gone = [_][]const u8{
        "dots.shcomp", "dot.shcomp", "notes.txt", "1bad.shcomp", "tb.shcomp",
    };
    for (gone) |name| try t.expect(!exists(&f, name));
    try t.expect(!exists(&f, ".schemify/hid.shcomp"));
    const stray = try readFile(&f, "stray.shprim");
    try t.expectEqualStrings("not a schemify file\n", stray); // an existing file is never replaced
}

test "an accepted unsaved edit is what the tools read" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const port = f.stage.port();
    const ops = "set_attr inst m00001 w 3u\n";
    try t.expect(try port.run(port.ctx, "amp.shcomp", ops, "w (agent)") == null);
    try verdict(&f, "amp.shcomp", true);
    const disk = try readFile(&f, "amp.shcomp");
    try t.expect(std.mem.indexOf(u8, disk, "w 3u") == null); // not saved: the file is stale
    const read = try f.ok("doc.read", "{\"path\":\"amp.shcomp\",\"response_format\":\"detailed\"}");
    try t.expect(std.mem.indexOf(u8, read, "w 3u") != null);
    const tree = try f.ok("doc.tree", "{\"cell\":\"amp.shcomp\"}");
    try t.expect(std.mem.indexOf(u8, tree, "amp") != null);
}
