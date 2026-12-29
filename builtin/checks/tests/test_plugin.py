"""Checks of the layout checks plugin: `python3 -I builtin/checks/tests/test_plugin.py` from the
repository root. The DRC case runs the real KLayout when one is found (KLAYOUT names it, else
`klayout` on PATH) on tests/fixtures/layout/dp_synth.gds with a two-rule script; without one it
checks the command line only."""
import os
import json
import subprocess
from pathlib import Path
import shutil
import sys
import tempfile

sys.dont_write_bytecode = True
sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "src"))
import plugin  # noqa: E402

DRC = """source($input)
report("fixture", $report)
input(1, 0).width(5.um).output("m1.w", "layer 1 narrower than 5 um")
input(1, 0).width(0.01.um).output("m1.tiny", "layer 1 narrower than 10 nm")
"""


def refused(fn, needle):
    try:
        fn()
    except plugin.Bad as e:
        assert needle in str(e), str(e)
        return
    raise AssertionError("not refused: " + needle)


def geometry(klayout):
    """Equivalent rotated arrays at different DBUs, plus an overlapping moved rectangle."""
    with tempfile.TemporaryDirectory() as project:
        rel = ".schemify/reviews/" + "a" * 32
        work = Path(project, rel)
        work.mkdir(parents=True)
        script = work / "fixture.py"
        script.write_text("""
import pya, os
for name, factor in (("before", 1), ("after", 2)):
    lay = pya.Layout()
    lay.dbu = 0.002 / factor
    top, tile = lay.create_cell("TOP"), lay.create_cell("TILE")
    common, moved = lay.layer(5, 1), lay.layer(42, 7)
    tile.shapes(common).insert(pya.Box(0, 0, 20*factor, 40*factor))
    trans = pya.Trans(1, True, 200*factor, 200*factor)
    top.insert(pya.CellInstArray(tile.cell_index(), trans, pya.Vector(100*factor, 0),
                                 pya.Vector(0, 100*factor), 2, 2))
    x = 0 if name == "before" else 40
    top.shapes(moved).insert(pya.Box(x*factor, 0, (x+100)*factor, 40*factor))
    lay.write(os.path.join(target, name + ".gds"))
""")
        subprocess.run([klayout, "-b", "-r", str(script), "-rd", "target=" + str(work)], check=True)
        inputs = {n: (work / n).read_bytes() for n in ("before.gds", "after.gds")}
        job = {"job": rel, "programs": {"klayout": {"path": klayout}}}
        assert plugin.compare(job, project) == {"compared": True}
        result = json.loads((work / "geometry.json").read_text())
        assert result["dbu"] == 0.001, result
        assert [r["layer"] for r in result["layers"]] == [[42, 7]], result
        row = result["layers"][0]
        for key, x in (("removed", 0), ("added", 200)):
            assert {tuple(p) for poly in row[key] for p in poly} == {
                (x, 0), (x + 80, 0), (x + 80, 80), (x, 80)}, row
        assert all((work / n).read_bytes() == contents for n, contents in inputs.items())
        for mode in ("identical", "new"):
            (work / "geometry.json").unlink()
            if mode == "identical":
                (work / "before.gds").write_bytes(inputs["after.gds"])
            else:
                (work / "before.gds").unlink()
            plugin.compare(job, project)
            layers = json.loads((work / "geometry.json").read_text())["layers"]
            if mode == "identical":
                assert layers == []
            else:
                assert len(layers) == 2 and all(row["added"] and not row["removed"] for row in layers)
        print("ok: KLayout GDS comparison, transformed arrays, units, additions and removals")


