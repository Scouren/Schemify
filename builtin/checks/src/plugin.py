"""Schemify's layout checks plugin: DRC, LVS, ERC and PEX with the person's own tools.

  checks.run   layout.check   one check of a block's GDS with KLayout, Magic (+ Netgen) or Calibre
  checks.view  layout.view    KLayout's editor on a GDS with the kit's layer properties and markers

Every tool runs the same way: find the program, take the check's deck from the person's step row
(`schemify.step(check, {tool, deck, host, setup})`, sent as `tool`, `deck`, `host`, `setup`), else
the kit's own under `<kit>/libs.tech/<tool>/`, run it unchanged, and read back only the tool's own
report: the verdict, the counts, and where the report and log are. Nothing is converted between
tools, and no other library is imported (stdlib only).

  klayout  local    drc, lvs, erc (a script); pex only with a script the person names
  magic    local    drc (the kit's magicrc), lvs (extraction, then Netgen with the kit's setup.tcl),
                    pex (extraction with resistance and coupling capacitance)
  calibre  ssh host drc, lvs, erc, pex (xrc): GDS, netlist and deck go up as one tar, the reports
                    come back the same way, the host's directory is removed

  gpurify  local    drc, lvs, erc, pex with the step's deck, else the one it carries for the kit
                    (`carried`); a rule it skipped is no pass
  others   local    a program of the person's (`schemify.tool`) or a licensed one Schemify only
           or host  knows how to start: the arguments its row gives for the check, with {gds}, {cell},
                    {netlist}, {deck}, {report}, {reports} and {work} filled in; ` && ` starts it
                    again with the next part. On a host the project is at the same path. Its report is
                    read when it is one of `read_report`; an exit code alone is never a pass

The answer is the evidence object of docs/plugins/layout-check.md; the core writes it. One JSON
object per line on stdin and stdout, as pyshim forwards them; requests run in order.
"""
import glob
import io
import json
import os
import re
import shlex
import shutil
import subprocess
import sys
import tarfile
import time
import tempfile
import xml.etree.ElementTree as ET

TIMEOUT_S = 1740  # one check, all its programs: under the host's own limit of 1800 s
LINE_MAX = 64 << 10
CHECKS = ("drc", "lvs", "erc", "pex")
# What each tool can do, for the refusal of a check it cannot (KLayout PEX: a named script only).
CAN = {"klayout": ("drc", "lvs", "erc", "pex"), "magic": ("drc", "lvs", "pex"),
       "gpurify": ("drc", "lvs", "erc", "pex"), "calibre": ("drc", "lvs", "erc", "pex")}
# The kit's KLayout scripts, first hit wins ({kit} is the kit's name), under libs.tech/klayout/.
KLAYOUT_SCRIPTS = {
    "drc": ["drc/{kit}_mr.drc", "drc/{kit}.drc", "drc/{kit}.lydrc", "tech/drc/{kit}_mr.drc",
            "tech/drc/{kit}.drc", "drc/*.drc", "drc/*.lydrc", "tech/drc/*.drc"],
    "lvs": ["lvs/{kit}.lvs", "lvs/*.lvs", "lvs/*.lylvs", "tech/lvs/*.lvs"],
    "erc": ["erc/{kit}.drc", "erc/*.drc", "erc/*.lydrc"],
    "pex": [],
}
# The kit's Calibre decks, under libs.tech/calibre/ (most kits ship none: the person names one).
CALIBRE_DECKS = {"drc": ["drc/*", "*drc*"], "lvs": ["lvs/*", "*lvs*"], "erc": ["erc/*", "*erc*"],
                 "pex": ["xrc/*", "rcx/*", "pex/*", "*xrc*", "*rcx*"]}
DEADLINE = 0.0  # when the running check ends (time.monotonic)
AT_MAX = 5  # boxes kept of one rule
MARKERS_MAX = 150  # boxes of one answer (it is one line of at most LINE_MAX bytes)
UPLOAD_MAX = 64 << 20  # bytes of a local deck directory sent to a Calibre host


class Bad(Exception):
    """A refusal the caller reads."""


# ---- shared ---------------------------------------------------------------------------------

def inside(root, rel, what):
    """Project file `rel` as an absolute path; Bad when it climbs out of the project."""
    real = os.path.realpath(os.path.join(root, rel))
    if os.path.commonpath([real, root]) != root:
        raise Bad("%s: %s is outside the project" % (what, rel))
    return real


def top_of(args, gds):
    """The top cell: it goes into Tcl scripts, rule files and file names, so only name characters."""
    top = args.get("top") or os.path.splitext(os.path.basename(gds))[0]
    if not re.fullmatch(r"[A-Za-z0-9_$.]+", top) or top.strip(".") == "":
        raise Bad("top: %r is not a cell name (letters, digits, _, $ and .)" % top)
    return top


def kit_dir(args):
    """The kit's directory: the core's `kit_dir`, else $PDK_ROOT/<pdk>; "" when unknown."""
    if args.get("kit_dir"):
        return args["kit_dir"]
    root, pdk = os.environ.get("PDK_ROOT", ""), args.get("pdk", "")
    return os.path.join(root, pdk) if root and pdk else ""


def kit_file(args, tool, patterns):
    """The first of `patterns` (with {kit}) under <kit>/libs.tech/<tool>/, or ""."""
    kit = kit_dir(args)
    name = os.path.basename(kit.rstrip("/"))
    for pattern in patterns if kit else []:
        hits = sorted(glob.glob(os.path.join(kit, "libs.tech", tool, pattern.format(kit=name))))
        hits = [h for h in hits if os.path.isfile(h)]
        if hits:
            return hits[0]
    return ""


def no_deck(job, what, tool=None):
    """The refusal of a check without a rule file: where a person names one."""
    kit = job["kit_name"]
    has = "" if kit == "(none)" else ", and the kit %s has none for %s" % (kit, tool or job["tool"])
    return Bad("No %s is set%s. Choose one in Settings, Layout: %s, Deck." % (what, has, job["stage"].upper()))


def local_program(args, word):
    """The program `word` here: the person's row path, else `word` on PATH; Bad naming the fix."""
    row = (args.get("programs") or {}).get(word) or {}
    path = row.get("path") or shutil.which(word)
    if not path or not os.path.isfile(path):
        raise Bad("%s is not installed: install it from the store (Layout tab) or name its path "
                  "in a program row" % word)
    return path


def left():
    """The seconds this check still has."""
    return max(DEADLINE - time.monotonic(), 1)


def run(argv, cwd, log, env=None, out=None):
    """Runs `argv` in `cwd`, stdout and stderr to `log` (stdout to the file `out` when named); its
    exit code (Bad past the check's time)."""
    with open(log, "w", encoding="utf-8", errors="replace") as f, open(out or os.devnull, "w") as o:
        try:
            return subprocess.run(argv, cwd=cwd, stdout=o if out else f, stderr=subprocess.STDOUT if not out else f,
                                  stdin=subprocess.DEVNULL, timeout=left(), env=env).returncode
        except subprocess.TimeoutExpired:
            raise Bad("%s was stopped: the check ran past %d s (log: %s)" % (argv[0], TIMEOUT_S, log))


def read(path):
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            return f.read()
    except OSError:
        return ""


def tail(text, n=8):
    return [l for l in text.splitlines() if l.strip()][-n:]


def errors_of(text):
    """What a KLayout log says went wrong: its error lines with what follows them, else its end."""
    lines = [l.rstrip() for l in text.splitlines() if l.strip()]
    at = [i for i, l in enumerate(lines) if l.lstrip().startswith("ERROR")]
    return (lines[at[0]:] if at else lines)[-8:]


