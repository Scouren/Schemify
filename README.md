# Schemify

A schematic editor and simulation front end for analog design, with your own coding agent working in it.

![A common-source stage after a run, its operating point on the schematic, and Claude Code asked for its gain](docs/window.png)

- **Draw** schematics with xschem's keys. Designs are plain text files that diff and merge.
- **Simulate** with ngspice, Xyce, VACASK, LTspice, HSPICE, Spectre or a program of your own, here or on a server
  over ssh. Currents, gm/Id and voltages come back onto the schematic; specs are checked per corner.
  A run goes on when you close the window or lose the server; open the project again to read its results and logs.
- **Install** SKY130, GF180MCU, SG13G2, FreePDK45 or ASAP7 with a click, or point at the kit you have.
- **Check** layouts with KLayout, Magic, netgen, GPurify, Calibre, Pegasus, Assura, ICV or your own tool.
- **Show** an xschem or Virtuoso design as a web page, [from its own GitHub repository](docs/site.md): you keep your
  editor, and nobody installs anything to look.
- **Ask** Claude Code, Codex, OpenCode or Antigravity, signed in as you are. It reads circuits as netlists, stages
  changes on the canvas for you to accept, simulates, and reads which spec fails and by how much.
- **Extend** it with plugins, simulators, layout tools and themes from the Marketplace, or [your own](docs/plugins/README.md).

There is no account, no server and no telemetry.

## Install

The app in this repository has no release yet. Build it in the Nix dev shell, which brings everything it needs:

```sh
git clone --recurse-submodules https://github.com/Scouren/Schemify.git
cd Schemify
nix develop
zig build run            # the window
zig build --release      # a release build in zig-out/
```

