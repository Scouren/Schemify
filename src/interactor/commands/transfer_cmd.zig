//! File → Import and Export: from Virtuoso, and to xschem and Virtuoso, by the program
//! `schemify-interop`. It reads and writes the project's files, so what is not saved does not
//! cross: an export waits for the person to save. What it did, and what did not cross one to one,
//! is a text tab, with what to type in Virtuoso.
//!
//! One transfer runs at a time, on a lent task (`Pending.transfer`), and the pump takes its result
//! (`poll`). Allocation failure is the only error; a refusal is the status line.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const commands = @import("../../entity/commands/cmd.zig");
const doc = @import("../../entity/doc/doc.zig");
const platform = @import("../platform/platform.zig");
const router = @import("../../router/dialog.zig");
const ed = @import("editor.zig");
const files = @import("files.zig");
const import_cmd = @import("import_cmd.zig");
const text_tab = @import("text_tab.zig");
const Cmd = commands.Cmd;
const Editor = ed.Editor;
const fs = platform.fs;

/// The file Virtuoso's side (`schemify.il`) writes and reads.
pub const EXT = ".sfyx";
/// Cells the person may name at a server.
const CELLS_MAX = 24;
/// Rows of a report its tab shows; the file has them all.
const ROWS_MAX = 400;

const Kind = enum { xschem_out, virtuoso_out, virtuoso_in, pull };

/// The transfer that runs, and what it reads or writes (`gpa`-owned): a file, a folder, or the
/// library of a server.
pub const Running = struct {
    task: platform.process.Spawned,
    kind: Kind,
    of: []u8,

    /// Waits for it.
    pub fn deinit(r: *Running, gpa: Allocator) void {
        r.task.deinit();
        gpa.free(r.of);
        r.* = undefined;
    }
};

/// Whether the cell shown can be exported: it and all others are in their files. Says why not.
pub fn ready(e: *Editor) Allocator.Error!bool {
    const h, _ = e.active() orelse return false;
    const cell = e.session.docs.pathOf(h) orelse return false;
    if (cell[0] != '/') {
        try e.refuse("it is built into Schemify: save a copy in the project first");
        return false;
    }
    const name = try unsaved(e) orelse return true;
    try e.refusef("Save {s} first: the export reads the files on the disk", .{name});
    return false;
}

/// Exports the cell shown, and those below it, to `path` (absolute): the folder of an xschem
/// library, or a file for Virtuoso.
pub fn exportTo(e: *Editor, cmd: Cmd, path: []const u8) Allocator.Error!void {
    assert(cmd == .export_xschem or cmd == .export_virtuoso);
    if (!try ready(e)) return; // an agent may have edited while the person was asked
    const cell = e.session.docs.pathOf(e.active().?[0]).?;
    const xschem = cmd == .export_xschem;
    if (e.sim.ctx) |c| if (std.fs.path.dirname(path)) |dir| {
        // tidy: allow(swallowed-error) the export says that it cannot write there
        std.Io.Dir.cwd().createDirPath(c.io, dir) catch {};
    };
    try begin(e, if (xschem) .xschem_out else .virtuoso_out, path, null, &.{
        if (xschem) "xschem-export" else "virtuoso-export",
        e.session.root,
        files.relToRoot(e.session.root, cell),
        "-o",
        path,
    });
}

/// A cell with changes that are not in its file; null: none.
fn unsaved(e: *Editor) Allocator.Error!?[]const u8 {
    var all: std.ArrayList(doc.open.DocHandle) = .empty;
    try e.project.handles(e.frame.allocator(), &all);
    for (all.items) |h| if (e.project.isDirty(h)) return e.session.docs.name(h);
    return null;
}

/// Imports the file `path` (absolute), which Virtuoso's side wrote, into the project.
pub fn importFile(e: *Editor, path: []const u8) Allocator.Error!void {
    if (!std.mem.endsWith(u8, path, EXT)) {
        return e.refuse("Virtuoso's side writes a file that ends in " ++ EXT);
    }
    try begin(e, .virtuoso_in, path, null, &.{
        "virtuoso-import", e.session.root, path, "--analoglib",
    });
}

const FIELDS = [_][2][]const u8{
    .{ "host", "Server (ssh name)" },
    .{ "vlib", "Library" },
    .{ "cells", "Cells, or all if none" },
    .{ "setup", "Setup script, if any" },
    .{ "folder", "Start folder, if any" },
};

/// Asks for the server and the library to import.
pub fn askPull(e: *Editor) Allocator.Error!void {
    const s = e.dialogs.strings();
    const fields = try s.alloc(router.Field, FIELDS.len);
    for (fields, FIELDS) |*f, x| f.* = .{ .key = x[0], .label = x[1], .value = "", .original = "" };
    const title = "Import a library from a Virtuoso server";
    e.showDialog(.{ .props = .{ .of = .pull, .title = title, .fields = fields } }, "dialog.props");
    e.dialogs.focus_next = "dialog.props.val.0";
}

