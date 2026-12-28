//! The `runs edit` executors: `netlist.stage`, `edit.stage`, `file.stage`. Each stages a change the
//! person accepts or rejects; none commits. A row not landed says so instead of a silent success:
//!
//! - `netlist.stage`: `netlist.zig`.
//! - `edit.stage`: op text on the records with no geometry, through the editor's stage port as one
//!   atomic stage; an op on a drawn record is refused (the schematic changes only through
//!   `netlist.stage`). A path that names no file opens a new document of its kind (the port),
//!   written when the person accepts.
//! - `file.stage`: a whole file that is not a design document, kept in the harness's staged-files
//!   table (`Harness.files`) and written only when the person accepts.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const json = @import("../../../entity/json/json.zig");
const doc = @import("../../../entity/doc/doc.zig");
const platform = @import("../../platform/platform.zig");
const format = @import("../../../entity/format/format.zig");
const toolcenter = @import("../../../entity/toolcenter/toolcenter.zig");
const call_mod = @import("call.zig");
const reads = @import("reads.zig");
const gate_state = @import("gate_state.zig");
const seen = @import("seen.zig");
const Harness = call_mod.Harness;
const Reply = call_mod.Reply;
const Out = std.ArrayList(u8);

/// Record kinds that are drawn: `edit.stage` refuses an op on one.
const DRAWN = [_][]const u8{
    "inst", "wire", "label", "port",   "noconn", "text",  "shape", "pin",
    "line", "rect", "poly",  "circle", "arc",    "stext",
};

/// A block or file written from a text that is no longer there would lose what came since.
const MOVED = "{s}: the person, or a run, changed it since it was read: doc.read it again, and stage " ++
    "from what it says now";

/// Files `file.stage` never writes: design documents (their own tools stage them) and the
/// project's and the person's own files.
const DESIGN = [_][]const u8{ ".shcomp", ".shbench", ".shprim" };
const OWN = [_][]const u8{
    "schemify.lua", "schemify.project", "schemify.lock", "init.lua",
};

pub fn run(
    h: *Harness,
    a: Allocator,
    t: *const toolcenter.Tool,
    args: toolcenter.Args,
) Allocator.Error!Reply {
    if (std.mem.eql(u8, t.name, "netlist.stage")) return @import("netlist.zig").stage(h, a, args);
    if (std.mem.eql(u8, t.name, "edit.stage")) return editStage(h, a, args);
    if (std.mem.eql(u8, t.name, "topology.stage")) return @import("library.zig").stage(h, a, args);
    if (std.mem.eql(u8, t.name, "best.restore")) return @import("best.zig").restore(h, a, args);
    if (std.mem.eql(u8, t.name, "file.stage")) return fileStage(h, a, args);
    return .{ .err = try std.fmt.allocPrint(a, "{s}: not available in this build yet", .{t.name}) };
}

fn editStage(h: *Harness, a: Allocator, args: toolcenter.Args) Allocator.Error!Reply {
    const rel = args.str("path");
    const ops = args.str("ops");
    if (h.ports.ctx == null) return fail(a, "edit.stage", "no project in this run", .{});
    if (!isDesign(rel)) return fail(a, "edit.stage", "{s} is not a design document " ++
        "(.shcomp, .shbench, .shprim): stage other files with file.stage", .{rel});
    const abs = switch (try reads.resolve(h, a, rel)) {
        .ok => |p| p,
        .err => |e| return .{ .err = e },
    };
    if (try drawnOp(a, ops, fileKind(rel))) |word| return fail(a, "edit.stage", "{s} is drawn: change the cell " ++
        "with netlist.stage", .{word});
    if (try blockLoses(h, a, rel, abs, ops)) |why| {
        return fail(a, "edit.stage", "{s}: {s}", .{ rel, why });
    }
    const port = h.ports.stage orelse
        return fail(a, "edit.stage", "staging needs the editor's stage port, not wired in this run", .{});
    const label = try gate_state.label(h, a, rel, args.str("label"));
    // One document, however its path is written; a new one's path is the port's to judge.
    const at = if (platform.fs.exists(h.ports.ctx.?.io, abs)) try reads.tidy(a, rel) else rel;
    if (try blockOp(a, ops, fileKind(rel))) if (try port.text(port.ctx, a, at)) |now| {
        if (seen.moved(h, abs, now)) return fail(a, "edit.stage", MOVED, .{rel});
    };
    if (try port.run(port.ctx, at, ops, label)) |why| return fail(a, "edit.stage", "{s}", .{why});
    if (h.seen.contains(abs)) if (try port.text(port.ctx, a, at)) |now| try seen.note(h, abs, now);
    var out: Out = .empty;
    try out.appendSlice(a, "{\"staged\":true,\"path\":");
    try json.writeStr(rel, a, &out);
    try out.print(a, ",\"ops\":{d}{s}}}", .{ opCount(ops), try gate_state.frozenNote(h, a, rel) });
    return .{ .done = out.items };
}

