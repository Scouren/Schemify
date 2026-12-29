//! The parity part of the state contribution: menu check marks and the status bar's mode and
//! stretch labels, the Open Recent rows, the chrome a canvas-only view or a hidden toolbar removes,
//! and the open dialog's rows (context and pane menus, layers, the edited file, the recovery
//! title). Pure: editor tables in, ui records out.
//!
//! Not here: the trust dialog's rows (the project init is the packages spec's) and
//! `highlight.compare_schematics`'s mark (the visual diff spec's; written unchecked).

const std = @import("std");
const assert = std.debug.assert;
const Writer = std.Io.Writer;
const editor = @import("../../interactor/commands/editor.zig");
const commands = @import("../../entity/commands/cmd.zig");
const rec = @import("records.zig");
const work = @import("work.zig");
const Editor = editor.Editor;

/// The canvas context menu over a selection: (label, command), in menu order.
const CTX_SELECTED = [14][2][]const u8{
    .{ "Abort command", "view.redraw" },
    .{ "Edit attributes", "properties.edit" },
    .{ "Edit attr in editor", "properties.edit_with_editor" },
    .{ "Descend schematic", "edit.push_schematic" },
    .{ "Descend symbol", "edit.push_symbol" },
    .{ "Delete selection", "edit.delete" },
    .{ "Rotate selection", "edit.rotate_selected_objects" },
    .{ "Flip selection", "edit.horizontal_flip_selected_objects" },
    .{ "Rotate in-place sel.", "edit.rotate_in_place_selected_objects" },
    .{ "Flip in-place sel.", "edit.horizontal_flip_in_place_selected_object" },
    .{ "Cut selection", "edit.cut" },
    .{ "Copy selection", "edit.copy" },
    .{ "Move selection", "edit.move_objects" },
    .{ "Duplicate selection", "edit.duplicate_objects" },
};

/// The canvas context menu over empty canvas: (label, command), in menu order.
const CTX_EMPTY = [14][2][]const u8{
    .{ "Abort command", "view.redraw" },
    .{ "Open most recent", "file.open_most_recent" },
    .{ "Edit attributes", "properties.edit" },
    .{ "Edit attr in editor", "properties.edit_with_editor" },
    .{ "Go to upper level", "edit.pop" },
    .{ "Insert symbol", "tools.insert_symbol" },
    .{ "Insert wire", "tools.insert_wire" },
    .{ "Insert line", "tools.insert_line" },
    .{ "Insert box", "tools.insert_rect" },
    .{ "Insert polygon", "tools.insert_polygon" },
    .{ "Insert arc", "tools.insert_arc" },
    .{ "Insert circle", "tools.insert_circle" },
    .{ "Insert text", "tools.insert_text" },
    .{ "Paste clipboard", "edit.paste" },
};

/// A pane's menu (the dock header's `···`): (label, command prefix).
const PANE_MENU = [4][2][]const u8{
    .{ "Move to left sidebar", "view.pane_left" },
    .{ "Move to right sidebar", "view.pane_right" },
    .{ "Move to bottom panel", "view.pane_bottom" },
    .{ "Close", "view.pane" },
};

/// Named canvas layers (index = layer), as the Layers menu names them; the rest are numbered.
pub const LAYER_NAMES = [_][]const u8{
    "Background", "Wires", "Grid", "Text", "Symbols", "Pins",
};
/// The Layers menu's named rows; the rest are `layers.<n>`.
const LAYER_ROWS = [_][]const u8{ "0_bg", "1_wire", "2_grid", "3_text", "4", "5_pin" };

/// The colour of canvas layer `l`, `rrggbb`, shown or not.
pub fn layerColor(e: *const Editor, l: usize) u24 {
    const p = editor.export_cmd.viewPalette(e, e.camera().scale);
    return @truncate((if (l == 2) p.grid else p.color[l]) >> 8);
}

/// Appends the parity records.
pub fn contribute(w: *Writer, e: *const Editor) Writer.Error!void {
    const start = w.end;
    try menuChecks(w, e);
    for (0..editor.USER_LAYERS) |l| for ([_]bool{ true, false }) |mark| {
        try w.writeAll("set layers.");
        if (l < LAYER_ROWS.len) try w.writeAll(LAYER_ROWS[l]) else try w.print("{d}", .{l});
        if (mark) {
            try w.print(" checked {d}\n", .{@intFromBool(l == e.opts.layer)});
        } else try w.print(" value {x:0>6}\n", .{layerColor(e, l)});
    };
    const root = e.session.root;
    try w.writeAll("set menubar.project label ");
    try rec.quote(w, std.fs.path.basename(root));
    try w.writeAll("\nset menubar.project tooltip ");
    try rec.quote(w, root);
    try w.writeByte('\n');
    try recentRows(w, e);
    try layoutMenu(w, e);
    try chromeRemovals(w, e);
    try dialogRows(w, e);
    assert(w.end > start); // the check marks are always written
    assert(w.buffer[w.end - 1] == '\n');
}

