//! File → Import → xschem drawings: the program `schemify-interop` makes a project of a folder of
//! drawings (`.sch`, `.sym`), which stay as they are, and the window goes to its first cell.
//! The same is offered where a folder is opened that holds drawings and no cell. The symbols the
//! drawings place are looked for in their folder, in xschem's own library and in the kits of
//! `PDK_ROOT`; a part whose symbol is not found is left out and is a line of the import's report.
//!
//! Allocation failure is the only error; a refusal is the status line or the dialog's note.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const platform = @import("../platform/platform.zig");
const ed = @import("editor.zig");
const chores = @import("chores.zig");
const Editor = ed.Editor;
const fs = platform.fs;

/// The converter, which ships beside the app.
pub const PROGRAM = "schemify-interop";
pub const NO_PROGRAM = "It needs the program " ++ PROGRAM ++
    ", which Schemify's releases bring along";
const REPORT = "import-report";
/// Folders of symbols the program is told of at most.
const ROOTS_MAX = 24;

/// The import that runs, and the folder it writes (`gpa`-owned).
pub const Running = struct { task: platform.process.Spawned, out: []u8 };

/// Whether `path` is a drawing or a symbol of xschem.
pub fn isDrawing(path: []const u8) bool {
    return std.mem.endsWith(u8, path, ".sch") or std.mem.endsWith(u8, path, ".sym");
}

/// The drawings in the folder `dir` and those below it.
fn drawings(io: std.Io, a: Allocator, dir: []const u8) Allocator.Error!usize {
    var all: std.ArrayList([]const u8) = .empty;
    try fs.listFiles(io, a, dir, &.{}, &all);
    var n: usize = 0;
    for (all.items) |f| n += @intFromBool(std.mem.endsWith(u8, f, ".sch"));
    return n;
}

/// Offers the import where the project just opened holds drawings and no cell of its own. Whether
/// it did.
pub fn offer(e: *Editor) Allocator.Error!bool {
    const ctx = e.sim.ctx orelse return false;
    for (e.project.cells.rows.items(.lib)) |lib| if (lib == 0) return false;
    if (try drawings(ctx.io, e.frame.allocator(), e.session.root) == 0) return false;
    try ask(e, e.session.root);
    return true;
}

/// Asks where the project made of the drawings in `src` (absolute) goes: beside them.
pub fn ask(e: *Editor, src: []const u8) Allocator.Error!void {
    assert(src[0] == '/');
    const io = (e.sim.ctx orelse return).io;
    const a = e.frame.allocator();
    const n = try drawings(io, a, src);
    const name = std.fs.path.basename(src);
    if (n == 0) return e.sayf("{s} holds no xschem drawing (.sch)", .{name});
    const s = e.dialogs.strings();
    const from = try s.dupe(u8, src);
    const f = "{s} holds {d} xschem drawing{s}. Make a Schemify project of them in";
    const title = try std.fmt.allocPrint(s, f, .{ name, n, if (n == 1) "" else "s" });
    e.openText(.{ .import_to = from }, title);
    e.dialogs.open.text.note = "The drawings stay as they are.";
    var out = try std.fmt.allocPrint(s, "{s}-schemify", .{src});
    var k: u32 = 2;
    while (fs.exists(io, out)) : (k += 1) {
        out = try std.fmt.allocPrint(s, "{s}-schemify{d}", .{ src, k });
    }
    e.dialogs.open.text.typed = out;
}

/// Starts the import of the folder `src` into `given`. Why not, or null.
pub fn start(e: *Editor, src: []const u8, given: []const u8) Allocator.Error!?[]const u8 {
    const ctx = e.sim.ctx orelse return "there is no disk here";
    const a = e.frame.allocator();
    if (given.len == 0) return "Type a folder";
    if (e.saves.pending.import != null) return "Another import is running";
    const out = try std.fs.path.resolve(a, &.{ std.fs.path.dirname(src) orelse "/", given });
    const taken = fs.exists(ctx.io, out) and
        (!fs.isDir(ctx.io, out) or (try fs.children(ctx.io, a, out)).len > 0);
    if (taken) return "There is something there already: name a new folder";
    const converter = try program(ctx, a) orelse return NO_PROGRAM;
    var words: std.ArrayList([]const u8) = .empty;
    try words.appendSlice(a, &.{ converter, "xschem-import", src });
    for (try symbolFolders(ctx, a, src)) |dir| try words.appendSlice(a, &.{ "--root", dir });
    const rc = try std.fs.path.join(a, &.{ src, "xschemrc" });
    if (fs.exists(ctx.io, rc)) try words.appendSlice(a, &.{ "--xschemrc", rc });
    try words.appendSlice(a, &.{ "-o", out });
    const own = try e.gpa.dupe(u8, out);
    const task = platform.process.spawnStart(ctx, src, words.items, "", null) catch |err| {
        e.gpa.free(own);
        return if (err == error.OutOfMemory) error.OutOfMemory else @errorName(err);
    };
    e.saves.pending.import = .{ .task = task, .out = own };
    try e.sayf("importing {s}", .{std.fs.path.basename(src)});
    return null;
}

