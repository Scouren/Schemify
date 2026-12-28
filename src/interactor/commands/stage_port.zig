//! The editor's side of the harness's stage port (harness `Ports.stage`): the open text of a cell,
//! and op text staged on it as one atomic `Mode.stage` transaction. The person accepts the stage
//! whole (`edit.accept_staged`: one commit, one undo entry) or rejects it. The harness never names
//! `Editor`; its glue (`EditorStage`) calls these.
//!
//! The stage is atomic: `edit.accept_change` and `edit.reject_change` cannot split it, and it
//! stands on the atomic stages before it, so the oldest is accepted first and the newest rejected
//! first (`decide` says so). A cell the editor has not open is opened first (`open`), in a tab the
//! person sees.
//!
//! The staged view (`overlay`): every document's text with the person's unsaved edits and, on it,
//! its atomic stages in order. A read of it makes a copy; no open document is touched.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../../entity/doc/doc.zig");
const Res = @import("../platform/platform.zig").Res;
const ed = @import("editor.zig");
const apply = @import("apply.zig");
const visual_cmd = @import("visual_cmd.zig");
const Editor = ed.Editor;
const format = @import("../../entity/format/format.zig");

/// The canonical text of the document opened from absolute `path`, its atomic stages applied, in
/// `a`; null when the editor has no such document open. Without its stages when they no longer
/// apply (`overlay` says that).
pub fn text(e: *Editor, a: Allocator, path: []const u8) Allocator.Error!?[]const u8 {
    assert(path.len > 0);
    const h = e.session.docs.handleOf(&e.project, path) orelse return null;
    return switch (try staged(e, a, h)) {
        .ok => |x| x,
        .err => try e.project.doc(h).?.canonical(a),
    };
}

/// A document as the staged view has it: its absolute path and text.
pub const Cell = struct { path: []const u8, bytes: []const u8 };

/// The documents whose staged view is not what their file holds: unsaved edits or atomic stages.
/// The refusal when a stage no longer applies to what the person made of its document.
pub fn overlay(e: *Editor, a: Allocator) Allocator.Error!Res([]const Cell) {
    const docs = &e.session.docs;
    assert(docs.handle.items.len == docs.path.items.len);
    var out: std.ArrayList(Cell) = try .initCapacity(a, docs.handle.items.len);
    for (docs.handle.items, docs.path.items) |h, path| {
        const waits = for (doc.requests.stages(&e.project, h)) |s| {
            if (s.atomic) break true;
        } else false;
        if (!waits and !doc.open.isDirty(&e.project, h)) continue;
        switch (try staged(e, a, h)) {
            .ok => |x| out.appendAssumeCapacity(.{ .path = path, .bytes = x }),
            .err => |code| return .{ .err = try std.fmt.allocPrint(a, "{s}: its staged edits no " ++
                "longer apply to the document as the person has it now ({s}): ask them to " ++
                "reject those, then stage again", .{ path, code }) },
        }
    }
    return .{ .ok = out.items };
}

/// The canonical text of open document `h` with its atomic stages applied, or the code of the
/// first that does not apply.
fn staged(e: *Editor, a: Allocator, h: doc.open.DocHandle) Allocator.Error!Res([]const u8) {
    const o = e.project.openRef(h).?;
    if (o.stages.items.len == 0) return .{ .ok = try o.doc.canonical(a) };
    var d = try o.doc.clone(e.gpa, e.project.origins.take());
    defer d.deinit(e.gpa);
    var scratch: std.heap.ArenaAllocator = .init(e.gpa);
    defer scratch.deinit();
    if (try doc.stages.applyWhole(&d, e.gpa, scratch.allocator(), o, null)) |errs| {
        assert(errs.len > 0);
        return .{ .err = errs[0].code.asStr() };
    }
    return .{ .ok = try d.canonical(a) };
}

