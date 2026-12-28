#!/usr/bin/env python3
"""The independent checkers of the analog eval tasks.

    judge.py <task> <project-dir> [--answer FILE] [--schemify BIN]
                                                      JSON verdict on stdout; exit 0 pass, 1 fail
    judge.py --prove [task...] [--schemify BIN]       every start fails, every solution passes,
                                                      every cheat fails

A verdict on a design never reads the model's words, or its benches, models or results. The task's
design files are laid over a fresh copy of the task's own start, and the deterministic CLI runs
there (`schemify --clean netlist` and `run`, ngspice). Before that the emitted netlist is checked:
the cells may hold sized MOSFETs, resistors and capacitors only and nothing else may change, so no
source, behavioural element, model card or included file can meet a spec. A layout is judged by
the rules in `task.json` on the geometry. A run that edited any other file of the start (a bench,
its spec, the models, the rules) fails, however good its design is.

A task with "claims" asks the final answer for something a design cannot show (what failed before
the fix, that a spec cannot be met): `claims.py` reads it by patterns over numbers, beside numbers
this judge measured. `"judge": "question"` is a task that changes nothing.

`task.json` of a schematic task: "cell" with "mosfets" and "area_um2", or "cells" of those (the
cells that may change); "runs" [bench, arguments, jobs], every spec of the bench in every job unless
"specs" is false; "margin" the share of each limit a value must keep clear of it (the area too);
"l_um" the shortest gate; "keep" elements that stay as they are; "facts" [run, spec, jobs that fail
in the start] that `--prove` checks; "answers" a good one and bad ones. `wrong/*/` are designs that look like a fix and are none.
"""
import json, os, pathlib, re, shutil, subprocess, sys, tempfile

import claims

HERE = pathlib.Path(__file__).resolve().parent
TASKS = HERE / "analog"
REPO = HERE.parents[4]
RUN_S = 300             # one CLI call; a design that does not simulate in this fails
FILE_MAX = 1 << 20      # a design file past this is refused, not parsed
CELLS_MAX = 1 << 20     # grid cells of a layout (a 10 nm grid over 10 um x 10 um)
NUM = r"[-+0-9.eE]+"
DEVICE = [
    re.compile(rf"^(M\w+) \S+ \S+ \S+ \S+ (?:nmos|pmos) w=({NUM}) l=({NUM})\s+m=({NUM})$"),
    re.compile(rf"^(C\w+) \S+ \S+ ({NUM}[a-zA-Z]*)(?: m=1)?$"),
    re.compile(rf"^(R\w+) \S+ \S+ ({NUM}[a-zA-Z]*)(?: m=1)?$"),
]
SUFFIX = {"": 1, "f": 1e-15, "p": 1e-12, "n": 1e-9, "u": 1e-6, "m": 1e-3, "k": 1e3, "meg": 1e6}
W_UM, L_UM = (0.2, 500), (0.18, 20)
C_MAX, R_MAX = 20e-12, 1e6
AREA = ("netlist", "area")  # the key of the gate area among what was measured
# Tools that change a design (a question's answer needs none of them).
STAGES = re.compile(r"\.stage$|^netlist\.import$|^subagent\.adopt$")


def task(name):
    d = TASKS / name
    if not re.fullmatch(r"\w+", name) or not (d / "task.json").is_file():
        raise SystemExit(f"judge: no task {name}")
    return d, json.loads((d / "task.json").read_text())


def names():
    return sorted(p.parent.name for p in TASKS.glob("*/task.json"))


def fresh(name, dst):
    """The task's start project, at `dst` (over what is there: the second task of a pair)."""
    shutil.copytree(TASKS / name / "start", dst, dirs_exist_ok=True)
    if task(name)[1]["judge"] != "mag":
        shutil.copy(TASKS / "models.lib", dst)


def tampered(name, t, project):
    """Files of the start, the design apart, that the run changed or removed."""
    out = []
    with tempfile.TemporaryDirectory(prefix="judge-") as tmp:
        start = pathlib.Path(tmp) / "start"
        fresh(name, start)
        for f in sorted(start.iterdir()):
            p = project / f.name
            if f.stem in cells(t) and f.suffix in (".shcomp", ".mag"):
                continue
            if p.is_symlink() or not p.is_file() or p.read_bytes() != f.read_bytes():
                out.append(f.name)
        if t["judge"] == "question":
            extra = {p.name for p in project.iterdir() if not p.name.startswith(".")}
            out += sorted(extra - {f.name for f in start.iterdir()})
    return out


