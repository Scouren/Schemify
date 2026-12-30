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
const commands = @import("../../entity/commands/cmd.zig");
const panes = @import("../../entity/panes/panes.zig");
const editor = @import("../../interactor/commands/editor.zig");
const rec = @import("records.zig");
const work = @import("work.zig");
const Cmd = commands.Cmd;
const explorer = @import("explorer.zig");
const router = @import("../../router/dialog.zig");
const Editor = editor.Editor;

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

/// The menu of a cell's row: (label, word of `explorer.menu`, the cells that have it, whether a
/// line is above it).
const CELL_MENU = [7]struct { []const u8, []const u8, enum { any, part, own, file }, bool }{
    .{ "Open", "open", .any, false },
    .{ "Insert into this schematic", "insert", .part, false },
    .{ "Rename or move…", "rename", .own, true },
    .{ "Duplicate…", "copy", .own, false },
    .{ "Delete…", "delete", .own, false },
    .{ "Copy its path", "path", .file, true },
    .{ "Show in the file manager", "folder", .file, false },
};
/// The menus of a new cell, of a part and of a net: (label, command).
const NEW_MENU = [2][2][]const u8{
    .{ "New schematic", "file.clear_schematic" },
    .{ "New symbol", "file.clear_symbol" },
};
const PART_MENU = [4][2][]const u8{
    .{ "Properties", "properties.edit" },
    .{ "Go into its schematic", "edit.push_schematic" },
    .{ "Its schematic in a new tab", "edit.open_sub_schematic_tab" },
    .{ "Delete", "edit.delete" },
};
const NET_MENU = [3][2][]const u8{
    .{ "Highlight", "highlight.highlight_selected_net_pins" },
    .{ "Take the highlight off", "highlight.un_highlight_selected_net_pins" },
    .{ "Rename its labels…", "properties.edit" },
};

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
    try toolRow(w, e);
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
    // A simulator that is no netlist format of ours (VACASK, a wrapper) writes its own.
    const runs = e.store.chosen.runs;
    const own = runs.len > 0 and editor.dialectIndex(runs) == null;
    try w.writeAll("set status.mode label ");
    try rec.quote(w, if (own) runs else editor.DIALECTS[e.dialect]);
    try w.writeByte('\n');
    try w.print("set status.stretch label {d}\n", .{@intFromBool(o.stretch)});
}

/// Open Recent: one row per remembered file, with the folder it is in when that is not this
/// project's, else a disabled `(none)`.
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
        const folder = recentFolder(e.session.root, p);
        if (folder.len > 0) {
            try w.writeAll("\n  accel ");
            try rec.quote(w, folder);
        }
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

/// Where the recent file `path` is, for one name in two folders: from the project at `root` for one
/// of its files ("": in the folder itself), else the last two folders.
fn recentFolder(root: []const u8, path: []const u8) []const u8 {
    const dir = std.fs.path.dirname(path) orelse return "";
    if (std.mem.cutPrefix(u8, dir, root)) |rest| {
        if (rest.len == 0 or rest[0] == '/') return std.mem.trimStart(u8, rest, "/");
    }
    const up = std.mem.lastIndexOfScalar(u8, dir, '/') orelse return dir;
    const from = std.mem.lastIndexOfScalar(u8, dir[0..up], '/') orelse return dir;
    return dir[from + 1 ..];
}

test "a recent file's folder tells it from its namesakes" {
    const t = std.testing;
    try t.expectEqualStrings("", recentFolder("/w/amp", "/w/amp/a.shcomp"));
    try t.expectEqualStrings("sub", recentFolder("/w/amp", "/w/amp/sub/a.shcomp"));
    try t.expectEqualStrings("w/amp2", recentFolder("/w/amp", "/w/amp2/a.shcomp"));
    try t.expectEqualStrings("/w", recentFolder("/w/amp", "/w/a.shcomp"));
}

