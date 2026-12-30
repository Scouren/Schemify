//! Save, Save As, open, open recent, reload and new files through the editor's frame spine
//! on a real directory. The pump runs over a synchronous stand-in for the platform writer
//! (the app's pump runs the same code over `platform.Writer`).
// tidy: allow-file(missing-assertion) tests: expect* are the checks

const std = @import("std");
const t = std.testing;
const doc = @import("../../../entity/doc/doc.zig");
const edit = @import("../../../entity/scene/edit.zig");
const format = @import("../../../entity/format/format.zig");
const session_mod = @import("../../../entity/session/session.zig");
const ed = @import("../editor.zig");
const frame = @import("../frame.zig");
const dispatch = @import("../dispatch.zig");
const apply = @import("../apply.zig");
const saving = @import("../saving.zig");
const platform = @import("../../platform/platform.zig");
const opening = @import("../opening.zig");
const queue = @import("../queue.zig");
const text_tab = @import("../text_tab.zig");
const Editor = ed.Editor;
const gpa = t.allocator;

pub const SEED = "schemify 1 shcomp\n  doc seed\n\nimpl sch schematic\n";

/// A writer that does each save at once and hands the outcome back at the next `takeSaved`.
const Sync = struct {
    /// Names a queued save in its outcome.
    pub const Ticket = enum(u64) { _ };
    /// A save's outcome (the platform writer's shape).
    pub const Saved = struct { ticket: Ticket, bytes: []u8, err: ?[]const u8 };
    done: std.ArrayList(Saved) = .empty,
    next: u64 = 0,

    fn deinit(w: *Sync) void {
        for (w.done.items) |s| gpa.free(s.bytes);
        w.done.deinit(gpa);
    }

    /// Writes `path` at once; the outcome waits for `takeSaved`.
    pub fn save(w: *Sync, path: []const u8, bytes: []u8) std.mem.Allocator.Error!Ticket {
        var err: ?[]const u8 = null;
        put(path, bytes) catch |e| {
            err = try std.fmt.allocPrint(gpa, "{s}: {t}", .{ path, e });
        };
        const tk: Ticket = @fromBackingInt(@intCast(w.next));
        w.next += 1;
        try w.done.append(gpa, .{ .ticket = tk, .bytes = bytes, .err = err });
        return tk;
    }

    /// The next outcome, in queue order.
    pub fn takeSaved(w: *Sync) ?Saved {
        if (w.done.items.len == 0) return null;
        return w.done.orderedRemove(0);
    }

    /// Replaces `path`; the failure text, or null.
    pub fn write(_: *Sync, path: []const u8, bytes: []u8) std.mem.Allocator.Error!?[]const u8 {
        defer gpa.free(bytes);
        put(path, bytes) catch |e| return try std.fmt.allocPrint(gpa, "{s}: {t}", .{ path, e });
        return null;
    }

    /// As `write` (the tests never read a journal back).
    pub fn append(w: *Sync, path: []const u8, bytes: []u8) std.mem.Allocator.Error!?[]const u8 {
        return w.write(path, bytes);
    }

    fn put(path: []const u8, bytes: []const u8) !void {
        if (std.fs.path.dirname(path)) |d| try std.Io.Dir.cwd().createDirPath(t.io, d);
        try std.Io.Dir.cwd().writeFile(t.io, .{ .sub_path = path, .data = bytes });
    }
};

