//! Capability decisions as a property: `authorize` allows an I/O request exactly when the spec's
//! rule, restated here independently of the host, says so, and refuses every other request with a
//! declared code.
const std = @import("std");
const testing = std.testing;
const plugin = @import("plugin.zig");
const IoOp = plugin.IoOp;

const all_grants = [_][]const u8{
    "read_project",  "write_project", "network", "clipboard", "spawn:ngspice", "spawn:xyce",
    "read:PDK_ROOT",
};
const ops = [_]IoOp{
    .fs_read,
    .fs_list,
    .fs_write,
    .fs_remove,
    .spawn,
    .fetch,
    .clipboard_get,
    .clipboard_set,
};
const samples = [_][]const u8{
    "lib/a.shcomp", "../x",                "/abs",                    "a/./b",
    "a//b",         "c:x",                 "ngspice",                 "xyce",
    "sh",           "",                    "https://x",               ".schemify/pdks/a",
    ".schemify",    ".schemify/../x",      ".schemify/schemify.lock", "schemify.project",
    "${PDK_ROOT}",  "${PDK_ROOT}/a/b.sym", "${PDK_ROOT}/../x",        "${PDK_ROOT}x",
    "${HOME}/x",    "a/${PDK_ROOT}/b",     "${pdk_root}/x",
};

fn clean(p: []const u8) bool {
    if (p.len == 0 or p[0] == '/') return false;
    if (std.mem.indexOfAny(u8, p, "\\:\x00") != null) return false;
    var it = std.mem.splitScalar(u8, p, '/');
    while (it.next()) |s| {
        if (s.len == 0 or std.mem.eql(u8, s, ".") or std.mem.eql(
            u8,
            s,
            "..",
        ) or std.mem.startsWith(u8, s, "${")) return false;
    }
    return true;
}

/// `${NAME}` or `${NAME}/<clean>` reads need `read:<NAME>`; null when `p` is not one.
fn envRead(granted: []const []const u8, p: []const u8) ?bool {
    if (!std.mem.startsWith(u8, p, "${")) return null;
    const close = std.mem.indexOfScalar(u8, p[2..], '}') orelse return null;
    const name = p[2..][0..close];
    const tail = p[2 + close + 1 ..];
    var named = name.len > 0 and !std.ascii.isDigit(name[0]);
    for (name) |c| named = named and (std.ascii.isUpper(c) or std.ascii.isDigit(c) or c == '_');
    const tail_ok = tail.len == 0 or (tail[0] == '/' and clean(tail[1..]) and tail.len - 1 <= 4096);
    if (!(named and tail_ok)) return null;
    for (granted) |g| {
        if (std.mem.startsWith(u8, g, "read:") and std.mem.eql(u8, g[5..], name)) return true;
    }
    return false;
}

fn has(granted: []const []const u8, g: []const u8) bool {
    for (granted) |x| if (std.mem.eql(u8, x, g)) return true;
    return false;
}

fn allowed(
    granted: []const []const u8,
    g: *const plugin.Grants,
    op: IoOp,
    args: []const []const u8,
) bool {
    const a = args[0..@min(args.len, 1)];
    return switch (op) {
        .fs_read, .fs_list => envRead(
            granted,
            a[0],
        ) orelse (g.has(op.cap()) and clean(a[0]) and a[0].len <= 4096),
        .fs_write => g.has(.write_project) and clean(a[0]) and a[0].len <= 4096,
        .fs_remove => blk: {
            const p = a[0];
            const last = p[if (std.mem.lastIndexOfScalar(u8, p, '/')) |i| i + 1 else 0..];
            break :blk g.has(.write_project) and clean(p) and p.len <= 4096 and
                std.mem.startsWith(u8, p, ".schemify/") and
                !std.mem.eql(
                    u8,
                    last,
                    "schemify.project",
                ) and !std.mem.eql(u8, last, "schemify.lock");
        },
        .spawn => for (granted) |x| {
            if (std.mem.startsWith(u8, x, "spawn:") and std.mem.eql(
                u8,
                x[6..],
                args[0],
            )) break true;
        } else false,
        .fetch => g.has(.network) and a[0].len > 0,
        .clipboard_get, .clipboard_set => g.has(.clipboard),
    };
}

test "capability decisions follow the grants" {
    const gpa = testing.allocator;
    var prng: std.Random.DefaultPrng = .init(0x9a47_5eed);
    const r = prng.random();
    var noise: [3][8]u8 = undefined;
    for (0..256) |_| {
        var granted_buf: [all_grants.len][]const u8 = undefined;
        var n: usize = 0;
        for (all_grants) |grant| {
            if (r.boolean()) {
                granted_buf[n] = grant;
                n += 1;
            }
        }
        const granted = granted_buf[0..n];
        var g = try plugin.Grants.parse(gpa, granted);
        defer g.deinit(gpa);
        const op = ops[r.uintLessThan(usize, ops.len)];
        var args_buf: [3][]const u8 = undefined;
        const nargs = r.uintLessThan(usize, 3);
        for (args_buf[0..nargs], 0..) |*a, i| {
            if (r.boolean()) {
                a.* = samples[r.uintLessThan(usize, samples.len)];
            } else {
                const len = r.uintLessThan(usize, 9);
                for (noise[i][0..len]) |*c| c.* = r.intRangeAtMost(u8, 0x20, 0x7e);
                a.* = noise[i][0..len];
            }
        }
        const args = args_buf[0..nargs];
        const got = plugin.authorize(&g, op, args);
        const arity = switch (op) {
            .fs_read, .fs_list, .fs_write, .fs_remove, .fetch => args.len == 1,
            .spawn => args.len >= 1,
            .clipboard_get, .clipboard_set => args.len == 0,
        };
        if (!arity) {
            try testing.expectError(error.Parse, got);
            continue;
        }
        const ok = if (got) |_| true else |e| blk: {
            try testing.expect(e == error.Denied);
            break :blk false;
        };
        try testing.expectEqual(allowed(granted, &g, op, args), ok);
        _ = has;
    }
}
