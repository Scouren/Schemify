# Architecture

One program: the window, the command line (`schemify check`, `netlist`, `run`, ...) and the tool server your
agent talks to. The three share every line below the outer layer.

```
src/
  entity/      tables and pure functions over them: documents, elaboration, expressions, waves, the UI's
               records, the tool center. Bytes in, bytes out: no files, no processes, no clock
  interactor/  the work: commands, netlists, runs, plugins, the store, PDKs, layout checks, the agent
  presenter/   tables in, UI records out
  view/        the window (on LCGF) and the command line
  app.zig      the frame
builtin/       the plugins that ship with the app, one folder each: the plugin, its marketplace page, and (as
               `lib/`, a submodule) the library it wraps. `rack.zig` draws the Simulators and Layout pages
deps/          what the app is built on, as submodules: `sprack` writes every netlist and runs project
               Python scripts (`src/interactor/run/engine.zig`); `plugin-sdk` is the public SDK for plugins
tools/         `gate` (what to run before a commit, and what CI runs), `capped` (a build under a memory cap),
               `lint/` (the house rules), `owner/` (releases and the store index: the owner's alone)
```

`entity` imports nothing above it; `presenter` imports no `interactor` and no `view` (the lint holds the few
exceptions as debt).

## A frame

```
router      which dialog and panes are open
present     presenter: entity tables -> UI records (only when something changed)
draw        view: records -> the window
interact    view: what the person did -> command requests
step        interactor/commands/frame.zig: the requests, then each owner's turn, in a fixed order
```

An idle frame does nothing. Long work (a run, a download, an agent's turn) is a task that the frame polls.

## How a module is shaped

- **Tables are struct-of-arrays** with `u32` row handles. A reader loops over the columns it needs.
- **A table that others cache from has an epoch** and a log of changed rows; a reader redoes only those.
- **Only the owner writes**, in whole requests (`apply(tables, edits, out)`), never a setter per field and never a
  callback. A refusal comes back as a row or a text, not as a panic.
- **Allocators are parameters.** Scratch is an arena the caller resets. No allocation inside a per-row loop.
- **An expected failure is an error the caller handles; a bug is an assert.** Every table has a capacity, every loop
  a bound, and nothing recurses on the depth of its input.
- **The same bytes on every target.** Output never depends on hash order, threads or the libc's `libm`.
- **A fast path has a slow one to check it**: `@Vector` code has a scalar oracle in its tests, and a claim about
  speed has a benchmark (`perf*.zig`).

## House rules

`python3 tools/lint/check_style.py` holds them (its header lists each): 500 code lines a file, 70 a function, 100 columns,
a `//!` header, comments that say what the code does now, nothing that nothing names. What broke a rule before it
existed is in `tools/lint/style_debt.tsv`, which only shrinks. [`perf-zig.md`](perf-zig.md) explains the performance rules
`tools/lint/perf_tidy.py` checks, [`zig.md`](zig.md) what differs in the pinned Zig.

`// ponytail:` marks a deliberate shortcut: its limit, and what to do when it is reached.

## Builds on a small machine

`tools/capped <command>` runs a build under a memory cap and queues it behind the others on the machine; `tools/gate`
and `tools/owner/release` use it. `CAP=6G` raises the cap, `SLOTS=2` lowers how many run at once.