/// An editor over a temporary project directory holding `a.shcomp`.
pub const Fix = struct {
    tmp: t.TmpDir,
    root: []u8,
    e: Editor,
    w: Sync = .{},
    h: doc.open.DocHandle,
    env: std.process.Environ.Map,
    ctx: platform.Context,

    /// `sub`: where the editor thinks `a.shcomp` lives (null: in the directory).
    pub fn init(f: *Fix, sub: ?[]const u8) !void {
        f.w = .{};
        f.tmp = t.tmpDir(.{});
        errdefer f.tmp.cleanup();
        try f.tmp.dir.writeFile(t.io, .{ .sub_path = "a.shcomp", .data = SEED });
        try f.tmp.dir.writeFile(t.io, .{ .sub_path = "blocker", .data = "x" });
        const real = try f.tmp.dir.realPathFileAlloc(t.io, ".", gpa);
        defer gpa.free(real);
        f.root = try gpa.dupe(u8, real);
        errdefer gpa.free(f.root);
        var diags: std.ArrayList(format.Diagnostic) = .empty;
        defer diags.deinit(gpa);
        var p = try doc.project.Project.init(gpa, null, null, 7, &diags);
        errdefer p.deinit(gpa);
        const o = try p.open(gpa, "", "a.shcomp", SEED, null, &diags);
        gpa.free(o.diags);
        f.h = o.handle;
        var s = try session_mod.Session.init(gpa, f.root, &.{f.root});
        errdefer s.deinit(gpa);
        f.e = .init(gpa, p, s);
        f.env = .init(gpa);
        f.ctx = .{ .io = t.io, .gpa = gpa, .environ = &f.env };
        f.e.sim.ctx = &f.ctx;
        const path = try std.fs.path.join(gpa, &.{ f.root, sub orelse "a.shcomp" });
        defer gpa.free(path);
        try f.addDoc(o.handle, path);
        try f.e.session.tabs.openTab(gpa, &f.e.sel, o.handle, .schematic, false);
        f.e.canvas = .{ .x0 = 0, .y0 = 0, .x1 = 800, .y1 = 600 };
    }

    /// A row for `h` opened from `path`, its journal beside the files.
    pub fn addDoc(f: *Fix, h: doc.open.DocHandle, path: []const u8) !void {
        const journal = try std.fmt.allocPrint(gpa, "{s}/.schemify/{s}.journal", .{
            f.root, std.fs.path.basename(path),
        });
        defer gpa.free(journal);
        try f.e.session.docs.add(gpa, h, path, journal);
    }

    pub fn deinit(f: *Fix) void {
        f.e.deinit();
        f.env.deinit();
        f.w.deinit();
        gpa.free(f.root);
        f.tmp.cleanup();
    }

    /// One frame running `command` (`arg`), then the pump and the frame that applies it.
    pub fn run(f: *Fix, command: []const u8, arg: []const u8) !void {
        _ = try frame.step(&f.e, .{ .routed = &.{.{ .command = command, .arg = arg }} }, 1);
        try f.settle();
    }

    pub fn settle(f: *Fix) !void {
        for (0..3) |_| {
            try saving.pump(&f.e, t.io, &f.w);
            _ = try frame.step(&f.e, .{}, 2);
        }
    }

    pub fn edit(f: *Fix, h: doc.open.DocHandle) !void {
        var reqs: apply.Reqs = .empty;
        defer reqs.deinit(gpa);
        const text = "insert wire - 0 0 10 0\n";
        const ops = (try doc.optext.opsFromText(f.e.frame.allocator(), text, .shcomp)).ok;
        try apply.commit(&f.e, &reqs, h, "wire", ops);
        _ = try apply.applyReqs(&f.e, &reqs);
    }

    pub fn read(f: *Fix, name: []const u8) ![]u8 {
        return f.tmp.dir.readFileAlloc(t.io, name, gpa, .limited(1 << 20));
    }
};

test "save writes the canonical bytes and the document is clean once it landed" {
    var f: Fix = undefined;
    try f.init(null);
    defer f.deinit();
    try f.edit(f.h);
    try t.expect(f.e.project.isDirty(f.h));
    _ = try frame.step(&f.e, .{ .routed = &.{.{ .command = "file.save" }} }, 1);
    try t.expectEqualStrings("saving a.shcomp", f.e.status());
    try t.expect(f.e.project.isDirty(f.h)); // dirty until the bytes are on disk
    try t.expect(f.e.saves.busy());
    try t.expect(frame.wakeMs(&f.e, .{}).? <= 4);
    try f.settle();
    try t.expect(!f.e.project.isDirty(f.h));
    try t.expectEqualStrings("saved a.shcomp", f.e.status());
    const want = try f.e.project.doc(f.h).?.canonical(gpa);
    defer gpa.free(want);
    const got = try f.read("a.shcomp");
    defer gpa.free(got);
    try t.expectEqualStrings(want, got);
    try t.expectEqual(@as(usize, 0), f.e.saves.jobs.items.len);
    // A clean document is not written again.
    _ = try frame.step(&f.e, .{ .routed = &.{.{ .command = "file.save" }} }, 3);
    try t.expectEqual(@as(usize, 0), f.e.saves.jobs.items.len);
}

