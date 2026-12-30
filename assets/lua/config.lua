---@meta schemify.config
-- What a Lua language server (LuaLS) needs to complete and check your `init.lua`: the global
-- `schemify`. Nothing runs this file. Options and commands also have a page in the app (Settings).

---@class schemify
---@field opt schemify.Options
schemify = {}

---@class (exact) schemify.Options
-- options: written by the test in src/entity/config/test/declared.zig (SCHEMIFY_BLESS=1)
---@field snap number Snap step, schematic units (xschem `cadsnap`).
---@field grid number Grid step, schematic units.
---@field show_grid boolean Draw the grid.
---@field grid_axes boolean Draw the x = 0 and y = 0 axes.
---@field light boolean A light canvas. It goes with `theme_mode` until it is turned over (View, Light or dark canvas).
---@field theme string The look: `modern` (Modern, the default), `xschem` (xschem Classic) or the id of an installed theme package. Kept across restarts when picked in the View menu.
---@field theme_mode "dark"|"light"|"system" A dark or a light window, its canvas with it, or whichever the system asks for. Kept across restarts.
---@field ui_zoom number Size of the menus, panes and texts over the system's (View, Larger interface), stored in percent. Kept across restarts.
---@field layer_colors table<integer, string> Canvas colour per layer `0`–`21` over the theme's (View, Colour of the current layer); `"#rrggbb"` is accepted. In Lua, assign the whole table: reading returns a copy, so changing one of its entries sets nothing.
---@field dim number Dims the canvas toward its background (View, Dim the colours), stored in percent.
---@field line_width number Canvas line width in pixels (View, Line width), stored in tenths of a pixel.
---@field variable_width boolean Line width follows the zoom.
---@field layer integer Current drawing layer of lines, rectangles, polygons and arcs.
---@field hidden integer Hidden canvas layers, bit `l` for layer `l`.
---@field fill boolean Filled layers are drawn filled.
---@field symbol_text boolean Texts inside symbol instances are drawn.
---@field show_changes boolean What changed since the last commit is drawn in green and red (a version-control plugin says it).
---@field show_symbols "graphics"|"cell_boxes"|"boxes" Instances as their symbol graphics, boxes for schematic cells, or boxes for all.
---@field crosshair boolean Crosshair at the snapped pointer.
---@field crosshair_px integer Crosshair half-size in pixels; 0 spans the canvas.
---@field snap_cursor boolean Diamond on the connection point nearest the pointer.
---@field manhattan "straight"|"horizontal"|"vertical" Manhattan mode while drawing and moving: straight, horizontal first or vertical first (Space cycles).
---@field constrain "none"|"horizontal"|"vertical" Axis constraint while drawing and moving (`h`, `v`).
---@field orthogonal boolean Pick the Manhattan mode from the dominant axis (Shift+L).
---@field stretch boolean Plain moves stretch attached wires (xschem `enable_stretch`, `y`).
---@field persistent boolean Wire and line modes continue from each committed segment.
---@field auto_trim boolean Join and trim wires after every wire edit.
---@field auto_highlight boolean Every selection change highlights the selection's nets.
---@field highlight_insts boolean Instances with a pin on a highlighted net are outlined.
---@field only_probes boolean Everything but the highlight is dimmed.
---@field incr_color boolean Each highlighted net gets its own colour.
---@field highlight_plotted boolean The nets plotted in the waves dock are highlighted.
---@field toolbar boolean The toolbar is shown.
---@field fullscreen boolean Canvas-only view: menus, toolbar, tabs and status hidden.
---@field flat boolean Netlists are flat (SPICE dialects).
---@field symbol_width number Box width Make symbol draws, schematic units.
---@field export_color boolean Exports use layer colours (else black on white).
---@field export_transparent boolean SVG exports have no background rectangle.
---@field export_page "a4"|"a3"|"a5"|"letter"|"legal"|"tabloid" Paper PDF and EPS exports are fitted to.
---@field export_portrait boolean PDF and EPS pages are portrait (else landscape).
---@field png_scale number PNG export scale; 1 is one image pixel per logical pixel (96 dpi), stored in percent.
---@field simulator string The simulator Simulate starts, by name: any simulator of the catalogue (ngspice, xyce, vacask, hspice, spectre, ltspice, espice, a simulator you defined with `schemify.sim(name, { grammar = ... })`, an installed wrapper). `auto` (the default): the Netlist dialect menu, a PDK's pinned simulator, else the first installed one (espice first). A name that is no netlist dialect (vacask, your own) is chosen only here.
---@field store_index string The index the Marketplace reads: a signed `index` file at an `https://` (or `file://`) URL. Empty: no index, the Marketplace lists the installed packages only. Dev builds default to empty. Only the user's own `init.lua` or settings set it (or the organisation's policy).
---@field check_app_updates boolean Ask for a new Schemify release once a day at startup. Off, the app asks only from Help → Check for updates; it never contacts anything at startup. Only the user's own `init.lua` sets it.
---@field privacy_mode boolean Treat every project as private: the agent pane starts only a program that can be kept to Schemify's own tools, and kit text is held back from it. Off, a project is private when its manifest says so. Only the user's own `init.lua` or settings set it.
---@field agent_python "off"|"ask"|"ask-unsandboxed" Whether the agent may run Python it wrote (`python.run`). `off`: never. `ask`: each call shows the script and asks; offered only where the OS sandbox exists (Linux with Landlock). `ask-unsandboxed`: as `ask`, with the script running with your own rights where there is no sandbox. Only the user's own `init.lua` or settings set it.
-- end of options