def lumped(caps):
    """The capacitance-only reference of an extraction: every cap to ground (no coupling)."""
    return {"coupling": 0, "ground": caps["coupling"] + caps["ground"], "coupling_f": 0.0,
            "ground_f": caps["coupling_f"] + caps["ground_f"]}


def caps_of(spice):
    """{coupling, ground, coupling_f, ground_f} of a netlist's C cards: a card to ground (`0`,
    or a node named like a ground or substrate) is ground, any other is coupling."""
    # ponytail: ground by node name (0, gnd*, vss*, vsubs, sub); a kit naming its substrate
    # otherwise counts its caps as coupling. Upgrade: take the substrate name from the deck.
    out = {"coupling": 0, "ground": 0, "coupling_f": 0.0, "ground_f": 0.0}
    scale = {"f": 1e-15, "p": 1e-12, "n": 1e-9, "u": 1e-6, "a": 1e-18, "m": 1e-3}
    for line in spice.splitlines():
        w = line.split()
        if len(w) < 4 or not w[0][:1] in ("C", "c"):
            continue
        m = re.match(r"^([0-9.eE+-]+)([fpnuam]?)", w[3])
        if not m:
            continue
        try:
            value = float(m.group(1)) * scale.get(m.group(2).lower(), 1.0)
        except ValueError:
            continue
        ground = any(n == "0" or re.match(r"(?i)^(gnd|vss|vsubs|sub)", n) for n in w[1:3])
        key = "ground" if ground else "coupling"
        out[key] += 1
        out[key + "_f"] += value
    return out


NODES = dict.fromkeys("rcldvibfh", 2) | dict.fromkeys("qj", 3) | dict.fromkeys("meg", 4)


def forget(path):
    """Removes an earlier run's extraction: a run that writes none leaves the opens unknown."""
    if os.path.isfile(path):
        os.remove(path)


def open_nets(path):
    """The open nets of the extracted netlist at `path`, "subckt/net": no port of its subcircuit
    and fewer than two terminals that are not capacitors (layout/spice.zig openNets). None when
    there is no netlist with a device to look at."""
    cards = []
    for line in read(path).splitlines():
        line = re.split(r"[$;](?=\s|$)|(?<=\s)[$;]", line)[0].strip()
        if line.startswith("+") and cards:
            cards[-1] += line[1:].split()
        elif line and not line.startswith("*"):
            cards.append(line.split())
    out, scope, ports, seen, devices = [], "", set(), {}, 0

    def flush():
        out.extend("%s/%s" % (scope, n) for n, k in seen.items() if k < 2 and n not in ports
                   and not re.fullmatch(r"(0|gnd|sub|vsub|substrate)!*", n))
        seen.clear()

    for w in cards:
        head = w[0].lower()
        if head in (".subckt", ".ends"):
            flush()
            opens = head == ".subckt"
            scope = w[1] if opens and len(w) > 1 else ""
            ports = {p.lower() for p in w[2:] if "=" not in p} if opens else set()
        elif head[0] != ".":
            bare = next((k for k, x in enumerate(w[1:]) if "=" in x), len(w) - 1)
            nodes = w[1:1 + (bare - 1 if head[0] == "x" else NODES.get(head[0], 0))]
            devices += bool(nodes)
            for n in nodes:
                seen[n.lower()] = seen.get(n.lower(), 0) + (head[0] != "c")
    flush()
    return sorted(out) if devices else None


# What turns KLayout's comparison of W, L and the like off or changes it (for the one device it names,
# if any), and a script part that lies outside the script's own directory (so it is not read here).
UNCOMPARED = re.compile(r"""ignore_parameter(?:\(\s*["']([^"']+)["'])?|disable_parameter|equal_parameters"""
                        r"|EqualDeviceParameters|%include\s+(?:/|\S*\.\.)")


def compares_properties(script, netlist):
    """Whether the KLayout LVS script compares the properties of the devices in `netlist` (its text):
    its default, unless it or a script beside it changes that. One too big to look through does not
    count as comparing."""
    texts = [read(script)]
    for base, _, names in os.walk(os.path.dirname(script)):
        texts += [read(os.path.join(base, n)) for n in names
                  if n.endswith((".lvs", ".lylvs", ".rb", ".lym"))][:501]
        if len(texts) > 500:
            return False
    off = [m.group(1) for t in texts for m in UNCOMPARED.finditer(t)]
    return bool(texts[0]) and not any(name is None or name.lower() in netlist.lower() for name in off)


def traces_properties(*texts):
    """Whether a Calibre report or deck states a TRACE PROPERTY: without one none is compared."""
    return any(re.search(r"(?im)^\s*TRACE\s+PROPERTY\b", t) for t in texts)


def lvs_facts(verdict, bad_properties, compared, netlist):
    """What G4 also asks of an LVS run: `property_errors` (true when the report names them, false
    on a match that `compared` them) and `opens` of the extracted netlist. One not looked at is
    absent, and the gate stays open."""
    facts = {}
    if bad_properties or (verdict and compared):
        facts["property_errors"] = bool(bad_properties)
    opens = open_nets(netlist)
    if opens is not None:
        facts["opens"] = opens[:500]
    return facts


# ---- KLayout ------------------------------------------------------------------------------

def klayout_command(klayout, path, stage, gds, top, report, netlist, work):
    """KLayout's batch command line for one check."""
    # The variables the kits' runsets read, under each spelling in use: sky130 (input, report,
    # topcell, top_cell), OpenROAD-flow-scripts (in_gds, report_file).
    argv = [klayout, "-b", "-r", path, "-rd", "input=" + gds, "-rd", "in_gds=" + gds,
            "-rd", "report=" + report, "-rd", "report_file=" + report,
            "-rd", "topcell=" + top, "-rd", "top_cell=" + top]
    # The kits' DRC runsets skip whole rule groups unless asked (sky130A_mr.drc: feol, beol,
    # offgrid); a script that does not read a variable ignores it.
    if stage in ("drc", "erc"):
        argv += ["-rd", "feol=true", "-rd", "beol=true", "-rd", "offgrid=true"]
    if stage == "lvs":
        argv += ["-rd", "schematic=" + netlist,
                 "-rd", "target_netlist=" + os.path.join(work, top + "_extracted.cir")]
    return argv


# SKY130's KLayout LVS script reads a subcircuit card as a device and a size as µm only when asked,
# and merges the netlist's parallel devices, as it does the layout's, only when asked too.
SKY130_LVS = ["-rd", "convert_subckts=true", "-rd", "scale=true", "-rd", "schematic_simplify=true"]


