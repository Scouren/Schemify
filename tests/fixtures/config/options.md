| Key | Type | Default | Meaning |
|---|---|---|---|
| `snap` | number in [0.001, 1000000] | `10` | Snap step, schematic units (xschem `cadsnap`). |
| `grid` | number in [0.001, 1000000] | `20` | Grid step, schematic units. |
| `show_grid` | boolean | `true` | Draw the grid. |
| `grid_axes` | boolean | `false` | Draw the x = 0 and y = 0 axes. |
| `light` | boolean | `false` | A light canvas. It goes with `theme_mode` until it is turned over (View, Light or dark canvas). |
| `theme` | name | `"modern"` | The look: `modern` (Modern, the default), `xschem` (xschem Classic) or the id of an installed theme package. Kept across restarts when picked in the View menu. |
| `theme_mode` | `"dark"`, `"light"`, `"system"` | `"dark"` | A dark or a light window, its canvas with it, or whichever the system asks for. Kept across restarts. |
| `ui_zoom` | number in [0.5, 3] | `1` | Size of the menus, panes and texts over the system's (View, Larger interface), stored in percent. Kept across restarts. |
| `layer_colors` | table `{ [layer] = "rrggbb" }` | `{}` | Canvas colour per layer `0`–`21` over the theme's (View, Colour of the current layer); `"#rrggbb"` is accepted. In Lua, assign the whole table: reading returns a copy, so changing one of its entries sets nothing. |
| `dim` | number in [0, 1] | `0` | Dims the canvas toward its background (View, Dim the colours), stored in percent. |
| `line_width` | number in [0.1, 10] | `1` | Canvas line width in pixels (View, Line width), stored in tenths of a pixel. |
| `variable_width` | boolean | `false` | Line width follows the zoom. |
| `layer` | number in [0, 21] | `4` | Current drawing layer of lines, rectangles, polygons and arcs. |
| `hidden` | number in [0, 4194303] | `0` | Hidden canvas layers, bit `l` for layer `l`. |
| `fill` | boolean | `true` | Filled layers are drawn filled. |
| `symbol_text` | boolean | `true` | Texts inside symbol instances are drawn. |
| `show_changes` | boolean | `true` | What changed since the last commit is drawn in green and red (a version-control plugin says it). |
| `show_symbols` | `"graphics"`, `"cell_boxes"`, `"boxes"` | `"graphics"` | Instances as their symbol graphics, boxes for schematic cells, or boxes for all. |
| `crosshair` | boolean | `false` | Crosshair at the snapped pointer. |
| `crosshair_px` | number in [0, 10000] | `0` | Crosshair half-size in pixels; 0 spans the canvas. |
| `snap_cursor` | boolean | `false` | Diamond on the connection point nearest the pointer. |
| `manhattan` | `"straight"`, `"horizontal"`, `"vertical"` | `"straight"` | Manhattan mode while drawing and moving: straight, horizontal first or vertical first (Space cycles). |
| `constrain` | `"none"`, `"horizontal"`, `"vertical"` | `"none"` | Axis constraint while drawing and moving (`h`, `v`). |
| `orthogonal` | boolean | `false` | Pick the Manhattan mode from the dominant axis (Shift+L). |
| `stretch` | boolean | `false` | Plain moves stretch attached wires (xschem `enable_stretch`, `y`). |
| `persistent` | boolean | `false` | Wire and line modes continue from each committed segment. |
| `auto_trim` | boolean | `false` | Join and trim wires after every wire edit. |
| `auto_highlight` | boolean | `false` | Every selection change highlights the selection's nets. |
| `highlight_insts` | boolean | `false` | Instances with a pin on a highlighted net are outlined. |
| `only_probes` | boolean | `false` | Everything but the highlight is dimmed. |
| `incr_color` | boolean | `false` | Each highlighted net gets its own colour. |
| `highlight_plotted` | boolean | `false` | The nets plotted in the waves dock are highlighted. |
| `toolbar` | boolean | `true` | The toolbar is shown. |
| `fullscreen` | boolean | `false` | Canvas-only view: menus, toolbar, tabs and status hidden. |
| `flat` | boolean | `false` | Netlists are flat (SPICE dialects). |
| `symbol_width` | number in [10, 10000] | `150` | Box width Make symbol draws, schematic units. |
| `export_color` | boolean | `true` | Exports use layer colours (else black on white). |
| `export_transparent` | boolean | `false` | SVG exports have no background rectangle. |
| `export_page` | `"a4"`, `"a3"`, `"a5"`, `"letter"`, `"legal"`, `"tabloid"` | `"a4"` | Paper PDF and EPS exports are fitted to. |
| `export_portrait` | boolean | `false` | PDF and EPS pages are portrait (else landscape). |
| `png_scale` | number in [0.1, 16] | `1` | PNG export scale; 1 is one image pixel per logical pixel (96 dpi), stored in percent. |
| `simulator` | name | `"auto"` | The simulator Simulate starts, by name: any simulator of the catalogue (ngspice, xyce, vacask, hspice, spectre, ltspice, espice, a simulator you defined with `schemify.sim(name, { grammar = ... })`, an installed wrapper). `auto` (the default): the Netlist dialect menu, a PDK's pinned simulator, else the first installed one (espice first). A name that is no netlist dialect (vacask, your own) is chosen only here. |
| `store_index` | URL string | `"https://scouren.github.io/Schemify/store/index"` | The index the Marketplace reads: a signed `index` file at an `https://` (or `file://`) URL. Empty: no index, the Marketplace lists the installed packages only. Dev builds default to empty. Only the user's own `init.lua` or settings set it (or the organisation's policy). |
| `check_app_updates` | boolean | `false` | Ask for a new Schemify release once a day at startup. Off, the app asks only from Help → Check for updates; it never contacts anything at startup. Only the user's own `init.lua` sets it. |
| `privacy_mode` | boolean | `false` | Treat every project as private: the agent pane starts only a program that can be kept to Schemify's own tools, and kit text is held back from it. Off, a project is private when its manifest says so. Only the user's own `init.lua` or settings set it. |
| `agent_python` | `"off"`, `"ask"`, `"ask-unsandboxed"` | `"ask"` | Whether the agent may run Python it wrote (`python.run`). `off`: never. `ask`: each call shows the script and asks; offered only where the OS sandbox exists (Linux with Landlock). `ask-unsandboxed`: as `ask`, with the script running with your own rights where there is no sandbox. Only the user's own `init.lua` or settings set it. |
