//! The pan/zoom camera: world milli-units to logical screen px for one view rectangle, and the
//! saturating float-to-int casts every screen-to-world site needs (Rust's `as` saturates and maps
//! NaN to 0; Zig's `@intFromFloat` is illegal out of range). Owned by the session per level; the
//! canvas presenter reads it. `scale` stays positive and finite; `zoomAt` and `fit` keep it in
//! `[SCALE_MIN, SCALE_MAX]`. Nothing fails; a non-finite input is an assert.

const std = @import("std");
const assert = std.debug.assert;

/// A view rectangle in logical px (kurbo's `Rect`: two corners, not ordered).
pub const Rect = struct {
    x0: f64,
    y0: f64,
    x1: f64,
    y1: f64,

    /// The centre, as kurbo computes it (`0.5 * (x0 + x1)`).
    pub fn center(r: Rect) [2]f64 {
        return .{ 0.5 * (r.x0 + r.x1), 0.5 * (r.y0 + r.y1) };
    }

    /// `x1 - x0` (negative for an unordered rectangle).
    pub fn width(r: Rect) f64 {
        return r.x1 - r.x0;
    }

    /// `y1 - y0`.
    pub fn height(r: Rect) f64 {
        return r.y1 - r.y0;
    }
};

/// The world point (milli-units, y down) at the view centre and the zoom in logical px per
/// milli-unit.
pub const Camera = struct {
    cx: f64,
    cy: f64,
    scale: f64,

    /// Smallest zoom: 1 px per 10^6 milli-units.
    pub const SCALE_MIN: f64 = 1e-6;
    /// Largest zoom: 10 px per milli-unit.
    pub const SCALE_MAX: f64 = 10.0;
    /// How far from the origin the centre goes, milli-units.
    pub const CENTER_MAX: f64 = 1e9;
    /// The camera of a level never fitted.
    pub const default: Camera = .{ .cx = 0, .cy = 0, .scale = 0.01 };

    /// World to screen for view `view`.
    pub fn toScreen(c: Camera, view: Rect, x: i32, y: i32) [2]f64 {
        assert(c.scale > 0);
        const o = c.origin(view);
        const wx: f64 = @floatFromInt(x);
        const wy: f64 = @floatFromInt(y);
        return .{ wx * c.scale + o[0], wy * c.scale + o[1] };
    }

    /// Screen position of world (0, 0): `screen = world * scale + origin`.
    pub fn origin(c: Camera, view: Rect) [2]f64 {
        // A NaN centre or zoom would put every point at NaN, drawing nothing without a word.
        assert(std.math.isFinite(c.scale));
        assert(std.math.isFinite(c.cx));
        assert(std.math.isFinite(c.cy));
        const m = view.center();
        return .{ m[0] - c.cx * c.scale, m[1] - c.cy * c.scale };
    }

    /// Screen to world (unrounded milli-units).
    pub fn toWorld(c: Camera, view: Rect, sx: f64, sy: f64) [2]f64 {
        assert(c.scale > 0);
        assert(std.math.isFinite(c.scale));
        const o = c.origin(view);
        return .{ (sx - o[0]) / c.scale, (sy - o[1]) / c.scale };
    }

    /// Moves the picture by `(dx, dy)` screen px; the centre must stay finite.
    pub fn pan(c: *Camera, dx: f64, dy: f64) void {
        assert(c.scale > 0);
        c.cx -= dx / c.scale;
        c.cy -= dy / c.scale;
        assert(std.math.isFinite(c.cx));
        assert(std.math.isFinite(c.cy));
    }

    /// Multiplies the zoom by `factor` (positive, finite), clamped, keeping the world point
    /// under `(sx, sy)` fixed.
    pub fn zoomAt(c: *Camera, view: Rect, sx: f64, sy: f64, factor: f64) void {
        assert(factor > 0);
        assert(std.math.isFinite(factor));
        const w = c.toWorld(view, sx, sy);
        c.scale = clampScale(c.scale * factor);
        const n = c.toWorld(view, sx, sy);
        c.cx += w[0] - n[0];
        c.cy += w[1] - n[1];
        assert(std.math.isFinite(c.cx));
        assert(std.math.isFinite(c.cy));
    }

    /// Fits ordered world bounds `[x0, y0, x1, y1]` into `view` with a 5% margin; an empty
    /// extent counts as 1 milli-unit wide.
    pub fn fit(c: *Camera, view: Rect, b: [4]i32) void {
        assert(b[0] <= b[2]);
        assert(b[1] <= b[3]);
        const x0: f64 = @floatFromInt(b[0]);
        const y0: f64 = @floatFromInt(b[1]);
        const x1: f64 = @floatFromInt(b[2]);
        const y1: f64 = @floatFromInt(b[3]);
        c.cx = (x0 + x1) / 2.0;
        c.cy = (y0 + y1) / 2.0;
        const sx = view.width() / @max(x1 - x0, 1.0);
        const sy = view.height() / @max(y1 - y0, 1.0);
        c.scale = clampScale(@min(sx, sy) * 0.95);
        assert(c.scale >= SCALE_MIN or std.math.isNan(c.scale));
    }

    /// Rust's `f64::clamp`: NaN passes through.
    fn clampScale(s: f64) f64 {
        assert(SCALE_MIN < SCALE_MAX);
        if (s < SCALE_MIN) return SCALE_MIN;
        if (s > SCALE_MAX) return SCALE_MAX;
        return s;
    }
};