def sky130_cards(text):
    """Netlist `text` with its SKY130 devices as the kit's KLayout LVS script knows them. The kit's
    symbols write subcircuits (`XC1 a b sky130_fd_pr__cap_mim_m3_1 W=2 L=2 m=1`); the script takes
    the device's kind from the letter after the X, whatever the model, and compares the area and
    perimeter of a capacitor or a diode and the emitters of a bipolar, which it does not find in
    `W`, `L`, `area`, `perim` and `m`. A size that is no number leaves its card as it is: no match."""
    kinds = (("fet", "M"), ("_res_", "R"), ("diode", "D"), ("pnp", "Q"), ("npn", "Q"), ("cap", "C"))
    renamed = {"special_nfet_01v8": "nfet_01v8", "cap_mim_m3_1": "model__cap_mim",
               "cap_mim_m3_2": "model__cap_mim_m4"}

    def card(m):
        name, nets, model, rest = m.groups()
        kind = next((k for part, k in kinds if part in "_" + model.lower()), None)
        p = {k.lower(): v for k, v in re.findall(r"(\w+)\s*=\s*(\S+)", rest)}
        try:
            n = float(p.get("m", 1))
            if kind == "C" and "w" in p:
                w, l = float(p["w"]), float(p["l"])
                rest = " A=%.12g P=%.12g" % (n * w * l, n * 2 * (w + l))
            elif kind == "D":  # the kit's are µm² times 1e12 and µm times 1e6
                rest = " A=%.12g P=%.12g" % (n * float(p["area"]) / 1e12, n * float(p["perim"]) / 1e6)
            elif kind == "Q":
                rest = " NE=%.12g" % (n * float(p.get("ne", 1)))
        except (KeyError, ValueError):
            return m.group(0)
        model = renamed.get(model.lower(), model)
        return "%s%s %s sky130_fd_pr__%s%s" % (kind, name, nets, model, rest) if kind else m.group(0)

    return re.sub(r"(?im)^x(\S+) +(.*?) +sky130_fd_pr__(\S+)(.*)$", card, re.sub(r"\n\+", " ", text))


def lyrdb_counts(path):
    """{category: items} of a KLayout report database."""
    counts = {}
    for item in ET.parse(path).getroot().iter("item"):
        cat = (item.findtext("category") or "?").strip().strip("'")
        counts[cat] = counts.get(cat, 0) + 1
    return counts


def lyrdb_markers(path, top):
    """The first boxes of each category of a KLayout report database, as the evidence's markers (nm):
    each item's hull. Only items of the top cell: an item of another one is in that cell's
    coordinates (ponytail: follow the cells' references for a hierarchical deck)."""
    out, seen = [], {}
    for item in ET.parse(path).getroot().iter("item"):
        cat = (item.findtext("category") or "?").strip().strip("'")
        if len(out) >= MARKERS_MAX or seen.get(cat, 0) >= AT_MAX:
            continue
        if (item.findtext("cell") or top).strip() != top:
            continue
        # box: (x,y;x,y), polygon: (x,y;...), edge: (x,y;x,y), edge-pair: (x,y;x,y)|(x,y;x,y)
        text = " ".join(v.text or "" for v in item.iter("value"))
        pts = re.findall(r"(-?[\d.]+(?:e[-+]?\d+)?),(-?[\d.]+(?:e[-+]?\d+)?)", text)
        try:
            box = hull([(float(x) * 1000, float(y) * 1000) for x, y in pts])
        except ValueError:
            continue
        if box:
            seen[cat] = seen.get(cat, 0) + 1
            out.append({"rule": cat, "box_nm": box})
    return out


def hull(points):
    """The bounding box of `points` (nm) in whole nm, or None for none of them or an absurd one."""
    if not points or not all(abs(v) < 2e9 for p in points for v in p):
        return None
    xs, ys = [p[0] for p in points], [p[1] for p in points]
    return [round(min(xs)), round(min(ys)), round(max(xs)), round(max(ys))]


def lvs_verdict(log_text):
    """True when a log says the netlists match, False when it says they differ, else None. Netgen
    says "Netlists match" of a cell's devices alone: whether the pins matched is in its last
    `Final result`, and that sizes differ in a line of its own."""
    low = log_text.lower()
    final = re.findall(r"(?m)^final result:\s*(.*)$", low)
    if final and "not checked" not in final[-1]:
        return (final[-1].startswith("circuits match") and "error" not in final[-1]
                and "property errors were found" not in low)
    if final:  # a side without devices: only its pins were looked at
        return None
    if ("don't match" in low or "do not match" in low or "netlists don't" in low
            or "netlists do not" in low):
        return False
    if "netlists match" in low or "congratulations" in low or "circuits match uniquely" in low:
        return True
    return None


def lvsdb_pins(text, top):
    """What is wrong with the pins of cell `top` in KLayout's LVS database `text`: its comparer calls
    a match by the wiring alone, and only notes a pin that has another name or is not there. A net
    the script names itself (`connect_global`: the substrate) says nothing of its label, so it is
    left out. None when the database has no comparison of the cell."""
    def cell(section):
        block = re.search(r"(?ms)^%s\($(.*?)^\)$" % section, text)
        rows = block and re.search(r"(?msi)^ X\('?%s'?(?=[\s)])(.*?)^ \)$" % re.escape(top), block.group(1))
        return rows and rows.group(1)

    drawn, wanted, pairs = cell("J"), cell("H"), cell("Z")
    if drawn is None or wanted is None or pairs is None:
        return None
    named = r"(?m)^  P\(\d+(?: I\('?([^)']*)'?\))?\)"
    drawn, wanted = re.findall(named, drawn), re.findall(named, wanted)
    own = {n.lower() for n in re.findall(r"(?m)^ G\(\S+ '?([^)']+)'?\)", text)}
    bad, seen = [], set()
    for a, b in re.findall(r"(?m)^   P\((\d+|\(\)) (\d+|\(\))", pairs):
        if b == "()":
            continue  # a label the netlist has no pin for
        seen.add(int(b))
        want = wanted[int(b)]
        if a == "()":
            bad.append("pin %s is not in the layout" % want)
        elif not own.union([want.lower()]) & set(drawn[int(a)].lower().split(",")):
            bad.append("pin %s is labelled %s in the layout" % (want, drawn[int(a)] or "nothing"))
    return bad + ["pin %s is not in the layout" % n for i, n in enumerate(wanted) if i not in seen]


def lvsdb_tree(text):
    """KLayout's LVS database `text` as nested lists: `X(a 'b c' Y(1))` is `["X", "a", "b c", ["Y", "1"]]`."""
    root = ["", []]
    stack = [root[1]]
    for m in re.finditer(r"([^\s()']*)\(|\)|'((?:[^'\\\\]|\\\\.)*)'|([^\s()']+)", re.sub(r"(?m)^#.*$", "", text)):
        if m.group(0) == ")":
            if len(stack) > 1:
                stack.pop()
        elif m.group(0).endswith("(") and m.group(1) is not None:
            node = [m.group(1)]
            stack[-1].append(node)
            stack.append(node)
        else:
            stack[-1].append(m.group(2) if m.group(2) is not None else m.group(3))
    return root[1]


