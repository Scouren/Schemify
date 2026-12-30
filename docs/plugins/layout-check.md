# Layout through capability providers

The core's layout rows keep what only the core knows (blocks, gates, the cell's netlist, the
person's program rows, evidence, recomputes). The programs and the layout code run in
packages that declare they **provide a capability**. Core names no plugin. The built-in
provider is the [Checks](https://github.com/Scouren/Checks) plugin (prefix `checks`, started with the app
like cktImg; Python standard library only). A store package can
provide a capability instead. With no provider, every row below answers `no package provides
<capability>: install one from the store`.

The checks plugin runs every tool the same way: find the program, take the check's deck from the
person's step row, else the kit's own under `<kit>/libs.tech/<tool>/`, run it unchanged, and read back
only the tool's own report (verdict, counts, the report and log paths).

| tool | drc | lvs | erc | pex |
|---|---|---|---|---|
| `klayout` | `klayout -b -r <script>` (`.lyrdb`) | its LVS script (verdict from the log) | a script, if one exists | only a named script |
| `magic` | the kit's magicrc, `drc listall why` | extraction, then `netgen -batch lvs` with the kit's setup.tcl | refused | extraction with resistance and coupling |
| `gpurify` | the step's deck, else the one it carries for the kit; a rule it skipped is no pass | the same | the same | the same |
| `calibre` | `calibre -drc -hier` | `calibre -lvs -hier` | the ERC deck in DRC mode | `-lvs`, then `-xrc` |
| `pegasus`, `assura`, `icv`, or your own | the arguments its row gives for the check | the same | the same | the same |

Your own program is a `schemify.tool(name, {...})` row of your `init.lua`; the Layout page writes it. It
says the program, or an ssh host to run it on, and per check the arguments, with `{gds}`, `{cell}`,
`{netlist}`, `{deck}`, `{report}`, `{reports}` and `{work}` filled in (` && ` starts it again with the next
part). Its report is read when it is one the plugin knows (`read_report`); an exit code alone is never a pass.

