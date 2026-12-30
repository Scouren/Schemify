//! Interaction options: the user config's options the editor reads every frame, in their table
//! widths, plus the export page and the one-number setting dialogs' parse (`setting`,
//! `settingPrompt`).
//!
//! One row, read whole. Built from `config.options.Options` (`fromOptions`) and written back
//! for the state rows (`toOptions`). Invariants: `snap > 0`, `grid > 0`, `layer <
//! USER_LAYERS`, `width_tenths >= 1`, `dim <= 100`. A setting outside its range leaves the
//! options as they were and returns the status text; nothing else fails.

const std = @import("std");
const assert = std.debug.assert;
const config = @import("../config/config.zig");
const text = @import("../text/text.zig");
const format = @import("../format/format.zig");
const Cmd = @import("../commands/cmd.zig").Cmd;
const Options = config.options.Options;

/// Milli-units per unit.
pub const UNIT: i32 = 1000;
/// `theme_mode` of the light theme (it lights the canvas too).
const THEME_LIGHT: u2 = 1;
/// Paper names of the export page, in `config.options.PAPERS` order.
pub const PAPERS = config.options.PAPERS;

/// The page a PDF or EPS export is fitted to; A4 landscape by default.
pub const Page = struct {
    /// Row of `PAPERS`.
    paper: u3 = 0,
    portrait: bool = false,

    /// Parses `<paper> [portrait|landscape]` (`a3`, `letter portrait`, `A4-portrait`;
    /// case-insensitive, landscape by default). Null for an unknown paper or extra word.
    pub fn parse(s: []const u8) ?Page {
        assert(s.len < 1 << 20);
        var words = std.mem.tokenizeAny(u8, std.mem.trim(u8, s, " \t\r\n"), " -_");
        const name = words.next() orelse return null;
        const paper = for (PAPERS, 0..) |p, i| {
            if (std.ascii.eqlIgnoreCase(p, name)) break i;
        } else return null;
        var page: Page = .{ .paper = @intCast(paper) };
        if (words.next()) |w| {
            if (std.ascii.eqlIgnoreCase(w, "portrait")) {
                page.portrait = true;
            } else if (!std.ascii.eqlIgnoreCase(w, "landscape")) return null;
        }
        if (words.next() != null) return null;
        assert(page.paper < PAPERS.len);
        return page;
    }

    /// The spelling `parse` reads back (`a4 landscape`).
    pub fn format(p: Page, w: *std.Io.Writer) std.Io.Writer.Error!void {
        assert(p.paper < PAPERS.len);
        assert(PAPERS.len == 6);
        const o: []const u8 = if (p.portrait) "portrait" else "landscape";
        try w.print("{s} {s}", .{ PAPERS[p.paper % PAPERS.len], o });
    }
};