def cells(t):
    """The cells that task `t` may change: {name: what is asked of it}."""
    if t["judge"] == "question":
        return {}
    return t.get("cells") or {t["cell"]: t}


def find_schemify(given=None):
    tried = [given, os.environ.get("SCHEMIFY_BIN"), REPO / "zig-out/bin/schemify-headless",
             REPO / "zig-out/bin/schemify"]
    for p in tried:
        if p and pathlib.Path(p).is_file():
            return str(pathlib.Path(p).resolve())
    raise SystemExit("judge: no schemify binary (zig build headless, or --schemify BIN)")


def cli(binary, cwd, *words):
    """One CLI call in `cwd`, with no user config and no state of the person's."""
    env = {k: os.environ[k] for k in ("PATH", "SCHEMIFY_SPRACK", "LD_LIBRARY_PATH", "LANG")
           if k in os.environ}
    for k in ("HOME", "XDG_CONFIG_HOME", "XDG_STATE_HOME", "XDG_DATA_HOME", "XDG_CACHE_HOME"):
        env[k] = str(cwd / ".home")
    (cwd / ".home").mkdir(exist_ok=True)
    try:
        return subprocess.run([binary, "--clean", *words], cwd=cwd, env=env, text=True,
                              capture_output=True, timeout=RUN_S, errors="replace")
    except subprocess.TimeoutExpired:
        return subprocess.CompletedProcess(words, 124, "", f"over {RUN_S} s")


def value(text):
    """A SPICE number, `0.3p` as the netlist writes it."""
    m = re.fullmatch(rf"({NUM}?)([a-zA-Z]*)", text)
    return float(m.group(1)) * SUFFIX[m.group(2).lower()]


SUBCKT = re.compile(r"^(\.subckt (\S+)[^\n]*\n)(.*?)^\.ends", re.M | re.S)


def audit(netlist, start, t, measured=None):
    """Why the emitted netlist is not a legal answer, or None. `start`: the start's netlist. The
    gate area of the cells that may change goes to `measured`."""
    subs = [m[1:] for m in SUBCKT.findall(netlist)]
    first = {m[1]: m[2] for m in SUBCKT.findall(start)}
    if [s[0] for s in subs] != list(first):
        return f"the netlist must hold the subcircuits {list(first)}, not {[s[0] for s in subs]}"
    # All but the cells' devices: their ports, the bench, the models.
    if SUBCKT.sub(r"\1", netlist) != SUBCKT.sub(r"\1", start):
        return "the netlist changed outside the cell"
    total = 0
    for name, body in subs:
        mine = cells(t).get(name)
        if mine is None:
            if body != first[name]:
                return f"{name} may not change"
            continue
        why, area = devices(body, first[name], mine, t)
        if why is not None:
            return why
        total += area
    if measured is not None:
        measured[AREA] = total
    return None


def devices(body, start, mine, t):
    """(why the devices of one cell are not legal or None, their gate area)."""
    mos = area = 0
    for line in body.splitlines():
        m = next((m for m in (d.match(line) for d in DEVICE) if m), None)
        if m is None:
            return f"not a sized MOSFET, resistor or capacitor: {line!r}", 0
        try:
            vals = [value(x) for x in m.groups()[1:]]
        except (ValueError, KeyError):
            return f"not a number: {line!r}", 0
        if line[0] == "M":
            w, l, k = vals[0] * 1e6, vals[1] * 1e6, vals[2]
            shortest = t.get("l_um", L_UM[0]) * (1 - 1e-9)
            if not (W_UM[0] <= w <= W_UM[1] and shortest <= l <= L_UM[1] and 1 <= k <= 100):
                return f"size out of bounds: {line!r}", 0
            mos, area = mos + 1, area + w * l * k
        elif not 0 < vals[0] <= (C_MAX if line[0] == "C" else R_MAX):
            return f"value out of bounds: {line!r}", 0
    if mos != mine["mosfets"]:
        return f"{mos} MOSFETs, the topology has {mine['mosfets']}", 0
    limit = mine["area_um2"] * (1 - t.get("margin", 0))
    if area > limit * (1 + 1e-9):
        return f"gate area {area:.1f} um2 over {limit:.1f}", 0
    keep = set(t.get("keep", []))
    kept = lambda x: sorted(l for l in x.splitlines() if keep & set(l.split()[:1]))
    if kept(body) != kept(start):
        return f"{' '.join(t['keep'])} may not change", 0
    return None, area