/// The converter's path; null: it is not on this computer.
pub fn program(ctx: *const platform.Context, a: Allocator) Allocator.Error!?[]const u8 {
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const found = platform.process.onPath(ctx.io, &buf, PROGRAM, ctx.environ.get("PATH"));
    return if (std.mem.eql(u8, found, PROGRAM)) null else try a.dupe(u8, found);
}

/// Where the symbols may lie that the drawings of `src` place: a reference is relative to a folder
/// of symbols or to the one above it.
fn symbolFolders(ctx: *const platform.Context, a: Allocator, src: []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    try add(ctx.io, a, &out, src);
    var all: std.ArrayList([]const u8) = .empty;
    try fs.listFiles(ctx.io, a, src, &.{}, &all);
    for (all.items) |f| if (std.mem.endsWith(u8, f, ".sym")) {
        const dir = std.fs.path.dirname(f).?;
        try add(ctx.io, a, &out, dir);
        if (dir.len > src.len) try add(ctx.io, a, &out, std.fs.path.dirname(dir).?);
    };
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const xschem = platform.process.onPath(ctx.io, &buf, "xschem", ctx.environ.get("PATH"));
    var real: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const n = std.Io.Dir.cwd().realPathFile(ctx.io, xschem, &real) catch 0;
    const bin = std.fs.path.dirname(real[0..n]) orelse "/usr/bin"; // not found: where it would be
    const prefix = std.fs.path.dirname(bin) orelse "/";
    const share = ctx.environ.get("XSCHEM_SHAREDIR") orelse
        try std.fs.path.join(a, &.{ prefix, "share", "xschem" });
    try add(ctx.io, a, &out, try std.fs.path.join(a, &.{ share, "xschem_library" }));
    try add(ctx.io, a, &out, try std.fs.path.join(a, &.{ share, "xschem_library", "devices" }));
    const kits = ctx.environ.get("PDK_ROOT") orelse return out.items;
    for (try fs.children(ctx.io, a, kits)) |kit| {
        try add(ctx.io, a, &out, try std.fs.path.join(a, &.{ kits, kit, "libs.tech", "xschem" }));
    }
    return out.items;
}

fn add(io: std.Io, a: Allocator, out: *std.ArrayList([]const u8), dir: []const u8) !void {
    if (out.items.len == ROOTS_MAX or !fs.isDir(io, dir)) return;
    for (out.items) |d| if (std.mem.eql(u8, d, dir)) return;
    try out.append(a, dir);
}

/// The pump's part: the import that ended, whose project the window goes to.
pub fn poll(e: *Editor, io: std.Io) Allocator.Error!void {
    const run = if (e.saves.pending.import) |*x| x else return;
    var said = try run.task.tryFinish() orelse return;
    defer said.deinit(e.sim.ctx.?.gpa);
    const out = run.out;
    defer e.gpa.free(out);
    run.task.deinit();
    e.saves.pending.import = null;
    // 1: something could not be read and is said; the rest is there.
    if (said.status != 0 and said.status != 1) {
        var lines = std.mem.splitBackwardsScalar(u8, std.mem.trim(u8, said.bytes, " \n"), '\n');
        return e.sayf("the import failed: {s}", .{lines.first()});
    }
    const a = e.frame.allocator();
    const path = try std.fs.path.join(a, &.{ out, REPORT ++ ".txt" });
    const report = switch (try fs.read(io, a, path)) {
        .ok => |b| b,
        .err => "",
    };
    const missing = std.mem.count(u8, report, "needs_review:missing-symbol\t");
    const lost = "imported without {d} parts whose symbols were not found: " ++ REPORT ++
        ".md lists them";
    const word = if (missing == 0)
        "imported; " ++ REPORT ++ ".md says what became of each drawing"
    else
        try std.fmt.allocPrint(a, lost, .{missing});
    // The drawing with the most in it is in front then: it is more often the design than a part.
    var all: std.ArrayList([]const u8) = .empty;
    try fs.listFiles(io, a, out, &.{}, &all);
    var first: struct { path: []const u8, bytes: usize = 0 } = .{ .path = out };
    for (all.items) |f| if (std.mem.endsWith(u8, f, ".shcomp")) switch (try fs.read(io, a, f)) {
        .ok => |b| if (b.len > first.bytes) {
            first = .{ .path = f, .bytes = b.len };
        },
        .err => {},
    };
    try chores.requestSwitch(e, first.path, true);
    e.saves.pending.switch_to.?.say = try e.gpa.dupe(u8, word);
}

test {
    std.testing.refAllDecls(@This());
}
