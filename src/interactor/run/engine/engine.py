"""Schemify's netlist engine: SPRack in one warm process, which the app starts and keeps
(src/interactor/run/engine.zig). It writes every netlist and runs the project's Python scripts.

It speaks the plugins' child protocol (docs/plugins/process-plugins.md): one JSON object per line
on stdin and stdout; `import sprack` is paid once. Each tool provides a capability of the core
(`provides` in tools.lua):

  sprack.netlist    netlist.emit       run a job's deck.py (the netlist as a SPRack script), write netlist.cir
  sprack.translate  netlist.translate  a SPICE file in another dialect, with the report
  sprack.to_script  netlist.to_script  a SPICE file as a sprack builder script
  sprack.catalogue  sim.catalogue      SPRack's dialects, runnable simulators, grammars
  sprack.run        sim.run            plan, run and collect one simulation (sprack.jobs)
  sprack.script     script.run         run a project Python script warm, answer exit, log, files
  sprack.read       netlist.read       a SPICE file's statements as JSON (netlist.import), by file

Requests run one at a time, in order (a deck changes the working directory and the standard
streams). Bulk data goes by files; a deck's own output goes to `deck.log` beside it. An answer
over the protocol's line (64 KiB) is an `err`, and a deck's stdin is /dev/null.
"""
import ast
import json
import os
import re
import runpy
import signal
import sys
import traceback

# The protocol owns the real stdin and stdout; whatever a deck, or a program it starts, prints
# goes to stderr, and what it reads is empty.
REPLY = os.fdopen(os.dup(1), "w", encoding="utf-8")
os.dup2(2, 1)
sys.stdout = sys.stderr
REQUESTS = os.fdopen(os.dup(0), "r", encoding="utf-8")
os.dup2(os.open(os.devnull, os.O_RDONLY), 0)
LINE_MAX = 64 << 10

hello = json.loads(REQUESTS.readline())           # {"abi": 1, "root": ..., "op_dir": ...}
ROOT = os.path.realpath(hello["root"])
TOOLS = ["sprack.netlist", "sprack.translate", "sprack.to_script", "sprack.catalogue", "sprack.run",
         "sprack.script", "sprack.read"]


class Bad(Exception):
    """A refusal the caller reads."""


def send(obj):
    line = json.dumps(obj, separators=(",", ":"))
    if len(line) > LINE_MAX:
        msg = ("the answer is %d KiB, over the 64 KiB one answer may be: ask for less (a smaller "
               "file, fewer outputs)" % (len(line) >> 10))
        line = json.dumps({"id": obj["id"], "err": {"code": "X010", "msg": msg}})
    REPLY.write(line + "\n")
    REPLY.flush()


def plain(e):
    """What the caller reads of exception `e`: its message, engine names left out."""
    text = "no %s" % e if isinstance(e, KeyError) else str(e) or type(e).__name__
    return re.sub(r"\b(?:SPRack|sprack|SpiceRack|cktimg|cktImg)\b(?![\w./])", "the netlist engine", text)


def inside(path, what):
    """`path` made real, when it lies inside the project; else Bad."""
    real = os.path.realpath(path)
    if os.path.commonpath([real, ROOT]) != ROOT:
        raise Bad("%s: %s is outside the project" % (what, path))
    return real


def in_kit(real):
    """Whether `real` lies in the project's PDKs or in the kits of `$PDK_ROOT`."""
    roots = [os.path.join(ROOT, ".schemify", "pdks"), os.environ.get("PDK_ROOT")]
    for kits in (os.path.realpath(r) for r in roots if r):
        if os.path.commonpath([real, kits]) == kits:
            return True
    return False


def tail(path):
    """The last non-blank line of a file ("" when there is none)."""
    try:
        with open(path, encoding="utf-8", errors="replace") as f:
            lines = [l.strip() for l in f.read().splitlines() if l.strip()]
    except OSError:
        return ""
    return lines[-1][:400] if lines else ""


