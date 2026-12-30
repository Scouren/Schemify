//! The themes the editor's picker lists: the bundled ones (`modern`, `xschem`), then those of the
//! installed theme packages, one each or a folder of them (`Themes.load`). Modern's records are
//! under a package's, which are read when it is picked (`Themes.read`); the default UI is all there
//! is to `xschem`. A theme whose id is taken is a note and no row. Allocation failure is the only
//! error.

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
pub const MAX = 4096;

/// A theme: its id, the records it composes, and whether the app ships it or a package does, whose
/// `file` has the records.
pub const Row = struct {
    id: []const u8,
    text: []const u8 = "",
    from: ui.From = .package,
    file: []const u8 = "",
};

/// The bundled themes' rows.
pub const BUNDLED = [_]Row{
    .{ .id = "modern", .text = default_ui.modern, .from = .app },
    .{ .id = "xschem", .text = "", .from = .app },
};

comptime {
    assert(BUNDLED.len == theme_cmd.BUNDLED.len);
    for (BUNDLED, theme_cmd.BUNDLED) |r, id| assert(std.mem.eql(u8, r.id, id));
}

/// The list, and the one package's theme that is read.
pub const Themes = struct {
    rows: []const Row = &BUNDLED,
    /// The installed rows' ids, for the editor.
    ids: []const []const u8 = &.{},
    /// Owns the rows and the ids.
    arena: ?std.heap.ArenaAllocator = null,
    /// The theme read last: its id and its records, in `text_arena`.
    picked: Row = .{ .id = "" },
    text_arena: ?std.heap.ArenaAllocator = null,

    /// Frees the list and the text.
    pub fn deinit(t: *Themes) void {
        if (t.arena) |*x| x.deinit();
        if (t.text_arena) |*x| x.deinit();
        t.* = .{};
    }

    /// Lists the bundled themes, then those the theme packages `specs` install under `paths` (user
    /// specs only; the project's wait for its trust), in the place of what it had. One note, in
    /// `a`, per theme left out.
    pub fn load(
        t: *Themes,
        ctx: *const platform.Context,
        a: Allocator,
        specs: []const packages.PackSpec,
        paths: *const packages.Paths,
        notes: *std.ArrayList([]const u8),
    ) Allocator.Error!void {
        var mine: std.ArrayList(packages.PackSpec) = .empty;
        for (specs) |s| if (!s.project) try mine.append(a, s);
        var found: std.ArrayList(packages.Installed) = .empty;
        try packages.installed(ctx, a, mine.items, paths, &found, notes);
        // A build the store index revoked does not load, a theme's neither.
        if (try platform.env.stateDir(ctx, a)) |state| {
            const gone = try store_ops.revoked(ctx, a, state);
            try notes.appendSlice(a, try store_ops.disableRevoked(ctx, a, &found, gone));
        }
        var arena: std.heap.ArenaAllocator = .init(ctx.gpa);
        errdefer arena.deinit();
        const keep = arena.allocator();
        var rows: std.ArrayList(Row) = .empty;
        try rows.appendSlice(keep, &BUNDLED);
        var known: std.StringHashMapUnmanaged(void) = .empty;
        for (BUNDLED) |r| try known.put(a, r.id, {});
        for (found.items) |i| {
            const id = i.theme orelse continue;
            const file = i.module.file;
            const files: []const []const u8 = if (std.mem.eql(u8, std.fs.path.extension(file), ""))
                try platform.fs.children(ctx.io, a, file)
            else
                &.{""};
            for (files) |f| {
                if (f.len > 0 and !std.mem.endsWith(u8, f, ".lua")) continue;
                const its = if (f.len > 0) std.fs.path.stem(f) else id;
                const path = if (f.len > 0) try std.fs.path.join(a, &.{ file, f }) else file;
                const old = try known.getOrPut(a, its);
                if (old.found_existing or rows.items.len >= MAX) {
                    const why = if (old.found_existing) "already installed" else "one too many";
                    const text = "theme {s} ({s}): {s}";
                    try notes.append(a, try std.fmt.allocPrint(a, text, .{ its, i.name, why }));
                } else try rows.append(keep, .{
                    .id = try keep.dupe(u8, its),
                    .file = try keep.dupe(u8, path),
                });
            }
        }
        const ids = try keep.alloc([]const u8, rows.items.len - BUNDLED.len);
        for (ids, rows.items[BUNDLED.len..]) |*d, r| d.* = r.id;
        t.deinit();
        t.* = .{ .rows = rows.items, .ids = ids, .arena = arena };
        assert(t.rows.len <= MAX);
    }

    /// Theme `id`, with the records it was read with; none for an unknown one.
    pub fn find(t: *const Themes, id: []const u8) Row {
        if (std.mem.eql(u8, t.picked.id, id)) return t.picked;
        for (t.rows) |r| if (std.mem.eql(u8, r.id, id)) return r;
        return .{ .id = id };
    }

    /// Reads the records of theme `id` unless it has them; why it cannot, in the frame's memory.
    pub fn read(
        t: *Themes,
        ctx: *const platform.Context,
        gpa: Allocator,
        id: []const u8,
    ) Allocator.Error!?[]const u8 {
        var row = t.find(id);
        if (row.file.len == 0 or row.text.len > 0) return null;
        var arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena.deinit();
        const a = arena.allocator();
        const got = try packages.sheets.read(ctx, a, .ui, row.file);
        row = .{ .id = try a.dupe(u8, id), .text = if (got == .ok) got.ok else "\n" };
        if (t.text_arena) |*old| old.deinit();
        t.text_arena = arena;
        t.picked = row;
        return if (got == .err) got.err else null;
    }
};