def gpurify(root, req):
    """GPurify's exit code is the verdict; a skipped rule is no pass."""
    exe = os.path.join(root, "gpurify")

    def check(said, code, stage="drc", **more):
        with open(exe, "w") as f:
            f.write("#!/bin/sh\nprintf '%s\\n' \"$*\" >&2\ncat <<'X'\n" + said + "\nX\nexit " + str(code) + "\n")
        os.chmod(exe, 0o755)
        return plugin.check(dict(req, tool="gpurify", stage=stage, deck=None, carried="sky130",
                                 programs={"gpurify": {"path": exe}}, **more), root)

    ran = '{"violations": [], "runs": [{"rule": "m1.1", "outcome": "ran"}]}'
    ok = check(ran, 0)
    assert ok["clean"] is True and ok["tool"] == "gpurify", ok
    assert "--deck sky130 --format json" in plugin.read(os.path.join(root, ok["log"])), ok
    bad = check('{"violations": [{"rule": "m1.1", "severity": "error", "at": {"unit": "nm", "x": 50.0, '
                '"y": 500.0}}, {"rule": "w", "severity": "warning"}], "runs": []}', 1)
    assert bad["clean"] is False and bad["by_rule"] == {"m1.1": 1}, bad
    assert bad["markers"] == [{"rule": "m1.1", "box_nm": [0, 450, 100, 550]}], bad
    skipped = check(ran.replace('"ran"', '"skipped:empty_layer"'), 1)
    assert skipped["clean"] is None and "m1.1" in skipped["why"], skipped
    pex = check(".subckt dp a b\nC1 a b 2f\n.ends", 0, stage="pex")
    assert pex["caps"]["coupling"] == 1 and pex["netlist"].endswith("dp.gpurify.spice"), pex
    refused(lambda: plugin.check(dict(req, tool="gpurify", deck=None, pdk="x"), root), "No DRC deck is set, and the kit x has none for GPurify")
    print("ok: GPurify")


def own_programs(root, req):
    """A program of the person's own: its arguments, its report, and never a pass on a guess."""
    exe = os.path.join(root, "mydrc")

    def check(script, stage="drc", args="{gds} -c {cell} -o {report}", **more):
        with open(exe, "w") as f:
            f.write("#!/bin/sh\n" + script)
        os.chmod(exe, 0o755)
        row = {"path": exe, "host": "", "args": {stage: args}}
        return plugin.check(dict(req, tool="mydrc", stage=stage, deck=None, programs={"mydrc": row},
                                 **more), root)

    bad = check("""printf '{"clean": false, "by_rule": {"m1.w": 3}}' > "$5"; echo "$1 $3" """)
    assert bad["clean"] is False and bad["by_rule"] == {"m1.w": 3} and bad["tool"] == "mydrc", bad
    assert plugin.read(os.path.join(root, bad["log"])).strip().endswith("dp.gds dp"), bad
    assert check("""printf '{"clean": true, "by_rule": {}}' > "$5" """)["clean"] is True
    svrf = check("echo 'RULECHECK m1.w ....... TOTAL Result Count = 2 (2)' > $5")
    assert svrf["clean"] is False and svrf["markers_total"] == 2, svrf
    silent = check("exit 0")
    assert silent["clean"] is None and "wrote no {report}" in silent["why"], silent
    assert check("echo fine > $5")["clean"] is None  # a report nobody reads is no pass
    broke = check("""printf '{"clean": true}' > "$5"; exit 3""")
    assert broke["clean"] is None and "exited 3" in broke["why"], broke
    refused(lambda: check("exit 0", args="{gds} {deck}"), "wants a deck for DRC")
    refused(lambda: check("exit 0", args="{gdsii}"), "{gdsii} is none of")
    refused(lambda: check("exit 0", stage="lvs"), "LVS needs the cell's netlist")
    print("ok: the person's own programs")