def lvsdb_differences(text, top):
    """What the devices of cell `top` differ in, from KLayout's LVS database `text`: the sizes or the
    nets of two it paired and found unlike, and of one it left without a partner against the likeliest."""
    def under(node, key):
        return [x for x in node if isinstance(x, list) and x[0] == key]

    def cell(section):
        for part in under(tree, section):
            for x in under(part, "X"):
                if len(x) > 1 and str(x[1]).lower() == top.lower():
                    return x
        return None

    tree = lvsdb_tree(text)
    drawn, wanted, pairs = cell("J"), cell("H"), cell("Z")
    if not (drawn and wanted and pairs):
        return []

    def devices(side):
        nets = {n[1]: next((i[1] for i in under(n, "I") if len(i) > 1), n[1]) for n in under(side, "N")}
        out = {}
        for d in under(side, "D"):
            out[d[1]] = {
                "kind": d[2].split("$")[-1].upper(),
                "name": next((i[1] for i in under(d, "I") if len(i) > 1), ""),
                "sizes": {e[1]: float(e[2]) for e in under(d, "E") if len(e) > 2},
                "nets": {t[1]: nets.get(t[2], t[2]).upper() for t in under(d, "T") if len(t) > 2}}
        return out

    left, right = devices(drawn), devices(wanted)
    rows = [d[1:] for z in under(pairs, "Z") for d in under(z, "D") if len(d) > 2]
    lone = lambda k, other: [r[k] for r in rows if r[other] == [""] and not isinstance(r[k], list)]
    free = [left[i] for i in lone(0, 1) if i in left]
    unlike = [(right[b], left[a]) for a, b, how in (r for r in rows if len(r) > 2)
              if how != "1" and [""] not in (a, b) and a in left and b in right]
    said, unit = [], {"W": " µm", "L": " µm"}
    for want, got in unlike + [(right[i], None) for i in lone(1, 0) if i in right]:
        who = "%s (%s)" % (want["name"] or "a device", want["kind"])
        if got is None:
            same = [d for d in free if d["kind"] == want["kind"]]
            if not same:
                said.append("%s is not in the layout" % who)
                continue
            got = max(same, key=lambda d: sum(d["nets"].get(t) == n for t, n in want["nets"].items()))
            free.remove(got)
        # AS, AD, PS, PD: a schematic seldom says them, and no script compares what it left at 0.
        sizes = ["%s is %g%s in the schematic and %g%s in the layout"
                 % (k, v, unit.get(k, ""), got["sizes"][k], unit.get(k, ""))
                 for k, v in want["sizes"].items()
                 if v and k in got["sizes"] and abs(v - got["sizes"][k]) > 1e-3 * abs(v)]
        nets = ["%s is on net %s in the schematic and on %s in the layout" % (t, n, got["nets"][t])
                for t, n in want["nets"].items() if t in got["nets"] and got["nets"][t] != n]
        said += ["%s: %s" % (who, x) for x in sizes or nets or ["no device of the layout has its place"]]
    said += ["the layout has a %s that the schematic has not" % d["kind"] for d in free]
    return said[:64]


def klayout_check(job):
    stage, args = job["stage"], job["args"]
    if args.get("deck"):
        path = job["deck"]
    else:
        path = kit_file(args, "klayout", KLAYOUT_SCRIPTS[stage])
    if not path:
        if stage == "pex":
            raise Bad("KLayout has no extractor of its own: name a script for it in Settings, Layout "
                      "(PEX, Deck), or run PEX on Magic or Calibre")
        raise no_deck(job, "%s deck" % stage.upper(), "KLayout")
    klayout = local_program(args, "klayout")
    report = os.path.join(job["out"], "%s.%s" % (job["top"], {"lvs": "lvsdb", "pex": "spice"}.get(stage, "lyrdb")))
    log = os.path.join(job["work"], "%s.%s.log" % (job["top"], stage))
    extracted = os.path.join(job["work"], job["top"] + "_extracted.cir")
    forget(extracted)
    netlist, sky130 = job["netlist"], stage == "lvs" and "$convert_subckts" in read(path)
    if sky130:
        netlist = os.path.join(job["work"], job["top"] + ".klayout.spice")
        with open(netlist, "w", encoding="utf-8") as f:
            f.write(sky130_cards(read(job["netlist"])))
    argv = klayout_command(klayout, path, stage, job["gds"], job["top"], report, netlist, job["work"])
    argv += SKY130_LVS if sky130 else []
    code = run(argv, job["work"], log)
    text, rel = read(log), job["rel"]
    if stage in ("drc", "erc"):
        if code != 0 or not os.path.isfile(report):
            raise Bad("KLayout stopped before it wrote a report (exit %d). It said:\n%s\nThe whole log is %s"
                      % (code, "\n".join(errors_of(text)), rel(log)))
        counts = lyrdb_counts(report)
        total = sum(counts.values())
        return {"clean": total == 0, "by_rule": counts, "markers_total": total,
                "markers": lyrdb_markers(report, job["top"]),
                "report": rel(report), "log": rel(log), "script": path}
    if stage == "lvs":
        verdict = lvs_verdict(text)
        if verdict is None:
            cause = [l.strip() for l in text.splitlines()
                     if "command not found" in l or l.startswith("ERROR")][:3]
            return {"clean": None, "why": "the LVS script gave no verdict (exit %d, log: %s)%s"
                    % (code, rel(log), (": " + " | ".join(cause)) if cause else ""),
                    "log": rel(log), "script": path}
        # A property difference is a mismatch to KLayout's comparer: a match that compared has none.
        facts = lvs_facts(verdict, False, compares_properties(path, read(netlist)), extracted)
        if verdict and os.path.isfile(extracted) and "opens" not in facts:
            return {"clean": None, "why": "the script found no device in the layout, so it compared "
                    "nothing (log: %s)" % rel(log), "log": rel(log), "script": path}
        pins = lvsdb_pins(read(report), job["top"])
        if verdict and pins is None:
            return {"clean": None, "why": "the wiring matches, but the script wrote no comparison to "
                    "$report, so the pins were not checked (log: %s)" % rel(log), "log": rel(log), "script": path}
        said = (pins or []) + ([] if verdict else lvsdb_differences(read(report), job["top"]))
        return {"clean": verdict and not pins, "mismatches": said or ([] if verdict else errors_of(text)),
                "log": rel(log), "report": rel(report) if os.path.isfile(report) else "", "script": path, **facts}
    if code != 0 or not os.path.isfile(report):
        return {"clean": None, "why": "the PEX script exited %d and wrote no %s (log: %s)"
                % (code, rel(report), rel(log)), "script": path}
    caps = caps_of(read(report))
    return {"clean": None, "netlist": rel(report), "caps": caps, "conly_caps": lumped(caps), "script": path}


# ---- Magic and Netgen ---------------------------------------------------------------------

# `drc listall` looks inside the box only, and Magic draws an error outward from the edge it is at:
# at the cell's own edge that is outside the box `select top cell` leaves, so the box grows first.
# `drc list count` counts them all whatever the box: what is counted and not listed is no pass.
DRC_TCL = """gds read {gds}
load {top}
select top cell
drc style drc(full)
drc euclidean on
drc check
drc catchup
box grow c 10um
set out [open {report} w]
set total 0
set um [cif scale out]
foreach {{why boxes}} [drc listall why] {{
  set n [llength $boxes]
  incr total $n
  puts $out "$n\\t$why"
  foreach b [lrange $boxes 0 4] {{
    set nm {{}}
    foreach v $b {{ lappend nm [expr {{$v * $um * 1000.0}}] }}
    puts $out "box\\t$why\\t[join $nm ,]"
  }}
}}
puts $out "counted\\t[drc list count total]"
puts $out "total\\t$total"
close $out
quit -noprompt
"""
EXTRACT_TCL = """gds read {gds}
load {top}
select top cell
extract path {ext}
extract all
ext2spice lvs
ext2spice -p {ext} -o {spice}
quit -noprompt
"""
PEX_TCL = """gds read {gds}
load {top}
select top cell
extract path {ext}
extract do capacitance
extract do coupling
extract do resistance
extract all
ext2sim labels on
ext2sim -p {ext}
extresist tolerance 10
extresist all
ext2spice cthresh 0
ext2spice extresist on
ext2spice -p {ext} -o {spice}
quit -noprompt
"""


def magic_run(job, tcl, name):
    """Magic in batch on the kit's magicrc with script `tcl`; its log, after it exits 0."""
    args = job["args"]
    rc = kit_file(args, "magic", ["{kit}.magicrc", "*.magicrc"])
    if job["stage"] == "drc" and args.get("deck"):
        rc = job["deck"]  # a DRC deck for Magic is a magicrc (tech and drc style)
    if not rc:
        raise no_deck(job, "Magic setup (magicrc)", "Magic")
    magic = local_program(args, "magic")
    script = os.path.join(job["work"], name + ".tcl")
    with open(script, "w") as f:
        f.write(tcl)
    log = os.path.join(job["work"], name + ".log")
    env = dict(os.environ, PDK_ROOT=os.path.dirname(kit_dir(args).rstrip("/")),
               PDK=job["kit_name"])
    code = run([magic, "-dnull", "-noconsole", "-rcfile", rc, script], job["work"], log, env)
    if code != 0:
        raise Bad("magic exited %d (log: %s): %s" % (code, job["rel"](log), " | ".join(tail(read(log), 3))))
    return log, rc


