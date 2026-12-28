"""A Python plugin's child that serves nothing: it exists so the package's `runs python` tool
rows load. Answers the handshake, then reads until stdin closes."""
import json
import sys

sys.stdin.readline()
sys.stdout.write(json.dumps({"abi": 1, "prefix": "pyscript", "functions": [], "tools": []}) + "\n")
sys.stdout.flush()
for _ in sys.stdin:
    pass