test "a failed save leaves the document dirty and says why" {
    var f: Fix = undefined;
    try f.init("blocker/a.shcomp");
    defer f.deinit();
    try f.edit(f.h);
    try f.run("file.save", "");
    try t.expect(f.e.project.isDirty(f.h));
    try t.expect(std.mem.indexOf(u8, f.e.status(), "a.shcomp not saved: ") != null);
    try t.expect(!f.e.saves.busy());
    // Fixing nothing: the next save tries again and fails the same way, never silently.
    try f.run("file.save", "");
    try t.expect(f.e.project.isDirty(f.h));
}

test "a save asked for while one is queued is queued again once the first lands" {
    var f: Fix = undefined;
    try f.init(null);
    defer f.deinit();
    try f.edit(f.h);
    _ = try frame.step(&f.e, .{ .routed = &.{.{ .command = "file.save" }} }, 1);
    try f.edit(f.h);
    _ = try frame.step(&f.e, .{ .routed = &.{.{ .command = "file.save" }} }, 2);
    try t.expectEqual(@as(usize, 1), f.e.saves.jobs.items.len);
    try f.settle();
    try t.expect(!f.e.project.isDirty(f.h));
    const got = try f.read("a.shcomp");
    defer gpa.free(got);
    try t.expectEqual(@as(usize, 2), std.mem.count(u8, got, "wire"));
}

test "save as goes on in the new file, with what can be undone" {
    var f: Fix = undefined;
    try f.init(null);
    defer f.deinit();
    try f.edit(f.h);
    try f.run("file.save_as", "b");
    try t.expectEqualStrings("saved b.shcomp", f.e.status());
    const b = try f.read("b.shcomp");
    defer gpa.free(b);
    try t.expect(std.mem.indexOf(u8, b, "wire") != null);
    const a = try f.read("a.shcomp");
    defer gpa.free(a);
    try t.expectEqualStrings(SEED, a); // the old file keeps its disk state
    const h, _ = f.e.active().?;
    try t.expect(h.eql(f.h));
    try t.expectEqual(1, f.e.project.historyLen(h)[0]);
    try t.expectEqualStrings("b.shcomp", f.e.session.docs.name(h));
    try t.expect(!f.e.project.isDirty(h));
    try f.run("file.save_as", "b");
    try t.expectEqualStrings("That is its own file: Save writes it", f.e.status());
    try f.run("file.save_as", "c.shprim");
    try t.expectEqualStrings("The name must end in .shcomp, or in nothing", f.e.status());
    try f.run("file.save_as", "/elsewhere/c");
    try t.expectEqualStrings("That is outside the project's folder", f.e.status());
    // A file in the way is asked about.
    try f.run("file.save_as", "a.shcomp");
    try t.expectEqualStrings("a.shcomp is there already. Replace it?", f.e.dialogs.open.ask.title);
    try f.run("dialog.close", "");
    const kept = try f.read("a.shcomp");
    defer gpa.free(kept);
    try t.expectEqualStrings(SEED, kept);
    try f.run("file.save_as", "a.shcomp");
    try f.run("dialog.ask.no", ""); // Replace
    const over = try f.read("a.shcomp");
    defer gpa.free(over);
    try t.expectEqualStrings(b, over);
    try t.expectEqualStrings("a.shcomp", f.e.session.docs.name(f.e.active().?[0]));
    // What is undone past the save, and drawn after, is kept for a crash.
    try f.run("edit.undo", "");
    try f.edit(h);
    try f.settle();
    const log = try f.read(".schemify/journal/a.shcomp.journal");
    defer gpa.free(log);
    try t.expect(std.mem.indexOf(u8, log, "tx ") != null);
}

