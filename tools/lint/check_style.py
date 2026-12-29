#!/usr/bin/env python3
"""The code rules no compiler checks, over src/, tools/ and build.zig. `zig build lint` and
tools/gate run it; exits 1 on a violation that tools/lint/style_debt.tsv does not hold as debt.

Rules, per file (each a `rule` name in the output and in the debt file):
  size      <= 500 code lines (non-blank, non-comment) before the first top-level `test`
  fn-length a function (`fn` to its closing brace) <= 70 lines
  column    a line <= 100 columns (code points)
  header    the file opens with `//!`
  layer     no upward import across layers: entity imports no interactor, presenter or view;
            presenter imports no interactor or view
  dead      (whole tree) a declaration no other line names: a private one in its file, a `pub`
            one in src/. Zig reports neither
  records   (whole tree) the UI's own rows (Lua): a `style` or `node` declared twice in one file, a
            style class no code or record names (`tab-*` is for packages' marketplace tabs)
  links     (whole tree) a page of docs/ that some code, README or page names exists
  test-root src/test.zig, the test binary's root, lists every file of src/ that holds a test
  history   a comment says what the code does now, not where it came from: no "main's", "port
            of", phase or decision numbers, or sections of a spec (git keeps the history); nor
            does a text the person reads name a decision or a spec section
  print     (src/, not perf*.zig) a `std.debug.print` runs only on a failure path or behind a
            guard (see `quiet`): a passing test is silent
  tidy      (src/, build.zig) an error of tools/lint/perf_tidy.py

There is no rule that asks for a comment or an assert by count: both were met with filler.

The debt file has a row per module (src/<layer>/<name>, src/abi, src/router; any other file is its
own) and rule: the violations allowed there. More fails; fewer asks for `--debt`, which rewrites
the file and refuses to raise a row (`--debt --raise` when a rule is added).

Usage: check_style.py [<file-or-dir>...]     (none: the whole tree)
       check_style.py --debt [--raise]       rewrites tools/lint/style_debt.tsv
       check_style.py --fix                  rewrites src/test.zig from the tree
       check_style.py --tests <file>...      the `zig build test --` texts that pick the tests
                                             of the folders holding the files
       check_style.py --self-test
"""

import collections
import os
import re
import subprocess
import sys
import tempfile

MAX_CODE_LINES = 500
MAX_FN_LINES = 70
MAX_COLUMNS = 100
REPO = os.path.dirname(os.path.dirname(os.path.dirname(os.path.abspath(__file__))))
ROOTS = ["src", "tools", "build.zig"]
# Guest code built by plugin authors' Zig (0.16), deliberately bad lint fixtures, spikes.
# pyshim.zig is a wasm module of its own: the plugin host calls its exports by name.
EXCLUDE = ("deps/", "tools/lint/fixtures/", "src/interactor/plugin/pyshim.zig")
SKIP_DIRS = {".git", "zig-out", ".zig-cache", "zig-pkg", "target", "node_modules"}
DEBT = os.path.join(REPO, "tools/lint/style_debt.tsv")
INTERNAL = re.compile(r'"[^"]*(?:\bD\d{1,2}[:)]|\bspec §|not yet ported)')
SHEETS = ["builtin/default-ui/ui.lua", "builtin/default-ui/modern.lua",
          "src/core_layer.lua", "src/core_light.lua"]
ROW = re.compile(r'\{\s*"(style|node)",\s*"([^"]+)"')
CLASS = re.compile(r"[a-zA-Z][\w-]*(?:\.[\w-]+)*")
FORBIDDEN = {"entity": {"interactor", "presenter", "view"}, "presenter": {"interactor", "view"}}

FN = re.compile(r"^(\s*)(?:pub\s+)?(?:export\s+|extern\s+(?:\"\w+\"\s+)?|inline\s+|noinline\s+)*fn\s+(@?\w+)")
# A condition or failure arm opening the block a print sits in.
GUARD = re.compile(r"\bif \(|\bwhile \(|\bcatch\b|\borelse\b|\belse\b|\berrdefer\b|=>")
EARLY_EXIT = re.compile(r"^\s*if \(.*\)\s*(return|continue)\b")
DECL = re.compile(r"^(pub\s+)?(inline\s+)?fn\s|^test\b")
IMPORT = re.compile(r'@import\("([^"]+)"\)')
HISTORY = re.compile(r"\bmain's\b|\b(?:as|from|in|on|to|like) main(?: does| did)?[,.;:)]|\b[Gg]oldens? from main\b|"
                     r"\b[Pp]ort(?:ed)? (?:of|from) (?!Rust `libm)|\bnot ported\b|\bdocs/(?:port|plans)/|crates/|"
                     r"\bmigration phase\b|\bphase \d|\bdecision \d|\bD\d{1,2}\b|\bspec §")
