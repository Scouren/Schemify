//! View, Options and Layers commands, and the netlist commands that only set an option.
//!
//! Every view command keeps the options in range (asserted on exit): a positive snap and
//! grid, `show_symbols < 3`, a user layer, a line width in 1..100. A bad argument is a
//! status line. Commands that need the scene (`view.zoom_full`, `view.zoom_selection`) or a
//! run are stubs. Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const commands = @import("../../entity/commands/cmd.zig");
const text = @import("../../entity/text/text.zig");
const tool_mod = @import("../../entity/tool/tool.zig");
const session_mod = @import("../../entity/session/session.zig");
const ed = @import("editor.zig");
const node_id = @import("node_id.zig");
const theme_cmd = @import("theme_cmd.zig");
const canvas_ops = @import("canvas_ops.zig");
const props_cmd = @import("props_cmd.zig");
const work_cmd = @import("work_cmd.zig");
const Cmd = commands.Cmd;
const Editor = ed.Editor;
const DebugStr = text.unicode.DebugStr;
const DocHandle = @import("../../entity/doc/doc.zig").open.DocHandle;
const UNIT = tool_mod.opts.UNIT;

/// Runs view command `cmd` with `arg`. Returns whether anything visible changed.
pub fn run(e: *Editor, cmd: Cmd, arg: []const u8) Allocator.Error!bool {
    assert(e.active() != null);
    if (try layoutView(e, cmd)) return true;
    const o = &e.opts;
    switch (cmd) {
        .half_snap => o.snap = @max(1, @divTrunc(o.snap, 2)),
        .double_snap => o.snap = @min(1000 * UNIT, o.snap *| 2),
        .draw_grid => o.show_grid = !o.show_grid,
        .orthogonal => o.orthogonal = !o.orthogonal,
        .toggle_theme => {
            if (e.theme.lit_sheet != null) {
                try e.sayf("The canvas has the colours of theme {s}", .{e.theme.id()});
                return true;
            }
            o.light = !o.light; // the app composes the UI and the canvas palette again
            try theme_cmd.saveView(e);
        },
        .set_snap, .set_grid => try setUnits(e, cmd, arg),
        .pan_left, .pan_right, .pan_up, .pan_down => pan(e, cmd),
        .pan_center => {
            var cam = e.camera();
            const w = cam.toWorld(e.canvas, @floatCast(e.g.pointer[0]), @floatCast(e.g.pointer[1]));
            cam.cx = w[0];
            cam.cy = w[1];
            e.setCamera(cam);
        },
        .zoom_in, .zoom_out => {
            var cam = e.camera();
            const f = if (cmd == .zoom_in) tool_mod.ZOOM_STEP else 1.0 / tool_mod.ZOOM_STEP;
            const c = e.canvas.center();
            cam.zoomAt(e.canvas, c[0], c[1], f);
            e.setCamera(cam);
        },
        .zoom_full => canvas_ops.fit(e, e.scene.extent),
        .zoom_selection => if (canvas_ops.selectionBox(e)) |b| canvas_ops.fit(e, b),
        .zoom_box => e.g.tool = .zoom_armed,
        .redraw => try redraw(e),
        .docs_toggle => work_cmd.toggle(e, .docs),
        .cell_toggle => work_cmd.toggle(e, .settings),
        .docs_source => if (e.session.tabs.activeTab()) |tab| {
            tab.docs_source = !tab.docs_source;
        },
        .view_schematic => try work_cmd.onCanvas(e, .schematic),
        .view_symbol => try work_cmd.onCanvas(e, .symbol),
        .view_open, .view_open_menu, .view_split => _ = try work_cmd.run(e, cmd, arg),
        .crosshair_size, .line_width, .dim_colors, .symbol_width => try setting(e, cmd, arg),
        .grid_dialog, .snap_dialog, .export_page, .png_scale => try setting(e, cmd, arg),
        .cycle_dialect => {
            e.dialect = @intCast((@as(usize, e.dialect) + 1) % ed.DIALECTS.len);
            try e.sayf("netlist dialect: {s}", .{ed.DIALECTS[e.dialect]});
        },
        .line_width_down, .line_width_up => {
            const by: i16 = if (cmd == .line_width_up) 5 else -5;
            const w: i16 = @as(i16, o.width_tenths) + by;
            o.width_tenths = @intCast(std.math.clamp(w, 1, 100));
        },
        .layer_color => try layerColor(e, arg),
        .reset_colors => {
            e.layer_colors.clearRetainingCapacity();
            o.dim = 0;
            o.hidden = 0;
            o.width_tenths = 10;
        },
        .layers_dialog => e.showDialog(.layers, "dialog.layers"),
        .toggle_layer => try toggleLayer(e, arg),
        .set_layer => try setLayer(e, arg),
        .all_layers => o.hidden = 0,
        .current_layer_only => {
            const all: u32 = (@as(u32, 1) << ed.USER_LAYERS) - 2; // every layer but the background
            o.hidden = @intCast(all & ~(@as(u32, 1) << o.layer));
        },
        .symbols_details => o.show_symbols = 0,
        .symbols_boxes_sub => o.show_symbols = 1,
        .symbols_boxes_all => o.show_symbols = 2,
        .symbols_cycle => o.show_symbols = @intCast((@as(u8, o.show_symbols) + 1) % 3),
        else => if (!toggle(o, cmd)) unreachable, // `family` routes only view commands here
    }
    assert(o.snap > 0);
    assert(o.grid > 0);
    assert(o.show_symbols < 3);
    assert(o.layer < ed.USER_LAYERS);
    assert(o.width_tenths >= 1);
    assert(o.width_tenths <= 100);
    e.flags.ui_stale = true;
    return true;
}

