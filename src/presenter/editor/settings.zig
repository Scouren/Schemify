//! The Settings overlay as ui records: under the default UI's `dialog.settings` frame, the scope
//! tabs, the search text and the footer path, the section list on the left, and in the list one
//! head, doc line and control per option row (a check box, a number or text field, the words as
//! buttons, or a field per layer colour). Only ordinary ids and `settings-*` styles, so a theme
//! restyles all of it. The rows are `interactor/commands/settings_rows.zig`'s over the editor's
//! loaded config.
//!
//! Written only while `Editor.dialogs.open` is `.settings`, so a closed overlay adds nothing. The
//! theme picker is the: a button per theme, a click previews it. Pure: tables in, records out.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const text = @import("../../entity/text/text.zig");
const editor = @import("../../interactor/commands/editor.zig");
const icon = @import("../ui/icon.zig");
const rec = @import("records.zig");
const parity = @import("parity.zig");
const tools_page = @import("tools_page.zig");
const settings_tools = @import("settings_tools.zig");
const words = @import("settings_words.zig");
const Editor = editor.Editor;
const rows = editor.settings_rows;
const q = rec.quote;

/// The width a row's doc text wraps at, logical px (the dialog is 920 wide at least).
const DOC_WIDTH = "700";

/// A presenter's error: the writer's or the scratch arena's.
pub const Error = Writer.Error || Allocator.Error;

// tidy: allow-fn(allocation-in-loop) a row and its texts per option, in the frame arena
/// Appends the overlay's records to `w` when it is open.
pub fn contribute(w: *Writer, a: Allocator, e: *const Editor) Error!void {
    if (e.dialogs.open != .settings) return;
    const start = w.end;
    const s = &e.settings;
    try frame(w, a, e);
    const all = s.group == null;
    try nav(w, "all", "All", all);
    for (rows.GROUPS, 0..) |g, i| {
        try nav(w, try std.fmt.allocPrint(a, "{d}", .{i}), g, isGroup(s.group, g));
    }
    try nav(w, "Tools", "Agent's tools", isGroup(s.group, "Tools"));
    try nav(w, "Layout", "Layout", isGroup(s.group, "Layout"));
    if (isGroup(s.group, "Tools")) return tools_page.contribute(w, a, e);
    const cfg = e.cfg orelse return empty(w);
    if (isGroup(s.group, "Layout")) return settings_tools.layout(w, a, e, cfg);
    const lower = try std.ascii.allocLowerString(a, s.query);
    var last: ?usize = null;
    var count: usize = 0;
    const sim_row = editor.settings_tools.simulatorRow();
    const sims = try settings_tools.matches(a, lower, &settings_tools.SIM_WORDS);
    const now = editor.settings_cmd.live(e);
    for (0..rows.ORDER.len) |r| {
        const row = try rows.row(a, cfg, now, s.scope, r);
        const g = groupIndex(row.spec.group);
        const in_group = s.group == null or isGroup(s.group, row.spec.group);
        const picker = r == sim_row and sims and in_group;
        if (!picker and (r == sim_row or !try shown(a, s.group, lower, row))) continue;
        if (last != g) {
            try w.print("node dialog.settings.section.{d} label\n", .{g});
            try rec.attr(w, "parent", "dialog.settings.list");
            try rec.attr(w, "label", row.spec.group);
            try rec.attr(w, "style", "settings-section");
            last = g;
        }
        count += 1;
        // The simulator is picked from the installed ones, not typed.
        if (picker) {
            try settings_tools.simulator(w, a, e, cfg);
        } else try writeRow(w, a, e, r, row);
    }
    const layout = s.group == null and
        try settings_tools.matches(a, lower, &settings_tools.LAYOUT_WORDS);
    if (layout) {
        try settings_tools.layout(w, a, e, cfg);
        count += settings_tools.CHECKS;
    }
    if (lower.len > 0) {
        const found = try std.fmt.allocPrint(a, "{d} setting{s} found", .{
            count, if (count == 1) "" else "s",
        });
        try w.writeAll("set dialog.settings.count label ");
        try q(w, found);
        try w.writeByte('\n');
    }
    if (last == null and !layout) try empty(w);
    assert(w.end > start); // the frame writes its tabs, search and footer
}

/// Most themes the dropdown lists: of more it has the app's own and the one in use, and the rest
/// are in the list that is typed in (`view.theme`).
const LISTED = 20;