test "the first save of a new cell asks for its name, and what waited for it goes on" {
    var f: Fix = undefined;
    try f.init(null);
    defer f.deinit();
    try f.run("file.clear_schematic", "");
    const h, _ = f.e.active().?;
    try f.edit(h);
    try f.run("file.save", "");
    try t.expect(f.e.dialogs.open.text.purpose == .save_as);
    try f.run("dialog.enter_text.ok", "");
    try t.expectEqualStrings("Type a name", f.e.dialogs.open.text.note); // it stays
    try f.run("dialog.enter_text.ok", "a");
    try t.expectEqualStrings("That cell is open in a tab", f.e.dialogs.open.text.note);
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "c.shcomp", .data = SEED });
    try f.run("dialog.enter_text.ok", "c");
    try t.expectEqualStrings("c.shcomp is there already. Replace it?", f.e.dialogs.open.ask.title);
    try f.run("dialog.close", ""); // it is no other cell's namesake now
    try t.expect(std.mem.startsWith(u8, f.e.session.docs.name(h), "untitled"));
    try f.run("file.close_schematic", "");
    try f.run("dialog.ask.yes", ""); // Save: under what name?
    try f.run("dialog.enter_text.ok", "sub/fresh");
    const got = try f.read("sub/fresh.shcomp");
    defer gpa.free(got);
    try t.expect(std.mem.indexOf(u8, got, "wire") != null);
    try t.expect(f.e.project.doc(h) == null or !saving.shows(&f.e, h)); // and it closed
}

test "a new cell whose name cannot be written may take another" {
    var f: Fix = undefined;
    try f.init(null);
    defer f.deinit();
    try f.run("file.clear_schematic", "");
    const h, _ = f.e.active().?;
    try f.edit(h);
    try f.run("file.save_as", "blocker/x"); // a file is where the folder would be
    try t.expect(std.mem.indexOf(u8, f.e.status(), "x.shcomp not saved: ") != null);
    try f.run("file.save_as", "y");
    try t.expectEqualStrings("saved y.shcomp", f.e.status());
    try t.expect((f.e.active().?[0]).eql(h));
}

test "a read-only file is written only when the person says so" {
    var f: Fix = undefined;
    try f.init(null);
    defer f.deinit();
    const mode: std.Io.File.Permissions = .fromMode(0o444);
    try f.tmp.dir.setFilePermissions(t.io, "a.shcomp", mode, .{});
    try f.edit(f.h);
    try f.run("file.save", "");
    try t.expectEqualStrings("a.shcomp is read-only. Save it anyway?", f.e.dialogs.open.ask.title);
    const kept = try f.read("a.shcomp");
    defer gpa.free(kept);
    try t.expectEqualStrings(SEED, kept);
    try f.run("dialog.close", "");
    try t.expect(f.e.project.isDirty(f.h));
    try queue.command(&f.e, "file.save", ""); // nobody to ask
    try f.settle();
    try t.expectEqualStrings("a.shcomp not saved: it is read-only", f.e.status());
    try t.expect(f.e.dialogs.open == .none);
}

test "a part built into the program is saved as a copy in the project" {
    var f: Fix = undefined;
    try f.init(null);
    defer f.deinit();
    const bytes = doc.core_lib.coreFile("res").?;
    const own = "<builtin>/core/res.shprim";
    const h = (try opening.openBytes(&f.e, 1, own, "res.shprim", bytes, null)).?;
    try opening.showOpened(&f.e, h);
    try f.run("file.save", "");
    try t.expect(f.e.dialogs.open == .none); // nothing to save
    var reqs: apply.Reqs = .empty;
    defer reqs.deinit(gpa);
    const a = f.e.frame.allocator();
    const ops = (try doc.optext.opsFromText(a, "insert line 0 0 10 0\n", .shprim)).ok;
    try apply.commit(&f.e, &reqs, h, "line", ops);
    _ = try apply.applyReqs(&f.e, &reqs);
    try f.run("file.save", "");
    try f.run("dialog.enter_text.ok", "res");
    try t.expectEqualStrings("saved as res.shprim", f.e.status());
    const got = try f.read("res.shprim");
    defer gpa.free(got);
    try t.expect(got.len > bytes.len);
    try t.expect(f.e.project.doc(h) == null); // the part is as it was
}