/// Menu check marks, then the status bar's mode and stretch labels.
fn menuChecks(w: *Writer, e: *const Editor) Writer.Error!void {
    const o = e.opts;
    const flags = [_]struct { []const u8, bool }{
        .{ "options.auto_join_trim_wires", o.auto_trim },
        .{ "options.color_postscript_svg", o.export_color },
        .{ "options.transparent_svg_background", o.export_transparent },
        .{ "options.crosshair.draw_crosshair", o.crosshair },
        .{ "options.crosshair.draw_snap_cursor", o.snap_cursor },
        .{ "options.enable_stretch", o.stretch },
        .{ "options.netlist_format_symbol_mode.flat_netlist", o.flat },
        .{ "options.persistent_wire_line_place_command", o.persistent },
        .{ "view.show_hide.draw_grid_axes", o.grid_axes },
        .{ "view.show_hide.show_toolbar", o.toolbar },
        .{ "view.show_hide.symbol_text", o.symbol_text },
        .{ "view.show_hide.show_erc_info_window", e.docks.isOpen("checks") },
        .{ "view.toggle_variable_line_width", o.variable_width },
        .{ "highlight.auto_highlight_net_pins", o.auto_highlight },
        .{ "highlight.enable_highlight_connected_instances", o.highlight_insts },
        .{ "highlight.increment_hilight_color", o.incr_color },
        .{ "highlight.view_only_probes", o.only_probes },
        .{ "highlight.compare_schematics", false }, // ponytail: visual diff spec's state
        .{ "simulation.graphs.auto_highlight_plotted_nets", o.highlight_plotted },
        .{ "simulation.graphs.annotate_operating_point_into_schematic", e.flags.op_on },
        .{ "symbol.show_symbols.show_symbol_details", o.show_symbols == 0 },
        .{ "symbol.show_symbols.show_instance_bounding_boxes_for_subcirc", o.show_symbols == 1 },
        .{ "symbol.show_symbols.show_instance_bounding_boxes_for_all_sym", o.show_symbols == 2 },
        .{ "view.theme.xschem", std.mem.eql(u8, e.theme.id(), "xschem") },
    };
    comptime assert(flags.len == 24);
    for (flags) |f| try w.print("set {s} checked {d}\n", .{ f[0], @intFromBool(f[1]) });
    assert(e.dialect < editor.DIALECTS.len);
    try w.print("set status.mode label {s}\n", .{editor.DIALECTS[e.dialect]});
    try w.print("set status.stretch label {d}\n", .{@intFromBool(o.stretch)});
}

/// Open Recent: one row per remembered file, else a disabled `(none)`.
fn recentRows(w: *Writer, e: *const Editor) Writer.Error!void {
    const start = w.end;
    const paths = e.session.recent.paths.items;
    if (paths.len == 0) {
        try w.writeAll("node file.open_recent.none item\n  parent menu.file.open_recent\n" ++
            "  label \"(none)\"\n  disabled 1\n");
    }
    for (paths, 0..) |p, i| {
        const base = std.fs.path.basename(p);
        try w.print("node file.open_recent.{d} item\n", .{i});
        try w.writeAll("  parent menu.file.open_recent\n  label ");
        try rec.quote(w, if (base.len == 0) p else base);
        try w.print("\n  command file.open_recent.{d}\n  tooltip ", .{i});
        try rec.quote(w, p);
        try w.writeByte('\n');
    }
    assert(w.end > start); // a row or `(none)`
}

/// View, Layouts: the named layouts, and under Delete those the editor saved. No menu without any.
fn layoutMenu(w: *Writer, e: *const Editor) Writer.Error!void {
    const cfg = e.cfg orelse return w.writeAll("remove menu.view.layouts\n");
    if (cfg.table.layouts.items.len == 0) return w.writeAll("remove menu.view.layouts\n");
    for (cfg.table.layouts.items) |l| {
        try w.print("node view.layout.{s} item\n  parent menu.view.layouts\n", .{l.name});
        try w.print("  label \"{s}\"\n  command view.layout.{s}\n", .{ l.name, l.name });
    }
    if (cfg.saved_layouts.items.len == 0) return;
    try w.writeAll("node menu.view.layouts.sep separator\n  parent menu.view.layouts\n" ++
        "node menu.view.layouts.delete menu\n  parent menu.view.layouts\n  label \"Delete\"\n");
    for (cfg.saved_layouts.items) |l| {
        try w.print("node view.layout_delete.{s} item\n", .{l.name});
        try w.print("  parent menu.view.layouts.delete\n  label \"{s}\"\n", .{l.name});
        try w.print("  command view.layout_delete.{s}\n", .{l.name});
    }
}

