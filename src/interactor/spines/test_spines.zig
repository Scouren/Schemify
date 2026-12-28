//! The spines (run from the repo root): the load tables, `openIn` and the elaboration
//! it enables, and the tree walk, each dumped as the oracle (`tests/fixtures/cli/PROVENANCE`, part
//! 3) dumps them and compared line by line; the ladder burn-down.
//!
//! An OS error compares without ` (os error N)`.
// tidy: allow-file(missing-assertion, allocation-in-loop, missing-reserve) test code

const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const doc = @import("../../entity/doc/doc.zig");
const elab = @import("../../entity/elab/elab.zig");
const tree = @import("../../entity/tree/tree.zig");
const json = @import("../../entity/json/json.zig");
const platform = @import("../platform/platform.zig");
const spines = @import("spines.zig");
const load = spines.load;
const open = spines.open;

const gpa = testing.allocator;
const io = testing.io;
const FIX = "tests/fixtures/cli";

fn readFixture(a: Allocator, name: []const u8) ![]u8 {
    const path = try std.fmt.allocPrint(a, "{s}/{s}", .{ FIX, name });
    return std.Io.Dir.cwd().readFileAlloc(io, path, a, .limited(1 << 22));
}

fn cwdAlloc(a: Allocator) ![]const u8 {
    return std.process.currentPathAlloc(io, a);
}

/// The comparable part of a dump line (see module docs).
fn normal(line: []const u8) []const u8 {
    var l = line;
    if (std.mem.indexOf(u8, l, " (os error ")) |i| l = l[0..i];
    for ([_][]const u8{ "schemify.project: ", "cannot open: " }) |cut| {
        if (std.mem.indexOf(u8, l, cut)) |i| return l[0 .. i + cut.len];
    }
    return l;
}

fn expectDump(want: []const u8, got: []const u8) !void {
    var w = std.mem.splitScalar(u8, want, '\n');
    var g = std.mem.splitScalar(u8, got, '\n');
    var n: u32 = 1;
    // Bounded by the longer text's lines: both iterators end.
    while (true) : (n += 1) {
        const x = w.next();
        const y = g.next();
        if (x == null and y == null) return;
        const xs = normal(x orelse "<end>");
        const ys = normal(y orelse "<end>");
        if (!std.mem.eql(u8, xs, ys)) {
            std.debug.print("line {d}:\n want {s}\n got  {s}\n", .{ n, xs, ys });
            return error.TestExpectedEqual;
        }
    }
}

fn dumpProject(a: Allocator, p: *const doc.project.Project, out: *std.ArrayList(u8)) !void {
    const l = p.libs.rows.slice();
    for (l.items(.name), l.items(.source), 0..) |n, s, r| {
        try out.print(a, "lib {d} {s} {s}\n", .{ r, if (n.len == 0) "-" else n, s.word() });
    }
    for (p.cells.rows.items(.lib), 0..) |lib, r| {
        const rel = try load.cellRelpath(a, p, @intCast(r));
        try out.print(a, "cell {d} {d} {s}\n", .{ r, lib, rel });
    }
}

fn strip(a: Allocator, text: []const u8, root: []const u8) ![]u8 {
    return std.mem.replaceOwned(u8, a, text, root, "<F>");
}

const LOADS = [_][]const u8{
    "plain", "nest", "tech", "badcell", "badman", "inv", "use", "../annotate",
};