schemify.keymap = {}

-- Runs a command, or your function, on a chord such as `"Ctrl+Shift+N"`.
---@param chord string
---@param target string|fun()
---@param opts? { desc?: string, when?: string }
function schemify.keymap.set(chord, target, opts) end

---@param chord string
---@param opts? { when?: string }
function schemify.keymap.del(chord, opts) end

schemify.layout = {}

-- Names a layout of the docks: `view.layout.<name>` applies it.
---@param name string
---@param spec { left?: string|false, right?: string|false, bottom?: string|false, sizes?: table<string, integer> }
function schemify.layout.define(name, spec) end

-- Runs a command, as a menu row would.
---@param name string
---@param args? string
function schemify.cmd(name, args) end

---@alias schemify.EventName "load"|"doc_opened"|"doc_closed"|"doc_changed"|"selection_changed"|"saved"|"run_done"
---@alias schemify.Event { event: string, id: integer, match?: string, doc?: integer, epoch?: integer, job?: integer }

-- Calls `f` after each such event; gives the id `schemify.api.del_autocmd` takes.
---@param event schemify.EventName
---@param f fun(ev: schemify.Event)
---@return integer
function schemify.on(event, f) end

---@param msg string
---@param level? "error"|"warn"|"info"
function schemify.notify(msg, level) end

-- A program of yours that runs netlists, here or on an ssh host. The name of one the app knows
-- (ngspice, xyce, ...) says where it is; another name also needs a `grammar`.
---@param name string
---@param spec { path?: string, args?: string[], env?: table<string, string>, host?: string, grammar?: string, raw?: string[], raw_format?: string, veriloga?: string }
function schemify.sim(name, spec) end

-- Where you keep each kit: `{ sky130 = "/opt/pdk/sky130" }`.
---@param roots table<string, string>
function schemify.pdk_root(roots) end

-- A program of yours that checks layouts: the arguments of each check it can run, in which `{gds}`,
-- `{cell}`, `{netlist}`, `{deck}` and `{report}` stand for the files of the run.
---@param name string
---@param spec { path: string, host?: string, probe?: string, roles?: string[], drc?: string, lvs?: string, erc?: string, pex?: string }
function schemify.tool(name, spec) end

-- Which program runs a check, with which deck.
---@param check "drc"|"lvs"|"erc"|"pex"
---@param spec { tool: string, deck?: string, args?: string, host?: string, setup?: string }
function schemify.step(check, spec) end

schemify.pack = {}

-- A plugin: one of `builtin`, `src` (a git address, with `version` or `rev`), `url` (with
-- `sha256`) or `path` (a folder of yours). A file of `lua/plugins/` returns one, or a list of them:
--
--     return { builtin = "gmid", grant = { "read_project" }, opts = { points = 40 } }
--
-- It loads at its first use, or when `cmd`, `event` or `keys` say.
---@class (exact) schemify.Pack
---@field name? string
---@field builtin? string
---@field src? string
---@field version? string
---@field rev? string
---@field url? string
---@field sha256? string
---@field path? string
---@field index? string A package of the store.
---@field enabled? boolean `false` turns it off; it stays installed.
---@field grant? string[] What it may do, of what it asks for.
---@field fuel? integer
---@field cmd? string|string[] The commands that load it.
---@field event? schemify.PackEvent|schemify.PackEvent[] The events that load it.
---@field keys? schemify.PackKey[] Keys for its commands; they load it too.
---@field opts? table<string, boolean|number|string> Its options: `opts = { points = 40 }` of `gmid` is `schemify.opt["gmid.points"] = 40`.
---@field lazy? boolean|{ cmd?: string|string[], event?: string|string[] } `false` loads it right after the window is up.
---@field bundle? string The bundle it came with.

---@alias schemify.PackEvent "doc_opened"|"doc_closed"|"doc_changed"|"selection_changed"|"saved"|"run_done"|"load"

---@class schemify.PackKey
---@field [1] string The chord: `"Ctrl+Alt+M"`.
---@field [2] string|fun() The command, or a function.
---@field desc? string
---@field when? string Where it holds, as for `schemify.keymap.set`.

---@param specs schemify.Pack|schemify.Pack[]
function schemify.pack.add(specs) end

-- The editor, readable in a hook, a keymap function or a user command.
schemify.api = {}
---@return integer[]
function schemify.api.list_docs() end
---@return integer?
function schemify.api.get_current_doc() end
---@return string[]
function schemify.api.get_selection() end
---@param doc integer
---@return table
function schemify.api.doc_get_info(doc) end
---@param doc integer
---@param kind? string
---@return table[]
function schemify.api.doc_get_objects(doc, kind) end
---@param name string
---@param f fun(ctx: table)
---@param opts? { desc?: string, nargs?: string|integer, force?: boolean }
function schemify.api.create_user_command(name, f, opts) end
---@param name string
function schemify.api.del_user_command(name) end
---@param name string
---@param opts? { clear?: boolean }
---@return integer
function schemify.api.create_augroup(name, opts) end
---@param event schemify.EventName|schemify.EventName[]
---@param opts { callback: fun(ev: schemify.Event), group?: string|integer, pattern?: string|string[], once?: boolean, desc?: string }
---@return integer
function schemify.api.create_autocmd(event, opts) end
---@param id integer
function schemify.api.del_autocmd(id) end