[Schemify 1.0.0](https://github.com/Scouren/Schemify/releases/tag/v1.0.0) is the earlier app, ready to run on Linux, macOS and
Windows. With Homebrew: `brew tap scouren/schemify https://github.com/Scouren/Schemify`, then `brew install schemify`.

A new window opens on an empty sheet that says what to do first. `schemify <folder or cell file>` opens a project;
`schemify --help` lists what runs without a window (`check`, `diff`, `fmt`, `pack`, and in dev builds `netlist` and
`run`).

A folder with a `schemify.lua` is a project; without one it is the folder's cells alone:

```lua
return {
  libs = {
    { name = "ip", path = "../ip" },                               -- or git and rev, or url and sha256
    { name = "sky130_fd_pr", path = ".schemify/pdks/sky130/..." }, -- a kit you picked in the Marketplace
  },
  set = { PDK_ROOT = "kits/sky130" },                              -- what ${PDK_ROOT} stands for
}
```

Schemify edits the rows of a kit itself and leaves the rest as you wrote it. For completion in your
editor, of this file and of your `init.lua`, name the folder `share/schemify/lua` of the installation in your Lua
language server's `workspace.library`. A `schemify.project` of before still opens.

## Your own agent

Install one of these, sign in to it, and pick it in the agent pane (Ctrl+Shift+L):

| Agent | Sign in with | With an API key | Speaks |
|---|---|---|---|
| [Claude Code](https://claude.com/claude-code) | `claude auth login` | `claude auth login --console`, `ANTHROPIC_API_KEY`, or its `settings.json` | its `stream-json` mode |
| [Codex](https://developers.openai.com/codex) | `codex login` | `printenv OPENAI_API_KEY \| codex login --with-api-key` | `codex app-server` |
| [OpenCode](https://opencode.ai) | `opencode auth login` | the same | the Agent Client Protocol |
| [Antigravity](https://antigravity.google) | `agy login` | | the Agent Client Protocol |

The pill under the message box picks the agent, one of the models it offers you, and how hard it thinks. Of Claude
Code's `~/.claude/settings.json` Schemify hands on what signs it in (`apiKeyHelper`, the clouds' refresh commands and
`env`, so Bedrock, Vertex or a proxy work as in your terminal); your hooks and allowed commands stay out.

- **What is left of your plan** stands beside it ("57% left"): of the limit that is nearest, and a click lists them
  all. With an API key there is no plan, and nothing stands there. Claude Code and Codex say it.
- **Another account, or an API key in place of your plan**: the last row of that pill's list opens the sign-in.
- **`/`** lists Schemify's own commands, your skills, your plugins, and what your agent has itself (Claude Code's
  `/dataviz` and `/code-review`, Codex's skills). Your skills are in `~/.config/schemify/skills`, `~/.agents/skills` and
  `~/.claude/skills`.

Schemify starts the program you installed, unchanged, and keeps no password or key. The program keeps the
conversation: a chat you open again goes on where it was. What it may do:

- It changes a design only by staging: you see the change on the canvas and as a card, and accept it.
- Its own tools (a shell, a file edit) ask you in the pane. *Ask* mode lets it read only.
- Settings, *Agent's tools*, says what it does freely and what it asks you first. A line `allow`, `ask` or `deny` and a
  tool's name ([`docs/spec/tools.md`](docs/spec/tools.md)) in `~/.local/state/schemify/prompt/tools.rules` changes that;
  a project's `.schemify/rules/tools.rules` can only make it stricter.
- In a private or NDA project only a program that can be kept from its own tools is started (Claude Code,
  OpenCode), and no picture leaves.
- A program that runs files a project brings (hooks, plugins) is not started in a project you do not trust.

Another program that speaks the Agent Client Protocol is a row in
[`src/entity/agent/agents.zig`](src/entity/agent/agents.zig).

The same tools work for an agent you run in a terminal, on the design that is open in the window. Once per project:

```sh
schemify mcp --setup      # writes .mcp.json, .claude/settings.json, .codex/config.toml, opencode.json, .agents/mcp_config.json
```

Then open the project in Schemify and start your agent in its folder. The files also keep Claude Code and OpenCode
from editing design files behind the window's back; the other two have no such rule. A file you already have is left
alone, and what to add to it is printed. An organisation's `agent off` policy keeps the tools closed.

## Your own simulator, layout tool or kit

The Marketplace (third icon on the left) has a page for each. *Add your own* takes a program's path or an ssh host, and
which dialect it speaks or a grammar file; it writes one line of your `init.lua`:

```lua
schemify.sim("lab", { path = "/opt/lab/bin/sim", grammar = "ngspice", args = { "-b", "{netlist}" }, raw = { "out.raw" } })
schemify.tool("mydrc", { path = "/opt/mydrc", drc = "{gds} --top {cell} -o {report}" })
```

A company's packages, and the pages they add, are in [`docs/plugins/company.md`](docs/plugins/company.md);
writing one starts with `schemify plugin new`.

## Developing

| | |
|---|---|
| `zig build --watch -fincremental` | the window, rebuilt in under a second on every save |
| `zig build test -- entity.doc.` | the tests whose name holds a text; none: all of them |
| `zig build test-cli` | the command line, case by case |
| `tools/gate pre-commit`, `tools/gate merge` | what to run before a commit; what CI runs |
| [`AGENTS.md`](AGENTS.md) | which build to use when, and what no config shows |
| [`docs/dev/architecture.md`](docs/dev/architecture.md) | how the code is laid out, and its rules |
| [`docs/plugins/`](docs/plugins/README.md) | how packages plug in |
| [`docs/spec/tools.md`](docs/spec/tools.md) | every tool the agent has (generated) |

### Following an agent session

A dev build can start the in-app agent with a prompt and write its whole session to a file, so a script or another
agent can follow it live:

```sh
SCHEMIFY_DEV_PROMPT="Create a Miller op-amp in this project" \
SCHEMIFY_DEV_LOG=.local/run/chat.log \
zig-out/bin/schemify edit examples/asap7

tail -F .local/run/chat.log
```

`SCHEMIFY_DEV_PROMPT` is sent once, as your first message; it spends the plan you are signed in with. What the agent is
told is in the repository: [`src/entity/agent/instructions.md`](src/entity/agent/instructions.md), the tools'
[descriptions](src/entity/toolcenter/tools.lua), and what a message carries beside your words
(`framing` in [`src/interactor/agent/thread.zig`](src/interactor/agent/thread.zig)). A change to a tool's text changes
the frozen catalogue: bless it with `SCHEMIFY_BLESS=1 zig build test -- interactor.harness.`.

[`src/interactor/harness/data/evals/live.py`](src/interactor/harness/data/evals/live.py) plays the design tasks with the
agent you have and scores them.

### Releasing

```sh
tools/owner/release build --interop <schemify-interop>   # archive, SHA256SUMS, packages in dist/
tools/owner/release publish --manifest update-stable.txt # uploads; needs the manifest signed offline
```

The archive holds `schemify`, `schemify-interop` (PDK downloads, xschem and Virtuoso exchange; found on `PATH`),
`LICENSE` and `python/`. Python 3.10+ with `venv` and `pip` is a run-time dependency. The header of `tools/owner/release` has
the rest; [`docs/plugins/store.md`](docs/plugins/store.md) is how the package index is published.

## License

MIT: see [`LICENSE`](LICENSE).