test "golden: the load tables equal the golden" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const fix = try std.fmt.allocPrint(a, "{s}/{s}", .{ try cwdAlloc(a), FIX });
    var out: std.ArrayList(u8) = .empty;
    for (LOADS) |name| {
        try out.print(a, "== {s}\n", .{name});
        const root = try std.fmt.allocPrint(a, "{s}/load/{s}", .{ fix, name });
        const c: spines.Ctx = .{ .io = io, .gpa = gpa, .a = a };
        var l = switch (try load.load(c, root, 7, null)) {
            .ok => |l| l,
            .err => |e| {
                try out.print(a, "err {s}\n", .{e});
                continue;
            },
        };
        defer l.project.deinit(gpa);
        try testing.expect(l.kept == null);
        for (l.lib_dir, 0..) |d, r| try out.print(a, "dir {d} {s}\n", .{ r, d orelse "-" });
        for (l.notes) |n| try out.print(a, "note {s}\n", .{n});
        try dumpProject(a, &l.project, &out);
    }
    try expectDump(try readFixture(a, "load.expected"), try strip(a, out.items, fix));
}

const OPENS = [_][]const u8{
    "plain/a.shcomp",                   "plain/sub/r.shprim",
    "plain/tb.shbench",                 "plain/notes.txt",
    "plain/missing.shcomp",             "plain/sub/UP.SHCOMP",
    "nest/cells/vendor/cells/v.shprim", "nest/cells/inner/leaf.shprim",
    "nest/.schemify/dev/d.shprim",      "nest/elsewhere.shcomp",
    "nest/cells/top.shcomp",            "badcell/z.shcomp",
    "inv/top.shcomp",                   "use/x/top.shcomp",
    "badman/a.shcomp",
};

fn kindName(k: @import("../../entity/format/format.zig").FileKind) []const u8 {
    return switch (k) {
        .shprim => "Shprim",
        .shcomp => "Shcomp",
        .shbench => "Shbench",
        else => @tagName(k),
    };
}

fn dumpOpened(a: Allocator, o: *open.Opened, out: *std.ArrayList(u8)) !void {
    for (o.notes) |n| try out.print(a, "note {s}\n", .{n});
    const p = &o.project;
    const kind = kindName(p.doc(o.top).?.kind);
    for (0..p.cells.rows.len) |r| {
        const h = p.openHandle(@intCast(r)) orelse continue;
        if (!h.eql(o.top)) continue;
        try out.print(a, "ok lib={d} rel={s} kind={s}\n", .{
            p.cells.rows.items(.lib)[r],
            try load.cellRelpath(a, p, @intCast(r)),
            kind,
        });
        break;
    } else try out.print(a, "ok unindexed kind={s}\n", .{kind});
    const req: elab.Request = .{ .dialect = .ngspice };
    switch (try spines.elaborateAll(gpa, o, o.top, req, elab.no_funcs)) {
        .err => |e| try out.print(a, "elab-err {s}\n", .{e}),
        .ok => |e0| {
            var e = e0;
            defer e.deinit(gpa);
            for (e.violations.rows.items) |*v| {
                try out.print(a, "v {s}\n", .{try spines.violationLine(a, null, &e.names, v)});
            }
        },
    }
    try out.appendSlice(a, "open");
    for (0..p.cells.rows.len) |r| {
        if (p.openHandle(@intCast(r)) == null) continue;
        try out.print(a, " {s}", .{try load.cellRelpath(a, p, @intCast(r))});
    }
    if (std.mem.endsWith(u8, out.items, "open")) try out.append(a, ' ');
    try out.append(a, '\n');
}

test "golden: openIn and elaborateAll equal the golden" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const cwd = try cwdAlloc(a);
    const fix = try std.fmt.allocPrint(a, "{s}/{s}", .{ cwd, FIX });
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    const ctx: platform.Context = .{ .io = io, .gpa = gpa, .environ = &env };
    var out: std.ArrayList(u8) = .empty;
    for (OPENS) |f| {
        try out.print(a, "== {s}\n", .{f});
        const file = try std.fmt.allocPrint(a, "{s}/load/{s}", .{ FIX, f });
        try out.print(a, "root {s}\n", .{try load.projectRoot(&ctx, a, cwd, file)});
        var o = switch (try open.openFile(&ctx, a, cwd, file, 7)) {
            .io => |m| {
                try out.print(a, "io {s}\n", .{m});
                continue;
            },
            .design => |m| {
                try out.print(a, "design {s}\n", .{m});
                continue;
            },
            .ok => |o| o,
        };
        defer o.deinit();
        try dumpOpened(a, &o, &out);
    }
    // The missing file's error names the path as given.
    const got = try std.mem.replaceOwned(u8, a, out.items, "io tests/fixtures/cli", "io <F>");
    try expectDump(try readFixture(a, "open.expected"), try strip(a, got, fix));
}

