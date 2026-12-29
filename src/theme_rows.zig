//! The themes the editor's picker lists: the bundled ones (`modern`, `xschem`) and one per
//! installed theme package, each with the UI records it composes after the default UI (`xschem`
//! composes none: the default UI is its look). The app reads the installed packages' records files
//! once at start; a package whose file cannot be read, or whose id is taken, is a note and no row.
//! Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const platform = @import("interactor/platform/platform.zig");
const packages = @import("interactor/packages/packages.zig");
const store_ops = @import("interactor/store/store_ops.zig");
const editor = @import("interactor/commands/editor.zig");
const default_ui = @import("default_ui");
const ui = @import("entity/ui/ui.zig");
const canvas = @import("entity/canvas/canvas.zig");
const dock = @import("presenter/waves/waves.zig").dock;

const theme_cmd = editor.theme_cmd;

/// Most themes the picker keeps, bundled and installed.
pub const MAX = 256;

/// A theme: its id, the records it composes, and whether the app ships it or a package does.
pub const Row = struct { id: []const u8, text: []const u8, from: ui.From = .package };

/// The bundled themes' rows.
pub const BUNDLED = [_]Row{
    .{ .id = "modern", .text = default_ui.modern, .from = .app },
    .{ .id = "xschem", .text = "", .from = .app },
};

comptime {
    assert(BUNDLED.len == theme_cmd.BUNDLED.len);
    for (BUNDLED, theme_cmd.BUNDLED) |r, id| assert(std.mem.eql(u8, r.id, id));
}

/// The bundled rows, then the theme packages `specs` install under `paths` (user specs only;
/// the project's wait for its trust). Texts and the list in `a`; one note per package left out.
pub fn load(
    ctx: *const platform.Context,
    a: Allocator,
    specs: []const packages.PackSpec,
    paths: ?packages.Paths,
    notes: *std.ArrayList([]const u8),
) Allocator.Error![]const Row {
    var rows: std.ArrayList(Row) = .empty;
    try rows.appendSlice(a, &BUNDLED);
    const p = paths orelse return rows.items;
    var mine: std.ArrayList(packages.PackSpec) = .empty;
    for (specs) |s| if (!s.project) try mine.append(a, s);
    var found: std.ArrayList(packages.Installed) = .empty;
    try packages.installed(ctx, a, mine.items, &p, &found, notes);
    // A build the store index revoked does not load, a theme's neither.
    if (try platform.env.stateDir(ctx, a)) |state| {
        const gone = try store_ops.revoked(ctx, a, state);
        try notes.appendSlice(a, try store_ops.disableRevoked(ctx, a, &found, gone));
    }
    for (found.items) |i| {
        const id = i.theme orelse continue;
        if (rows.items.len >= MAX or has(rows.items, id)) {
            const f = "theme {s} ({s}): already installed";
            try notes.append(a, try std.fmt.allocPrint(a, f, .{ id, i.name }));
            continue;
        }
        switch (try packages.sheets.read(ctx, a, .ui, i.module.file)) {
            .ok => |text| try rows.append(a, .{ .id = try a.dupe(u8, id), .text = text }),
            .err => |why| {
                try notes.append(a, try std.fmt.allocPrint(a, "theme {s}: {s}", .{ id, why }));
            },
        }
    }
    assert(rows.items.len <= MAX);
    return rows.items;
}

/// Theme `id`; with no records for an unknown id (`xschem` has none either).
pub fn find(rows: []const Row, id: []const u8) Row {
    for (rows) |r| if (std.mem.eql(u8, r.id, id)) return r;
    return .{ .id = id, .text = "" };
}

/// Whether the chat is light under theme text `text` in a `light` or dark window: the last
/// `chat-card` it names for one is, and the default UI's own (it names none) is. The canvas is
/// light or dark on its own.
// ponytail: a plugin that sets `chat-card` is not read; its colour only picks between two sets of
// buttons that each bring their own background.
pub fn lightChat(text: []const u8, light: bool) bool {
    const key = "\ncolor chat-card ";
    const lit = "\ncolor chat-card.light ";
    const own = if (std.mem.lastIndexOf(u8, text, key)) |at| at + key.len else 0;
    const its = if (std.mem.lastIndexOf(u8, text, lit)) |at| at + lit.len else 0;
    const at = if (light) @max(own, its) else own;
    if (at == 0) return true;
    const hex = std.mem.sliceTo(text[at..], '\n');
    const rgba = ui.StyleProp.bg.parseValue(std.mem.trim(u8, hex, " \t\r\"")) orelse return true;
    const sum = ((rgba >> 24) & 0xff) + ((rgba >> 16) & 0xff) + ((rgba >> 8) & 0xff);
    return sum >= 3 * 128;
}

