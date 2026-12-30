//! The folders of the disk in the chooser: Open project and Import xschem browse them, and Open
//! does once a path is typed. The chooser's filter is the path, its rows what lies there: a folder
//! is gone into, a file opened, and the folder itself opened (or imported) by a row of its own, on
//! top when there is something to open in it. A folder that is not there yet is made. The
//! Marketplace's Install from file looks for a package file the same way.
//!
//! ponytail: every folder shown is listed once more, to say what it holds, at each key typed; keep
//! the listing between keys if a slow disk shows it. Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const router = @import("../../router/dialog.zig");
const platform = @import("../platform/platform.zig");
const spines = @import("../spines/spines.zig");
const ed = @import("editor.zig");
const chores = @import("chores.zig");
const dialogs = @import("dialogs.zig");
const import_cmd = @import("import_cmd.zig");
const opening = @import("opening.zig");
const packages = @import("../packages/packages.zig");
const store_cmd = @import("store_cmd.zig");
const transfer_cmd = @import("transfer_cmd.zig");
const Editor = ed.Editor;
const Row = dialogs.Row;
const fs = platform.fs;

/// Whether the chooser for `purpose` with `typed` in its filter lists folders, not cells.
pub fn browses(purpose: router.ChooseFor, typed: []const u8) bool {
    return switch (purpose) {
        .project, .import, .package, .virtuoso => true,
        .open => typed.len > 0 and (typed[0] == '/' or typed[0] == '~'),
        else => false,
    };
}

/// Opens the chooser on the folder around the project, for a package's file on the person's own.
pub fn open(e: *Editor, purpose: router.ChooseFor) Allocator.Error!void {
    assert(browses(purpose, ""));
    const a = e.frame.allocator();
    const above = std.fs.path.dirname(e.session.root) orelse "/";
    try dialogs.openChooser(e, purpose);
    const from = if (purpose == .virtuoso) e.session.root else above; // where an export goes too
    const path = if (purpose == .package) "~" else try shown(e, a, from);
    try dialogs.refill(e, try slashed(a, path));
}

/// What a folder holds, as its row says it.
const Holds = struct {
    project: bool = false,
    cells: usize = 0,
    drawings: usize = 0,
    all: usize = 0,

    fn of(io: std.Io, a: Allocator, dir: []const u8) Allocator.Error!Holds {
        var h: Holds = .{};
        for (try fs.children(io, a, dir)) |name| h.count(name);
        return h;
    }

    fn count(h: *Holds, name: []const u8) void {
        if (name[0] == '.') return;
        h.all += 1;
        if (spines.project_file.isName(name)) h.project = true;
        if (spines.load.isCellFile(name)) h.cells += 1;
        if (std.mem.endsWith(u8, name, ".sch")) h.drawings += 1;
    }

    fn about(h: Holds, a: Allocator) Allocator.Error![]const u8 {
        if (h.project) return "project";
        if (h.cells > 0) return plural(a, h.cells, "cell");
        if (h.drawings > 0) return plural(a, h.drawings, "xschem drawing");
        return if (h.all == 0) "empty" else "";
    }

    fn plural(a: Allocator, n: usize, what: []const u8) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(a, "{d} {s}{s}", .{ n, what, if (n == 1) "" else "s" });
    }
};

/// Whether a file called `name` is one to pick.
fn opens(purpose: router.ChooseFor, name: []const u8) bool {
    return switch (purpose) {
        .import => false,
        .package => std.mem.endsWith(u8, name, "." ++ packages.file.EXT),
        .virtuoso => std.mem.endsWith(u8, name, transfer_cmd.EXT),
        else => spines.load.isCellFile(name),
    };
}

