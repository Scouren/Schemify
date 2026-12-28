//! The tool state: the one gesture in progress and the pointer fields around it. Module root of
//! `entity/tool` (the options are `opts.zig`).
//!
//! One row. Its slices (placement text, pasted records, polygon points) live in the arena of
//! whoever set the tool (the gesture interactor resets it with each new tool), so the row is a
//! plain value. A polygon holds at most `POLY_MAX` points. The keymap context and the state-row
//! name are pure functions of the row. Nothing fails; misuse is an assert.

const std = @import("std");
const assert = std.debug.assert;
const doc = @import("../doc/doc.zig");
const keymap = @import("../keymap/keymap.zig");
const selection = @import("../selection/selection.zig");
const ObjKey = selection.ObjKey;
const Pt = selection.Pt;
const When = keymap.When;

/// Interaction options.
pub const opts = @import("opts.zig");

/// Hit tolerance in logical px (world tolerance = `HIT_PX / scale`).
pub const HIT_PX: f64 = 5.0;
/// Pointer travel, logical px, that turns a press into a drag.
pub const DRAG_PX: f32 = 8;
/// Two clicks within this many ms (and < 4 px apart on both axes) are a double click.
pub const DOUBLE_CLICK_MS: u64 = 400;
/// Zoom factor per notch or key.
pub const ZOOM_STEP: f64 = 1.2;
/// The keymap context of a plugin's tool.
pub const PLUGIN_TOOL = "tool.plugin";
/// Points a polygon in progress holds.
pub const POLY_MAX = 4096;
/// The state-row owner of a core tool.
const CORE_OWNER = std.math.maxInt(u32);

/// `p' = A·p + t` with `A` one of the eight grid symmetries (its math is the geometry port's, this
/// module only carries the value).
pub const Xform = struct {
    m: [4]i8,
    t: [2]i64,

    pub const identity: Xform = .{ .m = .{ 1, 0, 0, 1 }, .t = .{ 0, 0 } };
};

/// What a `place` tool drops.
pub const Placement = union(enum(u8)) {
    /// An instance of a cellref.
    inst: []const u8,
    label: []const u8,
    port: struct { name: []const u8, output: bool },
    text: []const u8,
    /// A symbol pin by name.
    sym_pin: []const u8,
    /// Records relative to the pointer (≤ `selection.KEYS_MAX`).
    paste: []const doc.RecordBuf,
};

/// What a move carries.
pub const Carry = enum(u8) {
    /// Duplicate the selection.
    copy,
    /// Move it; attached wires stay.
    plain,
    /// Move it; attached wire ends follow.
    stretch,
    /// Move it; wires grow to keep touching pins.
    kiss,

    /// `stretch` when the stretch option swaps it in, else `plain`.
    pub fn stretchIf(on: bool) Carry {
        assert(@sizeOf(Carry) == 1);
        assert(@backingInt(Carry.stretch) != @backingInt(Carry.plain));
        return if (on) .stretch else .plain;
    }
};

/// The shape a `shape` tool draws.
pub const Form = enum(u8) {
    line,
    rect,
    poly,
    arc,
    circle,

    /// The points the form takes; null for a polygon (open-ended).
    pub fn points(f: Form) ?u8 {
        assert(@sizeOf(Form) == 1);
        assert(@backingInt(f) <= @backingInt(Form.circle));
        return switch (f) {
            .line, .rect, .circle => 2,
            .arc => 3,
            .poly => null,
        };
    }
};

/// The box tool's modifier flags.
pub const BoxFlags = bitpack struct(u8) {
    /// Shift: add to the selection.
    additive: bool = false,
    /// Alt: take from it.
    unselect: bool = false,
    /// Ctrl xor the stretch option: select wire ends only.
    partial: bool = false,
    _: u5 = 0,
};