def magic_box(markers, text):
    """Adds the report line `<why>\t<x0>,<y0>,<x1>,<y1>` (nm) to `markers`, when it is one."""
    why, _, nums = text.rpartition("\t")
    try:
        v = [float(x) for x in nums.split(",")]
    except ValueError:
        return
    box = hull([tuple(v[:2]), tuple(v[2:])]) if len(v) == 4 else None
    if box and len(markers) < MARKERS_MAX:
        markers.append({"rule": why, "box_nm": box})


def split_nets(path):
    """{label: pieces} of the labels Magic's extraction `path` has on more than one node. Its netlist
    joins such nodes by name, so Netgen never sees that they are apart."""
    names = re.findall(r'(?m)^node "([^"]+)"', read(path))
    return {n: names.count(n) for n in sorted(set(names)) if names.count(n) > 1}


def magic_check(job):
    stage, rel, top = job["stage"], job["rel"], job["top"]
    ext = os.path.join(job["work"], "ext")
    os.makedirs(ext, exist_ok=True)
    if stage == "drc":
        report = os.path.join(job["out"], top + ".magic.drc")
        log, rc = magic_run(job, DRC_TCL.format(gds=job["gds"], top=top, report=report), "drc")
        counts, total, counted, markers = {}, None, 0, []
        for line in read(report).splitlines():
            n, _, why = line.partition("\t")
            if n == "box":
                magic_box(markers, why)
            elif n == "counted" and why.isdigit():
                counted = int(why)
            elif n == "total":
                total = int(why)
            elif n.isdigit():
                counts[why] = counts.get(why, 0) + int(n)
        if total is None:
            raise Bad("magic wrote no DRC report (log: %s)" % rel(log))
        if total == 0 and counted > 0:
            counts, total = {"counted by Magic, not listed": counted}, counted
        return {"clean": total == 0, "by_rule": counts, "markers_total": total, "markers": markers,
                "report": rel(report), "log": rel(log), "script": rc}
    if stage == "lvs":
        spice = os.path.join(job["out"], top + ".ext.spice")
        forget(spice)
        log, rc = magic_run(job, EXTRACT_TCL.format(gds=job["gds"], top=top, ext=ext, spice=spice), "extract")
        if not os.path.isfile(spice):
            raise Bad("magic wrote no extracted netlist (log: %s)" % rel(log))
        setup = job["deck"] or kit_file(job["args"], "netgen", ["{kit}_setup.tcl", "setup.tcl"])
        if not setup:
            raise no_deck(job, "Netgen setup", "Netgen")
        netgen = local_program(job["args"], "netgen")
        report = os.path.join(job["out"], top + ".lvs.out")
        nlog = os.path.join(job["work"], "netgen.log")
        code = run([netgen, "-batch", "lvs", "%s %s" % (spice, top), "%s %s" % (job["netlist"], top),
                    setup, report], job["work"], nlog)
        text = read(report) + "\n" + read(nlog)
        verdict = lvs_verdict(text)
        if verdict is None:
            return {"clean": None, "why": "netgen gave no verdict (exit %d, log: %s)" % (code, rel(nlog)),
                    "log": rel(nlog), "script": setup}
        said = r"mismatch|\(no matching|failed pin matching|circuit1: .*circuit2: "
        bad = [l for l in read(report).splitlines() if re.search(said, l, re.I)]
        facts = lvs_facts(verdict, "property errors were found" in text.lower()
                          or "there were property errors" in text.lower(), True, spice)
        split = split_nets(os.path.join(ext, top + ".ext"))
        if split:
            bad += ["%s is in %d pieces that do not touch" % (n, k) for n, k in split.items()]
            facts["opens"] = ["%s/%s" % (top, n) for n in split] + facts.get("opens", [])
        verdict = verdict and not split
        return {"clean": verdict, "mismatches": [] if verdict else (bad or tail(text))[:64],
                "report": rel(report), "log": rel(nlog), "netlist": rel(spice), "script": setup, **facts}
    spice = os.path.join(job["out"], top + ".pex.spice")
    log, rc = magic_run(job, PEX_TCL.format(gds=job["gds"], top=top, ext=ext, spice=spice), "pex")
    if not os.path.isfile(spice):
        raise Bad("magic wrote no extraction (log: %s)" % rel(log))
    caps = caps_of(read(spice))
    return {"clean": None, "netlist": rel(spice), "caps": caps, "conly_caps": lumped(caps),
            "log": rel(log), "script": rc}


# ---- Calibre over ssh ---------------------------------------------------------------------

# The specification statements the wrapper owns: a deck that names its own layout or reports
# (FreePDK15's names TOPCELL) is included without those lines, everything else as it is.
SPEC = ("^[[:space:]]*(LAYOUT[[:space:]]+(PATH|PRIMARY|SYSTEM)|SOURCE[[:space:]]+(PATH|PRIMARY|"
        "SYSTEM)|DRC[[:space:]]+(RESULTS[[:space:]]+DATABASE|SUMMARY[[:space:]]+REPORT)|"
        "LVS[[:space:]]+REPORT[[:space:]]|PEX[[:space:]]+NETLIST)")


def calibre_rules(stage, top, has_netlist):
    """The wrapper rule file: where the layout (and source) are, where the reports go, then the
    person's deck (`deck.svrf`, its own copies of those statements left out) by INCLUDE."""
    lines = ['LAYOUT PATH "layout.gds"', 'LAYOUT PRIMARY "%s"' % top, "LAYOUT SYSTEM GDSII"]
    if stage in ("drc", "erc"):
        lines += ['DRC RESULTS DATABASE "results.db" ASCII', 'DRC SUMMARY REPORT "summary.rep"']
    else:
        if has_netlist:
            lines += ['SOURCE PATH "source.spice"', 'SOURCE PRIMARY "%s"' % top, "SOURCE SYSTEM SPICE"]
        lines += ['LVS REPORT "lvs.rep"']
        if stage == "pex":
            lines += ['PEX NETLIST "pex.spice" HSPICE 1 SOURCENAMES']
    lines.append('INCLUDE "deck.svrf"')
    return "\n".join(lines) + "\n"


def calibre_commands(stage):
    """The Calibre runs of a check, in the host's directory."""
    if stage in ("drc", "erc"):
        return ["calibre -drc -hier rules.svrf"]
    if stage == "lvs":
        return ["calibre -lvs -hier -spice layout.sp rules.svrf"]
    return ["calibre -lvs -hier -spice layout.sp rules.svrf",
            "calibre -xrc -pdb -rcc rules.svrf", "calibre -xrc -fmt -rcc rules.svrf"]


