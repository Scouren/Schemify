//! The kit check of `schemify annotate`: a bench's corners -> the model files each loads
//! (`cornerFiles`) -> the names they define (`kit`: each file read whole or only inside its `.lib`
//! section, following `.include` and `.lib <file> <section>` with paths from the naming file's
//! directory, as ngspice does) -> the devices an extracted netlist calls that none defines
//! (`checkKit`). Iterative over a LIFO list; at most `KIT_FILES_MAX` distinct (path, section)
//! pairs. Unreadable files are rows in `Kit.unread`. Walks are memoised by file list.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const platform = @import("../platform/platform.zig");
const doc = @import("../../entity/doc/doc.zig");
const elab = @import("../../entity/elab/elab.zig");
const kit_lines = @import("../../entity/annotate/annotate.zig").kit_lines;
const paths = platform.paths;

/// Distinct (file, section) pairs walked at most.
pub const KIT_FILES_MAX = 4096;

/// A model file and the section to read (null: whole).
pub const File = struct { path: []const u8, section: ?[]const u8 };

/// The names a corner defines (sorted, unique, lowercase) and the files it could not read.
pub const Kit = struct { names: []const []const u8, unread: []const []const u8 };

/// `path` joined to `dir`, an absolute `path` replacing it (Rust's `Path::join`).
fn join(a: Allocator, dir: []const u8, path: []const u8) Allocator.Error![]const u8 {
    assert(dir.len < std.math.maxInt(u32));
    assert(path.len > 0);
    if (path[0] == '/' or dir.len == 0) return a.dupe(u8, path);
    const j = try std.fmt.allocPrint(a, "{s}/{s}", .{ std.mem.trimEnd(u8, dir, "/"), path });
    assert(j.len > path.len);
    return j;
}

/// A corner's model path: `~/` from `HOME` when set, else against `dir`.
fn cornerPath(
    ctx: *const platform.Context,
    a: Allocator,
    dir: []const u8,
    path: []const u8,
) Allocator.Error![]const u8 {
    assert(path.len > 0);
    if (std.mem.startsWith(u8, path, "~/")) {
        if (platform.env.envVar(ctx, "HOME")) |home| return join(a, home, path[2..]);
    }
    const p = try join(a, dir, path);
    assert(p.len >= path.len);
    return p;
}

/// Walks the corner `files`, collecting the `.subckt` and `.model` names.
pub fn kit(io: std.Io, a: Allocator, files: []const File) Allocator.Error!Kit {
    assert(files.len < KIT_FILES_MAX);
    var names: std.ArrayList([]const u8) = .empty;
    var unread: std.ArrayList([]const u8) = .empty;
    var todo: std.ArrayList(File) = .empty;
    var i = files.len;
    while (i > 0) : (i -= 1) try todo.append(a, files[i - 1]);
    var seen: std.StringHashMapUnmanaged(void) = .empty;
    var pulls: std.ArrayList(kit_lines.Pull) = .empty;
    // Bounded: each pass pops one pair, and at most KIT_FILES_MAX distinct pairs are read.
    while (todo.pop()) |f| {
        const path = try paths.normal(a, f.path);
        const key = try std.fmt.allocPrint(a, "{s}\x00{s}", .{ path, f.section orelse "\x01" });
        if ((try seen.getOrPut(a, key)).found_existing) continue;
        if (seen.count() > KIT_FILES_MAX) {
            try unread.append(
                a,
                try std.fmt.allocPrint(
                    a,
                    "more than {d} model files",
                    .{KIT_FILES_MAX},
                ),
            );
            break;
        }
        const text = switch (try platform.fs.read(io, a, path)) {
            .ok => |b| b,
            .err => |e| {
                try unread.append(a, e);
                continue;
            },
        };
        const dir = std.fs.path.dirname(path) orelse "";
        pulls.clearRetainingCapacity();
        try kit_lines.file(a, text, f.section, &names, &pulls);
        for (pulls.items) |p| try todo.append(
            a,
            .{
                .path = try join(
                    a,
                    dir,
                    p.path,
                ),
                .section = p.section,
            },
        );
    }
    std.mem.sortUnstable([]const u8, names.items, {}, less);
    var n: usize = 0;
    for (names.items) |x| {
        if (n > 0 and std.mem.eql(u8, names.items[n - 1], x)) continue;
        names.items[n] = x;
        n += 1;
    }
    assert(seen.count() <= KIT_FILES_MAX + 1);
    return .{ .names = names.items[0..n], .unread = unread.items };
}