TEST = re.compile(r"^test\b", re.M)
NAMED = re.compile(r"^([ \t]*)(pub )?(?:inline |noinline |threadlocal )*(?:const|var|fn) (\w+)", re.M)
WORD = re.compile(r"[A-Za-z_]\w*")
# Roots of their own binaries.
NOT_TESTED = {"src/test.zig", "src/test_cli.zig"}


def rel(path):
    return os.path.relpath(os.path.abspath(path), REPO).replace(os.sep, "/")


def layer(path):
    parts = path.split("/")
    return parts[1] if len(parts) > 2 and parts[0] == "src" else None


def module(path):
    parts = path.split("/")
    if parts[0] == "src" and len(parts) > 2 and parts[1] in ("abi", "router"):
        return "/".join(parts[:2])
    if parts[0] == "src" and len(parts) > 3:
        return "/".join(parts[:3])
    # A root file's own folder (src/app.zig, src/app/*.zig) is part of its module.
    if parts[0] == "src" and len(parts) == 3 and os.path.exists(os.path.join(REPO, "src", parts[1] + ".zig")):
        return f"src/{parts[1]}.zig"
    return path


def functions(lines):
    """(first line index, last line index, name) of every fn with a body; zig fmt closes a
    body with `}` at the `fn` line's indent."""
    out = []
    for i, line in enumerate(lines):
        m = FN.match(line)
        if not m:
            continue
        close = m.group(1) + "}"
        j = i
        while j < len(lines) and not lines[j].rstrip().endswith(("{", ";")):
            j += 1
        if j >= len(lines) or lines[j].rstrip().endswith(";"):
            continue  # extern or type-only declaration
        k = j + 1
        while k < len(lines) and not lines[k].startswith(close):
            k += 1
        out.append((i, min(k, len(lines) - 1), m.group(2)))
    return out


def check_file(path, rows):
    """Appends (path, line, rule, message) to rows."""
    with open(os.path.join(REPO, path), encoding="utf-8") as f:
        lines = f.read().split("\n")
    first = next((k for k, l in enumerate(lines) if l.strip()), None)
    if first is None:
        return
    if not lines[first].startswith("//!"):
        rows.append((path, first + 1, "header", "file must open with a `//!` header"))
    test_at = next((k for k, l in enumerate(lines) if re.match(r"^test\b", l)), len(lines))
    code = sum(1 for l in lines[:test_at] if l.strip() and not l.lstrip().startswith("//"))
    if code > MAX_CODE_LINES:
        rows.append((path, 1, "size", f"{code} code lines before tests (max {MAX_CODE_LINES})"))
    for n, l in enumerate(lines, 1):
        if len(l) > MAX_COLUMNS:
            rows.append((path, n, "column", f"{len(l)} columns (max {MAX_COLUMNS})"))
        if "//" in l and HISTORY.search(l[l.index("//"):]):
            rows.append((path, n, "history", "says where the code came from, not what it does"))
        elif INTERNAL.search(l):
            rows.append((path, n, "history", "a text the person reads names an internal decision or spec"))
    for a, b, name in functions(lines):
        if b - a + 1 > MAX_FN_LINES:
            rows.append((path, a + 1, "fn-length", f"`{name}` is {b - a + 1} lines (max {MAX_FN_LINES})"))
    check_layers(path, lines, rows)
    if path.startswith("src/") and not re.search(r"(^|/)perf\w*\.zig$", path):
        for n, l in enumerate(lines, 1):
            if "debug.print(" in l and not l.lstrip().startswith("//") and not quiet(lines, n - 1):
                rows.append((path, n, "print", "prints on success: `zig build` shows a passing "
                             "test's stderr as `failed command`; print on a failure path only"))