def remote_command(setup, stage, deck):
    """The command the host's login shell (csh) runs: the setup script sourced there, then one
    POSIX `sh -c` script: a fresh directory, the upload, the deck less the wrapper's statements,
    the runs, the reports back as a tar on stdout, the directory removed."""
    for word in (setup, deck):
        if any(c in word for c in "'\"!$`\\\n"):
            raise Bad("a Calibre path may not hold quotes, !, $, ` or \\: %s" % word)
    src = 'source "%s" >& /dev/null ; ' % setup if setup else ""
    runs = " && ".join("%s" % c for c in calibre_commands(stage))
    back = "status calibre.log summary.rep results.db lvs.rep layout.sp pex.spice"
    script = ('d=$(mktemp -d /tmp/schemify.XXXXXX) && cd "$d" && tar xf - && '
              'grep -v -i -E "%s" "%s" > deck.svrf ; ( %s ) > calibre.log 2>&1 < /dev/null ; '
              'echo $? > status ; tar cf - --ignore-failed-read %s 2> /dev/null ; cd / ; '
              'rm -rf "$d"' % (SPEC, deck, runs, back))
    return "%ssh -c '%s'" % (src, script)


def calibre_check(job):
    stage, args, rel, top = job["stage"], job["args"], job["rel"], job["top"]
    host = args.get("host") or ((args.get("programs") or {}).get("calibre") or {}).get("host", "")
    if not host:
        raise Bad("calibre runs on a licensed host: name it with schemify.step(\"%s\", {tool = "
                  "\"calibre\", host = \"<host>\", setup = \"<script>\"})" % stage)
    deck = args.get("deck") or kit_file(args, "calibre", CALIBRE_DECKS[stage])
    if not deck:
        raise no_deck(job, "Calibre %s deck" % stage.upper(), "Calibre")
    if stage in ("lvs", "pex") and not job["netlist"]:
        raise Bad("%s needs the cell's netlist" % stage.upper())
    ssh = local_program(args, "ssh")
    # The upload: the GDS, the netlist, and a local deck with its directory (its INCLUDEs); a
    # deck path that is not here is the host's own.
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w", format=tarfile.USTAR_FORMAT) as tar:
        tar.add(job["gds"], "layout.gds")
        if job["netlist"]:
            tar.add(job["netlist"], "source.spice")
        local = deck if not os.path.isabs(deck) else (deck if os.path.isfile(deck) else "")
        if local:
            local = inside(job["root"], local, "deck") if not os.path.isabs(local) else local
            ddir = os.path.dirname(local)
            size = sum(os.path.getsize(os.path.join(d, f)) for d, _, fs in os.walk(ddir) for f in fs)
            if size > UPLOAD_MAX:
                tar.add(local, "deck/" + os.path.basename(local))
            else:
                tar.add(ddir, "deck")
            deck = "deck/" + os.path.basename(local)
        rules = calibre_rules(stage, top, bool(job["netlist"])).encode()
        info = tarfile.TarInfo("rules.svrf")
        info.size = len(rules)
        tar.addfile(info, io.BytesIO(rules))
    log = os.path.join(job["work"], "ssh.log")
    # BatchMode: never a prompt. The person's ssh config stands (a ControlMaster connection
    # they opened is how a host with interactive login is reached).
    argv = [ssh, "-o", "BatchMode=yes", "-o", "ConnectTimeout=20", host,
            remote_command(args.get("setup", ""), stage, deck)]
    with open(log, "w") as err:
        try:
            p = subprocess.run(argv, input=buf.getvalue(), stdout=subprocess.PIPE, stderr=err,
                               timeout=left())
        except subprocess.TimeoutExpired:
            raise Bad("calibre on %s ran past %d s and was stopped" % (host, TIMEOUT_S))
    forget(os.path.join(job["out"], "layout.sp"))
    if not p.stdout:
        raise Bad("ssh %s answered nothing (exit %d; log %s): %s"
                  % (host, p.returncode, rel(log), " | ".join(tail(read(log), 3))))
    with tarfile.open(fileobj=io.BytesIO(p.stdout), mode="r:") as tar:
        for m in tar.getmembers():
            if m.isfile() and "/" not in m.name and not m.name.startswith("."):
                with open(os.path.join(job["out"], m.name), "wb") as f:
                    f.write(tar.extractfile(m).read())
    out = lambda name: os.path.join(job["out"], name)
    code = read(out("status")).strip()
    clog = rel(out("calibre.log"))
    if stage in ("drc", "erc"):
        text = read(out("summary.rep"))
        counts = {m.group(1): int(m.group(2)) for m in
                  re.finditer(r"RULECHECK\s+(\S+)\s+\.+\s+TOTAL Result Count = (\d+)", text)}
        if not text:
            raise Bad("calibre wrote no summary on %s (exit %s; log %s): %s"
                      % (host, code, clog, " | ".join(tail(read(out("calibre.log")), 3))))
        total = sum(counts.values())
        return {"clean": total == 0, "by_rule": {k: v for k, v in counts.items() if v},
                "markers_total": total, "report": rel(out("summary.rep")), "log": clog,
                "script": deck, "host": host}
    report = read(out("lvs.rep"))
    if not report:
        raise Bad("calibre wrote no LVS report on %s (exit %s; log %s): %s"
                  % (host, code, clog, " | ".join(tail(read(out("calibre.log")), 3))))
    verdict = False if "INCORRECT" in report else (True if "CORRECT" in report else None)
    if stage == "lvs":
        bad = [l.strip() for l in report.splitlines() if "INCORRECT" in l or "Error" in l][:64]
        return {"clean": verdict, "mismatches": [] if verdict else bad, "report": rel(out("lvs.rep")),
                "log": clog, "script": deck, "host": host,
                **lvs_facts(verdict, "PROPERTY ERRORS" in report.upper(),
                            traces_properties(report, read(local) if local else ""), out("layout.sp"))}
    pex = out("pex.spice")
    if not os.path.isfile(pex):
        return {"clean": None, "why": "calibre wrote no PEX netlist on %s (log %s)" % (host, clog),
                "script": deck, "host": host}
    caps = caps_of(read(pex))
    return {"clean": None, "netlist": rel(pex), "caps": caps, "conly_caps": lumped(caps), "lvs": verdict,
            "log": clog, "script": deck, "host": host}


# ---- GPurify --------------------------------------------------------------------------------

def gpurify_check(job):
    """GPurify: the exit code is the verdict, the report says which rules and where."""
    stage, args, top, rel = job["stage"], job["args"], job["top"], job["rel"]
    deck = job["deck"] or args.get("carried", "")
    if not deck:
        raise no_deck(job, "%s deck" % stage.upper(), "GPurify")
    report = os.path.join(job["out"], "%s.gpurify.%s" % (top, "spice" if stage == "pex" else stage + ".json"))
    log = os.path.join(job["work"], "%s.gpurify.log" % top)
    argv = [local_program(args, "gpurify"), stage, job["gds"], "--deck", deck,
            "--format", "spice" if stage == "pex" else "json"]
    if job["netlist"]:
        argv += ["--reference", job["netlist"]]
    code = run(argv, job["work"], log, out=report)
    facts = {"report": rel(report), "log": rel(log), "script": job["deck"]}
    if stage == "pex":
        caps = caps_of(read(report))
        if code != 0 or not caps["coupling"] + caps["ground"]:
            return dict(facts, clean=None, why="GPurify exited %d and extracted nothing (log: %s): %s"
                        % (code, rel(log), " | ".join(tail(read(log), 3))))
        return dict(facts, clean=None, netlist=rel(report), caps=caps, conly_caps=lumped(caps))
    try:
        said = json.loads(read(report))
    except ValueError:
        raise Bad("GPurify exited %d and wrote no report (log: %s): %s"
                  % (code, rel(log), " | ".join(tail(read(log), 3))))
    counts, markers = {}, []
    for v in said.get("violations", []):
        if v.get("severity") != "error":
            continue
        rule = str(v.get("rule"))
        counts[rule] = counts.get(rule, 0) + 1
        at = v.get("at") or {}
        if counts[rule] <= AT_MAX and len(markers) < MARKERS_MAX and at.get("unit") == "nm":
            box = hull([(at["x"] - 50, at["y"] - 50), (at["x"] + 50, at["y"] + 50)])
            markers += [{"rule": rule, "box_nm": box}] if box else []
    left_out = [r["rule"] for r in said.get("runs", []) if r.get("outcome") != "ran"]
    if code != 0 and not counts:
        return dict(facts, clean=None, why="GPurify did not check everything: %s"
                    % (", ".join(left_out[:12]) or " | ".join(tail(read(log), 3)) or "exit %d" % code))
    rows = ["%s: %d" % r for r in counts.items()]
    return dict(facts, clean=code == 0, by_rule=counts, markers_total=sum(counts.values()),
                markers=markers, **({"mismatches": rows[:64]} if stage == "lvs" else {}))