/// The gesture in progress.
pub const Tool = union(enum(u8)) {
    idle,
    /// A button is down; nothing has moved yet.
    press: struct { at: [2]f32, world: Pt, hit: ?u32 },
    /// A selection box, world units unsnapped.
    box: struct { from: [2]f64, to: [2]f64, flags: BoxFlags },
    move: struct { from: Pt, to: Pt, lin: Xform, carry: Carry, drag: bool },
    wire: struct { from: Pt, to: Pt, drag: bool },
    /// `pts[0]` is the start; ≤ `POLY_MAX`.
    shape: struct { form: Form, pts: []const Pt, to: Pt },
    /// xschem `D`: the next click unselects.
    unselect_armed,
    place: struct { what: Placement, at: Pt, lin: Xform },
    vertex: struct { key: ObjKey, index: u32, from: Pt, to: Pt },
    /// `z`: the next drag zooms.
    zoom_armed,
    zoom: struct { from: [2]f64, to: [2]f64 },
    /// A plugin's tool owns the canvas.
    plugin: struct { owner: u32 },

    /// The keymap context this tool activates.
    pub fn context(t: Tool) When {
        assert(@sizeOf(When) == 1);
        const w: When = switch (t) {
            .idle, .press, .box, .unselect_armed => .@"tool.select",
            .move => .@"tool.move",
            .wire => .@"tool.wire",
            .shape => .@"tool.shape",
            .place => .@"tool.place",
            .vertex => .@"tool.vertex",
            .zoom_armed, .zoom => .@"tool.zoom",
            .plugin => .@"tool.plugin",
        };
        assert(std.mem.startsWith(u8, @tagName(w), "tool."));
        return w;
    }

    /// The plugin session-state row's tool name and owner (`CORE_OWNER` for a core tool):
    /// `copy` is a move carrying a copy, a shape is named by its form.
    pub fn stateName(t: Tool) struct { []const u8, u32 } {
        assert(@backingInt(std.meta.activeTag(t)) <= @backingInt(std.meta.Tag(Tool).plugin));
        const name: []const u8 = switch (t) {
            .move => |m| if (m.carry == .copy) "copy" else "move",
            .shape => |s| @tagName(s.form),
            .unselect_armed => "unselect",
            .zoom_armed, .zoom => "zoom",
            .plugin => |p| return .{ "plugin", p.owner },
            else => @tagName(t),
        };
        assert(name.len > 0);
        return .{ name, CORE_OWNER };
    }
};

/// The pointer and gesture fields beside the tool.
pub const Gesture = struct {
    tool: Tool = .idle,
    /// Pointer, logical px.
    pointer: [2]f32 = .{ 0, 0 },
    /// Held modifier bits (`keymap.Mods`).
    mods: u8 = 0,
    /// The middle-drag pan anchor.
    pan: ?[2]f32 = null,
    /// Space held: a drag pans.
    space_pan: bool = false,
    /// The right-press anchor of a zoom box.
    rzoom: ?[2]f32 = null,
    /// The last click: ms, x, y.
    last_click: ?struct { ms: u64, x: f32, y: f32 } = null,
    /// The document whose wires a gesture end trims next frame.
    trim_after: ?doc.open.DocHandle = null,
    /// A wire, shape or move was started by a click on a menu or toolbar row: the pointer is
    /// not where it should begin, so it begins at the next press on the canvas.
    start_pending: bool = false,
};

/// `to` held to the constraint `c` from `from`: 0 free, 1 horizontal, 2 vertical.
pub fn constrain(from: Pt, to: Pt, c: u2) Pt {
    assert(c <= 2);
    const p: Pt = switch (c) {
        1 => .{ to[0], from[1] },
        2 => .{ from[0], to[1] },
        else => to,
    };
    assert(c != 1 or p[1] == from[1]);
    return p;
}

test "tool contexts and state names" {
    const t = std.testing;
    try t.expectEqual(When.@"tool.select", (Tool{ .idle = {} }).context());
    try t.expectEqual(When.@"tool.zoom", (Tool{ .zoom_armed = {} }).context());
    const copy: Tool = .{ .move = .{
        .from = .{ 0, 0 },
        .to = .{ 1, 1 },
        .lin = .identity,
        .carry = .copy,
        .drag = false,
    } };
    try t.expectEqualStrings("copy", copy.stateName()[0]);
    const arc: Tool = .{ .shape = .{ .form = .arc, .pts = &.{}, .to = .{ 0, 0 } } };
    try t.expectEqualStrings("arc", arc.stateName()[0]);
    try t.expectEqual(@as(?u8, 3), Form.arc.points());
    try t.expectEqual(@as(u32, 7), (Tool{ .plugin = .{ .owner = 7 } }).stateName()[1]);
    try t.expectEqualStrings("idle", (Tool{ .idle = {} }).stateName()[0]);
    try t.expectEqualStrings("unselect", (Tool{ .unselect_armed = {} }).stateName()[0]);
    try t.expectEqual(Pt{ 5, 1 }, constrain(.{ 0, 1 }, .{ 5, 9 }, 1));
    try t.expectEqual(Pt{ 0, 9 }, constrain(.{ 0, 1 }, .{ 5, 9 }, 2));
}

test {
    std.testing.refAllDecls(@This());
    _ = opts;
}
