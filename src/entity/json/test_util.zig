//! Test helpers: fixture files, the goldens' line escapes (`\\ \n \r \t \xHH`), a seeded
//! xorshift64* generator and a random value builder.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;
const json = @import("json.zig");

pub fn fixture(name: []const u8) ![]u8 {
    assert(name.len > 0);
    var buf: [256]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, "tests/fixtures/cli/{s}", .{name});
    assert(path.len > name.len);
    return std.Io.Dir.cwd().readFileAlloc(testing.io, path, testing.allocator, .limited(1 << 26));
}

/// Undoes the goldens' escapes into `out` (cleared first).
pub fn unesc(line: []const u8, out: *std.ArrayList(u8)) !void {
    out.clearRetainingCapacity();
    var i: usize = 0;
    while (i < line.len) : (i += 1) {
        if (line[i] != '\\') {
            try out.append(testing.allocator, line[i]);
            continue;
        }
        assert(i + 1 < line.len);
        i += 1;
        const c: u8 = switch (line[i]) {
            '\\' => '\\',
            'n' => '\n',
            'r' => '\r',
            't' => '\t',
            'x' => x: {
                i += 2;
                break :x try std.fmt.parseInt(u8, line[i - 1 ..][0..2], 16);
            },
            else => unreachable,
        };
        try out.append(testing.allocator, c);
    }
    assert(out.items.len <= line.len);
}

/// Appends `b` with the goldens' escapes.
pub fn esc(b: []const u8, out: *std.ArrayList(u8)) !void {
    assert(out.items.len <= out.capacity);
    const before = out.items.len;
    for (b) |c| switch (c) {
        '\\' => try out.appendSlice(testing.allocator, "\\\\"),
        '\n' => try out.appendSlice(testing.allocator, "\\n"),
        '\r' => try out.appendSlice(testing.allocator, "\\r"),
        '\t' => try out.appendSlice(testing.allocator, "\\t"),
        0x20...0x5b, 0x5d...0x7e => try out.append(testing.allocator, c),
        else => try out.print(testing.allocator, "\\x{x:0>2}", .{c}),
    };
    assert(out.items.len >= before + b.len);
}

pub const Rng = struct {
    s: u64,

    pub fn next(r: *Rng) u64 {
        assert(r.s != 0);
        assert(r.s != 0);
        r.s ^= r.s >> 12;
        r.s ^= r.s << 25;
        r.s ^= r.s >> 27;
        return r.s *% 0x2545_f491_4f6c_dd1d;
    }

    pub fn below(r: *Rng, n: u64) u64 {
        assert(n < 1 << 32);
        assert(n > 0);
        return r.next() % n;
    }
};

/// A random value: every kind, strings and keys that need escapes, nesting up to `depth`.
// tidy: allow-fn(recursion) bounded by `depth`, which tests pass as at most 4
pub fn value(t: *json.Tree, r: *Rng, depth: u32) !json.Node {
    assert(depth <= 4);
    assert(r.s != 0);
    const gpa = testing.allocator;
    const pick = r.below(if (depth == 0) 5 else 7);
    switch (pick) {
        0 => return t.nullValue(gpa),
        1 => return t.boolean(gpa, r.below(2) == 1),
        2 => {
            const bits = r.next();
            const x: f64 = @bitCast(bits);
            if (!std.math.isFinite(x)) return t.num(gpa, @floatFromInt(r.below(2_000_000)));
            return t.num(gpa, x);
        },
        3 => return t.num(gpa, @as(f64, @floatFromInt(r.below(2_000_000))) - 1_000_000),
        4 => {
            var buf: [12]u8 = undefined;
            const n = r.below(13);
            for (buf[0..n]) |*c| c.* = @intCast(r.below(128));
            return t.str(gpa, buf[0..n]);
        },
        else => {},
    }
    var kids: [6]json.Node = undefined;
    var keys: [6][]const u8 = undefined;
    const names = [_][]const u8{ "", "a", "\"", "\\", "ab\"c", "z\\" };
    const n = r.below(6);
    for (0..n) |i| {
        kids[i] = try value(t, r, depth - 1);
        keys[i] = names[r.below(names.len)];
    }
    if (pick == 5) return t.arr(gpa, kids[0..n]);
    var members: [6]json.Member = undefined;
    for (0..n) |i| members[i] = .{ .key = keys[i], .value = kids[i] };
    return t.obj(gpa, members[0..n]);
}