def main():
    root = os.path.realpath(tempfile.mkdtemp())
    os.makedirs(os.path.join(root, ".schemify/tools/layout/dp"))
    shutil.copy("tests/fixtures/layout/dp_synth.gds", os.path.join(root, ".schemify/tools/layout/dp/dp.gds"))
    with open(os.path.join(root, "drc.drc"), "w") as f:
        f.write(DRC)
    req = {"tool": "klayout", "stage": "drc", "layout": ".schemify/tools/layout/dp/dp.gds",
           "top": "dp", "deck": "drc.drc"}

    # The command line: script, input, report, top cell; LVS adds the netlists.
    argv = plugin.klayout_command("kl", "s.lvs", "lvs", "/g.gds", "dp", "/r.lvsdb", "/n.spice", "/w")
    assert argv[:4] == ["kl", "-b", "-r", "s.lvs"], argv
    for arg in ("input=/g.gds", "report=/r.lvsdb", "topcell=dp", "schematic=/n.spice",
                "target_netlist=/w/dp_extracted.cir"):
        assert arg in argv, (arg, argv)

    # Refusals name the fix: another program, a missing PEX or ERC script, a path outside.
    refused(lambda: plugin.check(dict(req, tool="spice"), root), "add it with schemify.tool")
    refused(lambda: plugin.check(dict(req, tool="klayout", stage="pex", deck=None, kit_dir=root), root),
            "KLayout has no extractor of its own")
    refused(lambda: plugin.check(dict(req, tool="magic", stage="erc"), root), "klayout, gpurify, calibre can")
    refused(lambda: plugin.check(dict(req, tool="klayout", stage="erc", deck=None, kit_dir=root), root),
            "No ERC deck is set. Choose one in Settings, Layout: ERC, Deck.")
    refused(lambda: plugin.check(dict(req, tool="calibre"), root), "calibre runs on a licensed host")
    refused(lambda: plugin.check(dict(req, tool="calibre", deck=None, host="h", pdk="kit"), root),
            "No Calibre DRC deck is set, and the kit kit has none")
    caps = plugin.caps_of("C1 a b 2f\nC2 a 0 1.5f\nC3 a vss 1e-15\n")
    assert (caps["coupling"], caps["ground"]) == (1, 2), caps
    assert abs(caps["coupling_f"] - 2e-15) < 1e-20 and abs(caps["ground_f"] - 2.5e-15) < 1e-20, caps
    cmd = plugin.remote_command("/s.csh", "lvs", "deck/x.cal")
    assert cmd.startswith('source "/s.csh" >& /dev/null ; sh -c \'') and "mktemp -d" in cmd, cmd
    assert "!" not in cmd and cmd.count("'") == 2, cmd  # csh: no history, one quoted sh script
    refused(lambda: plugin.remote_command("", "drc", "it's"), "may not hold quotes")
    refused(lambda: plugin.inside(root, "../x.gds", "layout"), "outside the project")
    assert plugin.lvs_verdict("INFO : Congratulations! Netlists match.") is True
    assert plugin.lvs_verdict("ERROR : Netlists don't match") is False
    assert plugin.lvs_verdict("nothing here") is None
    # Netgen 1.5: "Netlists match" is of the devices; the pins and the sizes have their say after it.
    devices = "Netlists match uniquely.\nCell pin lists are equivalent.\n\nFinal result: "
    for said, want in (("Circuits match uniquely.\n", True), ("Circuits match with 2 symmetries.\n", True),
                       ("Circuits match uniquely.\nProperty errors were found.\n", False),
                       ("Circuits match uniquely with port errors.\n", False),
                       ("Top level cell failed pin matching.\n", False), ("Netlists do not match.\n", False),
                       ("Verify:  cell inv has no elements and/or nodes.  Not checked.\n", None)):
        assert plugin.lvs_verdict(devices + said) is want, said

    # KLayout pairs pins by the wiring: here the layout's d and s are swapped, then g has no label.
    db = ("#%%lvsdb-klayout\nJ(\n W(inv)\n X(inv\n  N(1 I(s)\n  )\n%s )\n)\nH(\n X(INV\n  P(1 I(D))\n  P(2 I(G))\n"
          "  P(3 I(S))\n )\n)\nZ(\n X(inv INV 1\n  Z(\n   N(1 1 1)\n%s  )\n )\n)\n")
    s, g, d = "  P(1 I(s))\n", "  P(2 I(g))\n", "  P(3 I(d))\n"
    pairs = "   P(0 0 1)\n   P(1 1 1)\n   P(2 2 1)\n"
    assert plugin.lvsdb_pins(db % (d + g + s, pairs), "inv") == []
    assert plugin.lvsdb_pins(db % (s + g + d, pairs), "inv") == [
        "pin D is labelled s in the layout", "pin S is labelled d in the layout"]
    assert plugin.lvsdb_pins(db % (d + s, "   P(0 0 1)\n   P(() 1 1)\n   P(1 2 1)\n"), "inv") == [
        "pin G is not in the layout"]
    ground = db.replace(" W(inv)\n", " W(inv)\n G(l2 s)\n")  # the script's own name for the substrate
    assert plugin.lvsdb_pins(ground % (s + g + d, pairs), "inv") == ["pin S is labelled d in the layout"]
    lone = ("J(\n X(inv\n  N(1 I(Y))\n  D(1 D$NMOS NMOS\n   E(W 0.081)\n   E(AS 0.002)\n   T(D 1)\n  )\n )\n)\n"
            "H(\n X(INV\n  N(4 I(%s))\n  D(7 NMOS\n   I(MN)\n   E(W %s)\n   E(AS 0)\n   T(D 4)\n  )\n )\n)\n"
            "Z(\n X(inv INV X\n  Z(\n   D(() 7 0)\n   D(1 () 0)\n  )\n )\n)\n")
    assert plugin.lvsdb_differences(lone % ("Y", "0.054"), "inv") == [
        "MN (NMOS): W is 0.054 µm in the schematic and 0.081 µm in the layout"]
    assert plugin.lvsdb_differences(lone % ("Z", "0.081"), "inv") == [
        "MN (NMOS): D is on net Z in the schematic and on Y in the layout"]
    assert plugin.lvsdb_differences(lone.replace("D(7 NMOS", "D(7 PMOS") % ("Y", "1"), "inv") == [
        "MN (PMOS) is not in the layout", "the layout has a NMOS that the schematic has not"]
    paired = lone.replace("   D(() 7 0)\n   D(1 () 0)\n", "   D(1 7 W)\n") % ("Y", "0.054")
    assert plugin.lvsdb_differences(paired, "inv") == [
        "MN (NMOS): W is 0.054 µm in the schematic and 0.081 µm in the layout"]
    assert plugin.lvsdb_differences(paired.replace("1 7 W", "1 7 1"), "inv") == []
    assert plugin.lvsdb_differences("", "inv") == []
    assert plugin.lvsdb_pins("", "inv") is None and plugin.lvsdb_pins(db % (s, pairs), "nand") is None

    # SKY130's KLayout script gets cards of the kinds and sizes it compares, and the switches to read
    # them; any other script gets the netlist as it is.
    kit, own = "sky130_fd_pr__", ".subckt dp a b\nX1 a b dp2 w=1\n.ends\n"
    for card, want in (("XM1 d g s b %snfet_01v8 L=0.15 W=1\n+ nf=2 m=3", "MM1 d g s b %snfet_01v8 L=0.15 W=1  nf=2 m=3"),
                       ("xsw d g s b %sspecial_nfet_01v8 w=1 l=1", "Msw d g s b %snfet_01v8 w=1 l=1"),
                       ("XC1 a b %scap_mim_m3_1 W=2 L=3 m=4", "CC1 a b %smodel__cap_mim A=24 P=40"),
                       ("XC1 a b %scap_mim_m3_1 W=wide L=3", "XC1 a b %scap_mim_m3_1 W=wide L=3"),
                       ("XD1 a b %sdiode_pd2nw_05v5 area=1.5e+13 perim=16000000", "DD1 a b %sdiode_pd2nw_05v5 A=15 P=16"),
                       ("XR1 a b s %sres_xhigh_po_0p35 L=2 mult=1 m=1", "RR1 a b s %sres_xhigh_po_0p35 L=2 mult=1 m=1"),
                       ("XQ1 c b e %spnp_05v5_W3p40L3p40 m=8", "QQ1 c b e %spnp_05v5_W3p40L3p40 NE=8")):
        assert plugin.sky130_cards(own + card % kit + "\n") == own + want % kit + "\n", card
    kl, net = os.path.join(root, "kl"), {"netlist": "x.net", "programs": {"klayout": {"path": os.path.join(root, "kl")}}}
    for name, text in (("kl", "#!/bin/sh\necho \"$*\"\n"), ("x.net", "XC1 a b sky130_fd_pr__cap_mim_m3_1 W=1 L=1\n"),
                       ("a.lvs", "if $convert_subckts\n"), ("b.lvs", "schematic($schematic)\n")):
        with open(os.path.join(root, name), "w") as f:
            f.write(text)
    os.chmod(kl, 0o755)
    for deck, there in (("a.lvs", True), ("b.lvs", False)):
        said = plugin.read(os.path.join(root, plugin.check(dict(req, stage="lvs", deck=deck, **net), root)["log"]))
        assert ("scale=true" in said) is there and ("schematic=%s/x.net" % os.path.realpath(root) in said) is not there, said
    assert "\nCC1" in "\n" + plugin.read(os.path.join(root, ".schemify/tools/lvs/dp/work/dp.klayout.spice"))

    # The top cell reaches Tcl and file names: name characters only.
    refused(lambda: plugin.check(dict(req, top="dp; exec sh"), root), "is not a cell name")
    refused(lambda: plugin.check(dict(req, top="dp\n"), root), "is not a cell name")
    # LVS facts: open nets of the extraction, property errors; absent when not looked at.
    cir = os.path.join(root, "x.spice")

    def facts(verdict, bad, text, compared=True):
        with open(cir, "w") as f:
            f.write(text)
        return plugin.lvs_facts(verdict, bad, compared, cir)

    amp = ".subckt amp in out vss\nM1 out mid vss vss n w=1u\n+ l=1u\n%s\nX1 in out cell m=1\n.ends\n"
    assert facts(True, False, amp % "C3 mid 0 1f") == {"property_errors": False, "opens": ["amp/mid"]}
    assert facts(True, True, amp % "R9 mid vss 1k") == {"property_errors": True, "opens": []}
    assert facts(False, False, amp % "R9 mid vss 1k") == {"opens": []}
    assert facts(False, False, "* empty\n") == {} and plugin.lvs_facts(None, False, True, root + "/no") == {}
    assert facts(True, False, amp % "R9 mid vss 1k", compared=False) == {"opens": []}
    assert plugin.traces_properties("", " Trace Property mn w w 0\n")
    assert not plugin.traces_properties("// TRACE PROPERTY mn w w 0\n", "")
    lvs = os.path.join(root, "kit", "x.lvs")
    os.makedirs(os.path.join(root, "kit", "rule_decks"))
    for name, text, want in (("x.lvs", "compare\n", True), ("y.rb", "# fine\n", True),
                             ("rule_decks/z.lvs", 'ignore_parameter("NPN_1", "AE")\n', True),
                             ("rule_decks/z.lvs", 'ignore_parameter("NPN_1", "AE")\nignore_parameter("nmos", "w")\n', False),
                             ("rule_decks/z.lvs", 'ignore_parameter(name, "w")\n', False)):
        with open(os.path.join(root, "kit", name), "w") as f:
            f.write(text)
        assert plugin.compares_properties(lvs, "M1 d g s b NMOS w=1") is want, text
    assert not plugin.compares_properties(os.path.join(root, "kit", "none.lvs"), "")

    # Markers: the first boxes of a rule, um to nm; another cell's and nonsense are left out.
    db = os.path.join(root, "x.lyrdb")
    item = "<item><category>'%s'</category><cell>%s</cell><values><value>%s</value></values></item>"
    values = ["box: (1,2;3,4.5)", "edge-pair: (0,0;0,1)|(0.14,0;0.14,1)", "polygon: (-1,0;0,2;1e0,-3)",
              "edge: (1e300,0;0,1)", "text: 'x'"] + ["box: (0,0;1,1)"] * 9
    with open(db, "w") as f:
        f.write("<report-database><items>%s%s</items></report-database>" % (
            item % ("m1", "other", values[0]), "".join(item % ("m1", "dp", v) for v in values)))
    marks = plugin.lyrdb_markers(db, "dp")
    assert [m["box_nm"] for m in marks] == [[1000, 2000, 3000, 4500], [0, 0, 140, 1000],
            [-1000, -3000, 1000, 2000], [0, 0, 1000, 1000], [0, 0, 1000, 1000]], marks
    got = []
    for line in ("a (b.1)\t-1.4,2,3,4", "a\tx,2,3,4", "a\t1,2,3", "a\t1e300,0,1,1", "a\tnan,0,1,1"):
        plugin.magic_box(got, line)
    assert got == [{"rule": "a (b.1)", "box_nm": [-1, 2, 3, 4]}], got

    gpurify(root, req)
    own_programs(root, req)

    klayout = os.environ.get("KLAYOUT") or shutil.which("klayout")
    if not klayout:
        print("klayout not found: the command line was checked, the DRC run was skipped")
        return
    got = plugin.check(dict(req, programs={"klayout": {"path": klayout, "host": ""}}), root)
    assert got["clean"] is False, got
    assert got["by_rule"].get("m1.w", 0) > 0 and "m1.tiny" not in got["by_rule"], got
    assert got["report"] == ".schemify/tools/drc/dp/reports/dp.lyrdb", got
    at = [m["box_nm"] for m in got["markers"]]
    assert len(at) == plugin.AT_MAX and all(b[0] <= b[2] and b[1] <= b[3] for b in at), got
    assert all(min(b[2] - b[0], b[3] - b[1]) < 5000 for b in at), at
    print("ok: KLayout DRC", got["by_rule"])
    geometry(klayout)


if __name__ == "__main__":
    main()
