//! The viewer's request rows and their answers: every change to the viewer tables is one `Request`,
//! applied by `Waves.apply`, answered by `Applied` or refused with a `Refusal` that leaves every
//! table unchanged. Positions are fractions of the visible span (0 = low end, 1 = high end) unless
//! a field says data units. An x request names a pane: it moves the x axis that pane shows (the
//! shared one when the pane is locked, every locked pane following).

const std = @import("std");
const assert = std.debug.assert;
const expr = @import("../expr/expr.zig");
const text = @import("../text/text.zig");
const pane = @import("pane.zig");

const Cursor = pane.Cursor;

/// A pane-and-fraction pair (`zoom_x`, `zoom_y`).
pub const Zoom = struct { pane: u8, at: f64, factor: f64 };
/// A pane and a shift in spans (`pan_x`, `pan_y`; positive moves the view right/up).
const Pan = struct { pane: u8, by: f64 };
/// A pane and two fractions (`box_x`, `box_y`), either order.
pub const Box = struct { pane: u8, from: f64, to: f64 };
/// A pane and a range in data units (`set_x`, `set_y`), keeping the log flag.
pub const Range = struct { pane: u8, lo: f64, hi: f64 };
/// A pane and a log flag (`log_x`, `log_y`).
pub const Log = struct { pane: u8, on: bool };

/// One change to the viewer tables. `add_trace.src` is borrowed for the call only.
pub const Request = union(enum(u8)) {
    /// Compiles `src` (calculator mode, or a `{b1, …, bn}` bus) over `dataset` into a new trace on
    /// `pane`; a trace on its own axis may land in a new pane.
    add_trace: struct { src: []const u8, dataset: u8, pane: u8 },
    /// Deletes a trace (later rows move up one).
    remove_trace: u8,
    /// Moves a trace to another pane and rescales both.
    move_trace: struct { trace: u8, pane: u8 },
    set_style: struct { trace: u8, style: pane.LineStyle },
    /// RGBA8 (the colour picker).
    set_color: struct { trace: u8, color: u32 },
    /// Appends an empty pane.
    add_pane,
    /// Deletes a pane and its traces; the last pane stays.
    remove_pane: u8,
    /// Replaces a pane's properties (the graph properties dialog).
    set_pane: struct { pane: u8, props: pane.PaneProps },
    /// `factor < 1` zooms in, about fraction `at`.
    zoom_x: Zoom,
    zoom_y: Zoom,
    pan_x: Pan,
    pan_y: Pan,
    box_x: Box,
    box_y: Box,
    set_x: Range,
    set_y: Range,
    /// Fits every x axis to its traces, then every pane's y (xschem `f`).
    autoscale,
    /// One pane's y over its visible x range.
    autoscale_y: u8,
    log_x: Log,
    log_y: Log,
    /// A vertical cursor at shared-x data value `at`; NaN (or any non-finite) hides it.
    cursor: struct { which: Cursor, at: f64 },
    /// One of `pane`'s horizontal cursors at y data value `at`; non-finite hides it.
    hcursor: struct { pane: u8, which: Cursor, at: f64 },
    /// Swaps cursors A and B (xschem `s`).
    swap_cursors,
};

/// What `Waves.apply` did.
pub const Applied = union(enum(u8)) {
    /// Tables changed (or the request was a no-op, like zooming past f64 resolution).
    done,
    /// A trace was added at this row.
    trace: u8,
    /// The expression is a measurement, shown as this text (in the caller's arena).
    value: []const u8,

    /// Structural equality (`value` by bytes).
    pub fn eql(a: Applied, b: Applied) bool {
        assert(@backingInt(std.meta.activeTag(b)) <= 2);
        if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
        assert(@backingInt(std.meta.activeTag(a)) <= 2);
        return switch (a) {
            .done => true,
            .trace => |t| t == b.trace,
            .value => |v| std.mem.eql(u8, v, b.value),
        };
    }
};

/// Why a request was refused. Messages live in the caller's arena.
pub const Refusal = union(enum(u8)) {
    /// The expression failed to compile or evaluate.
    expr: expr.Diag,
    /// A table is at capacity (`"traces"`, `"panes"`).
    full: []const u8,
    no_trace: u8,
    no_pane: u8,
    no_dataset: u8,
    /// A log axis was requested over data with no positive value.
    not_positive,
    /// An axis range that is empty, reversed, not finite, or not positive on a log axis.
    range: [2]f64,
    /// Pane properties outside spec
    props,
    /// A trace on its own x axis would share a locked pane's axis.
    own_axis,
    /// A malformed bus; the message.
    bus: []const u8,

    /// The display text (`no pane 3`, `invalid range 2.. 1`, the expr error's text).
    pub fn format(r: Refusal, w: *std.Io.Writer) std.Io.Writer.Error!void {
        assert(r != .full or r.full.len > 0);
        assert(@backingInt(std.meta.activeTag(r)) <= 9);
        switch (r) {
            .expr => |d| try d.format(w),
            .full => |what| try w.print("too many {s}", .{what}),
            .no_trace => |t| try w.print("no trace {d}", .{t}),
            .no_pane => |p| try w.print("no pane {d}", .{p}),
            .no_dataset => |d| try w.print("no dataset {d}", .{d}),
            .not_positive => try w.writeAll("no positive values for a log axis"),
            .range => |lh| {
                var a: [text.float.display_max]u8 = undefined;
                var b: [text.float.display_max]u8 = undefined;
                try w.print("invalid range {s} .. {s}", .{
                    text.float.formatDisplay(&a, lh[0]),
                    text.float.formatDisplay(&b, lh[1]),
                });
            },
            .props => try w.writeAll(
                "invalid pane properties (threshold must be finite, bins 2..=1024)",
            ),
            .own_axis => try w.writeAll("a trace on its own x axis cannot be in a locked pane"),
            .bus => |m| try w.print("bus: {s}", .{m}),
        }
    }
};

/// `apply`'s answer: applied or refused.
pub const Outcome = union(enum(u8)) {
    applied: Applied,
    refused: Refusal,

    /// The applied answer; asserts it was not refused.
    pub fn ok(o: Outcome) Applied {
        assert(o != .refused);
        assert(o == .applied);
        return o.applied;
    }
};

test "refusal texts" {
    var buf: [128]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    try (Refusal{ .range = .{ 2, std.math.nan(f64) } }).format(&w);
    try std.testing.expectEqualStrings("invalid range 2 .. NaN", w.buffered());
    w = std.Io.Writer.fixed(&buf);
    try (Refusal{ .full = "panes" }).format(&w);
    try std.testing.expectEqualStrings("too many panes", w.buffered());
}