/// The canvas styles over the tokens of a theme that names the canvas's colour, whatever the canvas
/// would be without it; what it styles itself comes after them.
const SHEET =
    \\style canvas.bg
    \\  fg @canvas
    \\style canvas.wire
    \\  fg @wire
    \\style canvas.symbol
    \\  fg @sym
    \\style canvas.pin
    \\  fg @pin
    \\style canvas.text
    \\  fg @note
    \\style canvas.grid
    \\  fg @grid
    \\style canvas.select
    \\  fg @mark
    \\style canvas-start-step
    \\  fg @note
    \\  accel-fg @note
    \\  hover-bg @grid
    \\style canvas-start-lit
    \\  fg @note
    \\  accel-fg @note
    \\  hover-bg @grid
    \\
;

/// The records that go before theme text `text` (`SHEET`); none for one that leaves the canvas.
pub fn sheetOf(text: []const u8) []const u8 {
    return if (colourOf(text, "canvas") == null) "" else SHEET;
}

/// Whether `token` is a light colour in theme text `text`: black reads better on it than
/// white. Null: the text does not give it one.
pub fn lit(text: []const u8, comptime token: []const u8) ?bool {
    const c = colourOf(text, token) orelse return null;
    const r, const g, const b = .{ c >> 24, (c >> 16) & 0xff, (c >> 8) & 0xff };
    // The relative luminance, its curve a square, against the 0.18 where the two are even.
    return 2126 * r * r + 7152 * g * g + 722 * b * b >= 2100 * 255 * 255;
}

/// The last colour `text` gives `token`, RGBA8.
fn colourOf(text: []const u8, comptime token: []const u8) ?u32 {
    const key = "color " ++ token ++ " ";
    var end = text.len;
    while (std.mem.lastIndexOf(u8, text[0..end], key)) |at| : (end = at) {
        if (at > 0 and text[at - 1] != '\n') continue;
        const word = std.mem.sliceTo(text[at + key.len ..], '\n');
        return ui.StyleProp.bg.parseValue(std.mem.trim(u8, word, " \t\r\""));
    }
    return null;
}

test "a theme is as light as the colours it gives" {
    const t = std.testing;
    try t.expectEqual(null, lit("", "chrome"));
    try t.expectEqual(null, lit("color chrome2 ffffff\n", "chrome"));
    try t.expectEqual(true, lit("color chrome eff1f5\n", "chrome"));
    try t.expectEqual(false, lit("color chrome eff1f5\ncolor chrome \"#1e1e2e\"\n", "chrome"));
    try t.expectEqualStrings("", sheetOf("color wire ffffff\n"));
    try t.expectEqualStrings(SHEET, sheetOf("color canvas ffffff\n"));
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

test "a bundled theme composes its records, an unknown one none" {
    const all: Themes = .{};
    try std.testing.expect(all.find("modern").text.len > 0);
    try std.testing.expectEqual(ui.From.app, all.find("modern").from);
    try std.testing.expectEqualStrings("", all.find("xschem").text);
    try std.testing.expectEqual(ui.From.package, all.find("nope").from);
}