/// One finding of `checkKit`: `note` or `warning`, and the message.
pub const Finding = struct { level: []const u8, msg: []const u8 };

/// Walked kits by their file list (`fileKey`).
pub const Memo = std.StringHashMapUnmanaged(Kit);

/// What `checkKit` checks: bench `bench` of `project` under config `config`, against the
/// devices in `needs` (sorted, lowercase); `bench_dir` and `root` resolve corner paths.
pub const Check = struct {
    project: *const doc.project.Project,
    bench: doc.open.DocHandle,
    config: []const u8,
    env: []const doc.Assignment,
    needs: []const []const u8,
    bench_dir: []const u8,
    root: []const u8,
};

/// Appends the findings of the device check on one bench: per corner (elaborated under
/// the config, as the post-layout runs select), the devices its model files do not
/// define, or the files it could not read; one note for a bench without a corner.
pub fn checkKit(
    ctx: *const platform.Context,
    a: Allocator,
    q: Check,
    memo: *Memo,
    out: *std.ArrayList(Finding),
) Allocator.Error!void {
    assert(q.needs.len > 0);
    const d = q.project.doc(q.bench).?; // an open bench
    const corners = d.corners.items(.fields);
    if (corners.len == 0) {
        const why = "no corner loads model files: devices not checked";
        return out.append(a, .{ .level = "note", .msg = why });
    }
    const before = out.items.len;
    for (corners) |fields| {
        const corner = d.strings.get(fields[0]);
        const req: elab.Request = .{ .config = q.config, .corner = corner, .env = q.env };
        var e = try elab.elaborateTop(ctx.gpa, q.project, q.bench, req, elab.no_funcs);
        defer e.deinit(ctx.gpa);
        const files = try cornerFiles(ctx, a, &e, q.bench_dir, q.root);
        const got = try memo.getOrPut(a, try fileKey(a, files));
        if (!got.found_existing) got.value_ptr.* = try kit(ctx.io, a, files);
        const k = got.value_ptr.*;
        if (k.unread.len > 0) {
            const why = "corner {s}: devices not checked: {s}";
            const msg = try std.fmt.allocPrint(a, why, .{ corner, try joined(a, k.unread, "; ") });
            try out.append(a, .{ .level = "warning", .msg = msg });
            continue;
        }
        var missing: std.ArrayList([]const u8) = .empty;
        for (q.needs) |n| {
            if (std.sort.binarySearch([]const u8, k.names, n, orderBytes) == null) {
                try missing.append(a, n);
            }
        }
        if (missing.items.len == 0) continue;
        const why = "corner {s}: {s} not defined by the extracted netlist or the corner's " ++
            "model files";
        const msg = try std.fmt.allocPrint(a, why, .{ corner, try joined(a, missing.items, ", ") });
        try out.append(a, .{ .level = "warning", .msg = msg });
    }
    assert(out.items.len - before <= corners.len);
}

/// The model files the corner of elaboration `e` loads: `(path, section)` per `lib` line,
/// `(path, null)` per `include`; a relative path joins the bench's directory, or the project root
/// when a project `set` value began it.
fn cornerFiles(
    ctx: *const platform.Context,
    a: Allocator,
    e: *const elab.Elab,
    bench_dir: []const u8,
    root: []const u8,
) Allocator.Error![]const File {
    const b = &e.bench;
    const n = b.corner_kind.items.len;
    assert(b.corner_start.items.len == n + 1);
    var out: std.ArrayList(File) = try .initCapacity(a, n);
    for (b.corner_kind.items, 0..) |kind, k| {
        const args = b.corner_args.items[b.corner_start.items[k]..b.corner_start.items[k + 1]];
        const section: ?[]const u8 = switch (kind) {
            .lib => if (args.len > 1) e.names.get(args[1]) else null,
            .include => null,
            .temp => continue,
        };
        if (args.len == 0) continue;
        const project = k < b.corner_project.items.len and b.corner_project.items[k];
        const dir = if (project) root else bench_dir;
        const path = try cornerPath(ctx, a, dir, e.names.get(args[0]));
        out.appendAssumeCapacity(.{ .path = path, .section = section });
    }
    assert(out.items.len <= n);
    return out.items;
}