# ---- netlist.emit -------------------------------------------------------------------------

def spice_line(call):
    """The SPICE line a builder call of a deck stands for (`c.dc("VIN", "0")`: `.dc VIN 0`), so an
    error names what the person wrote; the call as it is when it is no plain one."""
    try:
        node = ast.parse(call.strip()).body[0].value
        name = node.func.attr
        words = [str(ast.literal_eval(a)) for a in node.args]
        words += ["%s=%s" % (k.arg, ast.literal_eval(k.value)) for k in node.keywords]
    except (SyntaxError, ValueError, AttributeError, IndexError):
        return call.strip()
    if len(name) == 1 and words:  # an element: its letter and its name are one word
        return " ".join([name + words[0]] + words[1:])
    return " ".join(["." + name] + words)


def blamed(e, deck):
    """What exception `e` of `deck` says, a line for each problem: the SPICE line it is in, then
    what is wrong with it."""
    with open(deck, encoding="utf-8", errors="replace") as f:
        lines = f.read().splitlines()

    def of(n, why):
        why = re.sub(r"^\w+: no (\w+) form of this statement can say ", r"\1 cannot say ", why)
        return "%s: %s" % (spice_line(lines[n - 1]), why) if 0 < n <= len(lines) else why

    said = [m.strip() for m in plain(e).splitlines() if m.strip()] or [type(e).__name__]
    at = [re.match(r"- line (\d+): (.*)", m) for m in said]
    if any(at):
        return [of(int(m[1]), m[2]) for m in at if m]
    calls = [f.lineno for f in traceback.extract_tb(e.__traceback__) if f.filename == deck]
    text = re.sub(r"; by name: .*|_Scope\.|\bpositional ", "", said[-1])
    return [of(calls[-1], text) if calls else text]


def run_deck(deck, python_path, log, ours=False):
    """Runs `deck` as `__main__` in its directory, its output in `log`; the exit code (0, or 1
    after an exception or a nonzero `sys.exit`: what is wrong is the log's last lines, for a deck
    of `ours` in the words of the bench it was made from)."""
    here = (os.getcwd(), sys.path[:], sys.argv)
    code = 0
    with open(log, "w", encoding="utf-8", errors="replace") as out:
        os.chdir(os.path.dirname(deck))
        sys.path[:0] = python_path
        sys.argv = [deck]
        sys.stdout = sys.stderr = out
        try:
            runpy.run_path(deck, run_name="__main__")
        except SystemExit as e:
            code = 0 if e.code in (None, 0) else 1
            if code:
                print("exit %s" % (e.code,), file=out)
        except BaseException as e:
            traceback.print_exc(file=out)
            if ours:
                print("", *blamed(e, deck), sep="\n", file=out)
            code = 1
        finally:
            sys.stdout = sys.stderr = sys.__stderr__
            os.chdir(here[0])
            sys.path[:], sys.argv = here[1], here[2]
    return code


def netlist_emit(args):
    d = inside(args["dir"], "dir")
    deck = os.path.join(d, "deck.py")
    if not os.path.isfile(deck):
        raise Bad("no deck.py in %s" % d)
    paths = [p for p in args.get("python_path") or [] if isinstance(p, str)]
    log = os.path.join(d, "deck.log")
    code = run_deck(deck, paths, log, ours=True)
    return {"exit": code, "why": tail(log)}


# ---- netlist.translate, netlist.to_script -------------------------------------------------

def source_text(args):
    """The file's text, and how many lines were put before it: a file whose first line is a
    directive has no title, and SPICE would read that directive as one."""
    for key in ("path", "from", "to"):
        if in_kit(os.path.realpath(os.path.join(ROOT, args.get(key) or ""))):
            raise Bad("%s: %s is a PDK file, which is not read here: name a file of the project"
                      % (key, args[key]))
    for key in ("from", "to"):           # a dialect, or a grammar file: no other file is opened
        word = args.get(key) or ""
        if ("/" in word or os.sep in word) and not word.endswith(".spgrammar"):
            raise Bad("%s: %s is neither a dialect nor a .spgrammar file" % (key, word))
    with open(inside(args["path"], "path"), encoding="utf-8") as f:
        text = f.read()
    if text.lstrip().startswith("."):
        return "* title\n" + text, 1
    return text, 0