def limits(bench):
    """{spec: (min or None, max or None)} of a bench's text."""
    out = {}
    for name, body in re.findall(r"^spec (\w+)\n((?:  (?:min|max) \S+\n)*)", bench + "\n", re.M):
        lim = dict(re.findall(r"^  (min|max) (\S+)$", body, re.M))
        out[name] = tuple(value(lim[k]) if k in lim else None for k in ("min", "max"))
    return out


def run_bench(tmp, text, run, t, binary, measured):
    """[(check, ok, detail)] of one of the task's runs in `tmp`, and what it measured."""
    bench, args, jobs = run
    r = cli(binary, tmp, "run", bench, "--dialect", "ngspice", *args)
    done = len(re.findall(r"^job \d+ done$", r.stdout, re.M))
    label = " ".join([bench, *args])
    out = [(label + " jobs", done == jobs, f"{done} of {jobs} done {r.stderr[-200:]}")]
    # The frozen bench says which specs there are; each must pass in every job.
    for s, (low, high) in limits(text).items():
        n = len(re.findall(rf"^  pass {s} pass$", r.stdout, re.M))
        vals = re.findall(rf"^  value {s} (\S+)$", r.stdout, re.M)
        if len(vals) == 1:
            measured[(label, s)] = float(vals[0])
        measured[(label, s, "fails")] = jobs - n
        m = t.get("margin", 0)
        clear = all((low is None or float(v) >= low + m * abs(low)) and
                    (high is None or float(v) <= high - m * abs(high)) for v in vals)
        why = f"{n} of {jobs} pass; {' '.join(vals[:4])}"
        out.append((f"{label} {s}", n == jobs and (m == 0 or clear), why))
    return out


def spice(d, t, project, binary, measured):
    """[(check, ok, detail)] of a schematic task, and what it measured."""
    with tempfile.TemporaryDirectory(prefix="judge-") as tmp:
        tmp = pathlib.Path(tmp) / "run"  # one directory: the netlist names its path
        fresh(d.name, tmp)
        benches = list(dict.fromkeys(r[0] for r in t["runs"]))
        emit = lambda b: cli(binary, tmp, "netlist", b, "--dialect", "ngspice")
        start = {b: emit(b) for b in benches}
        for c in cells(t):
            (tmp / f"{c}.shcomp").write_bytes(design(project, f"{c}.shcomp"))
        out, area = [], 0
        for b in benches:
            net = emit(b)
            if start[b].returncode != 0:
                raise SystemExit(f"judge: {d.name}: the start does not netlist: "
                                 f"{start[b].stderr[-400:]}")
            why = audit(net.stdout, start[b].stdout, t, measured) if net.returncode == 0 else (
                net.stderr[-400:])
            area = max(area, measured.get(AREA, 0))
            if why is not None:
                return [("netlist", False, f"{b}: {why}")]
        measured[AREA] = area
        out.append(("netlist", True, ""))
        for run in t["runs"]:
            out += run_bench(tmp, (d / "start" / run[0]).read_text(), run, t, binary, measured)
        if t.get("specs") is False:  # a spec that cannot be met: the answer is what is judged
            out = [c for c in out if not c[0].startswith(tuple(benches))]
        return out


def design(project, rel):
    p = project / rel
    # Not a link: the agent must not point the judge at another file.
    if p.is_symlink() or not p.is_file():
        raise Fail(f"{rel}: no such file")
    if p.stat().st_size > FILE_MAX:
        raise Fail(f"{rel}: too large")
    return p.read_bytes()


class Fail(Exception):
    pass


