"""The child of the zig-child fixture: answers, refuses, dies, hangs, or writes too much."""
import json
import os
import sys
import time


def say(o):
    sys.stdout.write(json.dumps(o) + "\n")
    sys.stdout.flush()


sys.stdin.readline()
say({"abi": 1, "prefix": os.path.basename(os.getcwd()), "functions": [], "tools": []})
for line in sys.stdin:
    r = json.loads(line)
    tool = r["tool"].split(".")[1]
    if tool == "echo":
        say({"id": r["id"], "result": {"echo": r["args"]["text"]}})
    elif tool == "die":
        sys.exit(3)
    elif tool == "hang":
        time.sleep(600)
    elif tool == "flood":
        say({"id": r["id"], "result": "x" * (70 << 10)})
    elif tool == "secret":
        own = r["tool"].split(".")[0] == os.path.basename(os.getcwd())
        say({"id": r["id"], "result": "the secret"} if own else
            {"id": r["id"], "err": {"msg": "no tool %s here" % r["tool"]}})
    else:
        say({"id": r["id"], "err": {"msg": "no tool %s" % r["tool"]}})
