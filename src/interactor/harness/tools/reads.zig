//! The `runs reads` executors: the one name switch of the rows, which `doc.read` and `file.list`
//! answer here. Every path goes through `resolve` first: project-relative, never under a kit root
//! and never outside the project after `..` and symbolic links; `doc.read` learns the kit files a
//! text includes, so the harness's last pass drops their lines.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const json = @import("../../../entity/json/json.zig");
const toolcenter = @import("../../../entity/toolcenter/toolcenter.zig");
const call_mod = @import("call.zig");
const reply = @import("reply.zig");
const sim = @import("reads_sim.zig");
const project = @import("reads_project.zig");
const kit_text = @import("../../../entity/harness/harness.zig").kits;
const design = @import("reads_design.zig");
const misc = @import("reads_misc.zig");
const find = @import("reads_find.zig");
const store = @import("reads_store.zig");
const ui = @import("reads_ui.zig");
const images = @import("images.zig");
const layout_reads = @import("layout_reads.zig");
const waves = @import("waves.zig");
const Harness = call_mod.Harness;
const Reply = call_mod.Reply;
const Tool = toolcenter.Tool;
const Args = toolcenter.Args;
const Out = std.ArrayList(u8);

/// Bytes `doc.read` reads of one file.
pub const READ_MAX: usize = 16 << 20;

/// The `runs reads` rows the core answers.
const Row = enum {
    @"doc.read",
    @"file.list",
    @"netlist.read",
    @"layout.read",
    @"layout.image",
    @"layout.report",
    @"layout.tools",
    @"results.read",
    @"results.list",
    @"sim.log",
    @"waves.list",
    @"waves.read",
    @"waves.measure",
    @"waves.op",
    @"waves.noise",
    @"sim.active",
    @"sim.list",
    @"python.env",
    @"doc.tree",
    @"doc.list",
    @"project.info",
    check,
    @"netlist.emit",
    @"netlist.script",
    @"netlist.dialects",
    @"pdk.devices",
    @"pdk.info",
    @"pdk.list",
    @"store.list",
    @"store.info",
    @"packages.list",
    @"settings.list",
    @"keymap.list",
    @"file.search",
    @"doc.find",
    @"doc.diff",
    @"elab.nets",
    @"expr.eval",
    @"select.get",
    @"select.set",
    @"ui.state",
    @"edit.show",
    @"waves.show",
    @"doc.image",
    @"waves.image",
    @"ui.screenshot",
};

/// Runs a `runs reads` row (paths through `resolve` first): each row goes to the file that owns its
/// data; a name no file owns answers `notYet`.
pub fn run(h: *Harness, a: Allocator, t: *const Tool, args: Args) Allocator.Error!Reply {
    assert(t.runs == .reads);
    const row = std.meta.stringToEnum(Row, t.name) orelse return reply.notYet(a, t.name);
    return switch (row) {
        .@"doc.read" => docRead(h, a, args),
        .@"file.list" => fileList(h, a, args),
        .@"netlist.read" => @import("netlist.zig").read(h, a, args),
        .@"layout.read" => layout_reads.read(h, a, args),
        .@"layout.image" => images.layoutImage(h, a, args),
        .@"layout.report" => layout_reads.report(h, a, args),
        .@"layout.tools" => layout_reads.tools(h, a),
        .@"results.read",
        .@"results.list",
        .@"sim.log",
        .@"waves.list",
        .@"waves.read",
        .@"waves.measure",
        .@"waves.op",
        .@"waves.noise",
        => waves.run(h, a, t.name, args),
        .@"sim.active" => sim.active(h, a),
        .@"sim.list" => sim.list(h, a),
        .@"python.env" => sim.pythonEnv(h, a),
        .@"doc.tree" => design.docTree(h, a, args),
        .@"doc.list" => project.docList(h, a, args),
        .@"project.info" => project.projectInfo(h, a),
        .check => design.check(h, a, args),
        .@"netlist.emit" => design.emit(h, a, args),
        .@"netlist.script" => design.script(h, a, args),
        .@"netlist.dialects" => design.dialects(h, a),
        .@"pdk.devices" => project.pdkDevices(h, a, args),
        .@"pdk.info" => project.pdkInfo(h, a),
        .@"pdk.list" => store.kits(h, a),
        .@"store.list" => store.list(h, a),
        .@"store.info" => store.info(h, a, args),
        .@"packages.list" => store.installed(h, a, args),
        .@"settings.list" => misc.settingsList(h, a, args),
        .@"keymap.list" => misc.keymapList(h, a, args),
        .@"file.search" => misc.fileSearch(h, a, args),
        .@"doc.find" => find.docFind(h, a, args),
        .@"doc.diff" => find.docDiff(h, a, args),
        .@"elab.nets" => find.elabNets(h, a, args),
        .@"expr.eval" => misc.exprEval(h, a, args),
        .@"select.get" => ui.selectGet(h, a),
        .@"select.set" => ui.selectSet(h, a, args),
        .@"ui.state" => ui.state(h, a),
        .@"edit.show" => ui.editShow(h, a, args),
        .@"waves.show" => ui.wavesShow(h, a, args),
        .@"doc.image" => images.docImage(h, a, args),
        .@"waves.image" => images.wavesImage(h, a, args),
        .@"ui.screenshot" => images.screenshot(h, a),
    };
}

