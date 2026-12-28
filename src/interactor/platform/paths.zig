//! Lexical path rules. Pure: no file system, symlinks are never resolved; `/`-separated. Results go
//! in the caller's allocator. Golden: `tests/fixtures/cli/annotate_plan.expected`.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

const Parts = struct {
    root: bool,
    list: std.ArrayList([]const u8),
};

/// The components of `p` with empty and `.` ones dropped.
fn parts(a: Allocator, p: []const u8) Allocator.Error!Parts {
    assert(p.len < std.math.maxInt(u32));
    var out: Parts = .{ .root = p.len > 0 and p[0] == '/', .list = .empty };
    var it = std.mem.tokenizeScalar(u8, p, '/');
    while (it.next()) |c| {
        if (std.mem.eql(u8, c, ".")) continue;
        try out.list.append(a, c);
    }
    assert(out.list.items.len <= p.len);
    return out;
}

/// `p` with `.` dropped and each `..` taking off the normal component before it; a `..` with none
/// before it stays.
pub fn normal(a: Allocator, p: []const u8) Allocator.Error![]const u8 {
    assert(p.len < std.math.maxInt(u32));
    const ps = try parts(a, p);
    var keep: std.ArrayList([]const u8) = .empty;
    for (ps.list.items) |c| {
        const top = if (keep.items.len > 0) keep.items[keep.items.len - 1] else null;
        if (std.mem.eql(u8, c, "..") and top != null and !std.mem.eql(u8, top.?, "..")) {
            keep.items.len -= 1;
        } else {
            try keep.append(a, c);
        }
    }
    assert(keep.items.len <= ps.list.items.len);
    const body = try std.mem.join(a, "/", keep.items);
    if (!ps.root) return body;
    const out = try std.fmt.allocPrint(a, "/{s}", .{body});
    assert(out[0] == '/');
    return out;
}

/// `p` made absolute against `cwd` (an absolute directory), then `normal`.
pub fn absolute(a: Allocator, cwd: []const u8, p: []const u8) Allocator.Error![]const u8 {
    assert(cwd.len > 0);
    assert(cwd[0] == '/');
    if (p.len > 0 and p[0] == '/') return normal(a, p);
    return normal(a, try std.fmt.allocPrint(a, "{s}/{s}", .{ cwd, p }));
}

/// `path` relative to `dir`, components joined by `/`; null when `path` is not strictly
/// under `dir`.
pub fn relPath(a: Allocator, dir: []const u8, path: []const u8) Allocator.Error!?[]const u8 {
    assert(dir.len < std.math.maxInt(u32));
    const d = try parts(a, dir);
    const p = try parts(a, path);
    if (d.root != p.root or p.list.items.len <= d.list.items.len) return null;
    for (d.list.items, p.list.items[0..d.list.items.len]) |x, y| {
        if (!std.mem.eql(u8, x, y)) return null;
    }
    const rest = p.list.items[d.list.items.len..];
    assert(rest.len > 0);
    return try std.mem.join(a, "/", rest);
}

/// `Path` order: component by component (`/a/b/c` < `/a/b-c`), a root before none.
pub fn order(x: []const u8, y: []const u8) std.math.Order {
    assert(x.len < std.math.maxInt(u32));
    assert(y.len < std.math.maxInt(u32));
    const rx = x.len > 0 and x[0] == '/';
    const ry = y.len > 0 and y[0] == '/';
    if (rx != ry) return if (rx) .lt else .gt;
    var ix = std.mem.tokenizeScalar(u8, x, '/');
    var iy = std.mem.tokenizeScalar(u8, y, '/');
    // Bounded by the shorter path's components.
    while (true) {
        const cx = nextPart(&ix);
        const cy = nextPart(&iy);
        if (cx == null or cy == null) {
            return if (cx == null and cy == null) .eq else if (cx == null) .lt else .gt;
        }
        const o = std.mem.order(u8, cx.?, cy.?);
        if (o != .eq) return o;
    }
}

fn nextPart(it: *std.mem.TokenIterator(u8, .scalar)) ?[]const u8 {
    assert(it.index <= it.buffer.len);
    while (it.next()) |c| {
        if (!std.mem.eql(u8, c, ".")) return c;
    }
    assert(it.index <= it.buffer.len);
    return null;
}

test "golden: absolute, normal, relPath equal the golden" {
    const gpa = std.testing.allocator;
    const want = try std.Io.Dir.cwd().readFileAlloc(
        std.testing.io,
        "tests/fixtures/cli/annotate_plan.expected",
        gpa,
        .limited(1 << 20),
    );
    defer gpa.free(want);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var lines = std.mem.tokenizeScalar(u8, want, '\n');
    var n: u32 = 0;
    while (lines.next()) |line| {
        var w = std.mem.tokenizeScalar(u8, line, ' ');
        const kind = w.next().?;
        if (std.mem.eql(u8, kind, "absolute") or std.mem.eql(u8, kind, "normal")) {
            const rest = line[kind.len + 1 ..];
            const eq = std.mem.indexOf(u8, rest, " = ").?;
            const in = rest[0..eq];
            const got = if (kind[0] == 'a') try absolute(a, "/cwd", in) else try normal(a, in);
            try std.testing.expectEqualStrings(rest[eq + 3 ..], got);
            n += 1;
        } else if (std.mem.eql(u8, kind, "rel")) {
            const dir = w.next().?;
            const path = w.next().?;
            _ = w.next();
            const got = try relPath(a, dir, path);
            const text = if (got) |g| try std.fmt.allocPrint(a, "Some(\"{s}\")", .{g}) else "None";
            try std.testing.expectEqualStrings(w.rest(), text);
            n += 1;
        }
    }
    try std.testing.expectEqual(25, n);
    try std.testing.expectEqual(.lt, order("/a/b/c", "/a/b-c"));
    try std.testing.expectEqual(.eq, order("/a//b/./c", "/a/b/c"));
    try std.testing.expectEqual(.gt, order("/a/b", "/a"));
}