/// The netlist family's option arms (dialect, netlist view, OP annotation); the other
/// `net` commands are routed by `arms.net`.
pub fn runNet(e: *Editor, cmd: Cmd, arg: []const u8, node: []const u8) Allocator.Error!bool {
    assert(e.active() != null);
    switch (cmd) {
        .set_dialect => {
            const typed = std.mem.trim(u8, arg, " \t\r\n");
            const word = if (arg.len == 0) node_id.afterLast(node, '.') else typed;
            if (ed.dialectIndex(word)) |i| {
                e.dialect = i;
                try e.sayf("netlist dialect: {s}", .{word});
                return true;
            }
            try e.refusef("{f}: not a netlist dialect", .{DebugStr{ .s = word }});
        },
        .show_netlist => e.flags.show_netlist = !e.flags.show_netlist,
        .op_annotate, .op_annotate_graphs => {
            e.flags.op_on = !e.flags.op_on;
            try e.sayf("OP annotation {s}", .{if (e.flags.op_on) "on" else "off"});
        },
        else => unreachable, // `arms.net` routes every other `net` command elsewhere
    }
    assert(e.dialect < ed.DIALECTS.len);
    return true;
}

/// A one-number setting: with no argument the enter-text dialog, prefilled; else the value.
pub fn setting(e: *Editor, cmd: Cmd, arg: []const u8) Allocator.Error!void {
    if (std.mem.trim(u8, arg, " \t\r\n").len > 0) {
        var a: std.Io.Writer.Allocating = .init(e.gpa);
        defer a.deinit();
        tool_mod.opts.setting(&e.opts, cmd, arg, &a.writer) catch return error.OutOfMemory;
        if (a.written().len > 0) try e.say(a.written());
        return;
    }
    var a: std.Io.Writer.Allocating = .init(e.gpa);
    defer a.deinit();
    const title = tool_mod.opts.settingPrompt(&e.opts, cmd, &a.writer) catch
        return error.OutOfMemory;
    e.openText(.{ .setting = cmd }, title);
    e.dialogs.open.text.typed = try e.dialogs.strings().dupe(u8, a.written());
    assert(e.dialogs.open == .text);
}

fn toggle(o: *tool_mod.opts.EditOpts, cmd: Cmd) bool {
    assert(o.snap > 0);
    const field: *bool = switch (cmd) {
        .auto_trim => &o.auto_trim,
        .export_color => &o.export_color,
        .export_transparent => &o.export_transparent,
        .crosshair => &o.crosshair,
        .snap_cursor => &o.snap_cursor,
        .enable_stretch => &o.stretch,
        .flat_netlist => &o.flat,
        .persistent_wire => &o.persistent,
        .grid_axes => &o.grid_axes,
        .toolbar_toggle => &o.toolbar,
        .fullscreen => &o.fullscreen,
        .symbol_text => &o.symbol_text,
        .fill_toggle => &o.fill,
        .variable_width => &o.variable_width,
        .auto_highlight => &o.auto_highlight,
        .highlight_instances => &o.highlight_insts,
        .increment_color => &o.incr_color,
        .only_probes => &o.only_probes,
        // ponytail: turning it on also highlights the plotted nets (netlist spec)
        .auto_highlight_plotted => &o.highlight_plotted,
        else => return false,
    };
    const before = field.*;
    field.* = !before;
    assert(field.* != before);
    return true;
}

fn setUnits(e: *Editor, cmd: Cmd, arg: []const u8) Allocator.Error!void {
    const v = tool_mod.opts.number(arg, -std.math.floatMax(f64), std.math.floatMax(f64));
    assert(cmd == .set_snap or cmd == .set_grid);
    if (v != null and v.? > 0 and v.? <= 1000) {
        const m: i32 = @max(1, @as(i32, @intFromFloat(@round(v.? * UNIT))));
        if (cmd == .set_snap) e.opts.snap = m else e.opts.grid = m;
        return;
    }
    try e.refusef("{f}: not a positive number of units", .{DebugStr{ .s = arg }});
}