An LVS is clean only when the devices, their sizes and the pins of the top cell match. With Magic, a label on two pieces
that do not touch is a mismatch too: its netlist joins them by name, so Netgen cannot see it. KLayout matches the wiring
alone, so the plugin compares the pins' names itself, from the database the script writes to `$report`
(all but the substrate's, which the script names). A comparison that
found no device in the layout, or wrote no such database, gives no verdict. SKY130's KLayout script reads the cards the
kit's symbols write (`XM1 d g s b sky130_fd_pr__nfet_01v8 L=0.15 W=1`) only with `convert_subckts=true scale=true`, which
the plugin gives it, and its capacitors, diodes and bipolars only by area, perimeter and emitters: the plugin gives it a
copy of the netlist with those (`work/<cell>.klayout.spice`). GPurify's LVS does not look at the pins'
names.

A check a tool cannot run is refused, naming the tools that can. KLayout scripts get `-rd
input=<gds> -rd report=<out> -rd topcell=<top> -rd top_cell=<top>`, DRC also `feol=true
beol=true offgrid=true` (sky130's runset skips those rule groups otherwise), LVS also
`schematic=<netlist> target_netlist=<file>`. Calibre gets a wrapper rule file (the layout,
source and report statements) that INCLUDEs the person's deck; the GDS, the netlist and a
local deck with its directory go up as one ustar archive over `ssh -o BatchMode=yes` (the
person's own ssh config and connections) into a `mktemp -d` directory. The host's login shell
sources the step's `setup` script, then one `sh -c` script runs the rest, so csh never parses
it. A deck's own layout, source and report statements are left out of its copy there (the
wrapper names those), the reports come back the same way, and the directory is removed. A deck
path that is not on this machine is the host's own and never leaves it. The checks child sees
`~/.ssh` read only (the app adds it to the sandbox, never the home directory), `SSH_AUTH_SOCK`
and the network. A project's PDK is often a link in its `kits/`: the child reads what such a link points
to, but no home, no directory around the project and nothing hidden in the home (`.volare` and `.ciel`
excepted).

### The step rows

`schemify.step(check, {tool = ..., deck = ..., host = ..., setup = ...})` (check: drc, lvs,
erc, pex) is the one source of what runs, per user or per trusted project (project over
user). The core sends `tool`, `deck`, `host` and `setup` of the row in each `layout.check`
request; `layout.drc|lvs|erc|pex` also take a `tool` argument that names the program for one
call.

Secular has no tools of its own: it is `rla` in the app's Python plus a skill, and the agent draws a
layout by writing an rla script and running it with `python.run` (its `schemify/config/skill.md`). The
script's GDS reaches the project through `python.run`'s `stage` list (to
`.schemify/tools/layout/<block>/<cell>.gds`, where the checks read it), written when the person accepts.

## Capabilities

A package tool row (`runs plugin`) says `provides <capability>`. The core owns the fixed list
(`toolcenter/row.zig` `CAPABILITIES`); an unknown name, a provider that does not run a plugin,
two tools of one package for one capability, and a second package for a taken one are refused
at load (`Dynamic.add`), the last naming both tools. The provider is also an ordinary package
row (its own effect and ask); the core row that calls it keeps its own effect, admission, ask
and Ask-mode, so a provider cannot lower them. `Dynamic.provider(cap)` finds it, and answers
null for a name that is no capability.

| capability | called by | arguments | answer |
|---|---|---|---|
| `layout.check` | `layout.drc`, `layout.erc`, `layout.lvs`, `layout.pex` (a task) | `tool` (its word), `stage` (drc, erc, lvs, pex), `layout` (project GDS), `top`, `netlist`? (LVS reference), `pdk`?, `kit_dir`?, `deck`?, `host`?, `setup`?, `programs`? | the result object below |
| `layout.view` | `layout.open` | `layout`, `top`, `markers`? (a project `.lyrdb`), `nets`? (mark their labels), `report`? (the open check's own: a `.lyrdb` or `.lvsdb`), `pdk`?, `kit_dir`? | `{opened, markers, marked}`, or `{opened, already}` for a window that shows just that |

There is no generation capability and no generator starter: drawing a layout is the agent's
rla script, not a core row.

## Reviewing geometry

A staged GDS file has a **Review geometry** button. It opens the cell's Layout view beside what is
shown, with removed area in red and added area in green for each changed layer/datatype. **Close
review** returns to the saved layout; the chat stays where it is. For direct GDS edits, open the
cell's Layout view (**Layout** on the strip over the canvas), choose **Compare › Capture baseline**,
save the edited GDS and choose **Compare › Compare with baseline**. The baseline lasts for the editor
session.

The `layout.compare` provider runs the local KLayout on snapshot copies of the two files. It
compares filled area recursively from each file’s single top cell, on a common database grid.
Each view shows the bounds of the change in micrometres. Labels, properties, device connectivity
and verification results are outside this comparison. Opening the review leaves the staged file
available for Accept or Reject.

## Which program runs a check

One function decides, for the Layout page, the menus, the window's checks and the agent's
(`layout/setup.zig`): the person's step row's program, else the first installed one that can run the check and
has rules in the project's kit, else the first installed one that can run it. Installed means a store
install, a program on `PATH`, or a path or ssh host in the person's program rows. With none the row says
so and the provider is never asked.

`programs` is `{<program>: {path, host}}` from the person's program rows (`config.programs`):
a path of their own, or an ssh host. The provider runs the program there.

## Evidence

The core keeps the check's answer at `.schemify/tools/<check>/<block>/result.json`
(`layout/evidence.zig`) and the readers (`layout/report.zig`, behind `recompute.drc|lvs|coupling`,
`layout.report`, the Layout view) read only that:

```
clean          true | false | null   null: no verdict, `why` says why
by_rule        {rule id: violations}          (drc, erc)
markers        [{rule, layer, box_nm}], markers_total   box_nm: x0, y0, x1, y1 in nm; 5 a rule are kept
mismatches     [text]                         (lvs)
opens          [net]                          (lvs; absent: not checked)
property_errors  true | false                 (lvs; absent: not compared)
caps, conly_caps  {coupling, ground, coupling_f, ground_f}   (pex: rc+coupling, capacitance only)
netlist        project path of the pex extraction
report, log    project paths of the program's own
tool           the program that ran
why            text
```

The core adds the hashes of the GDS and, for an LVS, of the netlist the check started on
(`gds_sha256`, `netlist_sha256`). The checks read the block's GDS at
`.schemify/tools/layout/<block>/<stem>.gds`. A result of another GDS is stale, and so is an LVS in the
window once the schematic's netlist is another one.

An LVS of KLayout names what differs from the database its script writes: `MN (NMOS_RVT): W is 0.054 µm
in the schematic and 0.081 µm in the layout`.

## What the agent reads

The rows an agent reads (`layout.drc|lvs|pex`, `layout.report`): a rule with its count and boxes
(um), a mismatch by its two sides (Netgen's two-column lines; any other line is `text`), and, of a
SPICE extraction up to 1 MiB, the ten nets with most capacitance and the ten pairs that couple most.

## Drawn over a foundry cell

`layout/foundry.zig` looks at the GDS a DRC starts on: a diffusion, tap, poly or contact shape of the
block that adds area inside the devices of a placed cell the kit ships is one more rule of the result
(`drawn over foundry cell <name>`), so the check fails whatever the deck says. The core stamps it as
`over_foundry`, like the hash; a provider that sends that member is refused. Only kits that list their
cells (`libs.ref/<library>/maglef` or `mag`) and whose layers `layout/tech.zig` knows are looked at:
`foundry_checked` says whether this one was.

## LVS facts and the GDS stamp

An LVS answer also carries `opens` (the open nets of the extracted netlist; `[]` when it was read
and has none) and `property_errors` (bool), each only when the tool really checked it. One that is
absent leaves gate G4 open. The core stamps the stored result with `gds_sha256`, the hash of the GDS
when the check started; a provider never sends that field (the answer is refused).