/// `x as i32` in Rust: truncates toward zero, saturates at the range, NaN is 0.
pub fn satI32(x: f64) i32 {
    return sat(i32, x);
}

/// `x as u32` in Rust.
pub fn satU32(x: f64) u32 {
    return sat(u32, x);
}

/// `x as i64` in Rust.
pub fn satI64(x: f64) i64 {
    return sat(i64, x);
}

fn sat(comptime T: type, x: f64) T {
    if (std.math.isNan(x)) return 0;
    const lo: f64 = @floatFromInt(std.math.minInt(T));
    // 2^bits as f64 is exact; every finite value below it truncates into range.
    const hi: f64 = @floatFromInt(@as(i128, std.math.maxInt(T)) + 1);
    if (x <= lo) return std.math.minInt(T);
    if (x >= hi) return std.math.maxInt(T);
    const v: T = @intFromFloat(x);
    assert(@abs(@as(f64, @floatFromInt(v))) <= @abs(x));
    return v;
}

const testing = std.testing;
const VIEW: Rect = .{ .x0 = 0, .y0 = 0, .x1 = 800, .y1 = 600 };

test "to_world inverts to_screen" {
    const cam: Camera = .{ .cx = 1_234.0, .cy = -500.0, .scale = 0.25 };
    const s = cam.toScreen(VIEW, 7_000, -3_000);
    try testing.expectEqual([2]f64{ 7_000.0, -3_000.0 }, cam.toWorld(VIEW, s[0], s[1]));
    try testing.expectEqual([2]f64{ 400.0, 300.0 }, cam.toScreen(VIEW, 1_234, -500));
}

test "zoom keeps the point under the cursor" {
    var cam: Camera = .{ .cx = 0, .cy = 0, .scale = 1 };
    const before = cam.toWorld(VIEW, 100, 50);
    cam.zoomAt(VIEW, 100, 50, 4);
    const after = cam.toWorld(VIEW, 100, 50);
    try testing.expect(@abs(before[0] - after[0]) < 1e-9);
    try testing.expect(@abs(before[1] - after[1]) < 1e-9);
    cam.zoomAt(VIEW, 0, 0, 1e9);
    try testing.expectEqual(Camera.SCALE_MAX, cam.scale);
    const cx = cam.cx;
    cam.pan(10, 0);
    try testing.expectEqual(cx - 1.0, cam.cx);
}

test "fit shows the bounds" {
    var cam: Camera = .{ .cx = 0, .cy = 0, .scale = 1 };
    cam.fit(VIEW, .{ -1_000, 0, 3_000, 1_000 });
    const a = cam.toScreen(VIEW, -1_000, 0);
    const b = cam.toScreen(VIEW, 3_000, 1_000);
    try testing.expect(a[0] >= 0 and b[0] <= 800);
    try testing.expect(a[1] >= 0 and b[1] <= 600);
    try testing.expectEqual([2]f64{ 400, 300 }, .{ (a[0] + b[0]) / 2, (a[1] + b[1]) / 2 });
}
