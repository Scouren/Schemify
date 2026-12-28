# AGENTS.md

## Builds

Work inside `nix develop`: it pins Zig and sets `ZIG_GLOBAL_CACHE_DIR` and `SCHEMIFY_SPRACK`.
`zig build --help` lists every step; `tools/gate`'s header explains each gate tier.

Pick the build by what you are doing:

| Doing | Run | Why |
|---|---|---|
| Editing app code, checking it in the GUI | `zig build --watch -fincremental` (plus `zig build run` in another shell) | the **watch loop**: an edit rebuilds `schemify` in under a second |
| Editing test-first | `zig build test --watch -fincremental -- entity.doc. "opens a cell"` | the same loop over the one test binary; the texts pick tests by any part of their name |
| Before committing | `tools/gate pre-commit` | fmt, style and the tests of the folders your changed files are in |
| Before merging, or checking what CI sees | `tools/gate merge` | CI runs exactly this: every test in Debug and ReleaseSafe, plus the perf budgets |
| A release, or anything you profile | `zig build --release` | ReleaseSafe, the mode releases ship in; dev verbs and `SCHEMIFY_DEV_*` hooks off |
| Following the in-app agent's session | a Debug build, plus README "Following an agent session in the GUI" | `SCHEMIFY_DEV_PROMPT` and `SCHEMIFY_DEV_LOG` exist only in dev builds |

Gotchas no config shows:

- A test's name is its file's path and its text: `entity.doc.open.test.opens a cell`. Picking is
  at run time, so another pick costs no rebuild. `zig-out/bin/test --list` prints the names
  (`zig build test-bin` installs it).
- Files under `src/` import each other by path, and there is no module to declare. A new file with
  a test must be in `src/test.zig`: `python3 tools/lint/check_style.py --fix` writes that list, and the
  gate fails when it is stale.
- `-fincremental` pays off only under `--watch`: the compiler keeps its state in memory, so
  a one-shot `zig build -fincremental` is a full build.
- The longest tests do less in Debug (fewer seeds, or skipped with the reason in the test).
  ReleaseSafe runs all of them, so run `tools/gate merge` after touching undo, journals, float
  text or connectivity.
- `-Dtest-filter=<text>` compiles only the tests whose name holds the text. Use it in the
  release modes, where compiling them all takes minutes; in Debug, `--` is enough.
- The cache keeps every test binary (~850 MB each). `tools/gate` drops all but the newest four.
- Tests run in 16 processes (`-Dshards`), each test alone in its process.
- SPRack's Python extension (`_core`) always builds ReleaseSafe and never incrementally. It
  costs ~40 s once and then comes from the cache.
- `zig build test` hands the tests the Python bundle it installed. A test binary you start by hand
  reads it from `SCHEMIFY_SPRACK`.
- `test-cli` needs the dev verbs: pass `-Ddev-cli=true` in a release mode.
