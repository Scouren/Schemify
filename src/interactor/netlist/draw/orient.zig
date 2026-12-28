//! The eight orientations both sides share (cktImg's `rot` and `mirror`): mirror about the vertical
//! axis first, then quarter turns clockwise, y down. An orientation is `rot + 4 * mirror`, an index
//! into `words`.

const std = @import("std");
const assert = std.debug.assert;

/// An orientation: `rot + 4 * mirror`.
pub const Orient = u3;
/// A point, symbol or sheet units.
pub const P = [2]i32;

/// Orientation words indexed by `Orient`.
pub const words = [8][]const u8{ "R0", "R90", "R180", "R270", "MR0", "MR90", "MR180", "MR270" };

/// The frame turn from a Schemify device symbol (upright: current path on y) into cktImg's
/// canonical frame (current path on x): R90.
const TURN: Orient = 1;

/// `o`'s word.
pub fn word(o: Orient) []const u8 {
    return words[o];
}

/// The orientation `w` names (case ignored), or null.
pub fn parse(w: []const u8) ?Orient {
    for (words, 0..) |x, i| if (std.ascii.eqlIgnoreCase(x, w)) return @intCast(i);
    return null;
}

/// `p` mapped through `o`.
pub fn xform(o: Orient, p: P) P {
    var q: P = if (o >= 4) .{ -p[0], p[1] } else p;
    var k: u2 = @truncate(o);
    while (k > 0) : (k -= 1) {
        const r: P = .{ -q[1], q[0] }; // a copy: `q = .{…}` would write q[0] before reading it
        q = r;
    }
    assert(@abs(q[0]) + @abs(q[1]) == @abs(p[0]) + @abs(p[1]));
    return q;
}

/// The orientation that applies `b`, then `a`.
pub fn compose(a: Orient, b: Orient) Orient {
    const probes = [_]P{ .{ 1, 0 }, .{ 0, 1 } };
    for (0..8) |i| {
        const o: Orient = @intCast(i);
        for (probes) |p| {
            const want = xform(a, xform(b, p));
            if (!std.mem.eql(i32, &xform(o, p), &want)) break;
        } else return o;
    }
    unreachable; // the eight orientations are closed under composition
}

/// The orientation that undoes `o`.
pub fn inverse(o: Orient) Orient {
    for (0..8) |i| if (compose(@intCast(i), o) == 0) return @intCast(i);
    unreachable; // a group
}

/// The engine orientation of a Schemify orientation `o` of a symbol drawn with frame turn
/// `t`, and back: Schemify's = engine's composed after `t` (the importer's read-back).
fn toEngine(o: Orient, t: Orient) Orient {
    return compose(o, inverse(t));
}

/// See `toEngine`.
fn fromEngine(e: Orient, t: Orient) Orient {
    return compose(e, t);
}

test "orientations: the format's transform, a group, the importer's frame turn" {
    const t = std.testing;
    try t.expectEqual(P{ 30, 0 }, xform(TURN, .{ 0, -30 })); // the importer's own check
    try t.expectEqual(P{ -20, -30 }, xform(4, .{ 20, -30 }));
    try t.expectEqual(@as(Orient, 7), compose(4, 1));
    for (0..8) |i| {
        const o: Orient = @intCast(i);
        try t.expectEqual(o, compose(o, 0));
        try t.expectEqual(o, fromEngine(toEngine(o, TURN), TURN));
        try t.expectEqual(o, parse(word(o)).?);
        // A pin read back lands where the engine's frame put it.
        const pin: P = .{ 20, -30 };
        const e = toEngine(o, TURN);
        try t.expectEqual(xform(o, pin), xform(e, xform(TURN, pin)));
    }
}
