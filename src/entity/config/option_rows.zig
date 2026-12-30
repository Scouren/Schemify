//! The `OPTIONS` data: one row per `schemify.opt.<key>`, in the spec's table order, which is
//! `options.Options`' field order (comptime-checked there). Each `doc` is the spec table's Meaning
//! column. Data only; cannot fail.

const options = @import("options.zig");
const OptSpec = options.OptSpec;
const PAPERS = options.PAPERS;

/// Every option, in the spec's table order (= `options.Options` field order).
pub const OPTIONS = [_]OptSpec{
    .{
        .key = "snap",
        .user_only = false,
        .group = "Canvas",
        .kind = .{ .number = .{ .scale = 1000, .min = 1, .max = 1_000_000_000 } },
        .doc = "Snap step, schematic units (xschem `cadsnap`).",
    },
    .{
        .key = "grid",
        .user_only = false,
        .group = "Canvas",
        .kind = .{ .number = .{ .scale = 1000, .min = 1, .max = 1_000_000_000 } },
        .doc = "Grid step, schematic units.",
    },
    .{
        .key = "show_grid",
        .user_only = false,
        .group = "Canvas",
        .kind = .bool,
        .doc = "Draw the grid.",
    },
    .{
        .key = "grid_axes",
        .user_only = false,
        .group = "Canvas",
        .kind = .bool,
        .doc = "Draw the x = 0 and y = 0 axes.",
    },
    .{
        .key = "light",
        .user_only = false,
        .group = "Appearance",
        .kind = .bool,
        .doc = "A light canvas. It goes with `theme_mode` until it is turned over (View, " ++
            "Light or dark canvas).",
    },
    .{
        .key = "theme",
        .user_only = false,
        .group = "Appearance",
        .kind = .name,
        .doc = "The look: `modern` (Modern, the default), `xschem` (xschem Classic) or " ++
            "the id of an installed theme package. Kept across restarts when picked " ++
            "in the View menu.",
    },
    .{
        .key = "theme_mode",
        .user_only = false,
        .group = "Appearance",
        .kind = .{ .word = .{ .words = &.{ "dark", "light", "system" } } },
        .doc = "A dark or a light window, its canvas with it, or whichever the system " ++
            "asks for. Kept across restarts.",
    },
    .{
        .key = "ui_zoom",
        .user_only = false,
        .group = "Appearance",
        .kind = .{ .number = .{ .scale = 100, .min = 50, .max = 300 } },
        .doc = "Size of the menus, panes and texts over the system's (View, Larger " ++
            "interface), stored in percent. Kept across restarts.",
    },
    .{
        .key = "layer_colors",
        .user_only = false,
        .group = "Appearance",
        .kind = .colors,
        .doc = "Canvas colour per layer `0`–`21` over the theme's (View, Colour of the " ++
            "current layer); `\"#rrggbb\"` is accepted. In Lua, assign the whole table: " ++
            "reading returns a copy, so changing one of its entries sets nothing.",
    },
    .{
        .key = "dim",
        .user_only = false,
        .group = "Appearance",
        .kind = .{ .number = .{ .scale = 100, .min = 0, .max = 100 } },
        .doc = "Dims the canvas toward its background (View, Dim the colours), stored in " ++
            "percent.",
    },
    .{
        .key = "line_width",
        .user_only = false,
        .group = "Appearance",
        .kind = .{ .number = .{ .scale = 10, .min = 1, .max = 100 } },
        .doc = "Canvas line width in pixels (View, Line width), stored in tenths of a " ++
            "pixel.",
    },
    .{
        .key = "variable_width",
        .user_only = false,
        .group = "Appearance",
        .kind = .bool,
        .doc = "Line width follows the zoom.",
    },
    .{
        .key = "layer",
        .user_only = false,
        .group = "Canvas",
        .kind = .{ .number = .{ .scale = 1, .min = 0, .max = 21 } },
        .doc = "Current drawing layer of lines, rectangles, polygons and arcs.",
    },
    .{
        .key = "hidden",
        .user_only = false,
        .group = "Canvas",
        .kind = .{ .number = .{ .scale = 1, .min = 0, .max = (1 << 22) - 1 } },
        .doc = "Hidden canvas layers, bit `l` for layer `l`.",
    },
    .{
        .key = "fill",
        .user_only = false,
        .group = "Canvas",
        .kind = .bool,
        .doc = "Filled layers are drawn filled.",
    },
    .{
        .key = "symbol_text",
        .user_only = false,
        .group = "Canvas",
        .kind = .bool,
        .doc = "Texts inside symbol instances are drawn.",
    },
    .{
        .key = "show_changes",
        .user_only = false,
        .group = "Canvas",
        .kind = .bool,
        .doc = "What changed since the last commit is drawn in green and red (a version-control " ++
            "plugin says it).",
    },
    .{
        .key = "show_symbols",
        .user_only = false,
        .group = "Canvas",
        .kind = .{ .word = .{ .words = &.{ "graphics", "cell_boxes", "boxes" } } },
        .doc = "Instances as their symbol graphics, boxes for schematic cells, or boxes for " ++
            "all.",
    },
    .{
        .key = "crosshair",
        .user_only = false,
        .group = "Canvas",
        .kind = .bool,
        .doc = "Crosshair at the snapped pointer.",
    },
    .{
        .key = "crosshair_px",
        .user_only = false,
        .group = "Canvas",
        .kind = .{ .number = .{ .scale = 1, .min = 0, .max = 10_000 } },
        .doc = "Crosshair half-size in pixels; 0 spans the canvas.",
    },
    .{
        .key = "snap_cursor",
        .user_only = false,
        .group = "Canvas",
        .kind = .bool,
        .doc = "Diamond on the connection point nearest the pointer.",
    },
    .{
        .key = "manhattan",
        .user_only = false,
        .group = "Editing",
        .kind = .{ .word = .{ .words = &.{ "straight", "horizontal", "vertical" } } },
        .doc = "Manhattan mode while drawing and moving: straight, horizontal first or " ++
            "vertical first (Space cycles).",
    },
    .{
        .key = "constrain",
        .user_only = false,
        .group = "Editing",
        .kind = .{ .word = .{ .words = &.{ "none", "horizontal", "vertical" } } },
        .doc = "Axis constraint while drawing and moving (`h`, `v`).",
    },
    .{
        .key = "orthogonal",
        .user_only = false,
        .group = "Editing",
        .kind = .bool,
        .doc = "Pick the Manhattan mode from the dominant axis (Shift+L).",
    },
    .{
        .key = "stretch",
        .user_only = false,
        .group = "Editing",
        .kind = .bool,
        .doc = "Plain moves stretch attached wires (xschem `enable_stretch`, `y`).",
    },
    .{
        .key = "persistent",
        .user_only = false,
        .group = "Editing",
        .kind = .bool,
        .doc = "Wire and line modes continue from each committed segment.",
    },
    .{
        .key = "auto_trim",
        .user_only = false,
        .group = "Editing",
        .kind = .bool,
        .doc = "Join and trim wires after every wire edit.",
    },
    .{
        .key = "auto_highlight",
        .user_only = false,
        .group = "Highlight",
        .kind = .bool,
        .doc = "Every selection change highlights the selection's nets.",
    },
    .{
        .key = "highlight_insts",
        .user_only = false,
        .group = "Highlight",
        .kind = .bool,
        .doc = "Instances with a pin on a highlighted net are outlined.",
    },
    .{
        .key = "only_probes",
        .user_only = false,
        .group = "Highlight",
        .kind = .bool,
        .doc = "Everything but the highlight is dimmed.",
    },
    .{
        .key = "incr_color",
        .user_only = false,
        .group = "Highlight",
        .kind = .bool,
        .doc = "Each highlighted net gets its own colour.",
    },
    .{
        .key = "highlight_plotted",
        .user_only = false,
        .group = "Highlight",
        .kind = .bool,
        .doc = "The nets plotted in the waves dock are highlighted.",
    },
    .{
        .key = "toolbar",
        .user_only = false,
        .group = "Appearance",
        .kind = .bool,
        .doc = "The toolbar is shown.",
    },
    .{
        .key = "fullscreen",
        .user_only = false,
        .group = "Appearance",
        .kind = .bool,
        .doc = "Canvas-only view: menus, toolbar, tabs and status hidden.",
    },
    .{
        .key = "flat",
        .user_only = false,
        .group = "Simulation",
        .kind = .bool,
        .doc = "Netlists are flat (SPICE dialects).",
    },
    .{
        .key = "symbol_width",
        .user_only = false,
        .group = "Editing",
        .kind = .{ .number = .{ .scale = 1000, .min = 10_000, .max = 10_000_000 } },
        .doc = "Box width Make symbol draws, schematic units.",
    },
    .{
        .key = "export_color",
        .user_only = false,
        .group = "Export",
        .kind = .bool,
        .doc = "Exports use layer colours (else black on white).",
    },
    .{
        .key = "export_transparent",
        .user_only = false,
        .group = "Export",
        .kind = .bool,
        .doc = "SVG exports have no background rectangle.",
    },
    .{
        .key = "export_page",
        .user_only = false,
        .group = "Export",
        .kind = .{ .word = .{ .words = PAPERS } },
        .doc = "Paper PDF and EPS exports are fitted to.",
    },
    .{
        .key = "export_portrait",
        .user_only = false,
        .group = "Export",
        .kind = .bool,
        .doc = "PDF and EPS pages are portrait (else landscape).",
    },
    .{
        .key = "png_scale",
        .user_only = false,
        .group = "Export",
        .kind = .{ .number = .{ .scale = 100, .min = 10, .max = 1600 } },
        .doc = "PNG export scale; 1 is one image pixel per logical pixel (96 dpi), stored in " ++
            "percent.",
    },
    .{
        .key = "simulator",
        .user_only = false,
        .group = "Simulation",
        .kind = .name,
        .doc = "The simulator Simulate starts, by name: any simulator of the catalogue " ++
            "(ngspice, xyce, vacask, hspice, spectre, ltspice, espice, a simulator you " ++
            "defined with `schemify.sim(name, { grammar = ... })`, an installed wrapper). " ++
            "`auto` (the default): the Netlist dialect menu, a PDK's pinned simulator, else " ++
            "the first installed one (espice first). A name that is no netlist dialect " ++
            "(vacask, your own) is chosen only here.",
    },
    .{
        .key = "store_index",
        .user_only = true,
        .group = "Application",
        .kind = .url,
        .doc = "The index the Marketplace reads: a signed `index` file at an `https://` (or " ++
            "`file://`) URL. Empty: no index, the Marketplace lists the installed packages " ++
            "only. Dev builds default to empty. Only the user's own `init.lua` or " ++
            "settings set it (or the organisation's policy).",
    },
    .{
        .key = "check_app_updates",
        .user_only = true,
        .group = "Application",
        .kind = .bool,
        .doc = "Ask for a new Schemify release once a day at startup. " ++
            "Off, the app asks only from Help → Check for updates; it never contacts " ++
            "anything at startup. Only the user's own `init.lua` sets it.",
    },
    .{
        .key = "privacy_mode",
        .user_only = true,
        .group = "AI",
        .kind = .bool,
        .doc = "Treat every project as private: the agent pane starts only a program that can " ++
            "be kept to Schemify's own tools, and kit text is held back from it. Off, a project " ++
            "is private when its manifest says so. Only the user's own `init.lua` or settings " ++
            "set it.",
    },
    .{
        .key = "agent_python",
        .user_only = true,
        .group = "AI",
        .kind = .{ .word = .{ .words = &.{ "off", "ask", "ask-unsandboxed" } } },
        .doc = "Whether the agent may run Python it wrote (`python.run`). " ++
            "`off`: never. `ask`: each call shows the script and asks; offered only " ++
            "where the OS sandbox exists (Linux with Landlock). `ask-unsandboxed`: as `ask`, " ++
            "with the script running with your own rights where there is no sandbox. Only " ++
            "the user's own `init.lua` or settings set it.",
    },
};
