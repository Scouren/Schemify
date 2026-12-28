"""A minimal Python plugin's child (pyshim.wasm, `child python3 plugin.py`): one function
`mysize.scale`, a counter `mysize.tick`, a tool `mysize.echo` and a long tool `mysize.count`
with progress lines. Reads one JSON line per request on stdin, writes one per answer on stdout."""
import json
import os
import sys
import threading
import time

hello = json.loads(sys.stdin.readline())           # {"abi":1,"root":...,"op_dir":...}
lock = threading.Lock()
ticks = 0


def send(obj):
    with lock:
        sys.stdout.write(json.dumps(obj) + "\n")
        sys.stdout.flush()


def scale(a, b, c=1):
    if a < 0:
        raise ValueError("a must not be negative")
    return a * b * c


def tick(_):
    global ticks
    ticks += 1
    return ticks


FUNCS = {"scale": (2, 3, scale), "tick": (1, 1, tick)}


def count(rid, args):
    for i in range(int(args["n"])):
        send({"id": rid, "progress": "step %d" % (i + 1)})
    send({"id": rid, "result": {"counted": int(args["n"])}, "reload": True})


send({"abi": 1, "prefix": "mysize",
      "functions": [{"name": n, "arity": [lo, hi]} for n, (lo, hi, _) in FUNCS.items()],
      "tools": ["mysize.echo", "mysize.count"]})
for line in sys.stdin:
    req = json.loads(line)
    rid = req["id"]
    if "fn" in req:
        lo, hi, fn = FUNCS[req["fn"]]
        try:
            send({"id": rid, "ok": fn(*req["args"])})
        except ValueError as e:
            send({"id": rid, "err": {"code": "X010", "msg": "mysize.%s: %s" % (req["fn"], e)}})
        except TypeError:
            send({"id": rid, "err": {"code": "X003", "msg": "mysize.%s: numbers only" % req["fn"]}})
    elif req["tool"] == "mysize.echo":
        with open(os.path.join(hello["op_dir"], "echo.txt"), "w") as f:
            f.write(req["args"]["text"])
        send({"id": rid, "result": {"echo": req["args"]["text"], "files": ["echo.txt"]}})
    elif req["tool"] == "mysize.count":
        threading.Thread(target=count, args=(rid, req["args"])).start()
    elif req["tool"] == "mysize.die":
        os._exit(0)
    elif req["tool"] == "mysize.hang":
        time.sleep(60)
    elif req["tool"] == "mysize.open":            # the sandbox test: may it read this path?
        try:
            open(req["args"]["path"]).close()
            send({"id": rid, "result": {"opened": True}})
        except OSError:
            send({"id": rid, "result": {"opened": False}})
    elif req["tool"] == "mysize.peek":
        send({"id": rid, "result": {"peeked": True},
              "reads": ["/etc/hostname", "relative/x", "/etc/hostname", "/a/../b"]})