/// A resolved path or the refusal.
pub const Resolved = @import("kits.zig").Resolved;

/// Project-relative `rel` without `.` and `..` steps: `./ota/x` and `ota/x` are one document.
pub fn tidy(a: Allocator, rel: []const u8) Allocator.Error![]const u8 {
    const r = try std.fs.path.resolve(a, &.{rel});
    return if (std.mem.eql(u8, r, ".")) rel else r;
}

/// `rel` under the project root, canonical and never under a kit root; else the refusal.
pub fn resolve(h: *const Harness, a: Allocator, rel: []const u8) Allocator.Error!Resolved {
    assert(h.ports.root.len > 0);
    if (h.kits) |*k| return k.resolveRead(h.ports.ctx.?.io, a, rel);
    if (rel.len == 0 or std.fs.path.isAbsolute(rel)) {
        return .{ .err = try std.fmt.allocPrint(a, "{s}: paths are project-relative", .{rel}) };
    }
    if (h.ports.root.len + rel.len + 1 >= std.fs.max_path_bytes) {
        return .{ .err = @import("kits.zig").TOO_LONG };
    }
    const io = h.ports.ctx.?.io;
    const root = Io.Dir.cwd().realPathFileAlloc(io, h.ports.root, a) catch h.ports.root;
    const joined = try std.fs.path.resolve(a, &.{ root, rel });
    // Lexically first (`..`), then through symbolic links when the file exists.
    const real = Io.Dir.cwd().realPathFileAlloc(io, joined, a) catch joined;
    const inside = std.mem.startsWith(u8, real, root) and
        (real.len == root.len or real[root.len] == '/');
    if (!inside) return .{ .err = try std.fmt.allocPrint(a, "{s}: outside the project", .{rel}) };
    return .{ .ok = real };
}

fn docRead(h: *Harness, a: Allocator, args: Args) Allocator.Error!Reply {
    assert(h.ports.root.len > 0);
    if (h.ports.ctx == null) return reply.notYet(a, "doc.read");
    const rel = args.str("path");
    const path = switch (try resolve(h, a, rel)) {
        .ok => |p| p,
        .err => |e| return .{ .err = e },
    };
    const io = h.ports.ctx.?.io;
    // The editor's text when the document is open (an accepted unsaved edit counts), else the file.
    const open_text = if (h.ports.stage) |s| try s.text(s.ctx, a, try tidy(a, rel)) else null;
    const text = open_text orelse (Io.Dir.cwd().readFileAlloc(io, path, a, .limited(READ_MAX)) catch |e|
        return .{ .err = switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.FileNotFound => try std.fmt.allocPrint(a, "{s}: no such file (file.list and " ++
                "doc.list show the project's)", .{rel}),
            error.IsDir => try std.fmt.allocPrint(a, "{s}: a directory: file.list lists it", .{rel}),
            error.StreamTooLong => try std.fmt.allocPrint(a, "{s}: over {d} MiB, not a file to " ++
                "read as text", .{ rel, READ_MAX >> 20 }),
            else => try std.fmt.allocPrint(a, "{s}: {s}", .{ rel, @errorName(e) }),
        } });
    if (std.mem.indexOfScalar(u8, text[0..@min(text.len, 4096)], 0) != null) return .{
        .err = try std.fmt.allocPrint(a, "{s}: a binary file, not text (waves.read for raw " ++
            "results, layout.read for GDS)", .{rel}),
    };
    try @import("seen.zig").note(h, path, text);
    // A netlist or deck names kit files: learn them so the scrub drops any pasted line.
    if (h.kits) |*k| try k.learnIncludes(io, a, text, std.fs.path.dirname(path) orelse "/");
    var total: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |_| total += 1;
    if (std.mem.endsWith(u8, text, "\n") or text.len == 0) total -= 1; // Rust's `lines()`
    const offset: usize = @intCast(args.int("offset", 0));
    const limit: usize = @intCast(args.int("limit", if (args.detailed()) 4000 else 400));
    var shown: Out = .empty;
    var n: usize = 0;
    lines = std.mem.splitScalar(u8, text, '\n');
    var i: usize = 0;
    // Model cards are left out here, followed from the file's first line: the scrub sees the page
    // only, and of a page that starts inside a card nothing tells it so. A line left out counts
    // as read, so the next page goes on after it.
    var card = false;
    var rest: u32 = 0;
    while (lines.next()) |l| : (i += 1) {
        if (i >= total or n == limit) break;
        card = kit_text.inCard(l, card);
        if (i < offset) continue;
        n += 1;
        if (card) {
            rest += 1;
            continue;
        }
        if (n > rest + 1) try shown.append(a, '\n');
        try shown.appendSlice(a, std.mem.trimEnd(u8, l, "\r"));
    }
    assert(rest <= n);
    var out: Out = .empty;
    try out.appendSlice(a, "{\"path\":");
    try json.writeStr(rel, a, &out);
    try out.print(a, ",\"lines_total\":{d},\"offset\":{d},\"text\":", .{ total, offset });
    try json.writeStr(shown.items, a, &out);
    if (h.kits) |*k| try k.withheld(a, &out, shown.items, rest);
    try more(a, &out, total, offset + n, "lines");
    try out.append(a, '}');
    return .{ .done = out.items };
}