/// The theme dropdown of the `theme` row, and the way to the ones the marketplace has: picking one
/// previews it (`settings.theme.<n>`); the footer then keeps it or goes back (`pending`).
fn themePicker(
    w: *Writer,
    a: Allocator,
    e: *const Editor,
    parent: []const u8,
    locked: bool,
) Error!void {
    assert(e.dialogs.open == .settings);
    const id = "dialog.settings.themes";
    const now = e.theme.id();
    const line = "dialog.settings.themeline";
    try rec.node(w, line, "panel", parent);
    try rec.attr(w, "style", "settings-checkline");
    try dropdown(w, id, line, editor.theme_cmd.title(now), locked);
    const many = e.theme.count() > LISTED;
    for (0..e.theme.count()) |j| {
        const name = e.theme.nth(j).?;
        const on = std.mem.eql(u8, name, now);
        if (many and !on and j >= editor.theme_cmd.BUNDLED.len) continue;
        try w.print("node dialog.settings.theme.{d} item\n", .{j});
        try rec.attr(w, "parent", id);
        try rec.attr(w, "label", try a.dupe(u8, editor.theme_cmd.title(name)));
        try w.print("  command settings.theme.{d}\n  checked {d}\n", .{ j, @intFromBool(on) });
        try rec.attr(w, "style", if (on) "settings-theme-on" else "settings-theme");
    }
    if (locked) return;
    if (many) {
        try rec.node(w, "dialog.settings.all_themes", "button", line);
        try w.print("  label \"All {d} themes…\"\n", .{e.theme.count()});
        try w.writeAll("  command view.theme\n  style settings-choice\n");
    }
    try rec.node(w, "dialog.settings.more_themes", "button", line);
    try w.writeAll("  label \"Get more themes\"\n  command view.store.theme\n" ++
        "  style settings-choice\n");
}

/// A dropdown (VS Code's select) `id` under `parent` showing `value`; its items follow.
pub fn dropdown(
    w: *Writer,
    id: []const u8,
    parent: []const u8,
    value: []const u8,
    locked: bool,
) Error!void {
    assert(std.mem.startsWith(u8, id, "dialog.settings."));
    try rec.node(w, id, "dropdown", parent);
    try rec.attr(w, "label", value);
    try rec.attr(w, "style", "settings-select");
    if (locked) try w.writeAll("  disabled 1\n");
}

/// The footer's two buttons while a previewed theme is not kept yet.
fn pending(w: *Writer, e: *const Editor) Error!void {
    if (std.mem.eql(u8, e.theme.id(), e.settings.before)) return;
    inline for (.{
        .{ "cancel", "Revert theme", "settings-foot-ghost" },
        .{ "done", "Keep theme", "settings-foot-button" },
    }) |b| {
        try rec.node(w, "dialog.settings." ++ b[0], "button", "dialog.settings.foot");
        try rec.attr(w, "label", b[1]);
        try rec.attr(w, "command", "settings." ++ b[0]);
        try rec.attr(w, "style", b[2]);
    }
}

fn isGroup(group: ?[]const u8, name: []const u8) bool {
    return if (group) |g| std.mem.eql(u8, g, name) else false;
}

fn groupIndex(name: []const u8) usize {
    for (rows.GROUPS, 0..) |g, i| if (std.mem.eql(u8, g, name)) return i;
    unreachable;
}

fn empty(w: *Writer) Writer.Error!void {
    try rec.node(w, "dialog.settings.empty", "label", "dialog.settings.list");
    try rec.attr(w, "label", "No setting matches");
    try rec.attr(w, "style", "settings-note");
}

/// Whether `row` shows under section `group` and the lowercased search `query`: any text of it.
fn shown(a: Allocator, group: ?[]const u8, query: []const u8, row: rows.Row) !bool {
    const spec = row.spec;
    if (group) |name| if (!std.mem.eql(u8, name, spec.group)) return false;
    const x = words.of(spec.key);
    return try settings_tools.matches(a, query, &.{ spec.key, x.title, x.text, spec.group }) or
        try settings_tools.matches(a, query, x.choices);
}