/// The button of the tool that draws now is lit.
fn toolRow(w: *Writer, e: *const Editor) Writer.Error!void {
    const now, _ = e.g.tool.stateName();
    const buttons = [_][2][]const u8{
        .{ "place", "symbol" }, .{ "wire", "wire" }, .{ "line", "line" },     .{ "rect", "rect" },
        .{ "poly", "poly" },    .{ "arc", "arc" },   .{ "circle", "circle" },
    };
    for (buttons) |b| if (std.mem.eql(u8, b[0], now)) {
        try w.print("set tb.{s} checked 1\n", .{b[1]});
    };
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
        .ctx => |c| try canvasMenu(w, e, c.selected),
        .pane_menu => |pane| try paneMenu(w, e, pane),
        .tab_menu => |i| try tabMenu(w, e, i),
        .view_menu => |n| try work.menu(w, e, @fromBackingInt(n)),
        .row_menu => |m| try rowMenu(w, e, m),
        .layers => try layerRows(w, e),
        .file => |text| {
            try w.writeAll("set dialog.edit_file.text value ");
            try rec.quoteMultiline(w, text);
            try w.writeAll("\nset dialog.edit_file.text input field.typed\n");
            const own = e.sim.door.editing; // a file that is no cell
            if (own.len > 0) {
                try w.writeAll("set dialog.edit_file.title label \"");
                try rec.escape(w, std.fs.path.basename(own));
                try w.writeAll(" (Ctrl+Enter or OK saves it)\"\n");
            }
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

/// The canvas's menu over a selection, and over the empty sheet; null: a line between groups.
const SELECTED = [_]?Cmd{
    .props,  .descend,       .descend_symbol, null,             .cut,
    .copy,   .duplicate,     .delete,         null,             .move,
    .rotate, .flip,          .v_flip,         .rotate_in_place, .flip_in_place,
    null,    .toggle_ignore,
};
const EMPTY = [_]?Cmd{
    .paste,          .select_all,  null,           .insert_symbol, .insert_wire,
    .place_label,    .insert_text, null,           .insert_line,   .insert_rect,
    .insert_polygon, .insert_arc,  .insert_circle, null,           .ascend,
    .zoom_full,
};

/// The canvas's menu: each row a command in the words the menu bar has for it, grey with the reason
/// while it can do nothing.
fn canvasMenu(w: *Writer, e: *const Editor, selected: bool) Writer.Error!void {
    const s: editor.able.State = .of(e);
    try menuTitle(w, if (selected) partName(e) else "");
    var n: usize = 0;
    for (if (selected) @as([]const ?Cmd, &SELECTED) else &EMPTY, 0..) |c, i| {
        const cmd = c orelse {
            try w.print("node dialog.ctx.rule.{d} separator\n  parent dialog.ctx\n", .{i});
            continue;
        };
        try menuRow(w, n, wordsOf(e, cmd), cmd.name(), s.why(cmd));
        n += 1;
    }
    // The design flow's harness runs: the cell on the canvas can become a block.
    if (!selected and e.chat.flow) {
        try menuRow(w, n, "Add as a design-flow block", Cmd.gate_add_block.name(), null);
    }
}

/// The menu of pane `id` (the dock header's `···`): the two docks it is not in, and Close.
fn paneMenu(w: *Writer, e: *const Editor, id: []const u8) Writer.Error!void {
    for (e.panes) |p| if (std.mem.eql(u8, p.id, id)) try menuTitle(w, p.title);
    const at = e.docks.dockOf(e.panes, id);
    const moves = [_]struct { panes.docks.Dock, []const u8, []const u8 }{
        .{ .left, "Move to the left", "view.pane_left" },
        .{ .right, "Move to the right", "view.pane_right" },
        .{ .bottom, "Move to the bottom", "view.pane_bottom" },
    };
    var n: usize = 0;
    for (moves) |m| {
        if (at == m[0]) continue;
        try menuRowOn(w, n, m[1], m[2], .{ .pane = id });
        n += 1;
    }
    try menuRowOn(w, n, "Close", "view.pane", .{ .pane = id });
}

/// The menu of tab `i`.
fn tabMenu(w: *Writer, e: *const Editor, i: usize) Writer.Error!void {
    try menuTitle(w, "");
    const one = e.session.tabs.tabs.items.len < 2;
    try menuRowOn(w, 0, "Close", "tab.close", .{ .tab = i });
    try menuRowOn(w, 1, "Close the others", "tab.close_others", .{ .tab = i });
    if (one) try w.writeAll("  disabled 1\n");
    try menuRowOn(w, 2, "Copy its path", "tab.copy_path", .{ .tab = i });
}

/// The menu's heading: what it is about; none when that is plain.
fn menuTitle(w: *Writer, text: []const u8) Writer.Error!void {
    if (text.len == 0) return w.writeAll("remove dialog.ctx.title\n");
    try w.writeAll("set dialog.ctx.title label ");
    try rec.quote(w, text);
    try w.writeByte('\n');
}

/// The name of the one part selected, else nothing.
fn partName(e: *const Editor) []const u8 {
    const keys = e.selected();
    if (keys.len != 1 or keys[0].table() != .instances) return "";
    const h, _ = e.active() orelse return "";
    const d = e.project.doc(h) orelse return "";
    const loc = d.findId(@fromBackingInt(keys[0].key())) orelse return "";
    assert(loc.table == .instances);
    return d.strings.get(d.instances.items(.name)[loc.row]);
}

/// The words the menu bar has for `cmd`; its name where no menu lists it.
fn wordsOf(e: *const Editor, cmd: Cmd) []const u8 {
    const t = e.ui_tables orelse return cmd.name();
    const s = e.ui_strings.?;
    const name = s.find(cmd.name()) orelse return cmd.name();
    const n = &t.nodes;
    for (n.items(.kind), n.items(.command), n.items(.id), n.items(.label)) |kind, c, id, label| {
        if (kind != .item or c != name) continue;
        if (!std.mem.startsWith(u8, s.get(id), "dialog.")) return s.get(label);
    }
    return cmd.name();
}

/// The menu of a row of the Explorer or Search, titled by it: of a cell (its rows run
/// `explorer.menu.<word>_<row>`), of a part or a net of the open one, which is selected, and of the
/// headings, where a new cell goes.
fn rowMenu(w: *Writer, e: *const Editor, m: router.RowMenu) Writer.Error!void {
    const p = &e.project;
    var i: usize = 0;
    try w.writeAll("set dialog.ctx.title label ");
    try rec.quote(w, switch (m) {
        .cell => |r| p.strings.get(p.cells.rows.items(.stem)[r]),
        .new => "New",
        .part, .net => |name| name,
    });
    try w.writeByte('\n');
    const rows: []const [2][]const u8 = switch (m) {
        .part => &PART_MENU,
        .net => &NET_MENU,
        .cell, .new => &NEW_MENU,
    };
    if (m == .cell) {
        const r = m.cell;
        const bench = p.cells.rows.items(.kind)[r] == .shbench;
        const own = editor.rename.own(e, r);
        const on_disk = e.session.libDir(p.cells.rows.items(.lib)[r]) != null;
        for (CELL_MENU) |x| {
            const has = switch (x[2]) {
                .any => true,
                .part => !bench,
                .own => own,
                .file => on_disk,
            };
            if (!has) continue;
            const rule = "node dialog.ctx.rule.{d} separator\n  parent dialog.ctx\n";
            if (x[3]) try w.print(rule, .{i});
            var buf: [48]u8 = undefined;
            const cmd = std.fmt.bufPrint(&buf, "{s}.{s}_{d}", .{ explorer.MENU, x[1], r }) catch
                @panic("a word and a row fit");
            const why = if (x[2] == .part) editor.choose_pick.unplaced(e, r) else null;
            try menuRow(w, i, x[0], cmd, why);
            i += 1;
        }
        try w.writeAll("node dialog.ctx.rule separator\n  parent dialog.ctx\n");
    }
    for (rows) |x| {
        try menuRow(w, i, x[0], x[1], null);
        i += 1;
    }
}

/// Row `i`: `label` running `cmd`, grey with the reason `why` it cannot.
fn menuRow(
    w: *Writer,
    i: usize,
    label: []const u8,
    cmd: []const u8,
    why: ?[]const u8,
) Writer.Error!void {
    try menuHead(w, i, label);
    try w.print("  command {s}\n", .{cmd});
    const text = why orelse return;
    try w.writeAll("  disabled 1\n");
    try rec.attr(w, "tooltip", text);
}

/// Row `i`: `label` running `cmd` on `of`.
fn menuRowOn(
    w: *Writer,
    i: usize,
    label: []const u8,
    cmd: []const u8,
    of: union(enum) { pane: []const u8, tab: usize },
) Writer.Error!void {
    try menuHead(w, i, label);
    switch (of) {
        .pane => |id| try w.print("  command {s}.{s}\n", .{ cmd, id }),
        .tab => |k| try w.print("  command {s}.{d}\n", .{ cmd, k }),
    }
}

fn menuHead(w: *Writer, i: usize, label: []const u8) Writer.Error!void {
    assert(label.len > 0);
    try w.print("node dialog.ctx.row.{d} item\n  parent dialog.ctx\n  label ", .{i});
    try rec.quote(w, label);
    try w.writeByte('\n');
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