def quiet(lines, i):
    """The print on line i runs only on a failure path or behind a guard: a condition or
    failure arm encloses it, an `if (..) return/continue` precedes it in its block, it sits in
    a non-test fn that returns an error, or the file times a ReleaseFast-only budget."""
    if GUARD.search(lines[i].split("debug.print(")[0]):
        return True
    if any("builtin.mode != .fast" in l for l in lines):
        return True
    indent = len(lines[i]) - len(lines[i].lstrip())
    for k in range(i - 1, -1, -1):
        l = lines[k]
        if not l.strip() or l.lstrip().startswith("//"):
            continue
        at = len(l) - len(l.lstrip())
        if at == indent and EARLY_EXIT.match(l):
            return True
        if at >= indent:
            continue
        if l.lstrip().startswith(")"):
            indent = at + 1  # a multi-line condition: look at the line that opened it
            continue
        indent = at
        if at == 0:
            head = next((h for h in range(k, -1, -1) if DECL.match(lines[h])), None)
            if head is None or lines[head].startswith("test"):
                return False
            end = next((e for e in range(i, len(lines)) if lines[e].startswith("}")), len(lines))
            return any("return error." in x for x in lines[head:end])
        if GUARD.search(l) or EARLY_EXIT.match(l):
            return True
    return False


def check_layers(path, lines, rows):
    banned = FORBIDDEN.get(layer(path))
    if not banned:
        return
    for n, l in enumerate(lines, 1):
        if l.lstrip().startswith("//"):
            continue
        for name in IMPORT.findall(l):
            if not name.endswith(".zig"):
                continue
            target = rel(os.path.join(REPO, os.path.dirname(path), name))
            if layer(target) in banned:
                rows.append((path, n, "layer", f"{layer(path)} imports {layer(target)} (`{name}`)"))


def tree_files(paths):
    for p in paths:
        p = rel(p)
        full = os.path.join(REPO, p)
        if os.path.isfile(full):
            if p.endswith(".zig") and not p.startswith(EXCLUDE):
                yield p
            continue
        for d, dirs, files in os.walk(full):
            dirs[:] = sorted(x for x in dirs if x not in SKIP_DIRS and not x.startswith("."))
            for f in sorted(files):
                fp = rel(os.path.join(d, f))
                if f.endswith(".zig") and not fp.startswith(EXCLUDE):
                    yield fp


def scan(paths, whole=True):
    """The violation rows over the files under paths."""
    rows, files = [], list(tree_files(paths))
    for p in files:
        check_file(p, rows)
    if not whole:
        return rows + tidy(files)
    return rows + tidy(files) + test_root() + dead([p for p in files if p.startswith("src/")]) + records() + links()


def dead(files):
    """A row per declaration of src/ that nothing names."""
    code = {}
    for p in files:
        with open(os.path.join(REPO, p), encoding="utf-8") as f:
            text = re.sub(r"(?m)^\s*//.*$", "", f.read())
        code[p] = re.sub(r'(?m)(?<!:)//[^"\n]*$', "", text)
    own = {p: collections.Counter(WORD.findall(s)) for p, s in code.items()}
    whole = sum(own.values(), collections.Counter())
    rows = []
    for p, s in code.items():
        for m in NAMED.finditer(s):
            indent, public, name = m.groups()
            seen = whole if public or indent else own[p]
            if seen[name] == 1 and name not in ("_", "main", "panic", "std_options"):
                rows.append((p, s.count("\n", 0, m.start(3)) + 1, "dead",
                             f"nothing names `{name}`"))
    return rows


def records():
    """A row per repeated or unused name in the app's own UI records."""
    sheets = [p for p in SHEETS if os.path.exists(os.path.join(REPO, p))]
    listed = subprocess.run(["git", "-C", REPO, "ls-files", "-co", "--exclude-standard", "src", "builtin", "sdk"],
                            capture_output=True, text=True).stdout.split("\n")
    used, rows, defs = set(), [], []
    for p in sheets + [p for p in listed if p.endswith((".zig", ".lua", ".py", ".rs")) and p not in sheets]:
        if not os.path.exists(os.path.join(REPO, p)):
            continue
        seen = set()
        with open(os.path.join(REPO, p), encoding="utf-8") as f:
            text = f.read()
        for m in ROW.finditer(text) if p in sheets else ():
            i = text.count("\n", 0, m.start()) + 1
            if m.groups() in seen:
                rows.append((p, i, "records", f"`{m.group(1)} {m.group(2)}` is declared twice"))
            seen.add(m.groups())
            if m.group(1) == "style":
                defs.append((p, i, m.group(2)))
        used.update(CLASS.findall(ROW.sub("", text) if p in sheets else text))
    plain = re.compile(r"(?:core\.)?(?!tab-)[a-z]+-[a-z0-9-]+")
    return rows + [(p, i, "records", f"nothing uses the class `{c}`")
                   for p, i, c in defs if plain.fullmatch(c) and c not in used]