/// The memo key of a file list: each path and section, NUL-separated.
fn fileKey(a: Allocator, files: []const File) Allocator.Error![]const u8 {
    assert(files.len < KIT_FILES_MAX);
    var key: std.ArrayList(u8) = .empty;
    for (files) |f| try key.print(a, "{s}\x00{s}\x00", .{ f.path, f.section orelse "\x01" });
    assert(key.items.len >= files.len * 2);
    return key.items;
}

fn joined(a: Allocator, parts: []const []const u8, sep: []const u8) Allocator.Error![]const u8 {
    assert(parts.len > 0);
    assert(sep.len > 0);
    return std.mem.join(a, sep, parts);
}

fn orderBytes(x: []const u8, y: []const u8) std.math.Order {
    assert(x.len < 1 << 16);
    assert(y.len < 1 << 16);
    return std.mem.order(u8, x, y);
}

fn less(_: void, x: []const u8, y: []const u8) bool {
    assert(y.len < 1 << 16);
    assert(x.len < 1 << 16);
    return std.mem.order(u8, x, y) == .lt;
}

test "kit follows sections and includes" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const io = testing.io;
    try tmp.dir.createDirPath(io, "corners");
    const w = struct {
        fn f(d: std.Io.Dir, name: []const u8, data: []const u8) !void {
            assert(name.len > 0);
            assert(data.len > 0);
            try d.writeFile(testing.io, .{ .sub_path = name, .data = data });
        }
    }.f;
    try w(tmp.dir, "lib.spice", "* kit\n.lib tt\n.include \"corners/tt.spice\"\n" ++
        ".endl tt\n.lib ff\n" ++
        ".include \"ff.spice\"\n.endl ff\n.lib mc\n.lib 'lib.spice' tt\n.model mcx nmos\n.endl\n" ++
        ".subckt outside a\n.ends\n");
    try w(
        tmp.dir,
        "corners/tt.spice",
        ".SUBCKT NFET d g s b\n.ends\n.model nch.3 nmos\n.include ../loop.spice\n",
    );
    try w(tmp.dir, "loop.spice", ".include \"corners/tt.spice\"\n.subckt res a b\n.ends\n");
    try w(tmp.dir, "ff.spice", ".subckt fast a\n.ends\n");
    const root = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}", .{tmp.sub_path});
    const lib = try std.fmt.allocPrint(a, "{s}/lib.spice", .{root});
    const cases = [_]struct { ?[]const u8, []const []const u8 }{
        .{ "TT", &.{ "nch", "nch.3", "nfet", "res" } },
        .{ "mc", &.{ "mcx", "nch", "nch.3", "nfet", "res" } },
        .{ null, &.{"outside"} },
    };
    for (cases) |c| {
        const k = try kit(io, a, &.{.{ .path = lib, .section = c[0] }});
        try testing.expectEqual(0, k.unread.len);
        try testing.expectEqual(c[1].len, k.names.len);
        for (c[1], k.names) |x, y| try testing.expectEqualStrings(x, y);
    }
    const missing = try std.fmt.allocPrint(a, "{s}/missing.spice", .{root});
    const k = try kit(io, a, &.{.{ .path = missing, .section = null }});
    try testing.expectEqual(1, k.unread.len);
    var map = std.process.Environ.Map.init(testing.allocator);
    defer map.deinit();
    try map.put("HOME", "/home/u");
    const ctx: platform.Context = .{ .io = io, .gpa = testing.allocator, .environ = &map };
    try testing.expectEqualStrings("/home/u/k.lib", try cornerPath(&ctx, a, "/p", "~/k.lib"));
    try testing.expectEqualStrings("/p/k.lib", try cornerPath(&ctx, a, "/p", "k.lib"));
    try testing.expectEqualStrings("/abs", try cornerPath(&ctx, a, "/p", "/abs"));
}