/// Stages `ops` on the document opened from absolute `path`, labelled `label`. Null when staged,
/// else why not (in `a`).
pub fn stage(
    e: *Editor,
    reqs: *apply.Reqs,
    a: Allocator,
    path: []const u8,
    ops: []const u8,
    label: []const u8,
) Allocator.Error!?[]const u8 {
    assert(label.len > 0);
    const h = e.session.docs.handleOf(&e.project, path) orelse
        return try std.fmt.allocPrint(a, "{s} is not open: ask the person to open it", .{path});
    const kind = e.project.doc(h).?.kind;
    const decoded = switch (try doc.optext.opsFromText(e.frame.allocator(), ops, kind)) {
        .ok => |o| o,
        .err => |errs| return try std.fmt.allocPrint(a, "op {d}: {s} ({s})", .{
            errs[0].op,
            errs[0].code.asStr(),
            errs[0].code.meaning(),
        }),
    };
    const before = doc.requests.stages(&e.project, h).len;
    const tx: doc.Transaction = .{ .label = label, .mode = .stage, .ops = decoded, .atomic = true };
    try apply.pushReq(e, reqs, h, .{ .tx = tx });
    _ = try apply.applyReqs(e, reqs);
    if (doc.requests.stages(&e.project, h).len == before + 1) return null;
    const why = try a.dupe(u8, e.status());
    return switch (try staged(e, a, h)) {
        .ok => why,
        .err => |code| try std.fmt.allocPrint(a, "the edits staged on it before no longer apply " ++
            "to the document as the person has it now ({s}): ask them to reject those", .{code}),
    };
}

/// Opens `bytes`, the file at absolute `path` (`rel` under the project root), as a document
/// in a new tab, as the open command does once the app has read the file: in the
/// project's own library. Null when opened, else why not (in `a`).
pub fn open(
    e: *Editor,
    a: Allocator,
    path: []const u8,
    rel: []const u8,
    bytes: []const u8,
) Allocator.Error!?[]const u8 {
    assert(rel.len > 0);
    assert(e.session.docs.handleOf(&e.project, path) == null);
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    defer diags.deinit(e.gpa);
    const o = e.project.open(e.gpa, "", rel, bytes, null, &diags) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return try std.fmt.allocPrint(a, "{s}: cannot open: {t}", .{ rel, err }),
    };
    e.gpa.free(o.diags);
    const name = std.fs.path.basename(rel);
    const journal = try std.fs.path.join(a, &.{ e.session.root, ".schemify", "journal", name });
    try e.session.docs.add(e.gpa, o.handle, path, journal);
    try e.session.tabs.openTab(e.gpa, &e.sel, o.handle, .schematic, false);
    e.flags.ui_stale = true;
    return null;
}

/// `edit.accept_staged.d<index>_<generation>_<id>` and `edit.reject_staged.…`: commits stage `id`
/// of that document whole (one undo entry, its label kept) or drops it. Returns whether anything
/// changed; a stale or malformed argument is said in the status.
pub fn decide(e: *Editor, reqs: *apply.Reqs, accept: bool, arg: []const u8) Allocator.Error!bool {
    assert(reqs.items.len < ed.REQUESTS_MAX);
    const name = if (accept) "edit.accept_staged" else "edit.reject_staged";
    // No `d<index>_<generation>_<stage>`: the stage under review, or the one `arg` numbers.
    const at = parseArg(arg) orelse return visual_cmd.decideOwn(e, reqs, accept, arg);
    const h: doc.open.DocHandle = .{ .index = at[0], .generation = at[1] };
    const id: u16 = @intCast(at[2]);
    const open_stages = doc.requests.stages(&e.project, h);
    const known = for (open_stages) |s| {
        if (s.id == id) break true;
    } else false;
    if (!known) {
        try e.sayf("{s}: no open stage {d} on that document", .{ name, id });
        return true;
    }
    if (doc.requests.neighbour(&e.project, h, id, accept)) |s| {
        try e.sayf("{s}: {s}: {s}", .{ name, if (accept)
            "this change starts from one before it: accept the older one first"
        else
            "a later change starts from this one: reject the newer one first", s.label });
        return true;
    }
    const before = open_stages.len;
    try apply.pushReq(e, reqs, h, if (accept) .{ .accept = id } else .{ .reject = id });
    const changed = try apply.applyReqs(e, reqs);
    assert(doc.requests.stages(&e.project, h).len <= before);
    return changed;
}

/// `d<index>_<generation>_<stage>` as its three numbers.
pub fn parseArg(arg: []const u8) ?[3]u32 {
    if (arg.len < 6 or arg[0] != 'd') return null;
    var it = std.mem.splitScalar(u8, arg[1..], '_');
    var out: [3]u32 = undefined;
    for (&out) |*n| n.* = std.fmt.parseInt(u32, it.next() orelse return null, 10) catch return null;
    if (it.next() != null or out[2] > std.math.maxInt(u16)) return null;
    return out;
}

test "staged argument parses the recorded shape only" {
    const t = std.testing;
    try t.expectEqual([3]u32{ 0, 1, 7 }, parseArg("d0_1_7").?);
    try t.expect(parseArg("d0_1") == null);
    try t.expect(parseArg("x0_1_7") == null);
    try t.expect(parseArg("d0_1_70000") == null);
    try t.expect(parseArg("d0_1_7_8") == null);
}