const View = struct { []const u8, []const ?[]const u8 };
const VIEWS = [_]View{
    .{ "native/opamp2.shcomp", &.{null} },
    .{
        "native/opamp2_ac.shbench",
        &.{ null, "children", "current", "diagram", "golden", "xtor", "nope" },
    },
    .{ "fallback/opamp2.shcomp", &.{null} },
    .{ "native/stage1.shcomp", &.{ null, "x" } },
};

/// The text of each view of `file` (`walk.expected`'s block format).
fn treeViews(
    a: Allocator,
    cwd: []const u8,
    file: []const u8,
    cfgs: []const ?[]const u8,
    out: *std.ArrayList(u8),
) !void {
    const dir = std.fs.path.dirname(file).?;
    const c: spines.Ctx = .{ .io = io, .gpa = gpa, .a = a };
    var o = (try open.openIn(c, cwd, dir, file, 7)).ok;
    defer o.deinit();
    var w = spines.Walk.init(gpa, &.{});
    defer w.deinit();
    for (cfgs) |cfg| {
        try out.print(a, "== {s} {s}\n", .{ file[FIX.len + 6 ..], cfg orelse "-" });
        const req = spines.walk.request(cfg, &.{});
        var e = switch (try spines.elaborateAll(gpa, &o, o.top, req, elab.no_funcs)) {
            .ok => |e| e,
            .err => |m| {
                try out.print(a, "elab-err {s}\n", .{m});
                continue;
            },
        };
        defer e.deinit(gpa);
        for (e.violations.rows.items) |*v| {
            try out.print(a, "v {s}\n", .{try spines.violationLine(a, null, &e.names, v)});
        }
        var nodes: tree.Nodes = .empty;
        const bench = std.mem.endsWith(u8, file, ".shbench");
        const err = if (bench)
            try w.bench(a, &o, &e, &nodes)
        else
            try w.cell(a, &o, o.top, &e, &nodes);
        if (err) |m| {
            try out.print(a, "walk-err {s}\n", .{m});
        } else try tree.text(a, nodes.slice(), out);
    }
}

test "golden: the tree walk equals the golden" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const cwd = try cwdAlloc(a);
    var out: std.ArrayList(u8) = .empty;
    for (VIEWS) |v| {
        const file = try std.fmt.allocPrint(a, "{s}/tree/{s}", .{ FIX, v[0] });
        try treeViews(a, cwd, file, v[1], &out);
    }
    try expectDump(try readFixture(a, "walk.expected"), out.items);
}

/// Copies fixture folder `from` (flat) into `to`.
fn copyFlat(a: Allocator, from: []const u8, to: std.Io.Dir) !void {
    var d = try std.Io.Dir.cwd().openDir(io, from, .{ .iterate = true });
    defer d.close(io);
    var it = d.iterate();
    while (try it.next(io)) |e| {
        if (e.kind != .file) continue;
        const bytes = try d.readFileAlloc(io, e.name, a, .limited(1 << 22));
        try to.writeFile(io, .{ .sub_path = e.name, .data = bytes });
    }
}

