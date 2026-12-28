//! What a Verilog-A or Verilog source includes: the files that go with it wherever it is copied or
//! compiled. Reads files; failure is a text for the person.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const platform = @import("../platform/platform.zig");
const Res = platform.Res;

/// Most files one copied source may `` `include`` (transitively).
pub const MAX = 256;
/// Deepest `` `include`` nesting of a copied source.
const INCLUDE_DEPTH_MAX = 16;
/// Most bytes of one source file.
pub const SOURCE_MAX: Io.Limit = .limited(1 << 30);
/// Headers the simulator's own Verilog-A compiler supplies: a missing one is no error.
const STANDARD_HEADERS = [_][]const u8{
    "disciplines.vams",
    "constants.vams",
    "discipline.h",
    "constants.h",
};

/// The files the Verilog-A or Verilog source `src` includes, transitively, relative to its
/// directory, sorted: each `` `include "<name>"`` resolves against the directory of the file
/// naming it. Absolute names resolve by themselves; a missing standard header is the
/// compiler's own. Each file is read once, so include cycles end.
pub fn includes(io: Io, a: Allocator, src: []const u8) !Res([]const []const u8) {
    assert(src.len > 0);
    const dir = std.fs.path.dirname(src) orelse "";
    var out: std.ArrayList([]const u8) = .empty;
    const Item = struct { file: ?[]const u8, depth: u32 };
    var stack: std.ArrayList(Item) = .empty;
    try stack.append(a, .{ .file = null, .depth = 0 });
    // Bounded: each file enters the stack once, at most MAX + 1 of them.
    while (stack.pop()) |it| {
        assert(it.depth <= INCLUDE_DEPTH_MAX);
        const path = if (it.file) |f| try std.fs.path.join(a, &.{ dir, f }) else src;
        const text = Io.Dir.cwd().readFileAlloc(io, path, a, SOURCE_MAX) catch |e|
            switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return .{ .err = try platform.fail(
                    a,
                    try std.fmt.allocPrint(a, "source {s}", .{path}),
                    e,
                ) },
            };
        const slash = if (it.file) |f| std.mem.lastIndexOfScalar(u8, f, '/') else null;
        const base = if (slash) |k| it.file.?[0..k] else null;
        var lines = std.mem.splitScalar(u8, text, '\n');
        while (lines.next()) |line| {
            const name = includeName(line) orelse continue;
            if (std.fs.path.isAbsolute(name)) continue;
            const joined = if (base) |b| try std.fs.path.join(a, &.{ b, name }) else name;
            const rel = try normalize(a, joined) orelse return .{ .err = try std.fmt.allocPrint(
                a,
                "{s} includes \"{s}\", outside the source's directory (unsupported: the copy " ++
                    "beside the job's netlist cannot reach it)",
                .{ path, name },
            ) };
            if (contains(out.items, rel)) continue;
            const full = try std.fs.path.join(a, &.{ dir, rel });
            if (!isFile(io, full)) {
                if (contains(&STANDARD_HEADERS, name)) continue;
                return .{ .err = try std.fmt.allocPrint(
                    a,
                    "{s} includes \"{s}\": no file {s}",
                    .{ path, name, full },
                ) };
            }
            if (it.depth + 1 > INCLUDE_DEPTH_MAX or out.items.len >= MAX)
                return .{ .err = try std.fmt.allocPrint(
                    a,
                    "{s}: includes nest deeper than {d} or name more than {d} files",
                    .{ src, INCLUDE_DEPTH_MAX, MAX },
                ) };
            try out.append(a, rel);
            try stack.append(a, .{ .file = rel, .depth = it.depth + 1 });
        }
    }
    std.sort.block([]const u8, out.items, {}, lessStr);
    for (1..@max(1, out.items.len)) |i| assert(lessStr({}, out.items[i - 1], out.items[i]));
    return .{ .ok = out.items };
}

fn lessStr(_: void, x: []const u8, y: []const u8) bool {
    return std.mem.order(u8, x, y) == .lt;
}

fn contains(list: []const []const u8, s: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, s)) return true;
    return false;
}

/// Whether `path` is a file.
pub fn isFile(io: Io, path: []const u8) bool {
    const st = Io.Dir.cwd().statFile(io, path, .{}) catch return false;
    return st.kind == .file;
}

/// The quoted name of a line's `` `include`` directive outside a `//` comment.
// ponytail: `/* */` comments and `ifdef`-disabled branches are not skipped, so an include
// there must exist too; handle them when a model needs it.
fn includeName(line: []const u8) ?[]const u8 {
    const code = line[0 .. std.mem.indexOf(u8, line, "//") orelse line.len];
    const at = std.mem.indexOf(u8, code, "`include") orelse return null;
    const after = code[at + "`include".len ..];
    const q = std.mem.indexOfScalar(u8, after, '"') orelse return null;
    const name = after[q + 1 ..];
    const e = std.mem.indexOfScalar(u8, name, '"') orelse return null;
    assert(e <= name.len);
    return name[0..e];
}

/// `p` with `.` dropped and `..` applied, `/`-separated (in `a`); null when it climbs
/// above its start or names nothing.
pub fn normalize(a: Allocator, p: []const u8) Allocator.Error!?[]const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, p, '/');
    while (it.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".")) continue;
        if (std.mem.eql(u8, seg, "..")) {
            _ = parts.pop() orelse return null;
        } else try parts.append(a, seg);
    }
    if (parts.items.len == 0) return null;
    const out = try std.mem.join(a, "/", parts.items);
    assert(out.len <= p.len);
    return out;
}

test "include names skip line comments" {
    const text = "`include \"a.vams\"\n// `include \"b.h\"\nx; `include \"c/d.h\" // e\n" ++
        "`include e.h\n";
    var got: [4][]const u8 = undefined;
    var n: usize = 0;
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l| if (includeName(l)) |name| {
        got[n] = name;
        n += 1;
    };
    try std.testing.expectEqual(@as(usize, 2), n);
    try std.testing.expectEqualStrings("a.vams", got[0]);
    try std.testing.expectEqualStrings("c/d.h", got[1]);
}

test "normalize keeps paths inside their start" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("a/c", (try normalize(a, "a/./b/../c")).?);
    try std.testing.expectEqualStrings("a/b", (try normalize(a, "a//b")).?);
    try std.testing.expect(try normalize(a, "../a") == null);
    try std.testing.expect(try normalize(a, "a/../..") == null);
    try std.testing.expect(try normalize(a, "a/..") == null);
}