/// Canvas-only view removes the chrome; a hidden toolbar removes the toolbar.
fn chromeRemovals(w: *Writer, e: *const Editor) Writer.Error!void {
    const o = e.opts;
    const start = w.end;
    if (o.fullscreen) {
        for ([_][]const u8{ "menubar", "toolbar", "tabs", "status", "activity" }) |id| {
            try w.print("remove {s}\n", .{id});
        }
    } else if (!o.toolbar) try w.writeAll("remove toolbar\n");
    assert(o.fullscreen or !o.toolbar or w.end == start); // nothing is removed
}

/// The open dialog's rows.
fn dialogRows(w: *Writer, e: *const Editor) Writer.Error!void {
    assert(e.dialogs.open == .none or e.dialogs.shown != null);
    assert(w.end == 0 or w.buffer[w.end - 1] == '\n');
    switch (e.dialogs.open) {
        .ctx => |c| {
            const rows: []const [2][]const u8 = if (c.selected) &CTX_SELECTED else &CTX_EMPTY;
            for (rows, 0..) |r, i| try menuRow(w, i, r[0], r[1], "");
            // The design flow's harness runs: the cell on the canvas can become a block.
            if (!c.selected and e.chat.flow) {
                const gate = commands.Cmd.gate_add_block.name();
                try menuRow(w, rows.len, "Add as a design-flow block", gate, "");
            }
        },
        .pane_menu => |pane| for (PANE_MENU, 0..) |r, i| try menuRow(w, i, r[0], r[1], pane),
        .view_menu => |n| try work.menu(w, e, @fromBackingInt(n)),
        .layers => try layerRows(w, e),
        .file => |text| {
            try w.writeAll("set dialog.edit_file.text value ");
            try rec.quoteMultiline(w, text);
            try w.writeAll("\nset dialog.edit_file.text input field.typed\n");
        },
        .ask => |q| {
            for ([_][2][]const u8{
                .{ "title", q.title }, .{ "why", q.why }, .{ "yes", q.yes }, .{ "no", q.no },
            }) |x| {
                if (x[1].len == 0) {
                    try w.print("remove dialog.ask.{s}\n", .{x[0]});
                    continue;
                }
                try w.print("set dialog.ask.{s} label \"", .{x[0]});
                try rec.escape(w, x[1]);
                try w.writeAll("\"\n");
            }
        },
        .recover => |r| {
            const theirs = e.project.conflicts(r.doc) != null; // it changed on disk
            const one = r.records == 1;
            try w.writeAll("set dialog.recover.title label \"");
            try rec.escape(w, e.session.docs.name(r.doc));
            try w.writeAll(if (theirs) " changed on disk" else " was not saved");
            try w.print("\"\nset dialog.recover.why label \"{d} ", .{r.records});
            try w.writeAll(if (theirs)
                if (one) "change meets yours. Whose stands?" else "changes meet yours. Whose stand?"
            else if (one)
                "edit of the last session can be recovered."
            else
                "edits of the last session can be recovered.");
            try w.writeAll("\"\n");
            if (!theirs) return;
            try w.writeAll("set dialog.recover.ok label \"Keep mine\"\n" ++
                "set dialog.recover.discard label \"Take the file's\"\n");
        },
        .none, .choose, .props, .text, .plugins, .settings, .store, .palette => {},
        .chats, .chat_activity, .grants => {},
        .updates => {}, // `updates.contribute`
    }
}

/// Row `i` of the context menu (`dialog.ctx`): `label` running `cmd` (`.<suffix>` added).
fn menuRow(
    w: *Writer,
    i: usize,
    label: []const u8,
    cmd: []const u8,
    suffix: []const u8,
) Writer.Error!void {
    assert(cmd.len > 0);
    try w.print("node dialog.ctx.row.{d} item\n  parent dialog.ctx\n  label ", .{i});
    try rec.quote(w, label);
    try w.print("\n  command {s}{s}{s}\n  style list-row\n", .{
        cmd,
        if (suffix.len > 0) "." else "",
        suffix,
    });
}

/// The layers dialog: layers 1..21 as the Layers menu writes them, checked while shown.
fn layerRows(w: *Writer, e: *const Editor) Writer.Error!void {
    const hidden = e.opts.hidden;
    const start = w.end;
    comptime assert(editor.USER_LAYERS <= 22);
    for (1..editor.USER_LAYERS) |l| {
        const name = if (l < LAYER_NAMES.len) LAYER_NAMES[l] else "";
        try w.print("node dialog.layers.row.{d} item\n  parent dialog.layers.list\n  label ", .{l});
        // Plain ASCII: the label needs no escape.
        try w.print("\"{d}{s}{s}\"", .{ l, if (name.len > 0) "  " else "", name });
        try w.print("\n  value {x:0>6}", .{layerColor(e, l)});
        const shown = hidden & (@as(u22, 1) << @intCast(l)) == 0;
        try w.print("\n  command layers.toggle.{d}\n  checked {d}\n  style list-row\n", .{
            l,
            @intFromBool(shown),
        });
    }
    assert(w.end > start);
}