fn fileList(h: *Harness, a: Allocator, args: Args) Allocator.Error!Reply {
    assert(h.ports.root.len > 0);
    if (h.ports.ctx == null) return reply.notYet(a, "file.list");
    const rel = args.optStr("dir") orelse ".";
    const path = switch (try resolve(h, a, rel)) {
        .ok => |p| p,
        .err => |e| return .{ .err = e },
    };
    const io = h.ports.ctx.?.io;
    var dir = Io.Dir.cwd().openDir(io, path, .{ .iterate = true }) catch |e|
        return .{ .err = try std.fmt.allocPrint(a, "{s}: {s}", .{ rel, @errorName(e) }) };
    defer dir.close(io);
    const limit: usize = @intCast(args.int("limit", 50));
    const offset: usize = @intCast(args.int("offset", 0));
    const glob = args.optStr("glob") orelse "";
    if (std.mem.indexOfScalar(u8, glob, '/') != null) return .{ .err = try std.fmt.allocPrint(a, "file.list " ++
        "`glob`: `{s}` has a `/`: name the directory in `dir`, and a pattern of one name here", .{glob}) };
    const Entry = struct {
        name: []const u8,
        is_dir: bool,

        fn less(_: void, x: @This(), y: @This()) bool {
            return std.mem.order(u8, x.name, y.name) == .lt;
        }
    };
    var names: std.ArrayList(Entry) = .empty;
    var it = dir.iterate();
    while (it.next(io) catch |e|
        return .{ .err = try std.fmt.allocPrint(a, "{s}: {s}", .{ rel, @errorName(e) }) }) |e|
    {
        if (e.name[0] == '.' or (glob.len > 0 and !globMatch(glob, e.name))) continue;
        // tidy: allow(allocation-in-loop) one name a directory entry, in the call's arena
        try names.append(a, .{ .name = try a.dupe(u8, e.name), .is_dir = e.kind == .directory });
    }
    std.mem.sort(Entry, names.items, {}, Entry.less);
    const from = @min(offset, names.items.len);
    const shown = names.items[from..][0..@min(limit, names.items.len - from)];
    var out: Out = .empty;
    try out.appendSlice(a, "{\"files\":[");
    for (shown, 0..) |e, i| {
        if (i > 0) try out.append(a, ',');
        try out.appendSlice(a, "{\"name\":");
        try json.writeStr(e.name, a, &out);
        if (e.is_dir) {
            try out.appendSlice(a, ",\"kind\":\"dir\"}");
            continue;
        }
        const size = if (dir.statFile(io, e.name, .{})) |s| s.size else |_| 0;
        try out.print(a, ",\"size\":{d}}}", .{size});
    }
    try out.print(a, "],\"total\":{d}", .{names.items.len});
    try more(a, &out, names.items.len, from + shown.len, "files");
    try out.append(a, '}');
    return .{ .done = out.items };
}

/// The `more` member of a paged list: how many rows are left and the offset of the next one.
pub fn more(a: Allocator, out: *Out, total: usize, next: usize, what: []const u8) Allocator.Error!void {
    if (total <= next) return;
    try out.print(a, ",\"more\":\"{d} more {s}: offset {d}\"", .{ total - next, what, next });
}

/// Whether every word of `query` is in `text` (any case); an empty query matches.
pub fn hasWords(text: []const u8, query: []const u8) bool {
    var words = std.mem.tokenizeAny(u8, query, " \t");
    while (words.next()) |w| if (std.ascii.findIgnoreCase(text, w) == null) return false;
    return true;
}

/// `*` matches any run, `?` one byte; nothing else is special. One step back to the last
/// `*` is enough, so it is O(pattern x name) whatever the pattern.
pub fn globMatch(p: []const u8, s: []const u8) bool {
    var i: usize = 0;
    var j: usize = 0;
    var star: ?usize = null;
    var mark: usize = 0;
    while (j < s.len) {
        if (i < p.len and p[i] == '*') {
            star = i;
            mark = j;
            i += 1;
        } else if (i < p.len and (p[i] == '?' or p[i] == s[j])) {
            i += 1;
            j += 1;
        } else if (star) |x| {
            i = x + 1;
            mark += 1;
            j = mark;
        } else return false;
    }
    while (i < p.len and p[i] == '*') i += 1;
    return i == p.len;
}

test "glob" {
    try std.testing.expect(globMatch("*.shcomp", "ota.shcomp"));
    try std.testing.expect(!globMatch("*.shcomp", "ota.shbench"));
    try std.testing.expect(globMatch("o?a*", "ota.x"));
    try std.testing.expect(globMatch("*a*b*", "xxaxxbxx"));
    try std.testing.expect(!globMatch("*a*a*a*a*a*a*a*a*a*b", &@as([4096]u8, @splat('a'))));
}