/// Starts the import `fields` asks for: Virtuoso runs on the server, over ssh, and what it writes
/// is imported here. Whether the dialog is done.
pub fn pull(e: *Editor, fields: []const router.Field) Allocator.Error!bool {
    assert(fields.len == FIELDS.len);
    const a = e.frame.allocator();
    var v: [FIELDS.len][]const u8 = undefined;
    for (&v, fields) |*x, f| x.* = std.mem.trim(u8, f.value, " \t");
    const host, const vlib, const cells, const setup, const folder = v;
    if (host.len == 0 or vlib.len == 0) {
        try e.refuse("Name the server and the library");
        return false;
    }
    // Words of a command line that begin with a dash would be read as its options.
    for (v) |x| if (std.mem.startsWith(u8, x, "-")) {
        try e.refusef("{s} is no name", .{x});
        return false;
    };
    var words: std.ArrayList([]const u8) = .empty;
    try words.appendSlice(a, &.{
        "virtuoso-pull", e.session.root, "--host", host, "--vlib", vlib, "--pins", "--analoglib",
    });
    var it = std.mem.tokenizeAny(u8, cells, " ,");
    var n: usize = 0;
    while (it.next()) |cell| : (n += 1) {
        if (n == CELLS_MAX or cell[0] == '-') {
            try e.refuse("Too many cells, or one that is no name: leave them out for all");
            return false;
        }
        try words.appendSlice(a, &.{ "--cell", try a.dupe(u8, cell) });
    }
    const own = try a.dupe(u8, vlib);
    var env = if (e.sim.ctx) |c| try c.environ.clone(e.gpa) else null;
    errdefer if (env) |*m| m.deinit();
    if (env) |*m| {
        if (setup.len > 0) try m.put("SFY_CADENCE_ENV", setup);
        if (folder.len > 0) try m.put("SFY_CDS_DIR", folder);
    }
    const from = try a.dupe(u8, host);
    for (words.items) |*w| w.* = try a.dupe(u8, w.*); // the dialog's strings go with it
    e.closeDialog();
    try begin(e, .pull, own, env, words.items);
    if (e.saves.pending.transfer != null) {
        try e.sayf("Virtuoso runs on {s} for {s}: this may take minutes", .{ from, own });
    }
    return true;
}

/// Starts the program on `words` in the project's folder. `env` is taken.
fn begin(
    e: *Editor,
    kind: Kind,
    of: []const u8,
    env: ?std.process.Environ.Map,
    words: []const []const u8,
) Allocator.Error!void {
    var taken = env;
    errdefer if (taken) |*m| m.deinit();
    const a = e.frame.allocator();
    const why: []const u8 = blk: {
        const ctx = e.sim.ctx orelse break :blk "there is no disk here";
        if (e.saves.pending.transfer != null) break :blk "Another import or export is running";
        const program = try import_cmd.program(ctx, a) orelse break :blk import_cmd.NO_PROGRAM;
        const argv = try std.mem.concat(a, []const u8, &.{ &.{program}, words });
        const own = try e.gpa.dupe(u8, of);
        errdefer e.gpa.free(own);
        const task = platform.process.spawnStart(ctx, e.session.root, argv, "", taken) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            e.gpa.free(own);
            break :blk @errorName(err);
        };
        e.saves.pending.transfer = .{ .task = task, .kind = kind, .of = own };
        return e.sayf("{s} {s}", .{ switch (kind) {
            .xschem_out, .virtuoso_out => "exporting",
            .virtuoso_in, .pull => "importing",
        }, std.fs.path.basename(of) });
    };
    if (taken) |*m| m.deinit();
    taken = null;
    try e.refuse(why);
}

/// The pump's part: says what the transfer that ended did.
pub fn poll(e: *Editor, io: std.Io) Allocator.Error!void {
    const run = if (e.saves.pending.transfer) |*x| x else return;
    var said = try run.task.tryFinish() orelse return;
    defer said.deinit(e.sim.ctx.?.gpa);
    var done = run.*;
    e.saves.pending.transfer = null;
    defer done.deinit(e.gpa);
    const a = e.frame.allocator();
    const name = std.fs.path.basename(done.of);
    const out = std.mem.trim(u8, said.bytes, " \r\n");
    const in = done.kind == .virtuoso_in or done.kind == .pull;
    if (said.status != 0) {
        var lines = std.mem.splitBackwardsScalar(u8, out, '\n');
        const last = lines.first();
        const what = if (in) "imported" else "exported";
        if (lines.next() != null) try show(e, name, "why not", out);
        return e.refusef("{s} was not {s}: {s}", .{ name, what, plain(last) });
    }
    if (in) try arrived(e);
    var text: std.ArrayList(u8) = .empty;
    if (done.kind == .virtuoso_out) try inVirtuoso(e, a, done.of, &text);
    const rows = try report(e, io, a, out, &text);
    if (rows > 0 or text.items.len > 0) try show(e, name, "report", text.items);
    const f = "{s} {s}: the report lists what did not cross one to one ({d})";
    const word = if (in) "imported" else "exported";
    const of = if (done.kind == .pull) name else files.shownPath(e, done.of);
    if (rows > 0) return e.sayf(f, .{ word, of, rows });
    try e.sayf("{s} {s}", .{ word, of });
}