def report(r, shift):
    return [dict(severity=e.severity, code=e.code, line=max(e.line - shift, 0), message=e.message) for e in r]


def unread(e, shift):
    """The refusal of a file the engine does not take, its line numbers those of the file."""
    return Bad(re.sub(r"\bline (\d+)", lambda m: "line %d" % (int(m[1]) - shift), plain(e)))


def translate(args):
    import sprack
    text, shift = source_text(args)
    try:
        out = sprack.translate(text, frm=args["from"], to=args["to"], strict=args.get("strict") == "yes")
    except (sprack.SprackError, ValueError) as e:
        raise unread(e, shift)
    return {"deck": str(out), "report": report(out.report, shift)}


def to_script(args):
    import sprack
    text, shift = source_text(args)
    try:
        out = sprack.to_python(text, args["from"])
    except (sprack.SprackError, ValueError) as e:
        raise unread(e, shift)
    return {"script": str(out), "report": report(out.report, shift)}


# ---- netlist.read -------------------------------------------------------------------------

def top_text(text):
    """The cards outside every `.subckt` ... `.ends` block, as written (title line and `.end`
    left out): what netlist.import stages as the bench's code block."""
    out, depth = [], 0
    for i, line in enumerate(text.splitlines()):
        word = line.strip().split(None, 1)[0].lower() if line.strip() else ""
        if i == 0 or word == ".end":
            continue
        if word == ".subckt":
            depth += 1
        elif word == ".ends":
            depth = max(depth - 1, 0)
        elif depth == 0:
            out.append(line)
    return "\n".join(out).strip("\n") + "\n"


def read(args):
    """SPRack's reading of a SPICE file: {circuit (the core JSON), top, gaps}, written to
    `out_file` (it is larger than one protocol line); the answer counts the statements."""
    import sprack
    text, shift = source_text(args)
    out, own = inside(args["out_file"], "out_file"), os.path.join(ROOT, ".schemify")
    if os.path.commonpath([out, own]) != own or in_kit(out):
        raise Bad("out_file: %s is not under the project's .schemify" % args["out_file"])
    try:
        c = sprack.read(text, args["from"])
    except (sprack.SprackError, ValueError) as e:
        raise unread(e, shift)
    circuit = json.loads(c.to_json())
    gaps = ["line %s: %s" % (e.line - shift, e.message) for e in c.read_report]
    with open(out, "w", encoding="utf-8") as f:
        json.dump({"circuit": circuit, "top": top_text(text), "gaps": gaps}, f)
    return {"out_file": out, "stmts": len(circuit["stmts"]), "gaps": len(gaps)}


# ---- sim.catalogue ------------------------------------------------------------------------

def catalogue(args):
    import sprack
    from sprack import jobs
    grammars = []
    for g in args.get("grammars") or []:
        row = {"path": g, "name": os.path.basename(g)[: -len(".spgrammar")] if g.endswith(".spgrammar") else g}
        try:                                  # writing a one-line deck compiles the grammar
            sprack.translate("* t\n.end\n", frm="ngspice", to=g, strict=False)
            row["ok"] = True
        except (sprack.SprackError, ValueError, OSError) as e:
            row.update(ok=False, error=plain(e))
        grammars.append(row)
    return {
        "dialects": list(sprack.dialects()),
        "runnable": list(jobs._TOOLS),
        "kinds": {k: list(v["writers"]) for k, v in sprack.KINDS.items()},
        "grammars": grammars,
    }


# ---- sim.run ------------------------------------------------------------------------------

