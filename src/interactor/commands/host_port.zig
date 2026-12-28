//! The editor's side of the plugin host (frame steps 1, 10-11 and 21-22): the one runtime dispatch
//! the editor has. The plugin host lives in `interactor/plugin` and
//! imports the editor, so the editor reaches it through these three function pointers, which the
//! app attaches once (`Editor.host`); an editor without a host (tests, headless) skips the steps.
//!
//! Failure: allocation failure is the only error; a plugin's misbehaviour is the host's
//! health report and the status line, never an error here.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const ed = @import("editor.zig");
const apply = @import("apply.zig");
const elab = @import("../../entity/elab/elab.zig");
const platform = @import("../platform/platform.zig");
const Editor = ed.Editor;

/// What the host owes the window's clock (`frame.Owners`).
pub const Wake = struct {
    /// The next timer is due in this many ms.
    timer_ms: ?u32 = null,
    /// Events, host events or worker events wait for a delivery.
    work: bool = false,
};

/// The host's three steps and its wake.
pub const Port = struct {
    ctx: *anyopaque,
    /// Steps 10-11: the host's poll (due timers), then up to two rounds of delivery of the
    /// editor's events with the plugins' requests applied between them (`reqs` is applied
    /// and empty on return). Returns whether anything changed.
    deliver: *const fn (
        ctx: *anyopaque,
        e: *Editor,
        reqs: *apply.Reqs,
        now_ms: u64,
    ) Allocator.Error!bool,
    /// Steps 21-22: the marks and the snapshot the next delivery reads. Returns whether
    /// anything changed.
    sync: *const fn (ctx: *anyopaque, e: *Editor) Allocator.Error!bool,
    /// What `wakeMs` waits for.
    wake: *const fn (ctx: *const anyopaque, now_ms: u64) Wake,
    /// The plugin functions (`<prefix>.f`) the editor's elaboration calls.
    funcs: elab.Funcs = elab.no_funcs,
    /// The plugins' marks on scene objects: appends one `Mark` per marked object of the active
    /// scene to `out`, in composition order.
    marks: ?*const fn (
        ctx: *anyopaque,
        e: *Editor,
        a: Allocator,
        out: *std.ArrayList(Mark),
    ) Allocator.Error!void = null,
    /// A number that changes whenever `marks` may answer differently.
    marks_epoch: ?*const fn (ctx: *const anyopaque) u32 = null,
    /// A capability call (`toolcenter.CAPABILITIES`; the layout commands' `layout.check` and
    /// `layout.view`): the package that provides `cap` runs its tool with the JSON `args`;
    /// the ticket `cap_poll` answers, or why nobody can (no provider installed).
    cap_start: ?*const fn (
        ctx: *anyopaque,
        a: Allocator,
        cap: []const u8,
        args: []const u8,
    ) Allocator.Error!platform.Res(u32) = null,
    /// The answer (the tool's JSON text, in `a`) of `cap`'s call `ticket`; null while it runs.
    cap_poll: ?*const fn (
        ctx: *anyopaque,
        a: Allocator,
        cap: []const u8,
        ticket: u32,
    ) Allocator.Error!?platform.Res([]const u8) = null,
};

/// A plugin's tint on one scene object (`0xRRGGBBAA`).
pub const Mark = struct { obj: u32, color: u32 };