fn fileStage(h: *Harness, a: Allocator, args: toolcenter.Args) Allocator.Error!Reply {
    const rel = args.str("path");
    if (h.ports.ctx == null) return fail(a, "file.stage", "no project in this run", .{});
    if (isDesign(rel)) return fail(a, "file.stage", "{s} is a design document: stage it with " ++
        "edit.stage or netlist.stage", .{rel});
    if (ownFile(rel)) |why| return fail(a, "file.stage", "{s}: {s}", .{ rel, why });
    const abs = switch (try reads.resolve(h, a, rel)) {
        .ok => |p| p,
        .err => |e| return .{ .err = e },
    };
    const max: std.Io.Limit = .limited(reads.READ_MAX);
    if (std.Io.Dir.cwd().readFileAlloc(h.ports.ctx.?.io, abs, a, max)) |now| {
        if (seen.moved(h, abs, now)) return fail(a, "file.stage", MOVED, .{rel});
    } else |e| if (e == error.OutOfMemory) return error.OutOfMemory; // a new file, or none to read
    if (try fileLoses(h, a, abs, args.str("text"))) |why| {
        return fail(a, "file.stage", "{s}: {s}", .{ rel, why });
    }
    const replaced = try h.stageFile(try reads.tidy(a, rel), abs, args.str("text"), args.str("label")) orelse
        return fail(a, "file.stage", "{d} files wait for the person already: ask them to " ++
            "accept or reject first", .{call_mod.FILES_MAX});
    var out: Out = .empty;
    try out.appendSlice(a, "{\"staged\":true,\"path\":");
    try json.writeStr(rel, a, &out);
    try out.print(a, ",\"bytes\":{d},\"replaced\":{},\"note\":\"written when the person " ++
        "accepts\"}}", .{ args.str("text").len, replaced });
    return .{ .done = out.items };
}

/// Why `new` may not replace the file at `abs` (`Kits.loses`); null when it may, or there is no
/// file that `doc.read` would show.
pub fn fileLoses(
    h: *Harness,
    a: Allocator,
    abs: []const u8,
    new: []const u8,
) Allocator.Error!?[]const u8 {
    assert(std.fs.path.isAbsolute(abs));
    const io = h.ports.ctx.?.io;
    const k = if (h.kits) |*k| k else return null;
    const max: std.Io.Limit = .limited(reads.READ_MAX);
    const old = std.Io.Dir.cwd().readFileAlloc(io, abs, a, max) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    return k.loses(io, a, old, new, std.fs.path.dirname(abs) orelse "/");
}

/// Why `ops` may not be staged on document `rel`: they replace or delete a block of lines (code,
/// a body) some of which were withheld, and do not write those again. Null when they may; a
/// document or ops that do not read are the stage port's to refuse.
fn blockLoses(
    h: *Harness,
    a: Allocator,
    rel: []const u8,
    abs: []const u8,
    ops: []const u8,
) Allocator.Error!?[]const u8 {
    const io = h.ports.ctx.?.io;
    const k = if (h.kits) |*k| k else return null;
    const decoded = switch (try doc.optext.opsFromText(a, ops, fileKind(rel))) {
        .ok => |x| x,
        .err => return null,
    };
    var new: Out = .empty;
    for (decoded) |*op| {
        const rec = switch (op.*) {
            .insert => |*i| &i.rec,
            .put => |*p| &p.rec,
            else => continue,
        };
        for (rec.verbatim) |l| try new.print(a, "{s}\n", .{l});
    }
    const open = if (h.ports.stage) |s| try s.text(s.ctx, a, try reads.tidy(a, rel)) else null;
    const max: std.Io.Limit = .limited(reads.READ_MAX);
    const cwd = std.Io.Dir.cwd();
    const bytes = open orelse (cwd.readFileAlloc(io, abs, a, max) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    });
    var said: Out = .empty;
    defer said.deinit(h.gpa);
    var d = doc.Document.fromText(h.gpa, bytes, 1, &said) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    defer d.deinit(h.gpa);
    var old: Out = .empty;
    for (decoded) |*op| {
        if (op.* != .put and op.* != .delete) continue;
        const s = op.subject();
        const table = doc.TableId.of(s.kind) orelse continue;
        for (0..d.tableLen(table)) |i| {
            const rec = try d.record(a, .at(table, @intCast(i)));
            if (rec.fields.len == 0 or !std.mem.eql(u8, rec.fields[0], s.key)) continue;
            for (rec.verbatim) |l| try old.print(a, "{s}\n", .{l});
        }
    }
    if (decoded.len == 0) assert(old.items.len == 0);
    return k.loses(io, a, old.items, new.items, std.fs.path.dirname(abs) orelse "/");
}