test "golden: count_va burns down leaf first" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try copyFlat(a, FIX ++ "/tree/native", tmp.dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "schemify.project", .data = "schemify 1 project\n" });
    const cwd = try cwdAlloc(a);
    const dir = try std.fmt.allocPrint(a, "{s}/.zig-cache/tmp/{s}", .{ cwd, tmp.sub_path });
    const retire = [_][]const u8{ "cs_stage", "mirror", "diffpair", "stage1", "opamp2" };
    var text: std.ArrayList(u8) = .empty;
    var js: std.ArrayList(u8) = .empty;
    for (0..retire.len + 1) |k| {
        if (k > 0) {
            const name = try std.fmt.allocPrint(a, "{s}.shcomp", .{retire[k - 1]});
            const old = try tmp.dir.readFileAlloc(io, name, a, .limited(1 << 20));
            const beh = "\n  default beh\n";
            const new = try std.mem.replaceOwned(u8, a, old, beh, "\n  default schematic\n");
            try testing.expect(!std.mem.eql(u8, old, new));
            try tmp.dir.writeFile(io, .{ .sub_path = name, .data = new });
        }
        const c: spines.Ctx = .{ .io = io, .gpa = gpa, .a = a };
        const top = try std.fmt.allocPrint(a, "{s}/opamp2.shcomp", .{dir});
        var o = (try open.openIn(c, cwd, dir, top, 7)).ok;
        defer o.deinit();
        const req = spines.walk.request(null, &.{});
        var e = (try spines.elaborateAll(gpa, &o, o.top, req, elab.no_funcs)).ok;
        defer e.deinit(gpa);
        var w = spines.Walk.init(gpa, &.{});
        defer w.deinit();
        var nodes: tree.Nodes = .empty;
        try testing.expectEqual(null, try w.cell(a, &o, o.top, &e, &nodes));
        try testing.expectEqual(retire.len - k, tree.countVa(nodes.slice()));
        const done = if (k == 0) "none" else try std.mem.join(a, " ", retire[0..k]);
        try text.print(a, "# retired: {s}\n", .{done});
        try tree.text(a, nodes.slice(), &text);
        var t: json.Tree = .empty;
        const root = try tree.toJson(&t, a, null, nodes.slice());
        try json.write(&t, root, a, &js);
        try js.append(a, '\n');
    }
    try testing.expectEqualStrings(try readFixture(a, "tree/ladder.txt"), text.items);
    try testing.expectEqualStrings(try readFixture(a, "tree/ladder.json"), js.items);
}

test "dialect words round trip and netlists land in .schemify" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    for (spines.DIALECTS) |d| {
        try testing.expectEqual(d.dialect, try elab.Dialect.parse(d.word));
        const f = try spines.netlistFile(a, "/p", "top", d.dialect);
        const want = try std.fmt.allocPrint(a, "/p/.schemify/netlist/top.{s}", .{d.ext});
        try testing.expectEqualStrings(want, f);
    }
    try testing.expectError(error.UnknownWord, elab.Dialect.parse("vacask"));
    try testing.expectError(error.UnknownWord, elab.Dialect.parse(""));
}

test "isCellFile, join, cellBytes of the builtin core, envPairs sorted" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    try testing.expect(load.isCellFile("a/b.shbench"));
    try testing.expect(!load.isCellFile("a/b.SHCOMP"));
    try testing.expectEqualStrings("/x", try load.join(a, "/a", "/x"));
    try testing.expectEqualStrings("/a/x", try load.join(a, "/a/", "x"));
    try testing.expectEqualStrings("/x", try load.join(a, "/", "x"));
    var diags: std.ArrayList(@import("../../entity/format/format.zig").Diagnostic) = .empty;
    defer diags.deinit(gpa);
    var p = try doc.project.Project.init(gpa, null, null, 1, &diags);
    defer p.deinit(gpa);
    const core = p.libs.find("core").?;
    const dirs = [_]?[]const u8{ "/p", null };
    const c: spines.Ctx = .{ .io = io, .gpa = gpa, .a = a };
    const cb = (try load.cellBytes(c, &dirs, &p, core, "res.shprim")).ok;
    try testing.expect(cb.builtin);
    try testing.expectEqualStrings("<builtin>/core/res.shprim", cb.path);
    const nope = try load.cellBytes(c, &dirs, &p, core, "nope.shprim");
    try testing.expectEqualStrings("core:nope: not a bundled cell", nope.err);
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    try env.put("B", "1");
    try env.put("A", "2");
    const pairs = try spines.envPairs(a, &env);
    try testing.expectEqualStrings("A", pairs[0].name);
    try testing.expectEqualStrings("B", pairs[1].name);
}