# ---- the person's own programs ----------------------------------------------------------------

def read_report(stage, path, text, top):
    """What a report says, or None when it is none this reads: a JSON object with `clean` (true or
    false) and, when it has them, `by_rule` and `markers`; a KLayout report database; a summary with
    `RULECHECK <rule> ... TOTAL Result Count = <n>` lines; for LVS a verdict in the usual words."""
    raw = read(path)
    if raw.lstrip().startswith("{"):
        try:
            said = json.loads(raw)
        except ValueError:
            return None
        if not isinstance(said, dict) or not isinstance(said.get("clean"), bool):
            return None
        rules = {str(k): int(v) for k, v in (said.get("by_rule") or {}).items()}
        out = {"clean": said["clean"] and not any(rules.values()), "by_rule": rules,
               "markers_total": sum(rules.values()), "markers": (said.get("markers") or [])[:MARKERS_MAX]}
        return out if stage in ("drc", "erc") else dict(out, mismatches=said.get("mismatches") or [])
    if stage in ("drc", "erc"):
        if "<report-database" in raw[:4096]:
            counts = lyrdb_counts(path)
            return {"clean": not counts, "by_rule": counts, "markers_total": sum(counts.values()),
                    "markers": lyrdb_markers(path, top)}
        rows = re.findall(r"RULECHECK\s+(\S+)\s+\.+\s+TOTAL Result Count = (\d+)", raw + "\n" + text)
        counts = {k: int(v) for k, v in rows}
        return {"clean": not any(counts.values()), "by_rule": {k: v for k, v in counts.items() if v},
                "markers_total": sum(counts.values())} if rows else None
    both = raw + "\n" + text
    verdict = False if "INCORRECT" in both else True if "CORRECT" in both else lvs_verdict(both)
    return None if verdict is None else {"clean": verdict, "mismatches": [] if verdict else tail(both)}


def own_check(job):
    """One check with the program and the arguments a row names."""
    stage, args, top, word = job["stage"], job["args"], job["top"], job["args"]["tool"]
    row = (args.get("programs") or {}).get(word) or {}
    template = args.get("args") or (row.get("args") or {}).get(stage)
    if not template:
        raise Bad("%s has no arguments for %s: its row (schemify.tool) names them" % (word, stage.upper()))
    host = args.get("host") or row.get("host", "")
    program = (row.get("path") or word) if host else local_program(args, word)
    report = os.path.join(job["out"], "%s.%s.%s" % (top, word, stage))
    forget(report)
    put = {"gds": job["gds"], "cell": top, "netlist": job["netlist"], "deck": job["deck"],
           "report": report, "reports": job["out"], "work": job["work"]}

    def fill(m):
        if m.group(1) not in put:
            raise Bad("%s: {%s} is none of %s" % (word, m.group(1), ", ".join("{%s}" % k for k in put)))
        if not put[m.group(1)]:
            raise Bad("%s wants a %s for %s: name one in Settings, Layout"
                      % (word, m.group(1), stage.upper()))
        return put[m.group(1)]

    code, text, log = 0, "", os.path.join(job["work"], "%s.%s.log" % (top, word))
    for part in template.split(" && "):
        argv = [program] + [re.sub(r"\{(\w+)\}", fill, w) for w in shlex.split(part)]
        if host:
            there = "cd %s && %s" % (shlex.quote(job["work"]), shlex.join(argv))
            if args.get("setup"):
                there = ". %s && %s" % (shlex.quote(args["setup"]), there)
            argv = [local_program(args, "ssh"), "-o", "BatchMode=yes", "-o", "ConnectTimeout=20",
                    host, there]
        code = run(argv, job["work"], log)
        text += read(log)
        if code != 0:
            break
    rel, seen = job["rel"], os.path.isfile(report)
    facts = {"report": rel(report) if seen else "", "log": rel(log), "script": job["deck"], "host": host}
    if stage == "pex" and seen and code == 0:
        caps = caps_of(read(report))
        return dict(facts, clean=None, netlist=rel(report), caps=caps, conly_caps=lumped(caps))
    said = read_report(stage, report, text, top) if stage != "pex" else None
    if said is None:
        why = "%s exited %d and %s (log: %s): %s" % (word, code, "its report is not one that is read here"
                                                   if seen else "wrote no {report}", rel(log),
                                                   " | ".join(tail(text, 3)))
        return dict(facts, clean=None, why=why)
    if code != 0 and said["clean"]:
        return dict(facts, clean=None, why="%s exited %d after a clean report (log: %s)" % (word, code, rel(log)))
    return dict(facts, **said)


# ---- the check ----------------------------------------------------------------------------

def check(args, root):
    """`layout.check`: one check of the block's GDS with the step's tool; the evidence object."""
    global DEADLINE
    DEADLINE = time.monotonic() + TIMEOUT_S
    stage = args.get("stage", "")
    if stage not in CHECKS:
        raise Bad("unknown stage %r: drc, erc, lvs or pex" % stage)
    tool = args.get("tool") or "klayout"
    tool = "magic" if tool == "netgen" else tool
    if tool not in CAN and tool not in (args.get("programs") or {}):
        raise Bad("%s is no layout program Schemify knows: add it with schemify.tool" % tool)
    host = args.get("host") or ((args.get("programs") or {}).get(tool) or {}).get("host")
    if host and tool in CAN and tool != "calibre":
        raise Bad("%s runs on this machine: to run it on %s, add it with schemify.tool(\"%s_there\", "
                  "{host = \"%s\", path = \"...\", ...}) and pick that" % (tool, host, tool, host))
    if stage not in CAN.get(tool, CHECKS):
        can = ", ".join(t for t in CAN if stage in CAN[t])
        raise Bad("%s does not run %s: %s can" % (tool, stage.upper(), can))
    rel = args.get("layout", "")
    gds = inside(root, rel, "layout")
    if not os.path.isfile(gds):
        raise Bad("no layout at %s" % rel)
    block = os.path.basename(os.path.dirname(rel)) or "top"
    top = top_of(args, gds)
    netlist = inside(root, args["netlist"], "netlist") if args.get("netlist") else ""
    if stage == "lvs" and not netlist:
        raise Bad("LVS needs the cell's netlist")
    deck = args.get("deck", "")
    if deck:
        deck = deck if os.path.isabs(deck) else os.path.join(root, deck)
        if tool != "calibre" and not host and not os.path.isfile(deck):
            raise Bad("the %s deck %s does not exist" % (stage, args["deck"]))
    base = os.path.join(root, ".schemify", "tools", stage, block)
    out, work = os.path.join(base, "reports"), os.path.join(base, "work")
    os.makedirs(out, exist_ok=True)
    os.makedirs(work, exist_ok=True)
    job = {"stage": stage, "args": args, "root": root, "gds": gds, "top": top, "netlist": netlist,
           "deck": deck, "out": out, "work": work, "kit_name": args.get("pdk") or "(none)",
           "rel": lambda p: os.path.relpath(p, root)}
    own = {"klayout": klayout_check, "magic": magic_check, "gpurify": gpurify_check,
           "calibre": calibre_check}
    run_tool = own.get(tool, own_check)
    result = run_tool(job)
    result["tool"] = tool
    return result


