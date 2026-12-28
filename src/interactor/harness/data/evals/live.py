#!/usr/bin/env python3
"""Plays the analog tasks (analog/) with the person's own Claude Code and judges what it left.

    live.py [task...] [--model NAME] [--effort N] [--trials N] [--keep] [--out FILE]
    live.py --fake [task...]      each task's own script of calls instead of a model: checks this
                                  runner, the driver and the tools, and spends nothing

Needs `zig build test-bin` and `zig build`, inside `nix develop`. Without --fake it spends the plan
of whoever is signed in: one conversation a trial, bounded by the task's `wall_s`. Each trial has a
fresh project, state and runtime folder; the login is the person's own. Exit 0: every trial passed
(with --fake: every script ran to its end).
"""
import argparse, json, os, pathlib, shutil, signal, subprocess, sys, tempfile, time

sys.dont_write_bytecode = True
import judge

DRIVER = "eval driver: the task of the environment"
FIXTURES = judge.REPO / "tests/fixtures/agent"


def rows(text):
    """[(kind, state, body)] of what the pane showed."""
    out = []
    for part in ("\n" + text).split("\n## ")[1:]:
        head, _, body = part.partition("\n")
        out.append((*head.split(" ", 1), body))
    return out


def trial(name, args):
    _, t = judge.task(name)
    tmp = pathlib.Path(tempfile.mkdtemp(prefix="sch-"))  # short: a socket path has 108 bytes
    project, seen = tmp / "p", tmp / "rows"
    judge.fresh(name, project)
    (tmp / "run").mkdir(mode=0o700)
    env = os.environ | {
        "XDG_RUNTIME_DIR": str(tmp / "run"), "XDG_STATE_HOME": str(tmp / "state"),
        "SCHEMIFY_EVAL_PROJECT": str(project), "SCHEMIFY_EVAL_PROMPT": t["prompt"],
        "SCHEMIFY_EVAL_EXE": str(judge.REPO / "zig-out/bin/schemify"),
        "SCHEMIFY_EVAL_MODEL": args.model, "SCHEMIFY_EVAL_EFFORT": str(args.effort),
        "SCHEMIFY_EVAL_ROWS": str(seen)}
    if args.fake:
        steps = tmp / "steps"
        lines = [{"call": c, "args": a} for c, a in t["fake"]] + [{"say": "Done."}]
        steps.write_text("".join(json.dumps(x) + "\n" for x in lines))
        env |= {"PATH": f"{FIXTURES}:{env['PATH']}", "FAKE_STEPS": str(steps)}
    began = time.monotonic()
    run = subprocess.Popen([judge.REPO / "zig-out/bin/test", DRIVER], env=env, text=True,
                           stdout=subprocess.PIPE, stderr=subprocess.STDOUT, start_new_session=True)
    try:
        said, _ = run.communicate(timeout=t["wall_s"])
    except subprocess.TimeoutExpired:
        os.killpg(run.pid, signal.SIGKILL)
        said = f"stopped at {t['wall_s']} s"
    shown = rows(seen.read_text()) if seen.is_file() else []
    steps_ = [(state, body.split("\n", 1)[0]) for kind, state, body in shown if kind == "step"]
    answer = next((b for k, _, b in reversed(shown) if k == "text"), "")
    verdict = judge.judge(name, project, answer=answer, calls=[c for s, c in steps_ if s == "ok"])
    out = verdict | {"seconds": round(time.monotonic() - began), "calls": len(steps_), "answer": answer,
                     "refused": sum(s == "failed" for s, _ in steps_), "ended": run.returncode == 0,
                     "why": "" if run.returncode == 0 else said[-2000:], "kept": str(tmp)}
    if not args.keep:
        shutil.rmtree(tmp, ignore_errors=True)
        del out["kept"]
    return out


def main():
    p = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawTextHelpFormatter)
    p.add_argument("tasks", nargs="*")
    p.add_argument("--model", default="")
    p.add_argument("--effort", type=int, default=0)
    p.add_argument("--trials", type=int, default=1)
    p.add_argument("--fake", action="store_true")
    p.add_argument("--keep", action="store_true")
    p.add_argument("--out", type=pathlib.Path)
    args = p.parse_args()
    got = []
    for name in args.tasks or judge.names():
        for _ in range(args.trials):
            r = trial(name, args)
            got.append(r)
            failed = ", ".join(c[0] for c in r["checks"] if not c[1])
            print(f"{'PASS' if r['pass'] else 'fail'} {name:16} {r['seconds']:4} s {r['calls']:3} calls "
                  f"{r['refused']} refused  {failed or r['why'][-200:]}", flush=True)
    if args.out:
        args.out.write_text(json.dumps(got, indent=1) + "\n")
    print(f"{sum(r['pass'] for r in got)} of {len(got)} passed")
    return 0 if all(r["ended"] if args.fake else r["pass"] for r in got) else 1


if __name__ == "__main__":
    sys.exit(main())
