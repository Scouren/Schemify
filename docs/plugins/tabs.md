# Marketplace tabs and programs

A package may add one tab to the marketplace, with a page of its own, and offer programs (simulators,
compilers, viewers) that core installs. The Simulators tab is made of these two parts and has
nothing another package lacks, except its title.

## Manifest (`config/plugin.lua`)

```lua
return {
  name = "filterlab",
  module = "filterlab.wasm",
  tab = "Filter lab",   -- the title of config/tab.lua, the page it shows first
}
```

The programs it offers are in `config/programs.lua`. A package may hold only these files: no module, no
child, no permission. One tab per package. A title is 2 to 24 ASCII letters, digits and single spaces,
and unique; Plugins, Simulators, Layout, PDKs and Themes are the app's. The installed packages' tabs
follow the app's own, in the order they were installed, at most eight. The strip is core's
(`core.store.tabs`): one line that scrolls sideways when it is longer than the window, which no package
can reorder or hide a tab of. Themes are no tab: their list opens from Settings ("Get more themes") and
from the View menu, and a search of the plugins finds them.

## The page

`config/tab.lua` returns its rows, each a kind and a name, then what it says:

```lua
return {
  { "style", "card", bg = "@surface", pad = 12, radius = 6 },
  { "node", "box", "panel", style = "card" },
  { "node", "go", "button", parent = "box", label = "Use it", command = "pick.fast" },
  { "slot", "sim", "program", "fastsim", parent = "box" },
}
```

A module sends the same rows as records, one line each (`node box panel`, then `  style card`): those of
`contribute ui`, confined to the page (`entity/store/tab.zig`).

- **Kinds**: `panel scroll list tree label prose separator button text_input checkbox dropdown item`.
- **Names are local.** Core writes `ptab.<package>.` in front of every node and style; a parent must be
  a node of the page, and one without a parent is the page's. There is no `set`, `remove`, `color`,
  `size`, `key` or `pane`.
- **Commands are the package's own.** `command pick.fast` reaches its module as `event command pick
  fast`, and a text field's `input name` as `event command name "<text>"`. A name the editor would
  resolve is refused. Only the person's click on that node runs one: not the agent, a script or another
  plugin.
- **Classes**: the page's own `style`s, with plain colours or the theme's tokens (`@surface @raised
  @hover @line @text @bright @muted @acc @ok @bad`), or the app's, which look native in every theme:
  `tab-split tab-side tab-col tab-row tab-tile tab-tile-on tab-tile-text tab-card tab-h1 tab-h2 tab-name
  tab-text tab-muted tab-prose tab-chip tab-button tab-primary tab-field tab-rule spacer`.
- **Markdown** (`prose`) is inert, as a store README is. A picture is one the package ships in
  `images/` (PNG, 1 MiB, 16 of them): `![A plot](images/plot.png)`.
- **Limits**: 256 KiB, 2048 nodes, 64 slots. One malformed line refuses the whole page and is named; the
  page before it stays.

### Slots: what core draws

| Slot | Core draws |
|---|---|
| `slot <name> program <id>` | where the program is, Install (or the maker's page), Remove; for the app's own Racks also the person's own file or ssh host, and Check |
| `slot <name> state <id>` | the same in two words: `Installed 47`, `Found here`, `Not installed` |
| `slot <name> choose simulator` | which simulator runs, and why. It may also have `parent menu.simulation` |
| `slot <name> add simulator` | the form that adds a simulator of the person's own |

`<id>` is a program of the same package. A slot takes a parent, an order and a style, nothing else.

The page's `choose` writes the person's default, the menu's the project's (`schemify.opt.simulator` in
the settings file of either). `add` writes a row of `lua/tools.lua`, which the next run uses:

```
schemify.sim("lab", { host = "me@lab", path = "/opt/lab/bin/sim", args = { "-b", "{netlist}" },
  grammar = "spectre", raw = { "out.raw" }, raw_format = "spice3", veriloga = "none" })
