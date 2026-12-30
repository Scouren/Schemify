//! What the Settings page calls each option and says of it: for the person who sets it there, where
//! `OPTIONS`' `doc` is the reference of who writes `init.lua`. In `OPTIONS`' order, checked when
//! compiling. Data only.

const std = @import("std");
const assert = std.debug.assert;
const options = @import("../../entity/config/config.zig").options;
const OPTIONS = options.OPTIONS;

pub const Words = struct {
    key: []const u8,
    title: []const u8,
    text: []const u8,
    /// What its words are called, in their order (none: they have no list).
    choices: []const []const u8 = &.{},
};

/// The words of option row `i` of `OPTIONS`.
pub const WORDS = [OPTIONS.len]Words{
    .{
        .key = "snap",
        .title = "Snap step",
        .text = "How far the pointer jumps when you draw and move, in schematic units.",
    },
    .{
        .key = "grid",
        .title = "Grid step",
        .text = "The distance between two points of the grid, in schematic units.",
    },
    .{
        .key = "show_grid",
        .title = "Show the grid",
        .text = "Draws the grid.",
    },
    .{
        .key = "grid_axes",
        .title = "Show the axes",
        .text = "Draws the lines x = 0 and y = 0.",
    },
    .{
        .key = "light",
        .title = "Light canvas",
        .text = "Draws the canvas light. View, Light or dark canvas, does the same.",
    },
    .{
        .key = "theme",
        .title = "Theme",
        .text = "How the window looks.",
    },
    .{
        .key = "theme_mode",
        .title = "Dark or light",
        .text = "The colours of the window: dark, light, or as the system has them.",
        .choices = &.{ "Dark", "Light", "As the system" },
    },
    .{
        .key = "ui_zoom",
        .title = "Interface size",
        .text = "1 is the system's size. View, Larger interface, does the same.",
    },
    .{
        .key = "layer_colors",
        .title = "Layer colours",
        .text = "A colour for each layer of the canvas, as rrggbb. An empty field keeps the " ++
            "theme's colour. View, Colour of the current layer, does the same.",
    },
    .{
        .key = "dim",
        .title = "Dim the colours",
        .text = "Fades the drawing toward its background: 0 not at all, 1 until it is gone. " ++
            "View, Dim the colours, does the same.",
    },
    .{
        .key = "line_width",
        .title = "Line width",
        .text = "The width of the lines on the canvas, in pixels.",
    },
    .{
        .key = "variable_width",
        .title = "Line width follows the zoom",
        .text = "Lines get thicker as you zoom in.",
    },
    .{
        .key = "layer",
        .title = "Drawing layer",
        .text = "The layer that new lines, rectangles, polygons and arcs go on.",
    },
    .{
        .key = "hidden",
        .title = "Visible layers",
        .text = "The layers of the canvas that are drawn.",
    },
    .{
        .key = "fill",
        .title = "Fill shapes",
        .text = "Draws shapes filled; off, only their outlines.",
    },
    .{
        .key = "symbol_text",
        .title = "Symbol texts",
        .text = "Draws the texts inside symbols.",
    },
    .{
        .key = "show_changes",
        .title = "Changes since the last commit",
        .text = "Draws them on the schematic: added green, removed red. It needs a " ++
            "version-control plugin.",
    },
    .{
        .key = "show_symbols",
        .title = "Symbols",
        .text = "What a part on the canvas is drawn as.",
        .choices = &.{ "Its symbol", "A box, if it is a schematic cell", "A box" },
    },
    .{
        .key = "crosshair",
        .title = "Crosshair",
        .text = "Draws a crosshair where the pointer snaps to.",
    },
    .{
        .key = "crosshair_px",
        .title = "Crosshair size",
        .text = "Half its size in pixels; 0 reaches across the canvas.",
    },
    .{
        .key = "snap_cursor",
        .title = "Mark the nearest connection",
        .text = "Draws a diamond on the pin or wire end nearest the pointer.",
    },
    .{
        .key = "manhattan",
        .title = "Wire corners",
        .text = "How a wire turns while you draw or move it. Space changes it as you draw.",
        .choices = &.{ "Straight", "Horizontal first", "Vertical first" },
    },
    .{
        .key = "constrain",
        .title = "Keep to one direction",
        .text = "Drawing and moving go along one direction only (H, V).",
        .choices = &.{ "Off", "Horizontal", "Vertical" },
    },
    .{
        .key = "orthogonal",
        .title = "Corners follow the pointer",
        .text = "A wire turns first the way the pointer moved most (Shift+L).",
    },
    .{
        .key = "stretch",
        .title = "Moves stretch wires",
        .text = "Wires stay connected to what you move (Y).",
    },
    .{
        .key = "persistent",
        .title = "Keep drawing",
        .text = "The next wire or line starts where the last one ended.",
    },
    .{
        .key = "auto_trim",
        .title = "Join wires",
        .text = "Joins and trims the wires after each change to one.",
    },
    .{
        .key = "auto_highlight",
        .title = "Highlight the selection's nets",
        .text = "Highlights the nets of whatever you select.",
    },
    .{
        .key = "highlight_insts",
        .title = "Outline connected parts",
        .text = "Outlines the parts with a pin on a highlighted net.",
    },
    .{
        .key = "only_probes",
        .title = "Dim everything else",
        .text = "Dims all but the highlighted nets.",
    },
    .{
        .key = "incr_color",
        .title = "A colour for each net",
        .text = "Gives each highlighted net a colour of its own.",
    },
    .{
        .key = "highlight_plotted",
        .title = "Highlight plotted nets",
        .text = "Highlights the nets that Waves shows.",
    },
    .{
        .key = "toolbar",
        .title = "Toolbar",
        .text = "Shows the toolbar.",
    },
    .{
        .key = "fullscreen",
        .title = "Full screen",
        .text = "Shows the canvas alone, without the menus, the toolbar, the tabs and the " ++
            "status bar.",
    },
    .{
        .key = "flat",
        .title = "Flat netlists",
        .text = "Writes SPICE netlists without subcircuits.",
    },
    .{
        .key = "symbol_width",
        .title = "Width of a new symbol",
        .text = "The width of the box that Symbol, Make the symbol from the schematic, draws, " ++
            "in schematic units.",
    },
    .{
        .key = "export_color",
        .title = "Colours",
        .text = "Exports the drawing in its colours; off, black on white.",
    },
    .{
        .key = "export_transparent",
        .title = "No background",
        .text = "Exports SVG files without a background.",
    },
    .{
        .key = "export_page",
        .title = "Paper",
        .text = "The paper that PDF and EPS files are fitted to.",
        .choices = &.{ "A4", "A3", "A5", "Letter", "Legal", "Tabloid" },
    },
    .{
        .key = "export_portrait",
        .title = "Portrait",
        .text = "PDF and EPS pages stand upright; off, they are landscape.",
    },
    .{
        .key = "png_scale",
        .title = "PNG size",
        .text = "How many pixels of the picture each pixel of the drawing becomes.",
    },
    .{
        .key = "simulator",
        .title = "Simulator",
        .text = "Which program Simulate starts. Only the simulators installed here are listed; " ++
            "the Marketplace's Simulators page installs the others. Automatic lets the netlist " ++
            "dialect and the kit decide.",
    },
    .{
        .key = "store_index",
        .title = "Marketplace address",
        .text = "The https:// address of the index the Marketplace reads its packages from. " ++
            "Empty, it lists only what is on this computer.",
    },
    .{
        .key = "check_app_updates",
        .title = "Look for updates",
        .text = "Asks once a day, as Schemify starts, whether there is a new version. Off, it " ++
            "asks only when you choose Help, Check for updates.",
    },
    .{
        .key = "privacy_mode",
        .title = "Private projects",
        .text = "Treats every project as private: the agent pane starts only a program that can " ++
            "be kept to Schemify's own tools, and it does not get to read the kit's texts. Off, " ++
            "a project is private when its own file says so.",
    },
    .{
        .key = "agent_python",
        .title = "The agent's Python",
        .text = "Whether the agent may run Python it wrote. When it asks, you see the script " ++
            "first, and it runs shut in where the system can do that (Linux).",
        .choices = &.{
            "Never",
            "Ask each time",
            "Ask, and also run it where nothing shuts it in",
        },
    },
};

comptime {
    @setEvalBranchQuota(10_000);
    for (OPTIONS, WORDS) |o, w| {
        assert(std.mem.eql(u8, o.key, w.key));
        if (o.kind == .word) assert(w.choices.len == o.kind.word.words.len);
    }
}

/// The words of option `key`, a key of `OPTIONS`.
pub fn of(key: []const u8) *const Words {
    return &WORDS[options.find(key).?];
}