test "open and open recent read the file in a tab and keep the recent list" {
    var f: Fix = undefined;
    try f.init(null);
    defer f.deinit();
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "c.shcomp", .data = SEED });
    f.e.saves.recent_path = try std.fs.path.join(gpa, &.{ f.root, "state/recent" });
    try opening.remember(&f.e, f.h);
    try f.run("file.open", "c.shcomp");
    try t.expectEqualStrings("opened c.shcomp", f.e.status());
    try t.expectEqual(@as(usize, 2), f.e.session.tabs.tabs.items.len);
    const h, _ = f.e.active().?;
    try t.expectEqualStrings("c.shcomp", f.e.session.docs.name(h));
    const text = try f.read("state/recent");
    defer gpa.free(text);
    try t.expect(std.mem.startsWith(u8, text, "schemify 1 config\n"));
    try t.expect(std.mem.indexOf(u8, text, "c.shcomp") != null);
    // Entry 1 is the first file's (still open): its tab shows.
    try f.run("file.open_recent", "1");
    try t.expectEqual(@as(usize, 2), f.e.session.tabs.tabs.items.len);
    try t.expect((f.e.active().?[0]).eql(f.h));
    // A file that is gone leaves the list.
    const gone = try std.fs.path.join(gpa, &.{ f.root, "gone.shcomp" });
    defer gpa.free(gone);
    try f.e.session.recent.push(gpa, gone);
    try f.run("file.open_recent", "0");
    try t.expect(std.mem.endsWith(u8, f.e.status(), "is not there any more"));
    try t.expect(!std.mem.eql(u8, f.e.session.recent.paths.items[0], gone));
    try f.run("file.open_recent", "x");
    try t.expect(std.mem.indexOf(u8, f.e.status(), "not a recent-file index") != null);
    try f.run("file.open", "missing.shcomp");
    try t.expectEqualStrings("missing.shcomp: there is no such file", f.e.status());
}

test "reload reads the file again unless the document has unsaved edits" {
    var f: Fix = undefined;
    try f.init(null);
    defer f.deinit();
    try f.run("file.reload", "");
    try t.expectEqualStrings("a.shcomp is as it is on disk", f.e.status());
    const other = "schemify 1 shcomp\n  doc other\n\nimpl sch schematic\n";
    try f.tmp.dir.writeFile(t.io, .{ .sub_path = "a.shcomp", .data = other });
    try f.run("file.reload", "");
    try t.expect(std.mem.startsWith(u8, f.e.status(), "reloaded"));
    const now = try f.e.project.doc(f.h).?.canonical(gpa);
    defer gpa.free(now);
    try t.expectEqualStrings(other, now);
    try f.edit(f.h);
    try f.run("file.reload", "");
    try t.expect(std.mem.indexOf(u8, f.e.status(), "unsaved changes") != null);
}

test "a staged new file is saved once accepted and closed when nothing was" {
    var f: Fix = undefined;
    try f.init(null);
    defer f.deinit();
    for ([_][]const u8{ "n.shcomp", "m.shcomp" }) |name| {
        const h = try f.e.project.create(gpa, "", name, .shcomp);
        const path = try std.fs.path.join(gpa, &.{ f.root, name });
        defer gpa.free(path);
        try f.addDoc(h, path);
        try f.e.session.tabs.openTab(gpa, &f.e.sel, h, .schematic, false);
        try saving.markCreated(&f.e, h);
        if (name[0] == 'n') try f.edit(h);
    }
    try f.settle();
    const n = try f.read("n.shcomp");
    defer gpa.free(n);
    try t.expect(std.mem.indexOf(u8, n, "wire") != null);
    try t.expectEqual(@as(usize, 0), f.e.saves.created.items.len);
    var hs: std.ArrayList(doc.open.DocHandle) = .empty;
    defer hs.deinit(gpa);
    try f.e.project.handles(gpa, &hs);
    for (hs.items) |h| try t.expect(!std.mem.eql(u8, f.e.session.docs.name(h), "m.shcomp"));
    try t.expectError(error.FileNotFound, f.tmp.dir.access(t.io, "m.shcomp", .{}));
}

test "project reload asks the app and keeps the documents" {
    var f: Fix = undefined;
    try f.init(null);
    defer f.deinit();
    _ = try frame.step(&f.e, .{ .routed = &.{.{ .command = "project.reload" }} }, 1);
    try t.expect(f.e.saves.project_reload);
    try t.expect(frame.wakeMs(&f.e, .{}).? <= 4);
    f.e.saves.project_reload = false;
    const other: []const ?[]const u8 = &.{ "/elsewhere", null };
    try opening.projectReloaded(&f.e, other);
    try t.expectEqualStrings("/elsewhere", f.e.session.cellRoot());
    try t.expect(f.e.project.doc(f.h) != null);
}