def links():
    """A row per mention of a document that is not there."""
    listed = subprocess.run(["git", "-C", REPO, "ls-files", "src", "tools", "docs", "builtin", "packaging",
                             ".github", "README.md", "AGENTS.md", "build.zig", "flake.nix"],
                            capture_output=True, text=True).stdout.split("\n")
    rows = []
    for p in listed:
        full = os.path.join(REPO, p)
        if not p or not os.path.isfile(full) or p.endswith((".png", ".wasm", ".pyc")):
            continue
        with open(full, encoding="utf-8", errors="replace") as f:
            for i, line in enumerate(f, 1):
                for m in re.finditer(r"(?<![\w/.-])(docs/[\w./-]+\.md)", line):
                    if "LCGF" in line or os.path.exists(os.path.join(REPO, m.group(1))):
                        continue
                    rows.append((p, i, "links", f"`{m.group(1)}` is not there"))
                # A page's own links, from where it stands (one in `code` is an example).
                for m in re.finditer(r"\]\((?!https?:|#|mailto:)([^)#]+)", re.sub(r"`[^`]*`", "", line)
                                     if p.endswith(".md") else ""):
                    if not os.path.exists(os.path.join(REPO, os.path.dirname(p), m.group(1))):
                        rows.append((p, i, "links", f"the link `{m.group(1)}` leads nowhere"))
    return rows


def test_files():
    """The files of src/ that hold a test."""
    for p in tree_files([os.path.join(REPO, "src")]):
        with open(os.path.join(REPO, p), encoding="utf-8") as f:
            if p not in NOT_TESTED and TEST.search(f.read()):
                yield p


def fix():
    """Rewrites src/test.zig from the tree."""
    lines = [f'    _ = @import("{p[4:]}");\n' for p in sorted(test_files())]
    with open(os.path.join(REPO, "src/test.zig"), "w", encoding="utf-8") as f:
        f.write("//! The root of the test binary: every file of `src/` that holds a test. "
                "Written by\n//! `tools/lint/check_style.py --fix`; the gate fails when it is "
                "stale.\n\ntest {\n" + "".join(lines) + "}\n")


def test_root():
    """A row per test file src/test.zig leaves out, or names though it holds no test."""
    root = os.path.join(REPO, "src/test.zig")
    if not os.path.exists(root):
        return []
    with open(root, encoding="utf-8") as f:
        listed = {"src/" + n for n in IMPORT.findall(f.read())}
    have = set(test_files())
    return [(p, 1, "test-root", "not in src/test.zig, so its tests do not run: "
             "tools/lint/check_style.py --fix") for p in have - listed] + [
        ("src/test.zig", 1, "test-root", f"{p} holds no test") for p in listed - have]


def tidy(files):
    """tools/lint/perf_tidy.py's errors over the files `zig build lint` checks (src/, build.zig),
    as `tidy` rows (warnings are advice, as in lint)."""
    script = os.path.join(REPO, "tools/lint/perf_tidy.py")
    files = [f for f in files if f.startswith("src/") or f == "build.zig"]
    if not files or not os.path.exists(script):
        return []
    out = subprocess.run([sys.executable, script, *files], cwd=REPO, capture_output=True,
                         text=True).stdout
    found = re.findall(r"^([^:\n]+):(\d+): error: (.*)$", out, re.M)
    # Length is `column`'s and `fn-length`'s.
    return [(path, int(n), "tidy", msg) for path, n, msg in found if "-too-long]" not in msg]


def debt():
    """{(module, rule): allowed} from the debt file."""
    if not os.path.exists(DEBT):
        return {}
    with open(DEBT, encoding="utf-8") as f:
        rows = (line.rstrip("\n").split("\t") for line in f if not line.startswith("#"))
        return {(m, r): int(n) for m, r, n in rows}


def counts(rows):
    out = {}
    for path, _, rule, _ in rows:
        key = (module(path), rule)
        out[key] = out.get(key, 0) + 1
    return out


def changed():
    """The files that differ from HEAD, untracked ones included."""
    def git(*args):
        return subprocess.run(["git", *args], cwd=REPO, capture_output=True, text=True).stdout.split()
    return {*git("diff", "--name-only", "HEAD"), *git("ls-files", "--others", "--exclude-standard")}