/// The scope tabs, the search text and the footer.
fn frame(w: *Writer, a: Allocator, e: *const Editor) Error!void {
    assert(e.dialogs.open == .settings);
    const s = &e.settings;
    const user = s.scope == .user;
    // A doc line is one long run of text: without a width the dialog grows to the longest.
    try w.writeAll("style settings-doc\n  width " ++ DOC_WIDTH ++ "\n");
    try w.print("set dialog.settings.scope.user checked {d}\n", .{@intFromBool(user)});
    try w.print("set dialog.settings.scope.project checked {d}\n", .{@intFromBool(!user)});
    if (!editor.settings_cmd.projectOpen(e)) {
        try w.writeAll("set dialog.settings.scope.project label \"Project: not trusted\"\n" ++
            "set dialog.settings.scope.project tooltip " ++
            "\"This project's settings are not read. Click to trust it\"\n");
    }
    try w.writeAll("set dialog.settings.search value ");
    try q(w, s.query);
    const dir: ?[]const u8 = if (e.cfg) |c| (if (user) c.root else e.session.root) else null;
    const steps = isGroup(s.group, "Layout");
    const file = if (steps) "lua/tools.lua" else "lua/settings.lua";
    const path = if (dir) |d| try std.fs.path.join(a, &.{ d, file }) else "";
    const label = if (dir == null)
        "No config directory: changes last for this session"
    else if (user)
        try std.fmt.allocPrint(a, "Saved to {s} in your config directory", .{file})
    else
        try std.fmt.allocPrint(a, "Saved to {s} in this project", .{file});
    try w.writeAll("\nset dialog.settings.path label ");
    try q(w, label);
    try w.writeAll("\nset dialog.settings.path tooltip ");
    try q(w, path);
    try w.writeByte('\n');
    try pending(w, e);
}

/// One section entry of the left list.
fn nav(w: *Writer, arg: []const u8, label: []const u8, on: bool) Writer.Error!void {
    assert(arg.len > 0);
    assert(std.mem.indexOfAny(u8, arg, " \t") == null);
    try w.print("node dialog.settings.nav.{s} button\n", .{arg});
    try rec.attr(w, "parent", "dialog.settings.nav");
    try rec.attr(w, "label", label);
    try w.print("  command settings.group.{s}\n  checked {d}\n", .{ arg, @intFromBool(on) });
    try rec.attr(w, "style", if (on) "settings-nav-on" else "settings-nav-item");
}

/// Opens row `id` of the list: its modified bar and its column, whose id comes back (the
/// head, text and control go under it).
pub fn rowOpen(w: *Writer, a: Allocator, id: []const u8, modified: bool) Error![]const u8 {
    assert(std.mem.startsWith(u8, id, "dialog.settings."));
    const style = if (modified) "settings-row-modified" else "settings-row";
    try rec.panel(w, id, "dialog.settings.list", style);
    const bar = try std.fmt.allocPrint(a, "{s}.mod", .{id});
    try rec.panel(w, bar, id, if (modified) "settings-mod-on" else "settings-mod");
    const col = try std.fmt.allocPrint(a, "{s}.col", .{id});
    try rec.panel(w, col, id, "settings-col");
    return col;
}

/// Row `r`: its head (`Section: Title`, marks, reset), doc line and control.
fn writeRow(w: *Writer, a: Allocator, e: *const Editor, r: usize, row: rows.Row) Error!void {
    assert(r < rows.ORDER.len);
    const spec = row.spec;
    const x = words.of(spec.key);
    const id = try std.fmt.allocPrint(a, "dialog.settings.row.{d}", .{r});
    const col = try rowOpen(w, a, id, row.modified);
    const head = try std.fmt.allocPrint(a, "dialog.settings.head.{d}", .{r});
    try rec.panel(w, head, col, "settings-row-head");
    try w.print("node dialog.settings.cat.{d} label\n", .{r});
    try rec.attr(w, "parent", head);
    try rec.attr(w, "label", try std.fmt.allocPrint(a, "{s}:", .{spec.group}));
    try rec.attr(w, "style", "settings-cat");
    try w.print("node dialog.settings.key.{d} label\n", .{r});
    try rec.attr(w, "parent", head);
    try rec.attr(w, "label", x.title);
    try rec.attr(w, "tooltip", try std.fmt.allocPrint(a, "schemify.opt.{s}", .{spec.key}));
    try rec.attr(w, "style", "settings-key");
    if (row.modified) try mark(w, "mark", r, head, "Modified", "settings-mark");
    if (row.lock orelse row.note) |why| try mark(w, "lock", r, head, why, "settings-lock");
    if (row.modified and row.lock == null) {
        try w.print("node dialog.settings.reset.{d} button\n", .{r});
        try rec.attr(w, "parent", head);
        try rec.attr(w, "label", "Reset");
        try w.print("  command settings.reset.{d}\n", .{r});
        try rec.attr(w, "tooltip", "Remove it from this scope's settings file");
        try rec.attr(w, "style", "settings-reset");
    }
    // A check box sits before its text, as VS Code writes a boolean setting.
    var up: []const u8 = col;
    if (row.control == .check) {
        up = try std.fmt.allocPrint(a, "dialog.settings.line.{d}", .{r});
        try rec.panel(w, up, col, "settings-checkline");
        try writeControl(w, a, e, r, up, row);
    }
    try w.print("node dialog.settings.doc.{d} prose\n", .{r});
    try rec.attr(w, "parent", up);
    try rec.attr(w, "value", x.text);
    try rec.attr(w, "style", "settings-doc");
    if (std.mem.eql(u8, spec.key, "theme")) {
        try themePicker(w, a, e, col, row.lock != null);
    } else if (row.control != .check) try writeControl(w, a, e, r, col, row);
}