def sim_run(args, progress):
    import sprack
    from sprack import jobs
    deck = inside(args["deck"], "deck")
    work = inside(args["workdir"], "workdir")
    progress("planning")
    here = os.getcwd()
    os.chdir(os.path.dirname(deck))
    try:
        c = runpy.run_path(deck, run_name="__main__")["c"]
        job = c.job(args["dialect"], work)
        version = jobs.tool_version(args["dialect"])
    except (sprack.SprackError, ValueError, KeyError) as e:
        raise Bad(plain(e))
    finally:
        os.chdir(here)
    progress("running %s" % job.tool)
    try:
        p = jobs.run(job, timeout=float(args.get("timeout_s") or 600))
    except sprack.SprackError as e:
        raise Bad(plain(e))
    progress("done")
    return {"tool": job.tool, "version": version, "exit": p.returncode, "files": job.outputs | job.inputs}


# ---- script.run ---------------------------------------------------------------------------

class Timeout(BaseException):
    """The script ran past its `timeout_s` (no `Exception`: a script's own handler lets it by)."""


def stamps(d):
    """Every file under `d` (hidden directories skipped) with its modification time."""
    out = {}
    for base, dirs, names in os.walk(d):
        dirs[:] = [x for x in dirs if not x.startswith(".")]
        for n in names:
            p = os.path.join(base, n)
            try:
                out[p] = os.stat(p).st_mtime_ns
            except OSError:
                pass
    return out


def script_run(args):
    """Runs a project script like a deck (warm, in its directory, output to `<stem>.log`); the
    project files it wrote are the answer's `files` (project paths).
    ponytail: the project is walked before and after (hidden directories skipped); keep a
    file list per project if that ever shows on a big one."""
    path = inside(args["path"], "path")
    if not path.endswith(".py") or not os.path.isfile(path):
        raise Bad("path: %s is not a .py file" % args["path"])
    log = os.path.splitext(path)[0] + ".log"
    if args.get("simulator"):            # the one the person picked: a testbench names none
        os.environ["SCHEMIFY_SIMULATOR"] = args["simulator"]
    else:
        os.environ.pop("SCHEMIFY_SIMULATOR", None)
    before = stamps(ROOT)
    limit = args.get("timeout_s")
    limit = 600 if limit is None else int(limit)      # 0: as long as it takes (a kept script)

    def ring(_signum, _frame):
        raise Timeout("stopped after %d s (timeout_s)" % limit)

    old = signal.signal(signal.SIGALRM, ring)
    signal.alarm(limit)
    try:
        code = run_deck(path, [], log)
    finally:
        signal.alarm(0)
        signal.signal(signal.SIGALRM, old)
    after = stamps(ROOT)
    wrote = sorted(p for p, t in after.items() if p != log and before.get(p) != t)
    return {"exit": code, "why": tail(log), "log": log, "files": [os.path.relpath(p, ROOT) for p in wrote]}


# ---- the loop -----------------------------------------------------------------------------

def main():
    send({"abi": 1, "prefix": "sprack", "functions": [], "tools": TOOLS})
    import sprack  # noqa: F401  (warm: every deck's own import is then free)
    for line in REQUESTS:
        req = json.loads(line)
        rid, args = req["id"], req.get("args") or {}
        try:
            tool = req.get("tool")
            if tool == "sprack.netlist":
                out = netlist_emit(args)
            elif tool == "sprack.translate":
                out = translate(args)
            elif tool == "sprack.to_script":
                out = to_script(args)
            elif tool == "sprack.catalogue":
                out = catalogue(args)
            elif tool == "sprack.run":
                out = sim_run(args, lambda s: send({"id": rid, "progress": s}))
            elif tool == "sprack.script":
                out = script_run(args)
            elif tool == "sprack.read":
                out = read(args)
            else:
                raise Bad("unknown tool %s" % tool)
            send({"id": rid, "result": out})
        except BaseException as e:                # a failed deck is an answer, not a crash
            send({"id": rid, "err": {"code": "X010", "msg": plain(e).replace("\n", " ")[-1000:]}})


main()