/// The cells of an import are the project's now: its libraries are read again, and the Explorer
/// shows them.
fn arrived(e: *Editor) Allocator.Error!void {
    e.saves.project_reload = true;
    e.saves.reload_quiet = true;
    _ = e.docks.open(e.gpa, e.panes, "explorer") catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.UnknownPane, error.EmptyDock => {},
    };
}

/// A line of the program without its name in front.
fn plain(line: []const u8) []const u8 {
    const mine = import_cmd.PROGRAM ++ ": ";
    return if (std.mem.startsWith(u8, line, mine)) line[mine.len..] else line;
}

fn show(e: *Editor, name: []const u8, what: []const u8, text: []const u8) Allocator.Error!void {
    const title = try std.fmt.allocPrint(e.frame.allocator(), "{s} ({s})", .{ name, what });
    try text_tab.show(e, title, "transfer.txt", text);
}

/// What the person types in Virtuoso to take the file at `path`, whose loader is put beside it.
fn inVirtuoso(
    e: *Editor,
    a: Allocator,
    path: []const u8,
    text: *std.ArrayList(u8),
) Allocator.Error!void {
    const ctx = e.sim.ctx orelse return;
    const dir = std.fs.path.dirname(path) orelse return;
    const program = try import_cmd.program(ctx, a) orelse return;
    var said = try platform.process.spawn(ctx, dir, &.{ program, "install-skill", dir }, "", &.{});
    defer said.deinit(ctx.gpa);
    const f = "In Virtuoso, type in the CIW:\n\n" ++
        "  load(\"{s}/schemify.il\")\n  SfyImport(\"{s}\")\n\n" ++
        "On another computer, copy both files there first and use the paths they have there.\n\n";
    try text.print(a, f, .{ dir, path });
}

/// Adds the rows of the report that the program's words `said` name to `text`; how many.
fn report(
    e: *Editor,
    io: std.Io,
    a: Allocator,
    said: []const u8,
    text: *std.ArrayList(u8),
) Allocator.Error!usize {
    const end = std.mem.lastIndexOf(u8, said, ".md)") orelse return 0;
    const from = (std.mem.lastIndexOfScalar(u8, said[0..end], '(') orelse return 0) + 1;
    const rel = try std.fmt.allocPrint(a, "{s}.txt", .{said[from..end]});
    const path = try std.fs.path.resolveAlloc(a, &.{ e.session.root, rel });
    const rows = switch (try fs.read(io, a, path)) {
        .ok => |b| b,
        .err => return 0,
    };
    const all = std.mem.count(u8, rows, "\n");
    if (all == 0) return 0;
    try text.print(a, "What did not cross one to one ({d}), also in {s}.md:\n\n", .{
        all, files.shownPath(e, path[0 .. path.len - ".txt".len]),
    });
    try grouped(a, rows, text);
    return all;
}

/// Adds `rows` (`<kind>\t<file>\t<what>`, a kind's together) to `text`, each kind under its name.
fn grouped(a: Allocator, rows: []const u8, text: *std.ArrayList(u8)) Allocator.Error!void {
    var it = std.mem.splitScalar(u8, rows, '\n');
    var last: []const u8 = "";
    var n: usize = 0;
    while (it.next()) |row| : (n += 1) {
        if (row.len == 0 or n == ROWS_MAX) break;
        var cols = std.mem.splitScalar(u8, row, '\t');
        const kind = cols.next().?;
        const file = std.fs.path.basename(cols.next() orelse "");
        if (!std.mem.eql(u8, kind, last)) {
            if (n > 0) try text.append(a, '\n');
            // `needs_review:model` as `needs review: model`.
            for (kind) |c| switch (c) {
                '_' => try text.append(a, ' '),
                ':' => try text.appendSlice(a, ": "),
                else => try text.append(a, c),
            };
            try text.append(a, '\n');
            last = kind;
        }
        try text.print(a, "  {s}: {s}\n", .{ file, cols.rest() });
    }
}

test "a report's rows stand under their kind" {
    const t = std.testing;
    var text: std.ArrayList(u8) = .empty;
    defer text.deinit(t.allocator);
    const rows = "needs_review:model\tk/a.shcomp\tno model\nneeds_review:model\tb.shcomp\tx\ty\n" ++
        "off-grid\ta.shcomp\t2 points\n";
    try grouped(t.allocator, rows, &text);
    try t.expectEqualStrings(
        "needs review: model\n  a.shcomp: no model\n  b.shcomp: x\ty\n\noff-grid\n" ++
            "  a.shcomp: 2 points\n",
        text.items,
    );
}

test "the program's name is no part of what it says" {
    const t = std.testing;
    try t.expectEqualStrings("a.shcomp: no", plain("schemify-interop: a.shcomp: no"));
    try t.expectEqualStrings("no", plain("no"));
}