/// Whether an op of `ops` replaces or deletes a block of lines (a body, code, prose); text that
/// does not decode has none.
fn blockOp(a: Allocator, ops: []const u8, file: format.FileKind) Allocator.Error!bool {
    const decoded = switch (try doc.optext.opsFromText(a, ops, file)) {
        .ok => |x| x,
        .err => return false,
    };
    for (decoded) |*op| switch (op.*) {
        .put, .delete => switch (op.subject().kind) {
            .body, .code, .prose => return true,
            else => {},
        },
        else => {},
    };
    return false;
}

/// The record kind of the first op on a drawn record, else null; text that does not decode has
/// none (the stage port answers why). The decoder's own reading: a quoted word, or
/// `insert_at`, names a record like any other.
fn drawnOp(a: Allocator, ops: []const u8, file: format.FileKind) Allocator.Error!?[]const u8 {
    const decoded = switch (try doc.optext.opsFromText(a, ops, file)) {
        .ok => |x| x,
        .err => return null,
    };
    for (decoded) |*op| {
        const kind = @tagName(op.subject().kind);
        for (DRAWN) |d| if (std.mem.eql(u8, d, kind)) return d;
    }
    return null;
}

fn fileKind(rel: []const u8) format.FileKind {
    if (std.mem.endsWith(u8, rel, ".shbench")) return .shbench;
    return if (std.mem.endsWith(u8, rel, ".shprim")) .shprim else .shcomp;
}

fn opCount(ops: []const u8) usize {
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, ops, '\n');
    while (it.next()) |line| {
        if (line.len > 0 and line[0] != ' ' and line[0] != '\t') n += 1;
    }
    return n;
}

fn isDesign(rel: []const u8) bool {
    for (DESIGN) |x| if (std.mem.endsWith(u8, rel, x)) return true;
    return false;
}

/// Why `rel` cannot be staged as a whole file (`file.stage`, `python.run`'s `stage`), else null.
pub fn notStageable(rel: []const u8) ?[]const u8 {
    if (isDesign(rel)) return "a design document: stage it with edit.stage or netlist.stage";
    return ownFile(rel);
}

/// Why `rel` is not the agent's to write, else null.
fn ownFile(rel: []const u8) ?[]const u8 {
    const base = std.fs.path.basename(rel);
    for (OWN) |x| if (std.mem.eql(u8, base, x)) return "the project's or the person's own file";
    var it = std.mem.splitScalar(u8, rel, '/');
    var first = true;
    while (it.next()) |seg| : (first = false) {
        if (std.mem.eql(u8, seg, ".schemify")) return "Schemify's own state";
        if (seg.len > 1 and seg[0] == '.') return if (std.mem.eql(u8, seg, "..")) null else "a hidden file is the project's own (version control, an editor)";
        if (first and std.mem.eql(u8, seg, "lua")) return "the project's settings and Lua: use " ++
            "settings.set or config.stage, which ask the person";
    }
    return null;
}

fn fail(a: Allocator, tool: []const u8, comptime f: []const u8, args: anytype) Allocator.Error!Reply {
    return .{ .err = try std.fmt.allocPrint(a, "{s}: " ++ f, .{tool} ++ args) };
}

test "edit.stage refuses an op on a drawn record; continuation lines are not ops" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const mixed = "set_field var W1 1 \"2u\"\ninsert inst - core:res\n  at 0 0 R0\n";
    try t.expectEqualStrings("inst", (try drawnOp(a, mixed, .shbench)).?);
    // Other spellings of a drawn record are the same record.
    try t.expectEqualStrings("wire", (try drawnOp(a, "insert_at 0 wire - 0 0 100 0\n", .shcomp)).?);
    try t.expectEqualStrings("inst", (try drawnOp(a, "insert \"inst\" - core:res\n", .shcomp)).?);
    const plain = "insert impl - beh veriloga\n  model m\nset_field param W 1 2u\n";
    try t.expect(try drawnOp(a, plain, .shcomp) == null);
    try t.expect(ownFile("lua/settings.lua") != null);
    try t.expect(ownFile(".git/hooks/post-commit") != null);
    try t.expect(ownFile("models/lua/x.va") == null);
    try t.expectEqual(@as(usize, 2), opCount("insert impl - beh veriloga\n  model m\nput x\n"));
    try t.expect(ownFile("a/.schemify/x") != null);
    try t.expect(ownFile("va/opamp.va") == null);
}
