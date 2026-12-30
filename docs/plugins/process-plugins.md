# Process plugins

A package whose manifest has a `child` line runs a program of its own as one warm process beside its
module. Schemify talks to it over stdio, one JSON object per line, through the same plugin ABI the
wasm plugins use (functions in expressions, tools for the agent). The child can be Python
(`python3 src/plugin.py`) or a native program. `schemify plugin new plugin <name>` writes a working Python
one. Source: `src/interactor/plugin/process/`.

## Manifest (`config/plugin.lua`)

```lua
---@type schemify.Plugin
return {
  name = "mysize",
  module = "pyshim.wasm",                 -- the app's own word for "only a child"; not in the package
  prefix = "mysize",                      -- the namespace of its functions and tools
  child = { "python3", "src/plugin.py" }, -- the command: a program, then its arguments
  grants = {
    "spawn:python3",                      -- what the person is asked for: it runs a program
    "read:PDK_ROOT",                      -- an environment variable the child may see
  },
}
```

[The README](README.md#a-plugins-folder) shows the whole folder.

`child`: a bare first word is looked up on PATH; any word naming a file of the package becomes its
absolute path. The child runs in `<project>/.schemify/plugins/<name>/` (its operation directory;
files it writes there are the tool's outputs), with exactly this environment: PATH, LANG,
`PYTHONUNBUFFERED=1`, the app's Python directory on `PYTHONPATH`, and the `read:NAME` variables
it was granted. stderr is dropped.

**Consent.** A program is native code: it starts only when its `spawn:` grant is given, in the store's
question or in `init.lua`:

```lua
schemify.pack.add {
  { path = "/home/me/mysize", grant = { "spawn:python3" } },
}
```

A built-in the app ships under `share/schemify/python/` is trusted. A prefix already served by another
plugin is refused at load, naming both.

## Protocol

The child starts at its first use, not with the app ([abi.md 11.1](abi.md#111-start)): a call, an
event, or `lazy = false` in the person's spec. Nothing waits for its handshake but the call that
needs it.

Lines are at most 64 KiB; a longer one kills the child. The host starts it, then:

```
host    {"abi":1,"root":"/abs/project","op_dir":"/abs/project/.schemify/plugins/mysize"}
plugin  {"abi":1,"prefix":"mysize","functions":[{"name":"scale","arity":[2,3]}],"tools":["mysize.echo"]}
host    {"id":7,"fn":"scale","args":[2,3]}          plugin  {"id":7,"ok":6}
host    {"id":8,"tool":"mysize.count","args":{"n":3}}
plugin  {"id":8,"progress":"step 1"}  ...           plugin  {"id":8,"result":{"counted":3},"reload":true}
failure plugin  {"id":7,"err":{"code":"X010","msg":"mysize.scale: a must not be negative"}}
```

The hello must come within 20 s and its prefix must be the manifest's. `ok` is a number, a string
or a bool; `args` are numbers, strings and bools (ints stay ints). `err.code` is an expression
code (`X003` type, `X008` argument count, `X010` the plugin refuses; default `X010`). The host
checks the declared arity before it asks (X008). A reply may come in any order: a plugin may
answer functions while a tool runs on a thread. `reload:true` on a result says every answer it
gave before is stale.

## Editor events

A hello may list `"events":["saved","doc_opened"]`. The host then writes one line per such event,
with no id and no reply expected: `{"event":"saved","doc":3,"path":"a.shcomp","cell":"a"}`. The
kinds are `doc_opened`, `doc_closed`, `saved`, `doc_changed` (adds `"epoch"`) and
`selection_changed` (no document). A child that is not running misses them: `events` of
`config/plugin.lua` names the ones that start it. `doc` is the wire id of the document (the `Docs` snapshot's
`handle`), `path` its project-relative path and `cell` its stem; a closed document has its id only.
A plugin that lists nothing gets nothing. Source: `plugin/bridge/proc_events.zig`.

## Functions in expressions

`mysize.scale(2, 3)` in a cell's `var` calls the child. Answers are cached for the session by
(function, arguments), errors too; `reload` empties the cache and the editor re-evaluates. On a
miss the frame waits for the answer up to 5 s (a timeout answers "not loaded": the cell's cached
value stands). So does a child that does not run: it is started, again at most 3 times a session
when it died, and the editor evaluates once more when it is up.
ponytail: the frame blocks on the first call of a new value; the upgrade is a batch prefetch of a
cell's calls.

## Tools and long jobs

The rows of `config/tools.lua` become package tools; their effect is at least what the
plugin's grants force (a shipped built-in: none). The call is `{"id","tool","args":<the JSON the
agent sent>}`. A short tool answers with `result` (or `err`, whose `msg` the agent reads). A row
with `long = true` is a task: the harness answers `{task, state: running}` at once and polls the host
each frame; `progress` lines are accepted while it runs, the `result` settles the task, and a
child that dies fails it. Output files go in the operation directory; name them in the result
(`"files":[...]`) so the agent can read them. The same messages carry what cktImg (a netlist in,
placed records out, a warm worker) and Interoperate (export/import tools, a long `pdk.fetch`
with progress lines) need; nothing in the host knows what a tool means.

**Deadline.** A call the core waits for (a short tool, or the drawing job below) gets 60 s for
each line of its answer (`progress` lines renew it). Past that the host kills the child, the call
fails ("the plugin process was stopped") and the next call starts the child again; a kill by the
host does not use up the restarts of a session.

**Stopping and restarting.** `Host.stop(name)` kills the child of the plugin added as `name`,
drops its cache and fails its running jobs; the slot stays in the list, so every package id stays
valid (`isLive(i)` is false, `nameOf(i)` still answers). A stopped plugin answers functions "not
loaded" and tools with an error, and never restarts by itself. Its prefix is free again: a later
`add` of the same name takes the slot over (a different name appends). The plugin bridge calls
these when the store installs or removes a process package. A plugin holds at most 16 jobs at once
("too many jobs of this plugin"); a feature that starts many (the runner's decks) caps itself below
that.

**Progress and threads.** The host keeps the latest `progress` line of each running job
(`Host.progressOf`). Every call that talks to a child takes the host's lock, so the frame (functions
in expressions) and a worker thread (the PDK store waiting for a long job) share the children safely.

**Long jobs the core waits for.** A feature of the core that needs a long tool on its own thread
asks `plugin_host.jobs.run(host, rows, a, "<capability>", args, sink)` with a core capability name
(`toolcenter.row.CAPABILITIES`) or a package tool name. For a capability it asks
`Dynamic.provider(cap)` and sends that row's own tool name; it starts the job, tells `sink` each
new progress line and returns the result JSON. The child's environment is only what its manifest
grants (`read:HOME`, `read:XDG_DATA_HOME`, `read:SSL_CERT_FILE`, ...): ciel finds its private
environment and its cache through those. See "Capabilities" for what is provided, and "Input and
answer by files" for payloads over one line.

**Reads.** Any answer (`ok`, `err`, `result`) may carry `"reads": ["/abs/path", ...]`: the files
the guest read for it. The host keeps the paths that are absolute, hold no NUL, newline, `.` or
`..` part and are at most 4096 bytes (at most 256 an answer, 1024 kept, the oldest go first) and
hands them out once through `Host.takeReads(a, i)` (the same take-and-clear, deduplicated,
capped-at-256 semantics as the wasm bridge's `Bridge.takeReads`). The harness's kit-learn hook
reads them after every package tool call (`Ports.plugin.reads`, `app.zig` `pluginReads`), so a kit
file a plugin read is fingerprinted and scrubbed from what the agent sees. A plugin that reads
kit files must say so; one that does not is trusted not to.

## A module calls its own child

A package with a module of its own (Zig, or any language of the SDK) and a `child` gets both: the
module changes the UI, the child has the library. The module calls the child with the import it
already has, `spawn` with an empty argv (the Zig SDK: `schemify.spawn("", call)`):

| Payload | What happens | `io_done` |
|---|---|---|
| `keep-alive` | attaches to the running child | status 0, the child's hello line |
| `<tool> <JSON object>`, on one line | one tool call of the child: the host adds the id, so the child reads `{"id","tool","args"}` and answers as it answers the app | status 0, the result's JSON |

Any `spawn:` grant lets the module do both; it is no new permission, as the child was consented to and
runs in the same sandbox. The payload names no child: the host knows which one is the module's, and
another package's is out of reach whatever tool is named. A refusal by the child (`err`), its exit, a
line over 64 KiB and silence answer `-E_GONE` with the reason; a payload that is not a call answers
`-E_PARSE`, and a call past the limits `-E_SPACE`. The child has 60 s, or 30 minutes for a tool whose
row says `long = true`; past that it is killed, and the next call starts it again (three
restarts after a crash, as everywhere). At most 8 calls wait at once, together at most 48 KiB, so a
busy child never holds the window. A package whose child cannot run (no Python) still runs its module:
its calls answer `-E_GONE`. Source: `bridge/io.zig` (`ask`, `pollAsks`); example and tests:
`tests/fixtures/plugins/zig-child`, `bridge/test_ask.zig`.

## Capabilities: the core calls a tool by what it provides

The core never names a plugin. A package tool row may say `provides <capability>`; the capability
must be in the core's list (`toolcenter.row.CAPABILITIES`) and the row must run in a plugin.
Several packages may provide one; `Dynamic.provider(cap)` is the one that answers: the person's
choice while that package is installed, else the one the app ships, else the one started first.
The choice is made on the package's store page ("Use this plugin", shown once two provide it) and
kept as `schemify.provider("<capability>", { package = "<name>" })` in `lua/tools.lua`. With no
provider the core feature answers "no plugin provides <capability>". There is no other lookup: a
tool's name is never matched by its base. What ships provides:

| Capability | Provider | What |
|---|---|---|
| `draw` | cktImg's `schemify/` (prefix `cktimg`, started with the app: `Sources.always`) | place one prepared drawing deck: `netlist.stage`'s redraw and `netlist.draw` |
| `netlist.emit`, `netlist.translate`, `netlist.to_script`, `sim.catalogue`, `sim.run` | the app's own netlist engine (`src/interactor/run/engine.zig`: SPRack in a warm child, prefix `sprack`), which is no package | the runner's deck step (`sprack.netlist`, a long job: `{dir, python_path}` runs `<dir>/deck.py` in the warm child, writes `netlist.cir` and `deck.log`, answers `{exit, why}`), dialect translation, a builder script of a SPICE file, the netlist engine's catalogue, plan-run-collect of one simulation |
| `pdk.fetch`, `pdk.import_kit`, `pdk.export_xschem`, `pdk.export_virtuoso`, `pdk.models`, `pdk.scan`, `pdk.remote_models` | Interoperate's `schemify/` (prefix `interop`; its child is `schemify-interop plugin`, started when that program is on PATH) | the PDK store's ciel steps, a kit's xschem symbols as cells, a kit's library out, model dialect conversion (exit 1 answers `"notes":true`), the local half of a remote kit's scan, a remote kit's models; a job answer is `{"output","files","status"[,"notes"]}`. Without the program there is no provider: the steps say so, and the agent has no `interop.*` tools |
| `layout.check`, `layout.view` | the checks plugin | a check on a GDS (klayout, magic, calibre), the viewer |

**Input and answer by files.** A protocol line is 64 KiB, so a tool whose input or answer is
larger takes and gives project files named in its arguments (`stdin_file`, `out_file`, the draw
directory) and says what it wrote in `"files"`. `pdk.scan` moves frames up to 64 MiB this way.

**`draw`** (`src/interactor/harness/tools/draw_door.zig`). The core writes `draw.py` (SPRack's
script of the netlist, which defines `c`), `symbols.json` and `start.json` into
`<project>/.schemify/draw/` and sends `{"dir": "<that directory>", "program": <path or null>,
"svg": bool, "symbols": bool}`. The plugin runs the deck, places it (`c.place(symbols=, start=)`),
writes `placement.json` and `report.json` there (and `drawing.svg` for `svg`; `symbols: false`
draws the bare netlist with the engine's own symbols, for a SPICE file) and answers
`{"files": [...]}`. The plugin accepts only the project's own `.schemify/draw` as `dir`; the row
is `effect spawn`, so the agent's own call of it is gated like any run. The drawing cache key
(`draw_place.zig`) includes the name, size and time of every module of the app's Python bundle,
so a changed engine or plugin redraws.

## Minimal plugin

`tests/fixtures/plugins/py-example/plugin.py`: read the hello line, write the handshake, then
loop over `sys.stdin`: a request with `fn` gets `ok` or `err`, one with `tool` gets `result`.
A long tool starts a thread and writes `progress` lines and one `result`; writes need a lock
and a flush.
