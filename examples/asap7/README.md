# ASAP7 example

Every device of the ASAP7 7 nm predictive PDK (r1p7) as a Schemify symbol, simulated in ngspice
through Schemify, with KLayout DRC on the OpenROAD std-cell layouts.

## Devices

The PDK's models (`models/hspice/7nm_{TT,FF,SS}_160803.pm`, BSIM-CMG level 72) define eight
FinFETs. Each is a symbol in the `asap7` library (`kit/lib/asap7/<cell>.shprim`), drawn as
`core:nmos4`/`core:pmos4`, sized by `nfin` (fins per finger), `nf` and `m`. The gate length is
the cards' fixed 21 nm.

| cell | used in |
|---|---|
| `asap7:nmos_rvt`, `asap7:pmos_rvt` | `inv_rvt`, `ro5`, `id_vgs_{n,p}mos_rvt` |
| `asap7:nmos_lvt`, `asap7:pmos_lvt` | `inv_lvt`, `id_vgs_{n,p}mos_lvt` |
| `asap7:nmos_slvt`, `asap7:pmos_slvt` | `inv_slvt`, `id_vgs_{n,p}mos_slvt` |
| `asap7:nmos_sram`, `asap7:pmos_sram` | `inv_sram`, `id_vgs_{n,p}mos_sram` |

`tech:nmos` and `tech:pmos` map to rvt (`core`) and lvt (`lvt`) through `kit/tech.map`, which
turns the class width into fins (`nfin = ceil(w / nf / 70.5n)`): `inv_tech` is `inv_rvt`
drawn in technology classes, `w = 211.5n` giving 3 fins.

## Files