test "a queued whole-file write owns copies and leaks nothing when an allocation fails" {
    var f: Fix = undefined;
    try f.init(null);
    defer f.deinit();
    const before = f.e.saves.plain.items.len;
    // The path, the bytes and the queue's growth are three allocations: each one failing in
    // turn leaves the queue empty and (the test allocator checks) nothing leaked.
    for (0..3) |fail_at| {
        var failing: std.testing.FailingAllocator = .init(gpa, .{ .fail_index = fail_at });
        f.e.gpa = failing.allocator();
        defer f.e.gpa = gpa;
        try t.expectError(error.OutOfMemory, saving.write(&f.e, "dir/x.txt", "bytes"));
        try t.expectEqual(before, f.e.saves.plain.items.len);
    }
    var path = "dir/x.txt".*;
    try saving.write(&f.e, &path, "bytes");
    path[0] = 'X'; // the row holds a copy
    const row = f.e.saves.plain.items[before];
    try t.expectEqualStrings("dir/x.txt", row.path);
    try t.expectEqualStrings("bytes", row.bytes);
    try t.expect(!row.append);
}

test "a text tab whose copies fail to allocate leaves no tab and leaks nothing" {
    var f: Fix = undefined;
    try f.init(null);
    defer f.deinit();
    const tabs = &f.e.session.tabs;
    const before = tabs.tabs.items.len;
    // The title, the path and the body are copied in turn (the empty find text allocates
    // nothing): each failing leaves the copies made so far to be freed.
    for (0..3) |fail_at| {
        var failing: std.testing.FailingAllocator = .init(gpa, .{ .fail_index = fail_at });
        f.e.gpa = failing.allocator();
        defer f.e.gpa = gpa;
        try t.expectError(error.OutOfMemory, text_tab.open(&f.e, "t", "/p/t.txt", "body"));
        try t.expectEqual(before, tabs.tabs.items.len);
    }
    try text_tab.open(&f.e, "t", "/p/t.txt", "body");
    try t.expectEqual(before + 1, tabs.tabs.items.len);
    try t.expectEqualStrings("body", tabs.textView().?.body);
}

/// Gives the cell shown a pin `A`.
fn addPin(f: *Fix) !void {
    var reqs: apply.Reqs = .empty;
    defer reqs.deinit(gpa);
    const ops = try f.e.frame.allocator().alloc(doc.Op, 1);
    const pin = try edit.pin(f.e.frame.allocator(), "A", .{ 0, 0 });
    ops[0] = .{ .insert = .{ .rec = pin } };
    try apply.commit(&f.e, &reqs, f.e.active().?[0], "pin", ops);
    _ = try apply.applyReqs(&f.e, &reqs);
}

test "the symbol of a cell is saved alone, and the cell keeps its tab and its edits" {
    var f: Fix = undefined;
    try f.init(null);
    defer f.deinit();
    try f.run("file.save_as_symbol", "s");
    try t.expect(std.mem.indexOf(u8, f.e.status(), "the cell has no symbol yet") != null);
    try f.edit(f.h);
    try addPin(&f);
    try f.run("file.save_as_symbol", "a"); // the cell's own name: a library has it once
    try t.expect(std.mem.indexOf(u8, f.e.status(), "a.shprim") != null);
    try f.run("file.save_as_symbol", "s");
    const text = try f.read("s.shprim");
    defer gpa.free(text);
    const want = "schemify 1 shprim\n  doc seed\n\npin A inout 0 0\n\nimpl spice spice\n";
    try t.expectEqualStrings(want, text);
    try t.expectEqualStrings("s.shprim", f.e.session.docs.name(f.e.active().?[0]));
    try t.expect(f.e.project.isDirty(f.h));
}

test "a new symbol says what it lacks, and is saved once it has a pin" {
    var f: Fix = undefined;
    try f.init(null);
    defer f.deinit();
    try f.run("file.clear_symbol", "");
    for ([_][2][]const u8{ .{ "file.save", "" }, .{ "file.save_as", "sym" } }) |c| {
        try f.run(c[0], c[1]);
        try t.expect(std.mem.startsWith(u8, f.e.status(), "Not saved: a symbol needs a pin"));
    }
    try f.run("file.save_as", "my sym");
    try t.expect(std.mem.startsWith(u8, f.e.status(), "Not saved: a cell's name is one word"));
    try addPin(&f);
    try f.run("file.save_as", "sym");
    const text = try f.read("sym.shprim");
    defer gpa.free(text);
    try t.expect(std.mem.indexOf(u8, text, "impl spice spice") != null);
    try t.expectEqual(.symbol, f.e.active().?[1]); // it has no schematic to show
}