```

With `host`, jobs run on that machine over `ssh` (keys, no password prompt) and go on there when the
connection drops or the window closes.

`grammar` is what it reads: `ngspice`, `xyce`, `hspice`, `spectre`, `vacask` or `ltspice`, or the full
path of a `.spgrammar` file (a regular file of at most 1 MiB, checked before anything reads it). Check
runs a resistor divider through it, here or on the host, and says it works only when 0.5 V came back.
The same rows, from one function (`interactor/commands/sim_choice.zig`), are the agent's `sim.list`.

### The Simulators tab

[Simulators](https://github.com/Scouren/Simulators) is a package with no code: `config/programs.lua` says
which programs there are, and `config/tab.lua` asks for the page of them. Netlists are the app's own work
(`src/interactor/run/engine.zig`), written for whichever simulator is picked when a run starts.

### A page of programs

A `config/tab.lua` with `groups` returns no rows. The app draws the page: the programs of
`config/programs.lua` in those groups on the left, the picked one on the right, the person's own last.

```lua
---@type schemify.ProgramsPage
return {
  title = "Simulators",
  about = "Draw once, simulate anywhere: the netlist is written for the one you pick.",
  choose = "simulator",   -- or "layout": what the page also chooses
  groups = { { "simulator", "SIMULATORS" }, { "compiler", "COMPILERS" } },
  own = { row = "Your simulators", title = "Your own simulators", about = "Any program that ..." },
}
```

### A page a module draws

The module sends `contribute tab` with the same records (the SDKs' `Kind` gets `tab` with their next
release; until then write the line: `out.put("contribute tab\n"); out.verbatim(page);`). It replaces the
whole page. Core takes at most four a second and waits for none: the packaged page shows until one is
accepted, and the last accepted one after that. The module hears `tab.open` and `tab.close` as command
events. Two seconds without a page is said over it; a module unloaded after eight aborts in a row, or a
child that is gone, is said with a Restart button.

Over every page core draws a strip: the package, its publisher, whether the publisher is verified, "not
part of Schemify", and Disable. Examples: `tests/fixtures/plugins/zig-tab` (a module),
`tests/fixtures/plugins/records-tab` (two files).

## Programs (`config/programs.lua`)

```lua
---@type schemify.Program[]
return {
  {
    id = "fastsim",
    title = "Fast simulator",
    group = "simulator",             -- simulator, compiler, layout, signoff
    license = "MIT",
    summary = "A small simulator for filters",
    home = "https://example.org/fastsim",
    release = "2.1",                 -- the version the rows of `get` pin
    program = "fastsim",             -- its file name on PATH
    probe = "--version",             -- prints its version
    grammar = "ngspice",             -- a simulator: how it runs
    args = { "-b", "-r", "{raw}", "{netlist}" },
    raw = { "out.raw" },
    raw_format = "spice3",
    get = {
      {
        "archive", os = "linux", arch = "x86_64", url = "https://example.org/f-2.1.tar.gz",
        sha256 = "<64 hex digits>", bytes = 1300000, bin = "f-2.1/bin",
      },
      {
        "build", os = "linux", url = "https://example.org/f-2.1-src.tar.gz",
        sha256 = "<64 hex digits>", script = "tools/build.sh", needs = { "cc", "make" },
      },
      { "page", os = "macos", url = "https://example.org/get" },
    },
  },
}
```

One row per system (`linux`, `macos`, `windows`) and architecture (`x86_64`, `aarch64`; none for the rest):

| Method | What core does |
|---|---|
| `archive` | downloads, checks the sha256, unpacks (`.tar.*`, `.zip`, `.7z`); `bin` is the folder of the programs, `.` the archive's top |
| `file` | the same for one runnable file (an AppImage) |
| `build` | unpacks the source and runs the package's script in it with `PREFIX` (put the program there), `FINAL` (the folder `PREFIX` is moved to afterwards, for a program that keeps its own paths) and `JOBS`. On Linux it runs in a sandbox that writes only the source and `PREFIX` and, where the kernel can, has no network; without a sandbox only the app's own scripts run. Its output shows while it runs |
| `pip` | a Python environment from the package's lock file (`script = "config/lock/x.txt"`): every wheel with its hash, nothing built |
| `conda` | the same from conda-forge (`script = "config/lock/x.lock"`): the program with every library it needs, for one whose maker has no build that runs on every Linux. `with` names more of its programs for `PATH` |
| `page` | opens the maker's page |

A lock file lists every package of the environment as `name==version` with one or more
`--hash=sha256:<64 hex digits>`, with `#` comments and `\` continuations. Nothing else: options,
addresses, paths, extras, markers and ranges are refused and named (`entity/store/pylock.zig`). pip
reads a file Schemify writes from those rows, with no settings or environment of the person's, from
the Python package index only. The install dialog shows the lock file's sha256, and one that changed
after Allow installs nothing.

A `conda` lock file is conda's explicit form: `@EXPLICIT`, then one
`https://conda.anaconda.org/conda-forge/<platform>/<file>#sha256:<64 hex digits>` a line
(`entity/store/condalock.zig`). Schemify downloads a pinned `micromamba` to unpack them; nothing is solved
here, and no script of a package runs. To make one, for the platform it is for:

```sh
micromamba create --dry-run --json --no-rc --override-channels -c conda-forge --platform linux-64 -n x magic |
  jq -r '"@EXPLICIT", (.actions.LINK[] | "\(.url)#sha256:\(.sha256)")' > config/lock/magic-linux-x86_64.lock
```

`file` is read strictly: `https` only, one line per platform, paths inside the package, a name no other
package has (`programs.OURS` are the app's). `schemify plugin check` says what is refused.

Core asks first: its dialog names the site, the file with its size and sha256, the licence, and what a
build needs. An archive whose sha256 the signed index revoked is not downloaded. What the simulators
and layout plugins install goes on `PATH`; what another package brings is kept in
`tools/<package>.<program>-<version>` and never does, since such an archive could hold a `python3`. An
index entry of the same name with a newer version wins for the app's own programs.

`tools/owner/program-build-check` builds the pinned ngspice in a clean container without a network and runs a
deck.