- `inv_{rvt,lvt,slvt,sram}.shcomp`: an inverter per flavour, 3 fins per device (an INVx1's).
- `inv_tech.shcomp`: the same inverter in `tech:` classes.
- `ro5.shcomp`: a five-stage ring oscillator of `inv_rvt`.
- `id_vgs_<device>.shbench`: Id-Vgs of one fin at |Vds| = 0.7 V, `ion` at |Vgs| = 0.7 V,
  `ioff` at Vgs = 0, corners `tt ff ss`.
- `inv_vtc.shbench`: the four inverters' switching thresholds at VDD = 0.7 V.
- `ro5_tran.shbench`: the ring's frequency and stage delay.
- `ota5t.shcomp`: the main circuit, a five-transistor OTA (nmos_rvt pair, pmos_rvt mirror
  load, 2:1 tail mirror from IBIAS) with two views: `sch` (the transistors) and `beh` (a
  Verilog-A model fitted to `sch`). A third, `pex`, is the extracted layout (below; an open
  stand-in extraction).
- `ota5t_ac.shbench`, `ota5t_tran.shbench`, `ota5t_dc.shbench`: open-loop AC, a follower's
  step response and a follower's DC sweep, each with configs `sch`, `beh` and `pex`.
- `gmid.chars`: GmIdW records for the eight devices (`gmid.characterize`).
- `kit/`: the Schemify-authored kit files, a copy of what the PDK store writes for
  `pdk.install asap7 local kits/asap7` (`lib/`, `tech.map`, `models/corners.lib`;
  `zig build test -- interactor.pdk.` checks they match), the DRC deck wrapper
  `kit/klayout/asap7_drc.rb` and `kit/init.lua` (the layout-check step).

No PDK file is in this directory. The kit is read where it is.

## Setup

Link the PDK and the OpenROAD-flow-scripts ASAP7 platform into `kits/` (git-ignored):

```sh
ln -s ~/pdks/asap7_pdk_r1p7 kits/asap7                     # git 58d72c9 of asap7_pdk_r1p7
ln -s <ORFS>/flow/platforms/asap7 kits/orfs-asap7          # asap7.lydrc, std-cell GDS
```

Install the kit for this project: in the store's PDKs tab pick asap7, *Point at an existing
PDK_ROOT* with `kits/asap7` (the path must be project-relative for this family), Save. The
install clones the BSIM-CMG Verilog-A (dwarning/VA-Models at 6099b4e) into
`.schemify/pdks/asap7/local/va/` and derives the corner cards for ngspice's OSDI there.
`schemify.project` already names that install (`lib asap7`, `lib tech map`, `PDK_ROOT`,
`PDK_MODELS`), as `pdk.use asap7 local` writes it.

Runs compile `bsimcmg.va` with OpenVAF (`openvaf` or `openvaf-r` on `PATH`).

## Simulation

```sh
schemify run id_vgs_nmos_rvt.shbench --dialect ngspice --corner tt --corner ff --corner ss
```

ngspice 44.2, OpenVAF-Reloaded 24.0.2, BSIM-CMG 111.2.1 (VA-Models), one fin, drain at
0.7 V (pmos -0.7 V), 2026-11-30:

| device | Ion tt (uA) | Ion ff | Ion ss | Ioff tt (pA) | Ion/Ioff tt |
|---|---|---|---|---|---|
| nmos_slvt | 48.5 | 61.9 | 38.4 | 1324 | 3.7e4 |
| nmos_lvt | 42.8 | 54.7 | 33.7 | 135 | 3.2e5 |
| nmos_rvt | 35.3 | 45.5 | 27.6 | 17.1 | 2.1e6 |
| nmos_sram | 26.1 | 33.8 | 20.2 | 5.6 | 4.6e6 |
| pmos_slvt | 43.7 | 57.2 | 33.7 | 1872 | 2.3e4 |
| pmos_lvt | 38.0 | 49.8 | 29.1 | 181 | 2.1e5 |
| pmos_rvt | 31.0 | 40.9 | 23.6 | 18.7 | 1.7e6 |
| pmos_sram | 25.3 | 33.5 | 19.2 | 4.3 | 5.8e6 |

Each step from sram to rvt, lvt and slvt raises Ion by 13 to 35 % and Ioff by 3x to 10x;
ff and ss move Ion by about +30 % and -23 %. Inverter switching thresholds (tt): lvt 0.337 V,
rvt 0.348 V, slvt 0.332 V, sram 0.374 V. The unloaded RVT ring runs at 32.9 GHz tt (37.2 ff, 28.5 ss),
3.0 ps per stage.

gm/Id: GmIdW characterizes all eight devices from `gmid.chars` (about 50 s); 100 uA at
gm/Id = 10 takes 12 fins for every nmos flavour and 15 to 18 for the pmos ones. It needs
SpiceRack's BSIM-CMG module in `BSIMCMG_OSDI` (`nix build deps/sprack#bsimcmg-osdi`) and
the kit in `ASAP7_ROOT`.

## The OTA in three views

VDD 0.7 V, IBIAS 10 uA (15.9 uA in the tail: the 21 nm mirror does not copy 2:1), 5 fF load,
tt. Each bench runs every view in one run, one job per config:

```sh
schemify run ota5t_ac.shbench --dialect ngspice --config sch --config beh --config pex
```

The `beh` model (`body beh` in `ota5t.shcomp`, module `ota5t`, card `ota5t_beh`) is a
transconductor `itail*tanh(gm*vid/itail)` into `ro` and `cout` around the quiescent output
`vout0`, with soft output limits `vol`/`voh` and a resistor standing in for the bias diode.
Its defaults come from the `sch` view: gm = 165 uS and ro = 1/(gds2 + gds4) = 117.8 k from
the operating point (M2, M4), itail = 15.9 uA, vout0 = 0.3385 V, cout = 0.32 fF from the
unity-gain frequency with the 5 fF load, vol/voh from the follower sweep.

| bench | metric | sch | beh | pex | beh vs sch | pex vs sch |
|---|---|---|---|---|---|---|
| ac | DC gain (dB) | 25.59 | 25.77 | 25.59 | +0.7 % | 0.0 % |
| ac | unity-gain frequency (GHz) | 4.936 | 4.934 | 4.637 | 0.0 % | -6.0 % |
| ac | phase margin (deg) | 89.7 | 93.0 | 85.7 | +3.6 % | -4.4 % |
| tran | rising slew (V/ns) | 2.381 | 2.242 | 2.002 | -5.8 % | -15.9 % |
| tran | 1 % settling (ps) | 137.2 | 148.2 | 140.2 | +8.0 % | +2.2 % |
| tran | follower output, 0.5 V in (V) | 0.4909 | 0.4921 | 0.4909 | +0.2 % | 0.0 % |
| dc | offset at 0.45 V (mV) | -5.41 | -5.46 | -5.41 | -0.9 % | 0.0 % |
| dc | lowest output (V) | 0.0576 | 0.0576 | 0.0578 | 0.0 % | +0.4 % |
| dc | highest output (V) | 0.6226 | 0.6235 | 0.6226 | +0.1 % | 0.0 % |

The extracted view is slower where wiring capacitance matters (2.6 fF to ground over 8 nets,
0.24 fF on OUT and 0.60 fF on the mirror node, plus 0.074 fF of net-to-net coupling, the
largest mirror-OUT and mirror-VDD) and equal at DC, as it should be: the stand-in extraction
adds no resistance. The editor's Simulate (no selection) runs all three configs in one run.

The agent's `results.read` puts a run's configs side by side under `compare`: per output
and corner, each config's value and its difference from the first config of the run.

`pex` comes from the layout: Secular's rla draws the OTA (`builtin/secular/lib`,
`PYTHONPATH=python python3 examples/asap7/ota5t.py <out>`), placed at
`.schemify/tools/layout/ota5t/ota5t.gds`; the layout checks give DRC clean (ORFS deck), LVS
clean against `schemify netlist ota5t.shcomp --dialect cdl` (stand-in), and the PEX stand-in's
netlist, which `schemify annotate ota5t.shcomp <netlist> --impl pex --config pex` made the
cell's `impl pex spice` (its body; each bench keeps `config pex`).