/// The options the editor reads (field meanings: `config.options.Options`).
// tidy: allow-fn(bool-heavy-struct) one row of the user's options, read whole per frame
pub const EditOpts = struct {
    snap: i32 = 10_000,
    grid: i32 = 20_000,
    show_grid: bool = true,
    light: bool = false,
    manhattan: u2 = 0,
    constrain: u2 = 0,
    orthogonal: bool = false,
    stretch: bool = false,
    persistent: bool = false,
    auto_trim: bool = false,
    crosshair: bool = false,
    crosshair_px: u16 = 0,
    snap_cursor: bool = false,
    grid_axes: bool = false,
    layer: u5 = 4,
    hidden: u22 = 0,
    fill: bool = true,
    width_tenths: u8 = 10,
    variable_width: bool = false,
    dim: u8 = 0,
    symbol_text: bool = true,
    show_changes: bool = true,
    show_symbols: u2 = 0,
    export_color: bool = true,
    export_transparent: bool = false,
    flat: bool = false,
    auto_highlight: bool = false,
    highlight_insts: bool = false,
    only_probes: bool = false,
    incr_color: bool = false,
    highlight_plotted: bool = false,
    toolbar: bool = true,
    fullscreen: bool = false,
    symbol_width: i32 = 150_000,
    export_page: Page = .{},
    png_scale: u16 = 100,
    theme_mode: u2 = 0,
    ui_zoom: u16 = 100,

    /// The editor's view of `o`; `light` is also on for the light theme mode.
    pub fn fromOptions(o: *const Options) EditOpts {
        o.assertInDomain();
        var out: EditOpts = .{};
        inline for (@typeInfo(EditOpts).@"struct".field_names) |name| {
            if (comptime shared(name)) @field(out, name) = @field(o, name);
        }
        out.light = o.light or o.theme_mode == THEME_LIGHT;
        out.width_tenths = o.line_width_tenths;
        out.export_page = .{ .paper = o.export_page, .portrait = o.export_portrait };
        assert(out.snap > 0);
        assert(out.grid > 0);
        assert(out.layer < config.table.USER_LAYERS);
        return out;
    }

    /// `base` with the editor's options written over it (for the state rows).
    pub fn toOptions(e: EditOpts, base: *const Options) Options {
        assert(e.snap > 0);
        var o = base.*;
        inline for (@typeInfo(EditOpts).@"struct".field_names) |name| {
            if (comptime shared(name)) @field(o, name) = @field(e, name);
        }
        o.light = e.light;
        o.line_width_tenths = e.width_tenths;
        o.export_page = e.export_page.paper;
        o.export_portrait = e.export_page.portrait;
        assert(o.snap == e.snap);
        return o;
    }
};

fn shared(comptime name: []const u8) bool {
    assert(name.len > 0);
    assert(@hasField(EditOpts, name));
    const own = [_][]const u8{ "light", "width_tenths", "export_page" };
    for (own) |n| if (std.mem.eql(u8, n, name)) return false;
    return @hasField(Options, name);
}

comptime {
    for (@typeInfo(EditOpts).@"struct".field_names) |n| {
        if (shared(n) and @FieldType(EditOpts, n) != @FieldType(Options, n)) {
            @compileError("EditOpts." ++ n ++ " differs from Options." ++ n);
        }
    }
}

/// A setting dialog's title and the current value it starts with, written to `value`.
pub fn settingPrompt(e: *const EditOpts, cmd: Cmd, value: *std.Io.Writer) ![]const u8 {
    assert(e.snap > 0);
    var buf: [12]u8 = undefined; // format.scalar.COORD_TEXT_MAX
    const title: []const u8 = switch (cmd) {
        .crosshair_size => "Crosshair size (px, 0 = full)",
        .line_width => "Line width (px)",
        .dim_colors => "Dim factor (0..1)",
        .symbol_width => "Symbol width (units)",
        .grid_dialog => "Grid spacing (units)",
        .export_page => "Export page (a4, a3, a5, letter, legal, tabloid; portrait)",
        .png_scale => "PNG export scale (1 = screen resolution, 96 dpi)",
        else => "Snap (units)",
    };
    switch (cmd) {
        .crosshair_size => try value.print("{d}", .{e.crosshair_px}),
        .line_width => try printF64(value, @as(f64, @floatFromInt(e.width_tenths)) / 10.0),
        .dim_colors => try printF64(value, @as(f64, @floatFromInt(e.dim)) / 100.0),
        .symbol_width => try value.writeAll(format.formatCoord(e.symbol_width, &buf)),
        .grid_dialog => try value.writeAll(format.formatCoord(e.grid, &buf)),
        .export_page => try e.export_page.format(value),
        .png_scale => try printF64(value, @as(f64, @floatFromInt(e.png_scale)) / 100.0),
        else => try value.writeAll(format.formatCoord(e.snap, &buf)),
    }
    assert(title.len > 0);
    return title;
}

