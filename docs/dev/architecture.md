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
builtin/       the plugins that ship with the app, one folder each (docs/plugins/README.md says what is in one);
               `lib/`, a submodule, is the library it wraps. `rack.zig` draws the Simulators and Layout pages.
               `default-ui/` is the window's own look and keys
deps/          what the app is built on, as submodules: `sprack` writes every netlist and runs project
               Python scripts (`src/interactor/run/engine.zig`)
sdk/           what a plugin is built on: the ABI's library in Zig, the bindings of other languages, and the Rust
               crates for the file format and version control. `examples/plugins/` has a plugin in each language
store/         the store's listings, their checker, and what signs and publishes them (docs/plugins/store.md)
tools/         `gate` (what to run before a commit, and what CI runs), `capped` (a build under a memory cap),
               `lint/` (the house rules), `owner/` (releases and the store's signer: the owner's alone)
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

## A simulation run

Simulate hands its jobs to a process of their own, so nobody waits for the window: `schemify --keep
<project>/.schemify/runs/<id>`, the *keeper* (`src/interactor/run/keeper.zig`). It compiles the models, writes
the netlists and runs the jobs with the same `Runner` the tests use; the window reads what it says.
The run's directory is all they share (`kept.zig`), and each file in it has one writer:

| File | Writer | Holds |
|---|---|---|
| `kept.json` | window, once | the bench, the simulator, the host: what a new keeper needs |
| `kept.queue` | window | the jobs, Stop, "no more come" |
| `kept.journal` | keeper | each job's start and end |
| `kept.lock` | keeper | held while it lives |
| `<job>/` | the job | its netlist, logs and raw file |
| `results` | window | the numbers, measured when a window reads the run; from then on it is history |

`<id>` hashes the design, the simulator and the host, so one design on two servers is two runs, and
Simulate on a run that goes on takes it up. The Results pane lists the runs nobody has read.

A job on a server is the server's (`remote.zig`): it runs detached in `~/.local/state/schemify/jobs/<id>/`
and writes its log and its end there. The connection only follows it, and is made again from the byte
that is missing. A host that ends a person's processes at logout (`KillUserProcesses=yes`) needs
`loginctl enable-linger`.

A project's Python testbench goes the same way (`kept_script.zig`): a keeper runs it in the sandboxed
netlist engine, as long as it takes, from `.schemify/scripts/<id>/`, and the same list shows it.

What still ends with the window: an optimizer's search (it picks each job from the last one's numbers),
layout checks, and the simulations an agent runs in its session.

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