fn mark(
    w: *Writer,
    kind: []const u8,
    r: usize,
    parent: []const u8,
    label: []const u8,
    style: []const u8,
) Writer.Error!void {
    try w.print("node dialog.settings.{s}.{d} label\n", .{ kind, r });
    try rec.attr(w, "parent", parent);
    try rec.attr(w, "label", label);
    try rec.attr(w, "style", style);
}

/// A text field `dialog.settings.<id>` under `parent` running `command`.
const Field = struct {
    id: []const u8,
    parent: []const u8,
    value: []const u8,
    command: []const u8,
    style: []const u8,
    locked: bool,
};

fn field(w: *Writer, f: Field) Writer.Error!void {
    assert(f.id.len > 0);
    try w.print("node dialog.settings.{s} text_input\n", .{f.id});
    try rec.attr(w, "parent", f.parent);
    try rec.attr(w, "value", f.value);
    try rec.attr(w, "command", f.command);
    try rec.attr(w, "style", f.style);
    if (f.locked) try w.writeAll("  disabled 1\n");
}

/// Row `r`'s control, disabled while locked.
// tidy: allow(too-many-parameters) a control's place in the page and what it shows
fn writeControl(
    w: *Writer,
    a: Allocator,
    e: *const Editor,
    r: usize,
    parent: []const u8,
    row: rows.Row,
) Error!void {
    assert(r < rows.ORDER.len);
    const locked = row.lock != null;
    const line = try std.fmt.allocPrint(a, "dialog.settings.line.{d}", .{r});
    const val = try std.fmt.allocPrint(a, "val.{d}", .{r});
    switch (row.control) {
        .check => |b| {
            try w.print("node dialog.settings.val.{d} checkbox\n", .{r});
            try rec.attr(w, "parent", parent);
            // The label is the box's accessible name: the icon stands for it.
            try rec.attr(w, "label", words.of(row.spec.key).title);
            try rec.attr(w, "icon", icon.TICK);
            try w.print("  command settings.toggle.{d}\n  checked {d}\n", .{ r, @intFromBool(b) });
            try rec.attr(w, "style", "settings-check");
            if (locked) try w.writeAll("  disabled 1\n");
        },
        .number => |n| {
            try rec.panel(w, line, parent, "settings-line");
            try field(w, .{
                .id = val,
                .parent = line,
                .value = n.text,
                .command = "settings.set",
                .style = "settings-input",
                .locked = locked,
            });
            var lo: [text.float.display_max]u8 = undefined;
            var hi: [text.float.display_max]u8 = undefined;
            try w.print("node dialog.settings.range.{d} label\n", .{r});
            try rec.attr(w, "parent", line);
            try rec.attr(w, "label", try std.fmt.allocPrint(a, "{s} to {s}", .{
                short(&lo, n.lo), short(&hi, n.hi),
            }));
            try rec.attr(w, "style", "settings-hint");
        },
        .choice => try choice(w, a, r, parent, row),
        .text => |t| try field(w, .{
            .id = val,
            .parent = parent,
            .value = t,
            .command = "settings.set",
            .style = "settings-text",
            .locked = locked,
        }),
        .hidden => |bits| try layerBoxes(w, a, e, r, parent, bits, locked),
        .layers => |cs| try layerFields(w, a, e, r, parent, cs, locked),
    }
}