/// Applies the typed `arg` of setting `cmd` to `e`. Writes the status to `status` when
/// there is one (an out-of-range value, or the export page set); `e` keeps its value then.
pub fn setting(e: *EditOpts, cmd: Cmd, arg: []const u8, status: *std.Io.Writer) !void {
    const bad = "{f}: out of range";
    const quoted: text.unicode.DebugStr = .{ .s = arg };
    switch (cmd) {
        .crosshair_size => if (number(arg, 0, 10_000)) |v| {
            e.crosshair_px = @intFromFloat(v);
        } else try status.print(bad, .{quoted}),
        .line_width => if (number(arg, 0.1, 10)) |v| {
            e.width_tenths = @intFromFloat(std.math.clamp(@round(v * 10), 1, 100));
        } else try status.print(bad, .{quoted}),
        .dim_colors => if (number(arg, 0, 1)) |v| {
            e.dim = @intFromFloat(@round(v * 100));
        } else try status.print(bad, .{quoted}),
        .symbol_width => if (number(arg, 10, 10_000)) |v| {
            e.symbol_width = @intFromFloat(@round(v * UNIT));
        } else try status.print(bad, .{quoted}),
        .grid_dialog, .snap_dialog => if (number(arg, 0.001, 1000)) |v| {
            const m: i32 = @max(1, @as(i32, @intFromFloat(@round(v * UNIT))));
            if (cmd == .grid_dialog) e.grid = m else e.snap = m;
        } else try status.print(bad, .{quoted}),
        .export_page => if (Page.parse(arg)) |p| {
            e.export_page = p;
            try status.print("export page: {f}", .{p});
        } else try status.print(
            "{f}: not a page (a4, a3, a5, letter, legal, tabloid; portrait)",
            .{quoted},
        ),
        .png_scale => if (number(arg, 0.1, 16)) |v| {
            e.png_scale = @intFromFloat(std.math.clamp(@round(v * 100), 10, 1600));
        } else try status.print(bad, .{quoted}),
        else => {},
    }
    assert(e.snap > 0);
    assert(e.grid > 0);
    assert(e.width_tenths >= 1);
    assert(e.dim <= 100);
}

/// `arg` trimmed as a finite decimal number in `[lo, hi]` (Rust's `f64` grammar: sign,
/// digits with an optional point, optional exponent); null otherwise.
pub fn number(arg: []const u8, lo: f64, hi: f64) ?f64 {
    assert(arg.len < 1 << 20);
    assert(lo <= hi);
    const s = text.unicode.trim(arg);
    var i: usize = @intFromBool(s.len > 0 and (s[0] == '+' or s[0] == '-'));
    var digits: usize = 0;
    while (i < s.len and (std.ascii.isDigit(s[i]) or s[i] == '.')) : (i += 1) {
        digits += @intFromBool(s[i] != '.');
    }
    if (digits == 0) return null;
    if (i < s.len and (s[i] == 'e' or s[i] == 'E')) {
        i += 1;
        i += @intFromBool(i < s.len and (s[i] == '+' or s[i] == '-'));
        const exp_start = i;
        while (i < s.len and std.ascii.isDigit(s[i])) i += 1;
        if (i == exp_start) return null;
    }
    if (i != s.len) return null;
    const v = std.fmt.parseFloat(f64, s) catch return null;
    if (!std.math.isFinite(v) or v < lo or v > hi) return null;
    return v;
}

fn printF64(w: *std.Io.Writer, x: f64) !void {
    assert(!std.math.isNan(x));
    assert(text.float.display_max > 0);
    var buf: [text.float.display_max]u8 = undefined;
    try w.writeAll(text.float.formatDisplay(&buf, x));
}

test "options map onto the editor" {
    const o: Options = .{};
    const e = EditOpts.fromOptions(&o);
    try std.testing.expectEqual(@as(i32, 10 * UNIT), e.snap);
    try std.testing.expectEqual(@as(i32, 20 * UNIT), e.grid);
    try std.testing.expectEqual(@as(u5, 4), e.layer);
    try std.testing.expect(e.fill and e.toolbar and !e.light);
    try std.testing.expectEqual(e, EditOpts{});
    var lit = o;
    lit.theme_mode = THEME_LIGHT;
    try std.testing.expect(EditOpts.fromOptions(&lit).light);
    try std.testing.expect(e.toOptions(&o).eql(&o));
}

test {
    // config's Lua C sources call back into Zig exports that only analysis of its Lua
    // bindings emits; reference them so this test binary links.
    std.testing.refAllDecls(config.Config);
}