def report(rows, whole):
    allowed, have = debt(), counts(rows)
    over = {k for k, n in have.items() if n > allowed.get(k, 0)}
    new = changed()
    for path, n, rule, msg in sorted(rows):
        # Of a module with debt, only what the working tree touched: the rest is known.
        if (module(path), rule) in over and ((module(path), rule) not in allowed or path in new):
            print(f"{path}:{n}: {rule}: {msg}")
    for m, r in sorted(over & set(allowed)):
        print(f"{m}: {r}: {have[m, r]} against {allowed[m, r]} in tools/lint/style_debt.tsv")
    if whole and not over and any(have.get(k, 0) < n for k, n in allowed.items()):
        print("check_style: the debt shrank: run tools/lint/check_style.py --debt")
    return 1 if over else 0


def write_debt(rows, may_raise):
    allowed, have = debt(), counts(rows)
    up = [k for k, n in have.items() if n > allowed.get(k, 0)]
    if up and not may_raise:
        print("check_style: these grew, fix them:", *(f"{m} {r}" for m, r in sorted(up)), sep="\n  ")
        return 1
    with open(DEBT, "w", encoding="utf-8") as f:
        f.write("# Violations allowed per module and rule; written by tools/lint/check_style.py --debt.\n")
        f.writelines(f"{m}\t{r}\t{n}\n" for (m, r), n in sorted(have.items()))
    return 0


def print_tests(files):
    """`src/entity/doc/open.zig` -> `entity.doc.`: the tests' names start with their folder."""
    folders = {module(rel(f)) for f in files if rel(f).startswith("src/")}
    for f in sorted(x for x in folders if x != "src/test.zig"):
        print(f[len("src/"):].removesuffix(".zig").replace("/", ".") + ".")


def self_test():
    good = '''//! Demo.
const std = @import("std");
const assert = std.debug.assert;

// tidy: hot
pub fn count(src: []const u8) u32 {
    assert(src.len < 10);
    const n: u32 = @intCast(src.len);
    assert(n < 10);
    if (n > 5) std.debug.print("big\\n", .{});
    return n;
}
'''
    bad = '''const view = @import("../../view/x.zig");
pub fn f() void {
    std.debug.print("hi", .{});
''' + "    _ = 1;\n" * 80 + "}\n// " + "x" * 120 + "\n"
    global REPO
    saved = REPO
    with tempfile.TemporaryDirectory() as t:
        REPO = t
        os.makedirs(os.path.join(t, "src/entity/demo"))
        for name, body in (("good.zig", good), ("bad.zig", bad)):
            with open(os.path.join(t, "src/entity/demo", name), "w") as f:
                f.write(body)
        rows = scan([os.path.join(t, "src/entity/demo/good.zig")], whole=False)
        assert rows == [], rows
        rows = scan([os.path.join(t, "src/entity/demo/bad.zig")], whole=False)
        got = {r for _, _, r, _ in rows}
        assert got == {"header", "fn-length", "column", "layer", "print"}, got
        with open(os.path.join(t, "src/entity/demo/x.zig"), "w") as f:
            f.write('//! Port of main\'s x.\ntest "x" {}\n')
        assert [r[2] for r in scan([os.path.join(t, "src/entity/demo/x.zig")], whole=False)] == ["history"]
        with open(os.path.join(t, "src/entity/demo/y.zig"), "w") as f:
            f.write("//! Y.\nconst gone = 1;\npub const kept = 2;\nconst z = kept;\n// gone\n"
                    "pub fn f() u8 {\n    return z;\n}\n")
        names = [r[3] for r in dead(["src/entity/demo/y.zig"])]
        assert names == ["nothing names `gone`", "nothing names `f`"], names
        with open(os.path.join(t, "src/test.zig"), "w") as f:
            f.write('//! Root.\ntest {\n    _ = @import("entity/demo/good.zig");\n}\n')
        assert sorted(r[0] for r in test_root()) == ["src/entity/demo/x.zig", "src/test.zig"]
    REPO = saved
    print("check_style: self-test passed")
    return 0


def main(argv):
    if argv == ["--self-test"]:
        return self_test()
    if argv[:1] == ["--tests"]:
        return print_tests(argv[1:]) or 0
    if argv == ["--fix"]:
        return fix() or 0
    tree = [os.path.join(REPO, r) for r in ROOTS]
    if argv[:1] == ["--debt"]:
        return write_debt(scan(tree), argv[1:] == ["--raise"])
    return report(scan(argv or tree, whole=not argv), whole=not argv)


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
