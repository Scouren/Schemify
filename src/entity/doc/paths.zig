//! Path and name rules of the project manifest: `besideManifest` (a `.schemify/` path),
//! `relative` (a manifest path stays inside the project), `globMatch` (the `place`
//! patterns: `*` any run, `?` one char, whole-name match over Unicode scalar values,
//! iterative with one backtrack point, bounded by `(g+1)(n+1)` steps). Owns nothing.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

/// Returns whether the first segment of `rel` (split on `/` or `\`) is `.schemify`.
pub fn besideManifest(rel: []const u8) bool {
    const end = std.mem.indexOfAny(u8, rel, "/\\") orelse rel.len;
    assert(end <= rel.len);
    return std.mem.eql(u8, rel[0..end], ".schemify");
}

/// Returns whether `path` is relative: no `\`, `:` or NUL, no empty or `.` segment, and
/// (unless `up`) no `..` segment.
pub fn relative(path: []const u8, up: bool) bool {
    if (std.mem.indexOfAny(u8, path, "\\:\x00") != null) return false;
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |s| {
        if (s.len == 0 or std.mem.eql(u8, s, ".")) return false;
        if (!up and std.mem.eql(u8, s, "..")) return false;
    }
    assert(path.len > 0);
    assert(path[0] != '/');
    return true;
}

/// Matches `name` against `glob` (see module docs). Both are decoded as UTF-8 into
/// `scratch` (a caller arena); invalid bytes count as one char each.
pub fn globMatch(scratch: Allocator, glob: []const u8, name: []const u8) Allocator.Error!bool {
    const g = try chars(scratch, glob);
    const n = try chars(scratch, name);
    assert(g.len <= glob.len);
    assert(n.len <= name.len);
    var gi: usize = 0;
    var ni: usize = 0;
    var star: ?[2]usize = null;
    var steps: usize = 0;
    while (ni < n.len) {
        steps += 1;
        assert(steps <= (g.len + 1) * (n.len + 1));
        if (gi < g.len and g[gi] == '*') {
            star = .{ gi, ni };
            gi += 1;
        } else if (gi < g.len and (g[gi] == '?' or g[gi] == n[ni])) {
            gi += 1;
            ni += 1;
        } else if (star) |s| {
            star = .{ s[0], s[1] + 1 };
            gi = s[0] + 1;
            ni = s[1] + 1;
        } else return false;
    }
    for (g[gi..]) |c| if (c != '*') return false;
    assert(ni == n.len);
    return true;
}

fn chars(scratch: Allocator, s: []const u8) Allocator.Error![]u21 {
    var out: std.ArrayList(u21) = try .initCapacity(scratch, s.len);
    var i: usize = 0;
    while (i < s.len) {
        const n = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        const cp = if (i + n <= s.len) std.unicode.utf8Decode(s[i .. i + n]) catch s[i] else s[i];
        out.appendAssumeCapacity(cp);
        i += if (i + n <= s.len) n else 1;
    }
    assert(out.items.len <= s.len);
    assert(i == s.len); // every byte consumed, never past the end
    return out.items;
}

test "globs match whole names" {
    var a = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer a.deinit();
    const ar = a.allocator();
    const yes = [_][2][]const u8{
        .{ "*.shcomp", "top.shcomp" },
        .{ "tb_*.shcomp", "tb_top.shcomp" },
        .{ "*", "" },
        .{ "a*b*c", "abxbc" },
        .{ "?b", "ab" },
        .{ "*_tb.*", "x_tb.shbench" },
    };
    for (yes) |c| try std.testing.expect(try globMatch(ar, c[0], c[1]));
    const no = [_][2][]const u8{
        .{ "*.shcomp", "top.shbench" },
        .{ "tb_*.shcomp", "top.shcomp" },
        .{ "?", "" },
        .{ "a*b", "abc" },
        .{ "top", "top.shcomp" },
    };
    for (no) |c| try std.testing.expect(!try globMatch(ar, c[0], c[1]));
    try std.testing.expect(besideManifest(".schemify/journal/x"));
    try std.testing.expect(!besideManifest("a/.schemify"));
    try std.testing.expect(relative("../a/b", true));
    try std.testing.expect(!relative("../a", false));
    try std.testing.expect(!relative("a//b", true));
}
