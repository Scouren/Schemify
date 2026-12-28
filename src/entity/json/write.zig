//! The JSON encoder: a node to compact JSON with no whitespace, so one value is one line. Integral
//! numbers below 2^53 have no fraction; other numbers take Rust's `{:?}` form (shortest round-trip
//! digits, `.0` on an integral decimal, exponent form below 1e-4 and from 1e16, no `+` in the
//! exponent); a non-finite number is `null`.
//!
//! Iterative over an explicit stack (`gpa`), so a deep builder tree never reaches the call
//! stack. Failure: only allocation.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const tree = @import("tree.zig");
const Tree = tree.Tree;
const Node = tree.Node;

const Open = struct { node: Node, next: u32 };

/// Appends `n` as compact JSON to `out`.
pub fn write(
    t: *const Tree,
    n: Node,
    gpa: Allocator,
    out: *std.ArrayList(u8),
) Allocator.Error!void {
    const before = out.items.len;
    var stack: std.ArrayList(Open) = .empty;
    defer stack.deinit(gpa);
    var cur: Node = n;
    // Each pass writes one value or closes one container: bounded by the tree's size.
    while (true) {
        switch (t.tagOf(cur)) {
            .arr, .obj => |tag| {
                try out.append(gpa, if (tag == .arr) '[' else '{');
                try stack.append(gpa, .{ .node = cur, .next = 0 });
            },
            else => try scalar(t, cur, gpa, out),
        }
        // Bounded by the stack: each pass closes one container or descends into a child.
        const next: ?Node = while (stack.items.len > 0) {
            const top = &stack.items[stack.items.len - 1];
            const is_arr = t.tagOf(top.node) == .arr;
            const kids = if (is_arr) t.items(top.node) else t.pairs(top.node);
            const step: u32 = if (is_arr) 1 else 2;
            if (top.next >= kids.len) {
                try out.append(gpa, if (is_arr) ']' else '}');
                stack.items.len -= 1;
                continue;
            }
            if (top.next > 0) try out.append(gpa, ',');
            if (!is_arr) {
                try writeStr(t.asStr(kids[top.next]).?, gpa, out);
                try out.append(gpa, ':');
            }
            const child = kids[top.next + step - 1];
            top.next += step;
            break child;
        } else null;
        cur = next orelse break;
    }
    assert(stack.items.len == 0);
    assert(out.items.len > before);
}

fn scalar(t: *const Tree, n: Node, gpa: Allocator, out: *std.ArrayList(u8)) Allocator.Error!void {
    assert(t.tagOf(n) != .arr);
    assert(t.tagOf(n) != .obj);
    switch (t.tagOf(n)) {
        .null => try out.appendSlice(gpa, "null"),
        .boolean => try out.appendSlice(gpa, if (t.asBool(n).?) "true" else "false"),
        .num => {
            var buf: [number_max]u8 = undefined;
            try out.appendSlice(gpa, number(&buf, t.asNum(n).?));
        },
        .str => try writeStr(t.asStr(n).?, gpa, out),
        .arr, .obj => unreachable,
    }
}

/// Appends `s` as a JSON string: quotes, the short escapes, `\u00xx` for other control
/// bytes; never a raw line break. Other bytes are copied as they are.
pub fn writeStr(s: []const u8, gpa: Allocator, out: *std.ArrayList(u8)) Allocator.Error!void {
    assert(out.items.len <= out.capacity);
    assert(s.len <= std.math.maxInt(u32));
    const before = out.items.len;
    try out.ensureUnusedCapacity(gpa, s.len + 2);
    out.appendAssumeCapacity('"');
    var run: usize = 0;
    for (s, 0..) |c, i| {
        const e: []const u8 = switch (c) {
            '"' => "\\\"",
            '\\' => "\\\\",
            '\n' => "\\n",
            '\r' => "\\r",
            '\t' => "\\t",
            0...0x08, 0x0b, 0x0c, 0x0e...0x1f => "",
            else => continue,
        };
        try out.appendSlice(gpa, s[run..i]);
        run = i + 1;
        if (e.len > 0) {
            try out.appendSlice(gpa, e);
        } else {
            const hex = "0123456789abcdef";
            try out.appendSlice(gpa, &.{ '\\', 'u', '0', '0', hex[c >> 4], hex[c & 0xf] });
        }
    }
    try out.appendSlice(gpa, s[run..]);
    try out.append(gpa, '"');
    assert(out.items.len >= before + 2);
}

/// Bytes `number` writes at most: sign, 17 digits, point, `e-324`, with room to spare.
pub const number_max = 32;