// tidy: allow-fn(allocation-in-loop) a layer's id and label texts, in the frame arena
/// A check box for each canvas layer: on while the canvas draws it.
// tidy: allow(too-many-parameters) a control's place in the page and what it shows
fn layerBoxes(
    w: *Writer,
    a: Allocator,
    e: *const Editor,
    r: usize,
    parent: []const u8,
    bits: u22,
    locked: bool,
) Error!void {
    for (1..editor.USER_LAYERS) |l| {
        const lid = try layerLine(w, a, e, r, parent, l);
        const on = bits & (@as(u22, 1) << @intCast(l)) == 0;
        try w.print("node dialog.settings.val.{d}-{d} checkbox\n", .{ r, l });
        try rec.attr(w, "parent", lid);
        try rec.attr(w, "label", try std.fmt.allocPrint(a, "Show layer {d}", .{l}));
        try rec.attr(w, "icon", icon.TICK);
        try w.print("  command settings.toggle.{d}-{d}\n", .{ r, l });
        try w.print("  checked {d}\n  order -1\n", .{@intFromBool(on)});
        try rec.attr(w, "style", "settings-check");
        if (locked) try w.writeAll("  disabled 1\n");
    }
}

// tidy: allow-fn(allocation-in-loop) a layer's id and label texts, in the frame arena
/// A field for each canvas layer's colour; an empty one shows the theme's.
// tidy: allow(too-many-parameters) a control's place in the page and what it shows
fn layerFields(
    w: *Writer,
    a: Allocator,
    e: *const Editor,
    r: usize,
    parent: []const u8,
    cs: anytype,
    locked: bool,
) Error!void {
    for (cs, 0..) |c, l| {
        const lid = try layerLine(w, a, e, r, parent, l);
        try field(w, .{
            .id = try std.fmt.allocPrint(a, "layer.{d}-{d}", .{ r, l }),
            .parent = lid,
            .value = if (c) |rgb| try std.fmt.allocPrint(a, "{x:0>6}", .{rgb}) else "",
            .command = "settings.color",
            .style = "settings-input",
            .locked = locked,
        });
        const now = try std.fmt.allocPrint(a, "{x:0>6}", .{parity.layerColor(e, l)});
        try rec.attr(w, "label", now);
    }
}

/// The line of canvas layer `l` in row `r`, its colour and its name at the left; its id.
// tidy: allow(too-many-parameters) a line's place in the page and what it shows
fn layerLine(
    w: *Writer,
    a: Allocator,
    e: *const Editor,
    r: usize,
    parent: []const u8,
    l: usize,
) Error![]const u8 {
    const lid = try std.fmt.allocPrint(a, "dialog.settings.layer.{d}-{d}.line", .{ r, l });
    try rec.panel(w, lid, parent, "settings-line");
    try w.print("node dialog.settings.layer.{d}-{d}.key label\n", .{ r, l });
    try rec.attr(w, "parent", lid);
    const name = if (l < parity.LAYER_NAMES.len) parity.LAYER_NAMES[l] else "";
    const gap = if (name.len > 0) "  " else "";
    try rec.attr(w, "label", try std.fmt.allocPrint(a, "{d}{s}{s}", .{ l, gap, name }));
    try rec.attr(w, "value", try std.fmt.allocPrint(a, "{x:0>6}", .{parity.layerColor(e, l)}));
    try rec.attr(w, "style", "settings-layer");
    return lid;
}

/// A choice row's select: the chosen word, its words as the dropdown's items, each as the page
/// calls it (`settings_words`).
fn choice(
    w: *Writer,
    a: Allocator,
    r: usize,
    parent: []const u8,
    row: rows.Row,
) Error!void {
    assert(r < rows.ORDER.len);
    const c = row.control.choice;
    const say = words.of(row.spec.key).choices;
    assert(say.len == c.words.len);
    const n = c.words.len + @intFromBool(c.unset);
    const none = "(none)";
    const id = try std.fmt.allocPrint(a, "dialog.settings.val.{d}", .{r});
    try dropdown(w, id, parent, if (c.at) |i| say[i] else none, row.lock != null);
    for (0..n) |i| {
        const on = c.at == i or (c.at == null and i == c.words.len);
        try w.print("node dialog.settings.pick.{d}-{d} item\n", .{ r, i });
        try rec.attr(w, "parent", id);
        try rec.attr(w, "label", if (i < c.words.len) say[i] else none);
        try w.print("  command settings.pick.{d}-{d}\n", .{ r, i });
        try w.print("  checked {d}\n", .{@intFromBool(on)});
    }
}

/// A range end as short text: `inf` for the far ends, else the number.
fn short(buf: *[text.float.display_max]u8, v: f64) []const u8 {
    assert(!std.math.isNan(v));
    if (@abs(v) >= 1e12) return if (v < 0) "-inf" else "inf";
    return text.float.formatDisplay(buf, v);
}