An extracted netlist uses the kit's BSIM-CMG cards but reaches no asap7 cell, and only a
reached asap7 cell makes the netlist load `bsimcmg.osdi`; so each OTA bench holds `MOSDI`, a
one-fin nmos_rvt with all four terminals at 0 V (no current), which loads it in every config.

## Layout checks

DRC runs KLayout on OpenROAD-flow-scripts' `asap7.lydrc` (BSD-2) through the layout checks
plugin (`checks.run`), with the step in `kit/init.lua`:

```lua
schemify.step("drc", { tool = "klayout", deck = "kit/klayout/asap7_drc.rb" })
```

The wrapper maps the plugin's `-rd input/report/topcell` onto the deck's `$in_gds` and
`$report_file`, and cuts a GDS with several top cells (a std-cell library) down to the named
one, which the deck needs.

Results (KLayout 0.30.14, 2026-11-30), one cell at a time, all 848 cells of ORFS's four
7.5-track libraries (`asap7sc7p5t_28_{L,R,SL,SRAM}_220121a.gds`, 212 each; the four give the
same counts):

- Clean: `TAPCELL_ASAP7_75t_*` and `FILLER_ASAP7_75t_*` only.
- `ACTIVE.LUP.1` (2 markers) on 208 of 212 cells: active area with no tap within the latch-up
  distance. Expected: taps are separate cells (`TAPCELL`), placed beside logic in a row.
- Known deck/library disagreements, per library: `V0.S.1` 13 cells, `LIG.S.4-5` 10, the
  deck's M1.S.2 check (written with a blank rule name, so it shows as `"  "`) 9, `V1.S.4` 5,
  `LIG.LISD.S.7` 2 (TIEHI, TIELO), `LIG.SDT.S.8` 1, `GATE.ACTIVE.S.4` 1 (AO211x2); the
  half-width filler `FILLERxp5` breaks `FIN.W.2`, `WELL.W.1` and the select widths, which a
  neighbour cell completes.
- A deliberately bad cell (INVx1 plus a 10 nm M1 strip and two M1 shapes 6 nm apart) adds
  `M1.W.1` and `M1.S.1` to INVx1's two latch-up markers.

LVS and PEX: OPEN STAND-INS, APPROXIMATE. The official path is the ASU Calibre package
(`calibre/ruledirs/lvs/lvsRules_calibre_asap7.rul`, `calibre/ruledirs/rcx/rcxControl_calibre_asap7.rul`),
which the GitHub kit does not ship (its `calibre/` holds README stubs; the decks come from
asap.asu.edu). Once it replaces `kits/asap7/calibre/`, point the lvs and pex steps at it (the
Calibre lines are in `kit/init.lua`, commented): no code change. Until then:

- `kit/klayout/asap7_lvs.lvs`: KLayout LVS. FinFETs are extracted from the layers
  (`asap7_layers.rb`: a gate finger over ACTIVE; class from NSELECT/PSELECT and the
  SLVT/LVT/SRAMVT layers; fins = gate width over ACTIVE / 27 nm; bulk not extracted) and
  compared, as devices and connectivity, with Schemify's own CDL of the cell
  (`schemify netlist <cell> --dialect cdl`) or a plain CDL. INVx1 matches both its CDL and
  Schemify's `inv_rvt`; a wrong fin count, a wrong threshold flavour or a swapped net does not.
- `kit/klayout/asap7_pex.lvs`: the extracted FinFETs as BSIM-CMG instances plus capacitors.
  Coupling between nets: facing edges on one level within 54 nm as parallel plates, and
  overlaps between adjacent levels, with k = 2.5 (assumed: the ASAP7 paper names a low-k
  dielectric but no value) and thicknesses from its 2:1 metal and via aspect ratios on 18 nm
  lines (36 nm; 48 nm for M4). Ground: interconnect length on LISD, LIG and M1 to M4 times
  the per-length capacitance of the OpenROAD-flow-scripts ASAP7 platform (`setRC.tcl`,
  fF/um: M2 0.1845, M3 0.1540, M4 0.1894; M1, LISD and LIG take M2's, as its M1 entry is a
  placeholder), less the net's coupling. No resistance.

ERC: no stand-in. The step stays unset, so `layout.erc` refuses and says why.