/// `x` in the number form (see the file comment), into `buf`.
pub fn number(buf: *[number_max]u8, x: f64) []const u8 {
    if (!std.math.isFinite(x)) return "null";
    var o: Out = .{ .buf = buf };
    if (x < 0) o.put("-");
    var tmp: [20]u8 = undefined;
    const a = @abs(x);
    if (@trunc(x) == x and a < 9_007_199_254_740_992.0) {
        o.put(decimal(&tmp, @intFromFloat(a)));
        return o.done();
    }
    assert(x != 0);
    const fl = std.fmt.float;
    const d = fl.binaryToDecimal(u64, @bitCast(x), 52, 11, false, &fl.Backend64_TablesFull);
    var m = d.mantissa;
    var e10: i32 = d.exponent;
    assert(m != 0);
    // Ryu breaks an exact tie to even; Rust's shortest form rounds it up.
    if (exactTie(x, m, e10)) m += 1;
    while (m % 10 == 0) : (e10 += 1) m /= 10;
    const digits = decimal(&tmp, m);
    assert(digits.len <= 17);
    // The exponent of the first digit: x = d.ddd × 10^sci.
    const sci: i32 = e10 + @as(i32, @intCast(digits.len)) - 1;
    if (a < 1e-4 or a >= 1e16) {
        o.put(digits[0..1]);
        if (digits.len > 1) o.put(".");
        o.put(digits[1..]);
        o.put("e");
        if (sci < 0) o.put("-");
        var etmp: [20]u8 = undefined;
        o.put(decimal(&etmp, @abs(sci)));
    } else if (sci < 0) {
        o.put("0.");
        o.zeros(@intCast(-sci - 1));
        o.put(digits);
    } else {
        const int_len: usize = @intCast(sci + 1);
        if (digits.len <= int_len) {
            o.put(digits);
            o.zeros(int_len - digits.len);
            o.put(".0");
        } else {
            o.put(digits[0..int_len]);
            o.put(".");
            o.put(digits[int_len..]);
        }
    }
    return o.done();
}

/// A bounded byte cursor over `number`'s buffer.
const Out = struct {
    buf: *[number_max]u8,
    n: usize = 0,

    fn put(o: *Out, s: []const u8) void {
        assert(s.len <= number_max);
        assert(o.n <= number_max);
        assert(o.n + s.len <= number_max);
        @memcpy(o.buf[o.n..][0..s.len], s);
        o.n += s.len;
    }

    fn zeros(o: *Out, k: usize) void {
        assert(k <= number_max);
        assert(o.n <= number_max);
        assert(o.n + k <= number_max);
        @memset(o.buf[o.n..][0..k], '0');
        o.n += k;
    }

    fn done(o: *const Out) []const u8 {
        assert(o.n > 0);
        assert(o.n <= number_max);
        return o.buf[0..o.n];
    }
};

/// `v` in decimal, into the end of `buf`.
fn decimal(buf: *[20]u8, v: u64) []const u8 {
    assert(buf.len == 20);
    var i: usize = buf.len;
    var x = v;
    // Bounded: at most 20 digits.
    while (true) {
        i -= 1;
        buf[i] = @intCast('0' + x % 10);
        x /= 10;
        if (x == 0) break;
    }
    assert(i < buf.len);
    return buf[i..];
}

/// Whether |x| is exactly (m + ½) × 10^e10, the midpoint after the shortest digits `m`.
/// With K = 10m + 5 (odd) and F = e10 − 1, |x| = M × 2^E (M odd) equals K × 10^F only when
/// E = F and K × 5^F = M (F ≥ 0) or K = M × 5^−F (F < 0); M < 2^53 bounds the powers.
fn exactTie(x: f64, m: u64, e10: i32) bool {
    assert(std.math.isFinite(x));
    assert(x != 0);
    const bits: u64 = @bitCast(@abs(x));
    const raw_e: i32 = @intCast(bits >> 52);
    var mant: u64 = bits & ((1 << 52) - 1);
    var e2: i32 = if (raw_e == 0) -1074 else raw_e - 1075;
    if (raw_e != 0) mant |= 1 << 52;
    assert(mant != 0);
    const tz: u6 = @intCast(@ctz(mant));
    mant >>= tz;
    e2 += tz;
    const f = e10 - 1;
    if (e2 != f) return false;
    const k = @as(u128, m) * 10 + 5;
    const n: u32 = @abs(f);
    if (n > 55) return false;
    const pow = std.math.powi(u128, 5, n) catch return false;
    if (f >= 0) {
        const lhs = std.math.mul(u128, k, pow) catch return false;
        return lhs == mant;
    }
    const rhs = std.math.mul(u128, mant, pow) catch return false;
    return rhs == k;
}
