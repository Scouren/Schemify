//! The usage texts: `USAGE`, the dev build's `DEV_USAGE`, and the per-verb texts of `plugin` and
//! `pack`. The `tools` lines are `toolcenter.listing.USAGE`.

const std = @import("std");

/// The help text: `--help` on stdout, and after every usage error on stderr.
pub const USAGE =
    \\usage: schemify [--project <dir>] [--clean | -u <init.lua>] <command> [args]
    \\       schemify --version
    \\
    \\commands:
    \\  edit [<project-dir>|<cell-file>]
    \\                                       open the editor; `edit` may be left out
    \\  fmt [--check] <file>...              rewrite files in canonical form
    \\  merge-driver <O> <A> <B> [<path>]    VCS merge driver (writes the result to A)
    \\  diff <A> <B>                         record-level semantic diff of two files
    \\  check <cell> [--config C] [--corner K]
    \\                                       report violations (exit 1 on errors)
    \\  site <project-dir> -o <dir>          draw every schematic into a web page (static files)
    \\  pack sync|update|restore|clean|status
    \\                                       manage the user packages of init.lua
    \\  pack mirror <index-url> <out-dir> <base-url>
    \\                                       copy the store index and its packages for an
    \\                                       air-gapped site; print the policy lines for it
    \\  plugin new <plugin|theme> <name> [--lang python|rust|c|zig|go|odin|as] | check [<dir>]
    \\       | preview [<dir>] | publish [<dir>] [--base <url>] [--index <checkout>]
    \\                                       author a store listing: scaffold, lint it as the index
    \\                                       does, preview its store page (installs nothing), write
    \\                                       its index entry and open the pull request
    \\  mcp [--setup] [<project-dir>]        the open window's tools for your own agent (Claude
    \\                                       Code, Codex, OpenCode), which starts this on stdio;
    \\                                       --setup writes the project's files that tell them
    \\  tools [--markdown | <name>]          the agent tools, read only (--markdown:
    \\                                       docs/spec/tools.md)
    \\
    \\--project <dir> makes <dir> (holding schemify.lua) the project of every file named,
    \\instead of the nearest one above each file.
    \\--clean skips init.lua and user packages; -u runs another init file.
    \\
;

/// The dev build's extra commands (build option `dev_cli`); never printed by a release.
pub const DEV_USAGE =
    \\dev-build commands:
    \\  netlist <cell> [--dialect D] [--config C] [--corner K] [--set VAR=EXPR]...
    \\          [-o FILE] [--allow-errors] [--python] [--grammar G.spgrammar]
    \\                                       write the netlist (dialects: ngspice espice xyce
++ " ltspice\n" ++
    \\                                       hspice cdl spectre verilog; default: as for run);
    \\                                       --python writes it as a Python deck that writes the
    \\                                       dialect (or the grammar G) when run
    \\  check <cell> [--config C] [--corner K]
    \\  tree <cell|bench> [--config C]... [--json]
    \\                                       the hierarchy, each node's selected impl, and count_va:
    \\                                       the Verilog-A nodes still selected (a view per config)
    \\  annotate <cell> <extracted.spice> [--impl I] [--subckt S] [--config C] [--dry-run]
    \\                                       add an extracted netlist as impl I (pex) of the cell,
    \\                                       pins checked by name, and config C (post) selecting it
    \\                                       to every bench that reaches the cell
    \\  run <bench> [--config C]... [--corner K]... [--sweep S]... [--mc M] [--set VAR=EXPR]...
    \\          [--jobs N] [--dialect D]     simulate a .shbench and print outputs and specs
    \\                                       (D: ngspice espice xyce ltspice spectre hspice;
++ " default: the\n" ++
    \\                                       PDK's simulator, schemify.opt.simulator, an
++ " installed one\n" ++
    \\                                       (espice first), else espice)
    \\  agent-stats <chat>                   what a chat cost, from the telemetry file beside its
    \\                                       .json (or that .stats.jsonl file)
    \\  rpc [--listen <socket>]              JSON-RPC command stream on stdio, or on a local socket
    \\                                       (a socket path, or 127.0.0.1:<port>)
    \\
;

/// `schemify plugin`'s usage (stderr, exit 2).
pub const PLUGIN =
    \\usage: schemify plugin new <plugin|theme> <name> [--lang python|rust|c|zig|go|odin|as]
++ " [--sdk <dir|url>] [--publisher <org>]\n" ++
    \\       schemify plugin check [<dir>]
    \\       schemify plugin preview [<dir>] [--print]
    \\       schemify plugin publish [<dir>] [--base <url>] [--git <url>] [--index <checkout>]
    \\       schemify plugin pack [<dir>] [--out <dir>] [--version <x.y.z>]
    \\
;

/// `schemify pack mirror`'s usage (stderr, exit 2).
pub const MIRROR = "usage: schemify pack mirror <index-url> <out-dir> <base-url>\n";
