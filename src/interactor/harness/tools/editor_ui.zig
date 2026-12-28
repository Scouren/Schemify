//! The UI door over an editor (`Ports.ui`): `editor` is `@import("../../commands/editor.zig")`,
//! passed by the caller so this module never imports it (as `command.EditorDoor`). The answers are
//! `editor.ui_port`'s. Pinned: the door points at the value.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const platform = @import("../../platform/platform.zig");
const config = @import("../../../entity/config/config.zig");
const ports = @import("ports.zig");

pub fn EditorUi(comptime editor: type) type {
    return struct {
        e: *editor.Editor,
        /// The loaded config, whose `theme` option `ui.state` reports (null: none).
        cfg: ?*const config.Config = null,
        /// The window's pixels, once the app has a window (null: `ui.screenshot` says so).
        grab: ?ports.Grab = null,

        const Self = @This();
        const Res = platform.Res([]const u8);

        pub fn port(s: *Self) ports.Ui {
            return .{
                .ctx = s,
                .select_get = getIt,
                .select_set = setIt,
                .state = stateIt,
                .edit_show = showIt,
                .waves_show = wavesIt,
                .keymap_rows = keysIt,
                .screenshot = shotIt,
            };
        }

        fn shotIt(ctx: *anyopaque, a: Allocator) Allocator.Error!ports.Snap {
            const s: *Self = @ptrCast(@alignCast(ctx));
            const g = s.grab orelse return .{ .err = "ui.screenshot: needs the editor's window, " ++
                "which this run has not" };
            const px = g.pixels(g.ctx) orelse return .{ .err = "ui.screenshot: the window has " ++
                "not drawn a frame yet" };
            return .{ .ok = .{ .pixels = px, .shown = try editor.ui_port.shownPath(s.e, a) } };
        }

        fn res(x: editor.ui_port.Answer) Res {
            return switch (x) {
                .ok => |t| .{ .ok = t },
                .err => |t| .{ .err = t },
            };
        }

        fn getIt(ctx: *anyopaque, a: Allocator) Allocator.Error!Res {
            const s: *Self = @ptrCast(@alignCast(ctx));
            return res(try editor.ui_port.selectGet(s.e, a));
        }

        fn setIt(ctx: *anyopaque, a: Allocator, p: ports.Ui.Pick) Allocator.Error!Res {
            const s: *Self = @ptrCast(@alignCast(ctx));
            assert(p.mode.len > 0);
            return res(try editor.ui_port.selectSet(s.e, a, .{
                .path = p.path,
                .ids = p.ids,
                .net = p.net,
                .connected = p.connected,
                .mode = p.mode,
                .zoom = p.zoom,
            }));
        }

        fn stateIt(ctx: *anyopaque, a: Allocator) Allocator.Error!Res {
            const s: *Self = @ptrCast(@alignCast(ctx));
            const theme = if (s.cfg) |c| c.table.opts.theme else "";
            return res(try editor.ui_port.state(s.e, a, theme));
        }

        fn showIt(ctx: *anyopaque, a: Allocator, path: []const u8) Allocator.Error!Res {
            const s: *Self = @ptrCast(@alignCast(ctx));
            return res(try editor.ui_port.editShow(s.e, a, path));
        }

        fn keysIt(ctx: *anyopaque, a: Allocator) Allocator.Error![]const ports.Ui.KeyRow {
            const s: *Self = @ptrCast(@alignCast(ctx));
            const rows = try editor.keys_port.rows(s.e, a);
            const out = try a.alloc(ports.Ui.KeyRow, rows.len);
            for (out, rows) |*o, r| o.* = .{ .chord = r.chord, .command = r.command, .context = r.context };
            return out;
        }

        fn wavesIt(ctx: *anyopaque, a: Allocator, w: ports.Ui.Waves) Allocator.Error!Res {
            const s: *Self = @ptrCast(@alignCast(ctx));
            assert(w.vectors.len > 0);
            return res(try editor.ui_port.wavesShow(s.e, a, .{
                .bench = w.bench,
                .job = w.job,
                .raw = w.raw,
                .vectors = w.vectors,
            }));
        }
    };
}
