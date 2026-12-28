"""A Schemify plugin in Python: a function for expressions (`hello.scale(2, 3)` in a cell's
parameter) and a tool for the agent (`hello.greet`, described in config/tools.lua).

Schemify starts it once and talks to it in lines of JSON: a request on stdin, an answer on stdout.
Use stderr for your own prints."""
import json
import sys


def scale(a, b):
    return a * b


def greet(args):
    return {"text": "Hello, %s" % args["name"]}


FUNCTIONS = {"scale": (scale, 2)}  # name: (the function, how many arguments)
TOOLS = {"hello.greet": greet}


def answer(request):
    if "fn" in request:
        return {"ok": FUNCTIONS[request["fn"]][0](*request["args"])}
    return {"result": TOOLS[request["tool"]](request["args"])}


def main():
    host = json.loads(sys.stdin.readline())  # {"abi": 1, "root": the project, "op_dir": your files}
    hello = {"abi": host["abi"], "prefix": "hello", "tools": list(TOOLS),
             "functions": [{"name": k, "arity": [n, n]} for k, (_, n) in FUNCTIONS.items()]}
    print(json.dumps(hello), flush=True)
    for line in sys.stdin:
        request = json.loads(line)
        try:
            out = answer(request)
        except Exception as e:  # said to the person, or to the agent
            out = {"err": {"msg": "%s: %s" % (type(e).__name__, e)}}
        print(json.dumps({"id": request["id"], **out}), flush=True)


if __name__ == "__main__":
    main()