/// The zoom and pan commands on the Layout view while the keyboard is its: its picture moves, not
/// the schematic behind it. False: they are the schematic's.
fn layoutView(e: *Editor, cmd: Cmd) Allocator.Error!bool {
    const area = e.session.tabs.area() orelse return false;
    if (area.front() != .layout) return false;
    const b = &e.layout.b;
    switch (cmd) {
        .zoom_in => b.zoom(null, 1),
        .zoom_out => b.zoom(null, -1),
        .zoom_full => b.follow = .all,
        .zoom_selection => b.follow = if (b.rule == null) .all else .marks,
        .pan_left, .pan_right, .pan_up, .pan_down => {
            const d = panBy(b.room, cmd);
            b.pan(d[0], d[1]);
        },
        .zoom_box, .pan_center => try e.say("in a layout the wheel zooms and a drag moves"),
        else => return false,
    }
    return true;
}

/// How far a pan key moves the picture of `v`, px.
fn panBy(v: @TypeOf(@as(Editor, undefined).canvas), cmd: Cmd) [2]f64 {
    const step = @min(v.width(), v.height()) / 8.0;
    assert(std.math.isFinite(step));
    return switch (cmd) {
        .pan_left => .{ step, 0 },
        .pan_right => .{ -step, 0 },
        .pan_up => .{ 0, step },
        else => .{ 0, -step },
    };
}

fn pan(e: *Editor, cmd: Cmd) void {
    const d = panBy(e.canvas, cmd);
    var cam = e.camera();
    cam.pan(d[0], d[1]);
    e.setCamera(cam);
}

/// Escape on the canvas: the tool in progress ends, else the properties form closes, else the
/// selection goes.
fn redraw(e: *Editor) Allocator.Error!void {
    const person = if (e.who) |w| w == .user else false;
    if (person and e.g.tool == .idle and e.form.state == .shown) {
        _ = props_cmd.close(e);
        return;
    }
    e.g.tool = .idle;
    e.opts.constrain = 0;
    e.g.space_pan = false;
    e.g.pan = null;
    try e.setSelection(&.{});
    try e.setPartial(&.{});
    assert(e.selected().len == 0);
}

/// Shows side `want` of the active cell on the canvas. The cell has it (`work_cmd.missing`).
pub fn switchTo(e: *Editor, want: session_mod.View) void {
    const h, const shown = e.active().?;
    if (shown != want) {
        // Schematic and symbol coordinates are unrelated: refit, drop the selection.
        if (e.session.tabs.show(&e.sel, h, want, true)) e.flags.sel_moved = true;
        e.g.tool = .idle;
    }
    assert(e.active().?[1] == want);
}

fn layerColor(e: *Editor, arg: []const u8) Allocator.Error!void {
    const v = std.mem.trimStart(u8, std.mem.trim(u8, arg, " \t\r\n"), "#");
    if (v.len == 0) return e.openText(.layer_color, "Colour of the current layer (rrggbb)");
    const rgb = if (v.len == 6) std.fmt.parseInt(u32, v, 16) catch null else null;
    const c = rgb orelse return e.refusef("{f}: not an rrggbb colour", .{DebugStr{ .s = arg }});
    const l: u32 = e.opts.layer;
    var i: usize = 0;
    while (i < e.layer_colors.items.len) {
        if (e.layer_colors.items[i][0] == l) _ = e.layer_colors.orderedRemove(i) else i += 1;
    }
    try e.layer_colors.append(e.gpa, .{ l, c });
    assert(e.layer_colors.items.len <= ed.USER_LAYERS);
}

fn toggleLayer(e: *Editor, arg: []const u8) Allocator.Error!void {
    const l = std.fmt.parseInt(u8, std.mem.trim(u8, arg, " \t\r\n"), 10) catch 0;
    if (l < 1 or l >= ed.USER_LAYERS) {
        return e.refusef("{f}: not a layer 1..21", .{DebugStr{ .s = arg }});
    }
    const before = e.opts.hidden;
    e.opts.hidden ^= @as(u22, 1) << @intCast(l);
    assert(e.opts.hidden != before);
}

fn setLayer(e: *Editor, arg: []const u8) Allocator.Error!void {
    // `layers.set_current.<n>` or a Layers-menu node `layers.<n>_<name>`.
    var n: usize = 0;
    while (n < arg.len and std.ascii.isDigit(arg[n])) n += 1;
    const l = std.fmt.parseInt(u8, arg[0..n], 10) catch ed.USER_LAYERS;
    if (l >= ed.USER_LAYERS) return e.refusef("{f}: not a layer 0..21", .{DebugStr{ .s = arg }});
    assert(n <= arg.len);
    e.opts.layer = @intCast(l);
    try e.sayf("current layer {d}", .{l});
}