test "the chat is as light as the theme's card, the default UI's is light" {
    const t = std.testing;
    try t.expect(lightChat("", false));
    try t.expect(!lightChat(default_ui.modern, false));
    try t.expect(lightChat(default_ui.modern, true));
    const own = "\ncolor chat-card 111111\ncolor chat-card \"#fafafa\"\n";
    try t.expect(lightChat(own, false));
    try t.expect(lightChat("\ncolor chat-card @x\n", false));
}

/// The canvas palette the composed tables' `canvas.<dark|light>.<layer>`, `.grid`, `.sel`, the
/// roles (`canvas.bg`, `canvas.wire`, ...), the decor and `canvas.diff.*` styles give over
/// xschem's.
pub fn palette(t: *const ui.UiTables, strings: *const ui.Strings, light: bool) canvas.Palette {
    const mode = if (light) "light" else "dark";
    var st: canvas.Styles = .{};
    var buf: [48]u8 = undefined;
    for (&st.layer, 0..) |*c, l| c.* = fg(t, strings, name(&buf, "canvas.{s}.{d}", .{ mode, l }));
    st.grid = fg(t, strings, name(&buf, "canvas.{s}.grid", .{mode}));
    st.sel = fg(t, strings, name(&buf, "canvas.{s}.sel", .{mode}));
    const roles = [_][]const u8{ "bg", "wire", "text", "symbol", "pin" };
    for (&st.role, roles) |*c, w| c.* = role(t, strings, w, light);
    st.role_grid = role(t, strings, "grid", light);
    st.role_select = role(t, strings, "select", light);
    const decor = [_][]const u8{ "hilite", "error", "warning", "info", "annot" };
    for (&st.decor, decor) |*c, w| c.* = fg(t, strings, name(&buf, "canvas.{s}.{s}", .{ mode, w }));
    const diff = [_][]const u8{ "add", "del", "mod" };
    for (&st.diff, diff) |*c, w| c.* = fg(t, strings, name(&buf, "canvas.diff.{s}", .{w}));
    return canvas.Palette.themed(&st).palette;
}

/// What canvas role `word` is on a light or a dark sheet.
fn role(t: *const ui.UiTables, strings: *const ui.Strings, word: []const u8, light: bool) ?u32 {
    var buf: [48]u8 = undefined;
    const own = fg(t, strings, name(&buf, "canvas.{s}", .{word}));
    if (!light) return own;
    return fg(t, strings, name(&buf, "canvas.{s}.light", .{word})) orelse own;
}

/// The waves' colours: styles `waves-plot` (its background, text and frame), `waves-grid`,
/// `waves-cursor` and a trace per lane.
pub fn waves(t: *const ui.UiTables, strings: *const ui.Strings) dock.Look {
    var out: dock.Look = .{};
    if (strings.find("waves-plot")) |sym| {
        const r = t.styles.row(sym);
        if (t.styles.lookup(r, .bg)) |c| out.background = c;
        if (t.styles.lookup(r, .fg)) |c| out.text = c;
        if (t.styles.lookup(r, .@"border-color")) |c| out.frame = c;
    }
    if (fg(t, strings, "waves-grid")) |c| out.grid = c;
    if (fg(t, strings, "waves-cursor")) |c| out.cursor = c;
    for (&out.trace, TRACES) |*c, class| c.* = fg(t, strings, class) orelse c.*;
    return out;
}

/// The styles of the traces, lane by lane.
pub const TRACES = [dock.LANES_MAX][]const u8{
    "wave-1", "wave-2", "wave-3", "wave-4", "wave-5", "wave-6", "wave-7", "wave-8",
};

fn name(buf: []u8, comptime f: []const u8, args: anytype) []const u8 {
    return std.fmt.bufPrint(buf, f, args) catch "";
}

/// The `fg` of style `selector`, when a style row sets it.
fn fg(t: *const ui.UiTables, strings: *const ui.Strings, selector: []const u8) ?u32 {
    const sym = strings.find(selector) orelse return null;
    return t.styles.lookup(t.styles.row(sym), .fg);
}

fn has(rows: []const Row, id: []const u8) bool {
    for (rows) |r| if (std.mem.eql(u8, r.id, id)) return true;
    return false;
}

test "a bundled theme composes its records, an unknown one none" {
    try std.testing.expect(find(&BUNDLED, "modern").text.len > 0);
    try std.testing.expectEqual(ui.From.app, find(&BUNDLED, "modern").from);
    try std.testing.expectEqualStrings("", find(&BUNDLED, "xschem").text);
    try std.testing.expectEqualStrings("", find(&BUNDLED, "nope").text);
}