/// The canonical text elaboration reads of cell `name` of the project opened over `extra`.
fn overText(a: Allocator, root: []const u8, extra: []const load.Extra) ![]const u8 {
    var env = std.process.Environ.Map.init(gpa);
    defer env.deinit();
    const ctx: platform.Context = .{ .io = io, .gpa = gpa, .environ = &env };
    const file = try std.fs.path.join(a, &.{ root, "tb.shbench" });
    var o = switch (try open.openFileOver(&ctx, a, root, file, 7, extra)) {
        .ok => |o| o,
        .io, .design => |why| return why,
    };
    defer o.deinit();
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, try o.project.doc(o.top).?.canonical(a));
    for (0..o.project.cells.rows.len) |r| {
        const row: u32 = @intCast(r);
        const lib = o.project.libs.rows.items(.name)[o.project.cells.rows.items(.lib)[r]];
        if (std.mem.eql(u8, lib, "core")) continue;
        try out.print(a, "{s}:{s}\n", .{ lib, try load.cellRelpath(a, &o.project, row) });
        if (o.project.openHandle(row) == null) try testing.expect(try o.openRow(row) == null);
        try out.appendSlice(a, try o.project.interface(row).?.canonical(a));
    }
    return out.items;
}

test "files a call has of its own take the place of the disk's, once each, and may be new" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "sub");
    const cell = "schemify 1 shcomp\n  doc {s}\n\nimpl sch schematic\n";
    for ([_][2][]const u8{
        .{ "schemify.project", "schemify 1 project\n\nlib sub path sub\n" },
        .{ "tb.shbench", "schemify 1 shbench\n  doc disk\n" },
        .{ "a.shcomp", try std.fmt.allocPrint(a, cell, .{"disk"}) },
        .{ "sub/b.shcomp", try std.fmt.allocPrint(a, cell, .{"disk"}) },
    }) |f| try tmp.dir.writeFile(io, .{ .sub_path = f[0], .data = f[1] });
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const at = struct {
        fn at(x: Allocator, r: []const u8, name: []const u8) ![]const u8 {
            return std.fs.path.join(x, &.{ r, name });
        }
    }.at;
    const mine = try std.fmt.allocPrint(a, cell, .{"mine"});
    const over = [_]load.Extra{
        .{ .path = try at(a, root, "tb.shbench"), .bytes = "schemify 1 shbench\n  doc mine\n" },
        .{ .path = try at(a, root, "a.shcomp"), .bytes = mine },
        .{ .path = try at(a, root, "sub/new.shcomp"), .bytes = mine },
    };
    const got = try overText(a, root, &over);
    // The bench, `a` and the new cell are the call's; `b` is the disk's.
    try testing.expectEqual(@as(usize, 4), std.mem.count(u8, got, "doc mine")); // the bench twice
    try testing.expectEqual(@as(usize, 1), std.mem.count(u8, got, "doc disk"));
    for ([_][]const u8{ ":a.shcomp\n", "sub:b.shcomp\n", "sub:new.shcomp\n" }) |row| {
        try testing.expectEqual(@as(usize, 1), std.mem.count(u8, got, row));
    }
    // It is the same as having written them.
    for (over) |x| {
        const name = x.path[root.len + 1 ..];
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = x.bytes });
    }
    try testing.expectEqualStrings(try overText(a, root, &.{}), got);
    // A bench that is nowhere on disk opens from the call's bytes.
    try tmp.dir.deleteFile(io, "tb.shbench");
    const only = try overText(a, root, &over);
    try testing.expectEqualStrings("schemify 1 shbench\n  doc mine\n", only[0..30]);
}