VIEWERS = {}  # what each KLayout this process started shows: (its arguments, when its files were written)


def view(args, root):
    """`layout.view`: KLayout's editor on the GDS, the kit's layer properties, the `report` of a check
    (violations, or an LVS comparison) and the markers: the core writes a box on each label of `nets`
    there. One that still shows just that is not started twice."""
    klayout = local_program(args, "klayout")
    gds = inside(root, args.get("layout", ""), "layout")
    if not os.path.isfile(gds):
        raise Bad("no layout at %s" % args.get("layout", ""))
    argv = [klayout, "-e", gds]
    kit = kit_dir(args)
    lyp = sorted(glob.glob(os.path.join(kit, "libs.tech", "klayout", "tech", "*.lyp"))) if kit else []
    if lyp:
        argv += ["-l", lyp[0]]
    marked = 0
    if args.get("markers"):
        markers = inside(root, args["markers"], "markers")
        argv += ["-m", markers]
        marked = sum(lyrdb_counts(markers).values()) if args.get("nets") else 0
    report = inside(root, args["report"], "report") if args.get("report") else ""
    if os.path.isfile(report) and report.endswith((".lyrdb", ".lvsdb")):
        argv += ["-mn" if report.endswith(".lvsdb") else "-m", report]
    shows = (tuple(argv), tuple(os.stat(f).st_mtime_ns for f in argv[1:] if os.path.isfile(f)))
    for old in [k for k, p in VIEWERS.items() if p.poll() is not None]:
        del VIEWERS[old]  # the person closed it
    if shows in VIEWERS:
        return {"opened": args["layout"], "already": True}
    VIEWERS[shows] = subprocess.Popen(argv, cwd=root, stdin=subprocess.DEVNULL, stdout=subprocess.DEVNULL,
                                      stderr=subprocess.DEVNULL, start_new_session=True)
    return {"opened": args["layout"], "markers": args.get("markers"),
            "nets": args.get("nets"), "marked": marked}



def compare(args, root):
    """Compute physical additions and removals on immutable input copies in a review job."""
    job = args.get("job", "")
    if not re.fullmatch(r"\.schemify/reviews/[a-f0-9]{32}", job):
        raise Bad("invalid layout review job")
    directory = inside(root, job, "review")
    for name in ("before.gds", "after.gds", "geometry.json"):
        inside(root, job + "/" + name, "review file")
    program = local_program(args, "klayout")
    with tempfile.TemporaryDirectory() as tmp:
        proc = subprocess.run([program, "-b", "-r", os.path.abspath(__file__),
                               "-rd", "review_dir=" + directory],
                              cwd=tmp, stdin=subprocess.DEVNULL, stdout=subprocess.PIPE,
                              stderr=subprocess.STDOUT, timeout=120, text=True, errors="replace")
    if proc.returncode or not os.path.isfile(os.path.join(directory, "geometry.json")):
        raise Bad("KLayout geometry comparison failed: " + proc.stdout.strip()[-800:])
    return {"compared": True}


def review_geometry(directory):
    """Executed inside KLayout batch. All coordinates in the result use one common DBU."""
    import pya
    from fractions import Fraction
    from math import gcd, lcm

    def read_layout(name):
        path = os.path.join(directory, name + ".gds")
        if name == "before" and not os.path.exists(path):
            return None
        layout = pya.Layout()
        layout.read(path)
        tops = layout.top_cells()
        if len(tops) != 1:
            raise ValueError(name + " GDS must have one top cell (found %d)" % len(tops))
        return (layout, tops[0], Fraction(str(layout.dbu)),
                {(i.layer, i.datatype): layout.find_layer(i) for i in layout.layer_infos()})

    old, new = read_layout("before"), read_layout("after")
    grids = [x[2] for x in (old, new) if x]
    denom = lcm(*(g.denominator for g in grids))
    grid = Fraction(gcd(*(int(g * denom) for g in grids)), denom)
    if not grid:
        raise ValueError("invalid GDS database unit")

    def region(info, layer):
        if info is None or layer not in info[3]:
            return pya.Region()
        layout, top, dbu, indices = info
        factor = int(dbu / grid)
        box = top.bbox()
        if any(abs(v) * factor >= 2**30 for v in (box.left, box.bottom, box.right, box.top)):
            raise ValueError("coordinates exceed the exact common database grid")
        reg = pya.Region(top.begin_shapes_rec(indices[layer]))
        if factor != 1:
            reg.transform(pya.ICplxTrans(factor, 0, False, 0, 0))
        return reg

    layers = []
    vertices = 0
    for layer in sorted(set(new[3]).union(old[3] if old else ())):
        before, after = region(old, layer), region(new, layer)
        row = {"layer": list(layer)}
        for key, delta in (("removed", before - after), ("added", after - before)):
            polygons = []
            for poly in delta.each():
                for trap in poly.decompose_trapezoids():
                    points = [[p.x, p.y] for p in trap.each_point()]
                    vertices += len(points)
                    if vertices > 250000:
                        raise ValueError("comparison exceeds 250,000 display vertices")
                    polygons.append(points)
            row[key] = polygons
        if row["removed"] or row["added"]:
            layers.append(row)
    result = {"dbu": float(grid), "layers": layers}
    with open(os.path.join(directory, "geometry.json"), "x", encoding="utf-8") as f:
        json.dump(result, f, separators=(",", ":"))


def main():
    reply = os.fdopen(os.dup(1), "w", encoding="utf-8")
    os.dup2(2, 1)
    sys.stdout = sys.stderr

    def send(obj):
        line = json.dumps(obj, separators=(",", ":"))
        if len(line) > LINE_MAX:
            msg = "the answer is over 64 KiB: the reports are under .schemify/tools/<check>/<block>"
            line = json.dumps({"id": obj["id"], "err": {"code": "X010", "msg": msg}})
        reply.write(line + "\n")
        reply.flush()

    hello = json.loads(sys.stdin.readline())          # {"abi": 1, "root": ..., "op_dir": ...}
    root = os.path.realpath(hello["root"])
    send({"abi": 1, "prefix": "checks", "functions": [], "tools": ["checks.run", "checks.view", "checks.compare"]})
    for line in sys.stdin:
        req = json.loads(line)
        rid, args = req["id"], req.get("args") or {}
        try:
            tool = req.get("tool")
            if tool == "checks.run":
                out = check(args, root)
                # A kit deck is kit text: the host's scrubber learns its lines.
                script = out.get("script", "")
                reads = [script] if script and os.path.isabs(script) and os.path.isfile(script) else []
                send({"id": rid, "result": out, "reads": reads})
                continue
            if tool == "checks.view":
                out = view(args, root)
            elif tool == "checks.compare":
                out = compare(args, root)
            else:
                raise Bad("unknown tool %s" % tool)
            send({"id": rid, "result": out})
        except BaseException as e:                # a failed run is an answer, not a crash
            msg = str(e) or type(e).__name__
            send({"id": rid, "err": {"code": "X010", "msg": msg.replace("\n", " ")[-1000:]}})


if "review_dir" in globals():  # KLayout supplies the -rd macro argument.
    review_geometry(review_dir)
elif __name__ == "__main__":
    main()