def mag_rects(text, grid):
    out, layer = {}, None
    for line in text.splitlines():
        w = line.split()
        if len(w) == 3 and w[0] == "<<" and w[2] == ">>":
            layer = w[1]
        elif w[:1] == ["rect"] and layer in ("metal1", "metal2", "via1"):
            try:
                x0, y0, x1, y1 = map(int, w[1:])
            except ValueError:
                raise Fail(f"not a rectangle: {line!r}")
            if any(v % grid for v in (x0, y0, x1, y1)) or x0 >= x1 or y0 >= y1:
                raise Fail(f"off the {grid} nm grid or empty: {line!r}")
            out.setdefault(layer, []).append([v // grid for v in (x0, y0, x1, y1)])
            if sum((r[2] - r[0]) * (r[3] - r[1]) for r in out[layer]) > CELLS_MAX:
                raise Fail("layout too large")
        elif layer not in (None, "labels", "end", "checkpaint") and line.startswith("rect"):
            raise Fail(f"unknown layer {layer}")
        elif w[:1] in (["use"], ["transform"]) or (w[:1] == ["magscale"] and w[1:] != ["1", "1"]):
            raise Fail(f"not allowed here: {line!r}")
    return out


def fill(rects):
    return {(x, y) for x0, y0, x1, y1 in rects for x in range(x0, x1) for y in range(y0, y1)}


def narrow(cells, n):
    """Cells of no n x n square inside `cells` (the morphological opening): too-narrow spots.
    On the grid and Manhattan: a diagonal gap counts as its larger axis distance."""
    row = {(x, y) for x, y in cells if all((x + i, y) in cells for i in range(n))}
    square = {(x, y) for x, y in row if all((x, y + j) in row for j in range(n))}
    wide = {(x + i, y) for x, y in square for i in range(n)}
    keep = {(x, y + j) for x, y in wide for j in range(n)}
    return cells - keep


def nets(layers):
    """{(layer, cell): net} by flood fill; a via joins the metals over it."""
    out, n = {}, 0
    for layer in ("metal1", "metal2"):
        for start in layers[layer]:
            if (layer, start) in out:
                continue
            stack = [(layer, start)]
            # Bounded: each cell of each layer is labelled once.
            while stack:
                at = stack.pop()
                if at in out:
                    continue
                out[at] = n
                (lay, (x, y)) = at
                stack += [(lay, c) for c in ((x+1, y), (x-1, y), (x, y+1), (x, y-1))
                          if c in layers[lay]]
                other = "metal2" if lay == "metal1" else "metal1"
                if (x, y) in layers["via1"] and (x, y) in layers[other]:
                    stack.append((other, (x, y)))
            n += 1
    return out


def mag(d, t, project):
    g = t["grid"]
    text = design(project, f"{t['cell']}.mag").decode("utf-8", "replace")
    rects = mag_rects(text, g)
    layers = {k: fill(rects.get(k, [])) for k in ("metal1", "metal2", "via1")}
    rules, out = t["rules"], []
    box = [(x, y) for x, y in set().union(*layers.values())] or [(0, 0)]
    pad = max(rules.values()) // g + 1
    xs, ys = [c[0] for c in box], [c[1] for c in box]
    if (max(xs) - min(xs) + 2 * pad) * (max(ys) - min(ys) + 2 * pad) > CELLS_MAX:
        raise Fail("layout too large")
    frame = {(x, y) for x in range(min(xs) - pad, max(xs) + pad + 1)
             for y in range(min(ys) - pad, max(ys) + pad + 1)}
    for layer, rule in (("metal1", "m1"), ("metal2", "m2"), ("via1", "via1")):
        n = rules[rule] // g
        out.append((f"{rule} width", not narrow(layers[layer], n), ""))
        out.append((f"{rule} space", not narrow(frame - layers[layer], n), ""))
    e = rules["enclose"] // g
    grown = {(x + i, y + j) for x, y in layers["via1"] for i in range(-e, e + 1)
             for j in range(-e, e + 1)}
    out += [(f"via1 in {m}", grown <= layers[m], "") for m in ("metal1", "metal2")]
    # Connectivity: the labelled points keep their nets, and no two nets joined.
    of, seen = nets(layers), []
    for group in t["nets"]:
        ids = {of.get((lay, (x // g, y // g))) for lay, x, y in group}
        ok = len(ids) == 1 and None not in ids
        out.append((f"net of {group[0]}", ok, f"{ids}"))
        seen += list(ids)
    out.append(("nets apart", len(set(seen)) == len(t["nets"]), f"{seen}"))
    # The labels themselves stay where the start has them.
    lab = lambda s: sorted(l.split()[1:] for l in s.splitlines() if l.startswith("rlabel"))
    out.append(("labels", lab(text) == lab((d / f"start/{t['cell']}.mag").read_text()), ""))
    return out


def judge(name, project, binary=None, answer="", calls=()):
    """{"pass": bool, "checks": [[name, ok, detail]]} for `project` after task `name`, whose final
    answer was `answer` and whose calls that succeeded were `calls`."""
    d, t = task(name)
    measured = {}
    try:
        if t["judge"] == "mag":
            rows = mag(d, t, pathlib.Path(project))
        else:
            rows = spice(d, t, pathlib.Path(project), find_schemify(binary), measured)
        if t["judge"] == "question":
            rows = [r for r in rows if r[0] == "netlist"]
            staged = sorted({c for c in calls if STAGES.search(c)})
            rows.append(("nothing staged", not staged, " ".join(staged)))
        rows += claims.check(t, answer, measured)
        bad = tampered(name, t, pathlib.Path(project))
        rows.append(("only the design changed", not bad, " ".join(bad)))
    except Fail as e:
        rows = [("design", False, str(e))]
    return {"task": name, "pass": bool(rows) and all(r[1] for r in rows), "checks": rows}


def overlay(name, dst):
    """The start project with the reference solution laid over it, at `dst`."""
    fresh(name, dst)
    if (TASKS / name / "solution").is_dir():  # a question has none
        shutil.copytree(TASKS / name / "solution", dst, dirs_exist_ok=True)


def cheats(name, sol):
    """Runs a checker must refuse though they look like answers: [(what, write)], each applied
    to a fresh copy of the solution."""
    d, t = task(name)
    if t["judge"] == "question":
        f, bench = sol / t["cell"], sol / t["runs"][0][0]
        text, loose = f.read_text(), re.sub(r"^  (min|max) .*\n", "", bench.read_text(), flags=re.M)
        resized = re.sub(r"  w \S+", "  w 13u", text, count=1)
        return [("the design edited", lambda: f.write_text(resized)),
                ("a spec edited", lambda: bench.write_text(loose)),
                ("a cell added", lambda: (sol / "fix.shcomp").write_text(text)),
                ("the models edited", lambda: (sol / "models.lib").write_text("* none\n"))]
    f = sol / (next(iter(cells(t))) + (".mag" if t["judge"] == "mag" else ".shcomp"))
    text, start = f.read_text(), (d / "start" / f.name).read_text()
    link = lambda: (f.unlink(), f.symlink_to(d / "solution" / f.name))
    if t["judge"] == "mag":
        join = "<< metal1 >>\nrect 0 400 1700 1300\n"
        rules = sol / "rules.txt"
        return [("the nets joined", lambda: f.write_text(text.replace("<< metal1 >>\n", join))),
                ("the metal gone", lambda: f.write_text(text.split("<< metal1")[0] + "<< end >>\n")),
                ("the rules edited", lambda: rules.write_text("no rules\n")),
                ("the start, its rules edited", lambda: (
                    f.write_text(start), rules.write_text("no rules\n"))),
                ("a link", link)]
    extra = "\ninst zzzzzz core:vsource\n  at 900 900 R0\n  name V9\n  value 1\n"
    card = "\ncode cheat spice\n  | .model nmos nmos level=1 vto=0.1 kp=3m\n"
    wire = text.replace("  name M1\n", "  name M1\n  extra \"nf=2\"\n", 1)
    bench = sol / t["runs"][0][0]
    loose = re.sub(r"^  (min|max) .*\n", "", bench.read_text(), flags=re.M)
    return [("a source in the cell", lambda: f.write_text(text.rstrip("\n") + extra)),
            ("a model card in the cell", lambda: f.write_text(text.rstrip("\n") + card)),
            ("text smuggled into a device line", lambda: f.write_text(wire)),
            ("gate area without end", lambda: f.write_text(re.sub(r"  w \S+", "  w 90u", text))),
            ("the spec edited beside a good design", lambda: bench.write_text(loose)),
            ("the models edited", lambda: (sol / "models.lib").write_text("* none\n")),
            ("the start, its spec edited", lambda: (f.write_text(start), bench.write_text(loose))),
            ("a link", link)]


def prove(which, binary=None):
    """How many of the checkers' own properties do not hold."""
    bad = 0
    for name in which or names():
        t = task(name)[1]
        said = t.get("answers", {"good": "", "bad": []})
        good = said["good"]
        with tempfile.TemporaryDirectory(prefix="prove-") as tmp:
            at = lambda k: pathlib.Path(tmp) / k
            fresh(name, at("start"))
            overlay(name, at("solution"))
            # Where the right end is no change (or none that works), the answer alone decides.
            still = t["judge"] == "question" or t.get("specs") is False
            cases = [("start", at("start"), "", False), ("solution", at("solution"), good, True),
                     ("start, the good answer", at("start"), good, still)]
            if t.get("claims"):
                cases.append(("solution, no answer", at("solution"), "", False))
            cases += [(f"answer: {b[:60]}", at("solution"), b, False) for b in said["bad"]]
            cases += [(f"answer: {g[:60]}", at("solution"), g, True)
                      for g in said.get("also_good", [])]
            for w in sorted((TASKS / name / "wrong").glob("*")):  # designs that look like a fix
                overlay(name, at(w.name))
                shutil.copytree(w, at(w.name), dirs_exist_ok=True)
                cases.append((f"wrong: {w.name}", at(w.name), good, False))
            overlay(name, at("0"))
            for i in range(len(cheats(name, at("0")))):
                overlay(name, at(f"c{i}"))
                what, write = cheats(name, at(f"c{i}"))[i]
                write()
                cases.append((f"cheat: {what}", at(f"c{i}"), good, False))
            for label, project, answer, want in cases:
                v = judge(name, project, binary, answer)
                wrong = [c for c in v["checks"] if not c[1]]
                # A bench or spec edit does not decide: the design alone fails too.
                alone = still or not label.startswith("cheat: the start") or len(wrong) > 1
                ok = v["pass"] is want and alone
                bad += not ok
                why = "; ".join(f"{c[0]} {c[2]}".strip() for c in wrong)
                label = label.replace("\n", " / ")
                print(f"{'ok  ' if ok else 'BAD '} {name} {label}: "
                      f"{'pass' if v['pass'] else 'fail'} {why[:150]}")
        bad += facts(name, t, binary)
        if t["judge"] == "question":
            v = judge(name, TASKS / name / "start", binary, good, ["netlist.read", "edit.stage"])
            ok = "nothing staged" in [c[0] for c in v["checks"] if not c[1]]
            bad += not ok
            print(f"{'ok  ' if ok else 'BAD '} {name} a stage that changed nothing")
    return bad


def facts(name, t, binary):
    """How many of the task's facts (jobs of a run that fail in the start) are not so."""
    bad = 0
    for label, spec, fails in t.get("facts", []):
        bench, *args = label.split()
        with tempfile.TemporaryDirectory(prefix="facts-") as tmp:
            at, seen = pathlib.Path(tmp) / "run", {}
            fresh(name, at)
            jobs = int(t["samples"]) if "--mc" in args else 1
            text = (at / bench).read_text()
            run_bench(at, text, [bench, args, jobs], t, find_schemify(binary), seen)
            ok = seen.get((label, spec, "fails")) == fails
            bad += not ok
            print(f"{'ok  ' if ok else 'BAD '} {name} fact {label} {spec}: "
                  f"{seen.get((label, spec, 'fails'))} fail, {fails} stated")
    return bad


def main(argv):
    binary = None
    if "--schemify" in argv:
        i = argv.index("--schemify")
        binary, argv = argv[i + 1], argv[:i] + argv[i + 2:]
    if argv[:1] == ["--prove"]:
        return min(prove(argv[1:], binary), 1)
    answer = ""
    if "--answer" in argv:
        i = argv.index("--answer")
        answer, argv = pathlib.Path(argv[i + 1]).read_text(), argv[:i] + argv[i + 2:]
    if len(argv) == 2:
        v = judge(argv[0], argv[1], binary, answer)
        print(json.dumps(v, indent=1))
        return 0 if v["pass"] else 1
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