/// The rows of the folder `typed` names, those that start with its last word.
pub fn rows(
    e: *const Editor,
    purpose: router.ChooseFor,
    typed: []const u8,
    a: Allocator,
    out: *std.ArrayList(Row),
) Allocator.Error!void {
    const io = (e.sim.ctx orelse return).io;
    const path = try whole(e, a, typed);
    const inside = typed.len == 0 or typed[typed.len - 1] == '/';
    const dir = if (inside) path else std.fs.path.dirname(path) orelse "/";
    const word = if (inside) "" else std.fs.path.basename(path);
    const one_file = purpose == .package or purpose == .virtuoso;
    if (!fs.isDir(io, dir)) return make(a, out, purpose, path);
    var here: Holds = .{};
    var exact = inside;
    for (try fs.children(io, a, dir)) |name| {
        if (name[0] == '.' or !std.unicode.utf8ValidateSlice(name)) continue;
        here.count(name);
        if (!std.ascii.startsWithIgnoreCase(name, word)) continue;
        const full = try std.fs.path.join(a, &.{ dir, name });
        if (fs.isDir(io, full)) {
            exact = exact or std.mem.eql(u8, name, word);
            const held = if (one_file) Holds{ .all = 1 } else try Holds.of(io, a, full);
            const about = try held.about(a);
            const label = try slashed(a, name);
            try out.append(a, .{ .label = label, .about = about, .pick = .{ .folder = full } });
        } else if (opens(purpose, name)) {
            exact = exact or std.mem.eql(u8, name, word);
            try out.append(a, .{ .label = name, .pick = .{ .file = full } });
        }
    }
    if (!exact) return make(a, out, purpose, path);
    if (!inside) return;
    if (dir.len > 1) {
        const above = std.fs.path.dirname(dir).?;
        const pick: router.Pick = .{ .folder = above };
        try out.append(a, .{ .label = "../", .about = "the folder above", .pick = pick });
    }
    if (one_file) return; // never a folder
    const useful = if (purpose == .import)
        here.drawings > 0
    else
        here.project or here.cells + here.drawings > 0 or here.all == 0;
    const about = if (useful) try here.about(a) else "nothing to open in it";
    const label = if (purpose == .import) "Import this folder" else "Open this folder";
    if (purpose == .import and !useful) return; // its folders may hold some
    const row: Row = .{ .label = label, .about = about, .pick = .{ .file = dir } };
    try out.insert(a, if (useful) 0 else out.items.len, row);
}

/// The row that makes the folder `path`, for a project to begin in.
fn make(
    s: Allocator,
    out: *std.ArrayList(Row),
    purpose: router.ChooseFor,
    path: []const u8,
) Allocator.Error!void {
    if (purpose != .project or std.fs.path.extension(path).len > 0) return;
    const f = "Make the folder {s} and open it";
    const label = try std.fmt.allocPrint(s, f, .{std.fs.path.basename(path)});
    try out.append(s, .{ .label = label, .about = "a new project", .pick = .{ .file = path } });
}

/// The person took `path` (absolute): a folder or a file to open, a folder to import, or a
/// package's file.
pub fn picked(e: *Editor, purpose: router.ChooseFor, path: []const u8) Allocator.Error!void {
    assert(path[0] == '/');
    const io = (e.sim.ctx orelse return).io;
    if (purpose == .import) return import_cmd.ask(e, path);
    if (purpose == .package) return store_cmd.fromFile(e, path);
    if (purpose == .virtuoso) return transfer_cmd.importFile(e, path);
    if (!fs.exists(io, path)) std.Io.Dir.cwd().createDirPath(io, path) catch |err| {
        return e.sayf("{s} cannot be made: {s}", .{ path, platform.osText(err) });
    };
    if (!fs.isDir(io, path) and try opening.openHere(e, path, .open)) return;
    try chores.requestSwitch(e, path, true);
}

/// The absolute path `typed` means: from the person's home after `~`, else from the folder around
/// the project.
fn whole(e: *const Editor, a: Allocator, typed: []const u8) Allocator.Error![]const u8 {
    const home = e.sim.ctx.?.environ.get("HOME") orelse "/";
    if (typed.len > 0 and typed[0] == '~') {
        const rest = std.mem.trimStart(u8, typed[1..], "/");
        return std.fs.path.resolve(a, &.{ home, rest });
    }
    return std.fs.path.resolve(a, &.{ std.fs.path.dirname(e.session.root) orelse "/", typed });
}

/// `path` with the person's home as `~`.
pub fn shown(e: *const Editor, a: Allocator, path: []const u8) Allocator.Error![]const u8 {
    const ctx = e.sim.ctx orelse return path;
    const home = std.mem.trimEnd(u8, ctx.environ.get("HOME") orelse return path, "/");
    const rest = std.mem.cutPrefix(u8, path, home) orelse return path;
    if (home.len == 0 or (rest.len > 0 and rest[0] != '/')) return path;
    return std.mem.concat(a, u8, &.{ "~", rest });
}

/// `path` with the slash that says it is a folder.
fn slashed(a: Allocator, path: []const u8) Allocator.Error![]const u8 {
    if (path[path.len - 1] == '/') return path;
    return std.mem.concat(a, u8, &.{ path, "/" });
}

/// Goes into the folder `path`.
pub fn enter(e: *Editor, path: []const u8) Allocator.Error!void {
    const a = e.frame.allocator();
    try dialogs.refill(e, try slashed(a, try shown(e, a, path)));
    e.dialogs.focus_next = "dialog.choose.filter";
}

test {
    std.testing.refAllDecls(@This());
}
