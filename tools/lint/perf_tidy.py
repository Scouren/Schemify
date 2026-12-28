#!/usr/bin/env python3
"""perf_tidy: a mechanical-sympathy linter for Zig.

It enforces the rules from "Software Fundamentals for the LLM Era" that a
compiler will not: layout, allocation, branching, SIMD hygiene, concurrency,
I/O batching and assertion discipline.

    perf_tidy.py [--strict] PATH...
    perf_tidy.py --list-rules

Exit status is 1 when an error-level finding remains, so it can gate a build.
Python 3.9+, standard library only.

Annotations, written as comments in the source:

    // tidy: hot-file                 every function in this file is a hot path
    // tidy: hot                      the next function is a hot path
    // tidy: allow(rule) reason       silence `rule` on this line or the next
    // tidy: allow-fn(rule) reason    silence `rule` in the next function or type
    // tidy: allow-file(rule) reason  silence `rule` in the whole file

A reason is mandatory. An allow without one is itself a finding.
"""

from __future__ import annotations

import argparse
import bisect
import dataclasses
import re
import sys
from pathlib import Path

SKIPPED_DIRECTORIES = {"zig-out", ".zig-cache"}

FUNCTION_LINES_MAX = 70      # Tiger Style: a function fits on one screen.
LINE_COLUMNS_MAX = 100       # Tiger Style: two files side by side.
PARAMETERS_MAX = 6           # System V passes six integer arguments in registers.
GENERIC_LINES_MAX = 25       # Larger generic bodies are copied per instantiation.
INLINE_LINES_MAX = 20
ASSERTION_FREE_LINES_MAX = 15

WARNINGS = {
    "allocation-in-loop", "io-call-in-loop", "missing-reserve", "large-generic-function",
    "missing-assertion",
}


# Rule catalog: rule -> (article topic, what it enforces). `--list-rules` prints it,
# and the self-test fails if a rule is reported that is not listed here.
RULES = {
    # 1. Clean code
    "function-too-long": (1, "A function is at most 70 lines."),
    "line-too-long": (1, "A line is at most 100 columns."),
    "recursion": (1, "No recursion without a stated depth bound."),
    "dynamic-dispatch-in-hot-path": (1, "No function-pointer calls on a hot path."),
    # 2. API design
    "too-many-parameters": (2, "At most six parameters: more spill out of the registers."),
    "bool-parameters": (2, "At most one bool parameter: use an enum or an options struct."),
    "global-allocator-in-library": (2, "Library code takes its allocator as a parameter."),
    # 3. Data-oriented design
    "linked-list": (3, "No linked lists."),
    "nested-growable": (3, "No growable array of growable arrays: flatten it."),
    "struct-padding": (3, "Fixed-layout structs are ordered so that no padding is wasted."),
    "bool-heavy-struct": (3, "No struct with three or more bool fields."),
    "missing-size-assert": (3, "Every struct in a hot file pins its size at compile time."),
    "arch-sized-field": (3, "No usize fields in hot structs: choose the width."),
    # 4. Branchless programming
    "branch-in-hot-loop": (4, "A branch in a hot loop is removed or justified in a comment."),
    "manual-bit-trick": (4, "Use the popcount and count-zeros intrinsics, not a bit loop."),
    "division-in-hot-loop": (4, "No division by a run-time value in a hot loop."),
    # 5. SIMD
    "fixed-vector-width": (5, "Vector widths come from the target, not from a literal."),
    "default-prefetch-options": (5, "@prefetch spells out its options."),
    # 6. Parallelism
    "float-reduction-single-chain": (6, "A hot float reduction uses several accumulators or SIMD."),
    "atomic-array-unpadded": (6, "Adjacent atomics are padded to separate cache lines."),
    "lock-in-hot-path": (6, "No mutex on a hot path."),
    "seqcst-unjustified": (6, "Sequentially consistent ordering is justified in a comment."),
    # 7. Measurement
    "benchmark-without-black-box": (7, "Timing code hides its inputs and results from the optimizer."),
    # 8. Allocation
    "allocation-in-hot-path": (8, "No allocation on a hot path."),
    "allocation-in-loop": (8, "No allocation inside a loop (warning)."),
    "missing-reserve": (8, "A list filled by a counted loop reserves its capacity first (warning)."),
    # 10. Working with the compiler
    "member-accumulator": (10, "A loop accumulates into a local, not through a pointer or member."),
    "large-generic-function": (10, "A generic function over 25 lines is split into a thin shell and a body (warning)."),
    "inline-always-large": (10, "No forced inlining of a function over 20 lines."),
    "float-mode-unjustified": (10, "@setFloatMode(.optimized) is justified in a comment."),
    # 12. I/O
    "unbuffered-writer": (12, "No writer with an empty buffer."),
    "print-in-loop": (12, "No print call inside a loop."),
    "flush-in-loop": (12, "No flush inside a loop."),
    "io-call-in-loop": (12, "No open, stat or sync call inside a loop (warning)."),
    # 13. Correctness
    "missing-assertion": (13, "A function over 15 lines asserts something."),
    "compound-assertion": (13, "One condition per assertion."),
    "swallowed-error": (13, "No discarded errors."),
    "unbounded-loop": (13, "An endless loop states what ends it."),
    "allow-without-reason": (13, "Every `tidy: allow` carries a reason."),
}


@dataclasses.dataclass(frozen=True)
class Finding:
    path: str
    line: int
    rule: str
    message: str

    @property
    def level(self) -> str:
        return "warning" if self.rule in WARNINGS else "error"


@dataclasses.dataclass
class Function:
    name: str
    header_start: int   # offset of the signature
    body_start: int     # offset of '{'
    body_end: int       # offset of the matching '}'
    params: str
    prefix: str         # attributes, template header and qualifiers before the signature
    is_test: bool = False
    is_hot: bool = False


# --------------------------------------------------------------------------- lexing

def mask_source(text: str) -> tuple[str, dict[int, str]]:
    """Returns the code with comments and literal contents blanked, plus comments by line."""
    out = list(text)
    comments: dict[int, str] = {}
    line = 1
    i, n = 0, len(text)

    def blank(start: int, end: int) -> None:
        for k in range(start, min(end, n)):
            if out[k] != "\n":
                out[k] = " "

    def note(start: int, end: int, at_line: int) -> None:
        comments[at_line] = (comments.get(at_line, "") + " " + text[start:end]).strip()

    while i < n:
        c = text[i]
        two = text[i:i + 2]
        if c == "\n":
            line += 1
            i += 1
        elif two == "//":
            end = text.find("\n", i)
            end = n if end < 0 else end
            note(i, end, line)
            blank(i, end)
            i = end
        elif two == "\\\\":
            end = text.find("\n", i)
            end = n if end < 0 else end
            blank(i, end)
            i = end
        elif c == '"':
            j = i + 1
            while j < n and text[j] != '"' and text[j] != "\n":
                j += 2 if text[j] == "\\" else 1
            blank(i + 1, j)
            i = j + 1
        elif c == "'":
            if text[i + 1:i + 2] == "\\":
                j = text.find("'", i + 2)
                j = i + 1 if j < 0 else j
                blank(i + 1, j)
                i = j + 1
            elif text[i + 2:i + 3] == "'":
                blank(i + 1, i + 2)
                i += 3
            else:
                i += 1
        else:
            i += 1
    return "".join(out), comments


def match_pairs(code: str, opener: str, closer: str) -> dict[int, int]:
    pairs, stack = {}, []
    for i, c in enumerate(code):
        if c == opener:
            stack.append(i)
        elif c == closer and stack:
            pairs[stack.pop()] = i
    return pairs


# --------------------------------------------------------------------------- one file

class SourceFile:
    def __init__(self, path: str, text: str, path_heuristics: bool = True):
        self.path, self.text = path, text
        self.code, self.comments = mask_source(text)
        self.line_starts = [0] + [m.end() for m in re.finditer("\n", text)]
        self.braces = match_pairs(self.code, "{", "}")
        self.parens = match_pairs(self.code, "(", ")")
        self.findings: list[Finding] = []
        name = Path(path).name.lower()
        # Tests, benchmarks and build scripts are exempt from the rules for shipped code.
        self.is_test_file = name == "build.zig" or \
            (path_heuristics and bool(re.search(r"test|bench|fuzz|example|probe", name)))
        self.is_bench_file = bool(re.search(r"bench", name))
        self.hot_file = any("tidy: hot-file" in c for c in self.comments.values())
        self.test_ranges = self._test_ranges()
        self.functions = self._functions()
        self.loops = self._loops()

    # ---- positions

    def line_of(self, offset: int) -> int:
        return bisect.bisect_right(self.line_starts, offset)

    def line_text(self, line: int) -> str:
        start = self.line_starts[line - 1]
        end = self.line_starts[line] if line < len(self.line_starts) else len(self.code)
        return self.code[start:end]

    def comment_near(self, line: int) -> str:
        """The comment on `line` plus the comment block directly above it."""
        parts = [self.comments.get(line, "")]
        above = line - 1
        while above >= 1 and above in self.comments and not self.line_text(above).strip():
            parts.append(self.comments[above])
            above -= 1
        return " ".join(parts)

    def in_ranges(self, offset: int, ranges: list[tuple[int, int]]) -> bool:
        return any(start <= offset < end for start, end in ranges)

    def in_loop(self, offset: int) -> bool:
        return self.in_ranges(offset, self.loops)

    def in_test(self, offset: int) -> bool:
        return self.is_test_file or self.in_ranges(offset, self.test_ranges)

    def function_at(self, offset: int) -> Function | None:
        best = None
        for function in self.functions:  # the signature counts: parameter types are part of the function
            if function.header_start <= offset <= function.body_end:
                if best is None or function.body_start > best.body_start:
                    best = function
        return best

    def is_hot(self, offset: int) -> bool:
        function = self.function_at(offset)
        return self.hot_file or bool(function and function.is_hot)

    def report(self, offset_or_line: int, rule: str, message: str, *, is_line: bool = False) -> None:
        line = offset_or_line if is_line else self.line_of(offset_or_line)
        self.findings.append(Finding(self.path, line, rule, message))

    # ---- structure

    def _test_ranges(self) -> list[tuple[int, int]]:
        ranges = []
        for m in re.finditer(r'(?m)^\s*test\b[^{;]*\{', self.code):
            ranges.append((m.start(), self.braces.get(m.end() - 1, len(self.code))))
        return ranges

    def _functions(self) -> list[Function]:
        functions = self._declared()
        for function in functions:
            first_line = self.line_of(function.header_start)
            prefix_line = self.line_of(function.header_start - len(function.prefix))
            block = " ".join(self.comment_near(line) for line in range(prefix_line, first_line + 1))
            function.is_hot = self.hot_file or bool(re.search(r"tidy: hot(?!-)", block))
            function.is_test = self.in_test(function.header_start)
        for start, end in self.test_ranges:  # test blocks are analysed like functions
            brace = self.code.find("{", start)
            functions.append(Function("test", start, brace, end, "", "", is_test=True))
        return functions

    def _body_after(self, offset: int) -> int | None:
        """Offset of the '{' that opens a body, or None for a bare declaration."""
        depth = 0
        for i in range(offset, len(self.code)):
            c = self.code[i]
            if c in "([":
                depth += 1
            elif c in ")]":
                depth -= 1
            elif depth == 0 and c == ";":
                return None
            elif depth == 0 and c == "{":
                return i
            elif depth < 0:
                return None
        return None

    def _declared(self) -> list[Function]:
        functions = []
        for m in re.finditer(r"\bfn\s+([A-Za-z_]\w*)\s*\(", self.code):
            open_paren = m.end() - 1
            if open_paren not in self.parens:
                continue
            close_paren = self.parens[open_paren]
            body = self._body_after(close_paren + 1)
            if body is None or body not in self.braces:
                continue
            line_start = self.line_starts[self.line_of(m.start()) - 1]
            functions.append(Function(m.group(1), m.start(), body, self.braces[body],
                                      self.code[open_paren + 1:close_paren], self.code[line_start:m.start()]))
        return functions

    def _loops(self) -> list[tuple[int, int]]:
        """Loop bodies. Also fills `counted_loops`: loops whose trip count is known on entry."""
        loops = []
        self.counted_loops: list[tuple[int, int]] = []
        code = self.code
        for m in re.finditer(r"(?<![\w.@])(for|while)\s*\(", code):
            open_paren = m.end() - 1
            if open_paren not in self.parens:
                continue
            i = self.parens[open_paren] + 1
            rest = re.match(r"\s*(\|[^|]*\|)?\s*(:\s*\()?", code[i:])  # captures and continue expression
            i += rest.end()
            if rest.group(2):
                i = self.parens.get(i - 1, i) + 1
            rest = re.match(r"\s*", code[i:])
            i += rest.end()
            if code[i:i + 1] == "{" and i in self.braces:
                loops.append((i, self.braces[i]))
            else:
                loops.append((i, self._statement_end(i)))
            if m.group(1) == "for":
                self.counted_loops.append(loops[-1])
        return loops

    def _statement_end(self, offset: int) -> int:
        depth = 0
        for i in range(offset, len(self.code)):
            c = self.code[i]
            if c in "([{":
                depth += 1
            elif c in ")]}":
                depth -= 1
                if depth < 0:
                    return i
            elif c == ";" and depth == 0:
                return i
        return len(self.code)

    def body_line_count(self, function: Function) -> int:
        body = self.code[function.body_start + 1:function.body_end]
        return sum(1 for line in body.split("\n") if line.strip())


# --------------------------------------------------------------------------- pattern rules

def P(rule, scope, regex, message):
    return (rule, scope, re.compile(regex), message)


ALLOCATION = re.compile(
    r"\b(?!arena\b|scratch\b|fba\b|bump\b)\w+\.(?:alloc|create|dupe|dupeZ|alignedAlloc|realloc)\s*\(|"
    r"\ballocPrint\s*\(|\balloc(?:Lower|Upper)String\s*\(\s*(?:gpa|allocator|alloc)\b|"
    r"\.(?:append|appendSlice|addOne|addManyAsSlice|ensureTotalCapacity|put|getOrPut)\s*\(\s*(?:gpa|allocator|alloc)\b")

PATTERNS = [
    # --- 1 clean code / 3 data-oriented design
    P("dynamic-dispatch-in-hot-path", "hot", r"\banyopaque\b|\*const\s+fn\b", "indirect call on a hot path: use a tagged union or a table indexed by kind"),
    P("linked-list", "any", r"\b(?:Singly|Doubly)LinkedList\b", "linked list: every hop is a cache miss; use an ArrayList"),
    P("nested-growable", "any", r"\bArrayList\(\s*(?:std\.)?ArrayList\(", "ArrayList of ArrayList: one allocation per row; use one flat list with computed indices"),
    # --- 4 branchless
    P("manual-bit-trick", "loop", r"\b(\w+)\s*&=\s*\1\s*-%?\s*1\b", "hand-rolled bit loop: use the popcount or trailing-zeros intrinsic"),
    P("division-in-hot-loop", "hot-loop", r"[\w)\]]\s*(?<![/*])[/%](?![/=*])\s*(?![0-9]|[A-Z][A-Z0-9_]*\b)[a-z_(]", "division by a run-time value in a hot loop: hoist a reciprocal, use a power of two and a mask, or justify it"),
    # --- 5 SIMD
    P("fixed-vector-width", "nontest", r"@Vector\(\s*\d+\s*,\s*[fiu]\d+\s*\)", "hard-coded vector width: use std.simd.suggestVectorLength so the target decides"),
    P("default-prefetch-options", "any", r"@prefetch\([^;]*,\s*\.\{\s*\}\s*\)", "spell out the @prefetch options (rw, locality, cache) at the call site"),
    # --- 6 parallelism
    P("atomic-array-unpadded", "any", r"\[[^\]]*\]\s*std\.atomic\.Value\(", "adjacent atomics share a cache line: give each one align(std.atomic.cache_line)"),
    P("lock-in-hot-path", "hot", r"\bMutex\b|\bRwLock\b", "lock on a hot path: partition the data, or batch outside the lock"),
    # --- 8 allocation
    P("global-allocator-in-library", "nontest", r"\bstd\.heap\.(?:page_allocator|c_allocator|smp_allocator)\b", "take an Allocator parameter instead of reaching for a global one"),
    # --- 10 working with the compiler
    # --- 12 I/O
    P("unbuffered-writer", "nontest", r"\.writer\(\s*(?:\w+\s*,\s*)?&\.\{\s*\}\s*\)", "writer with an empty buffer: every write is a system call"),
    P("print-in-loop", "loop", r"\bstd\.debug\.print\s*\(", "std.debug.print in a loop is an unbuffered write each time: use a buffered writer"),
    P("flush-in-loop", "loop", r"\.flush\(\)", "flush inside a loop: flush once after it"),
    P("io-call-in-loop", "loop", r"\.(?:openFile|createFile|sync|stat)\s*\(", "system call per iteration: batch the work or hoist the call"),
    # --- 13 correctness
    P("compound-assertion", "any", r"\bassert\s*\((?:[^;()]|\([^()]*\))*\band\b", "split the assertion: one condition each, so a failure names its cause"),
    P("swallowed-error", "nontest", r"\bcatch\s*(?:\|\w+\|)?\s*\{\s*\}|\bcatch\s+unreachable\b", "error discarded: handle it, or return it with `try`"),
]

JUSTIFIED = [
    # (rule, regex, words that justify it in a nearby comment, message)
    ("seqcst-unjustified", r"\.seq_cst\b", r"\w",
     "SeqCst is rarely needed: use Relaxed for counters and Release/Acquire for hand-offs, or say why in a comment"),
    ("unbounded-loop", r"\bwhile\s*\(\s*true\s*\)", r"(?i)bound|until|forever|event loop",
     "loop without a stated bound: say in a comment what ends it"),
    ("float-mode-unjustified", r"@setFloatMode\(\s*\.optimized\s*\)", r"\w",
     "@setFloatMode(.optimized) changes results: say in a comment why that is acceptable here"),
]

BRANCH = r"(?<![\w.@])(?:if|switch)\s*\("
ASSERTION = r"\bassert\s*\(|\bexpect\w*\s*\("
CLOCK = r"\bTimestamp\.now\b|\bnanoTimestamp\b|\bTimer\.start\b"
BLACK_BOX = r"\bdoNotOptimizeAway\b"


def check_patterns(source: SourceFile) -> None:
    for rule, scope, regex, message in PATTERNS:
        for m in regex.finditer(source.code):
            offset = m.start()
            function = source.function_at(offset)
            if scope == "nontest":
                if source.in_test(offset) or (function and function.is_test):
                    continue
            elif scope != "any":
                if function is None or function.is_test:
                    continue
                if "hot" in scope and not function.is_hot:
                    continue
                if "loop" in scope and not source.in_loop(offset):
                    continue
            source.report(offset, rule, message)

    for m in ALLOCATION.finditer(source.code):
        function = source.function_at(m.start())
        if function is None or function.is_test:
            continue
        offset = m.start()
        if function.is_hot:
            source.report(offset, "allocation-in-hot-path", "allocation on a hot path: reuse a buffer, or take memory from an arena")
        elif source.in_loop(offset):
            source.report(offset, "allocation-in-loop", "allocation inside a loop: hoist the buffer out and reuse it, or use an arena")

    for rule, regex, justification, message in JUSTIFIED:
        for m in re.finditer(regex, source.code):
            line = source.line_of(m.start())
            comment = re.sub(r"tidy:.*", "", source.comment_near(line))
            if not re.search(justification, comment):
                source.report(m.start(), rule, message)

    for m in re.finditer(BRANCH, source.code):
        function = source.function_at(m.start())
        if function and function.is_hot and not function.is_test and source.in_loop(m.start()):
            comment = source.comment_near(source.line_of(m.start()))
            if not re.search(r"(?i)predictable|rare|never|always|cold", comment):
                source.report(m.start(), "branch-in-hot-loop",
                              "data-dependent branch in a hot loop: make it branchless, or note in a comment why it is predictable")


# --------------------------------------------------------------------------- structural rules

def split_top_level(text: str) -> list[str]:
    parts, depth, current = [], 0, []
    for c in text:
        if c in "(<[{":
            depth += 1
        elif c in ")>]}":
            depth -= 1
        if c == "," and depth == 0:
            parts.append("".join(current))
            current = []
        else:
            current.append(c)
    parts.append("".join(current))
    return [part.strip() for part in parts if part.strip()]


def check_functions(source: SourceFile) -> None:
    assertion = re.compile(ASSERTION)
    for function in source.functions:
        if function.name == "test":
            continue
        line = source.line_of(function.header_start)
        body = source.code[function.body_start + 1:function.body_end]
        lines = source.body_line_count(function)
        params = [p for p in split_top_level(function.params) if not re.match(r"self\b", p)]

        if lines > FUNCTION_LINES_MAX:
            source.report(line, "function-too-long", f"`{function.name}` is {lines} lines; the limit is {FUNCTION_LINES_MAX}. "
                          "Keep control flow in the parent and move straight-line work into helpers", is_line=True)
        if len(params) > PARAMETERS_MAX:
            source.report(line, "too-many-parameters", f"`{function.name}` takes {len(params)} parameters; more than {PARAMETERS_MAX} "
                          "spill to the stack. Group them in a struct", is_line=True)
        bools = [p for p in params if re.search(r":\s*bool\b", p)]
        if len(bools) >= 2:
            source.report(line, "bool-parameters", f"`{function.name}` takes {len(bools)} bool parameters: call sites become "
                          "unreadable. Use an enum or an options struct", is_line=True)
        if re.search(r"(?<![\w.:])" + re.escape(function.name) + r"\s*\(", body):
            source.report(line, "recursion", f"`{function.name}` calls itself: use a loop, or state the depth bound in an allow", is_line=True)
        if function.is_test:
            continue
        # `fn List(comptime T: type) type` is a type definition; its methods are checked on their own.
        if re.search(r"\)\s*type\s*$", source.code[function.header_start:function.body_start]):
            continue
        if lines > ASSERTION_FREE_LINES_MAX and not assertion.search(body):
            source.report(line, "missing-assertion", f"`{function.name}` is {lines} lines with no assertion: "
                          "assert what it expects of its arguments and its result", is_line=True)

        generic = re.search(r"\banytype\b|\bcomptime\s+\w+\s*:\s*type\b", function.params)
        if generic and lines > GENERIC_LINES_MAX:
            source.report(line, "large-generic-function", f"generic `{function.name}` is {lines} lines and is compiled once per type: "
                          "keep a thin generic shell and move the body into a non-generic function", is_line=True)

        forced_inline = re.search(r"\binline\s*$", function.prefix)
        if forced_inline and lines > INLINE_LINES_MAX:
            source.report(line, "inline-always-large", f"`{function.name}` is {lines} lines and forced inline: "
                          "every call site gets a copy. Let the compiler decide", is_line=True)

        check_missing_reserve(source, function, body, r"var\s+(\w+)\s*:\s*[\w.]*ArrayList\([^;=]*=\s*\.empty",
                              r"\.append\(", r"ensure(?:Total|Unused)Capacity|initCapacity|AssumeCapacity")
        for m in re.finditer(r"\b(\w+)\.\w+\s*[+\-*|&^]%?=(?!=)", body):
            offset = function.body_start + 1 + m.start()
            if source.in_loop(offset) and re.search(r"\b" + m.group(1) + r"\s*:\s*\*(?!const)", function.params):
                source.report(offset, "member-accumulator", "accumulating through a pointer inside a loop: "
                              "use a local and store once (the pointer may alias the data being read)")

        if function.is_hot:
            for m in re.finditer(r"\bvar\s+(\w+)\s*:\s*f(?:32|64)\s*=", body):
                name = m.group(1)
                for use in re.finditer(r"\b" + name + r"\s*\+=", body):
                    offset = function.body_start + 1 + use.start()
                    if source.in_loop(offset):
                        source.report(offset, "float-reduction-single-chain", f"`{name}` is one floating-point dependency chain: "
                                      "use several accumulators or explicit SIMD (the compiler may not reorder float sums)")
                        break


def check_missing_reserve(source: SourceFile, function: Function, body: str, declare: str, push: str, reserve: str) -> None:
    for m in re.finditer(declare, body):
        name = m.group(1)
        if re.search(r"\b" + name + r"(?:\.items)?\s*" + reserve, body) or re.search(reserve.split("|")[-1], m.group(0)):
            continue
        for use in re.finditer(r"\b" + name + push, body):
            offset = function.body_start + 1 + use.start()
            if source.in_ranges(offset, source.counted_loops):
                source.report(function.body_start + 1 + m.start(), "missing-reserve",
                              f"`{name}` grows inside a counted loop from empty: reserve the capacity once before the loop")
                break


# --------------------------------------------------------------------------- structs and layout

PRIMITIVES = {"u8": 1, "i8": 1, "bool": 1, "u16": 2, "i16": 2, "u32": 4, "i32": 4, "f32": 4,
              "u64": 8, "i64": 8, "f64": 8, "usize": 8, "isize": 8, "u128": 16, "i128": 16}
ARCH_SIZED = r"^[ui]size$"


def size_and_align(type_text: str) -> tuple[int, int] | None:
    type_text = " ".join(type_text.split())
    if type_text in PRIMITIVES:
        return PRIMITIVES[type_text], PRIMITIVES[type_text]
    if m := re.fullmatch(r"\[(\d+)\](.+)", type_text):
        inner = size_and_align(m.group(2))
        return (inner[0] * int(m.group(1)), inner[1]) if inner else None
    if re.match(r"\*|\[\*\]|\?\*", type_text):
        return 8, 8
    return None


def struct_fields(body: str) -> list[tuple[str, str]] | None:
    """(name, type) per field, or None when the struct has anything this parser does not model."""
    fields = []
    for part in split_top_level(body):
        if re.match(r"(?:pub\s+)?(?:const|var|fn|comptime|test|usingnamespace)\b", part):
            return fields if fields else None  # declarations follow the fields
        m = re.match(r"(\w+)\s*:\s*([^=]+?)(?:\s+align\([^)]*\))?(?:\s*=.*)?$", part, re.S)
        if not m:
            return None
        fields.append((m.group(1), m.group(2).strip()))
    return fields


def laid_out_size(sizes: list[tuple[int, int]]) -> int:
    offset, alignment = 0, 1
    for size, align in sizes:
        offset = (offset + align - 1) // align * align + size
        alignment = max(alignment, align)
    return (offset + alignment - 1) // alignment * alignment


def check_structs(source: SourceFile) -> None:
    for m in re.finditer(r"(?:pub\s+)?const\s+(\w+)\s*=\s*(extern\s+|packed\s+)?struct\s*\{", source.code):
        open_brace = m.end() - 1
        if open_brace not in source.braces or source.in_test(m.start()):
            continue
        name = m.group(1)
        body = source.code[open_brace + 1:source.braces[open_brace]]
        fields = struct_fields(body)
        hot = source.hot_file
        if hot and not re.search(r"@sizeOf\(\s*" + name + r"\s*\)", source.code):
            source.report(m.start(1), "missing-size-assert", f"`{name}` is in a hot file without a size assertion: "
                          "pin its size at compile time so a new field cannot silently bloat it")
        if not fields:
            continue
        bools = [field for field, type_text in fields if type_text == "bool"]
        if len(bools) >= 3:
            source.report(m.start(1), "bool-heavy-struct", f"`{name}` has {len(bools)} bool fields: pack them into one flags "
                          "integer, or split the objects into one array per state")
        if hot:
            for field, type_text in fields:
                if re.search(ARCH_SIZED, type_text):
                    source.report(m.start(1), "arch-sized-field", f"`{name}.{field}` is `{type_text}`: use an explicitly sized type "
                                  "(u32 indices halve the footprint of u64 ones)")
        if not (m.group(2) or "").startswith("extern"):
            continue  # the compiler orders the fields of the others
        sizes = [size_and_align(type_text) for _, type_text in fields]
        if any(size is None for size in sizes):
            continue
        current = laid_out_size(sizes)
        order = sorted(range(len(fields)), key=lambda i: (-sizes[i][1], i))
        best = laid_out_size([sizes[i] for i in order])
        if best < current:
            names = ", ".join(fields[i][0] for i in order)
            source.report(m.start(1), "struct-padding", f"`{name}` is {current} bytes but {best} would do: "
                          f"order fields by decreasing alignment ({names})")


# --------------------------------------------------------------------------- file-level rules

def check_file(source: SourceFile) -> None:
    for number, raw in enumerate(source.text.split("\n"), start=1):
        if len(raw) > LINE_COLUMNS_MAX and "://" not in raw:
            source.report(number, "line-too-long", f"{len(raw)} columns; the limit is {LINE_COLUMNS_MAX}", is_line=True)
    if (source.is_bench_file or re.search(r"\bfn\s+bench\b|\bbench\s*\(", source.code)) and \
            (clock := re.search(CLOCK, source.code)) and not re.search(BLACK_BOX, source.code):
        source.report(clock.start(), "benchmark-without-black-box", "timing code with no black box: "
                      "the compiler may delete or pre-compute the work being measured")

# --------------------------------------------------------------------------- driver

def apply_suppressions(source: SourceFile) -> list[Finding]:
    allow_file: set[str] = set()
    allow_line: dict[int, set[str]] = {}
    allow_span: list[tuple[int, int, set[str]]] = []
    extra = []
    for line, comment in source.comments.items():
        for m in re.finditer(r"tidy:\s*allow(-file|-fn)?\(([^)]*)\)\s*(.*)", comment):
            rules = {rule.strip() for rule in m.group(2).split(",") if rule.strip()}
            if len(m.group(3).strip()) < 3:
                extra.append(Finding(source.path, line, "allow-without-reason", "an allow needs a reason after the parenthesis"))
            if m.group(1) == "-file":
                allow_file |= rules
            elif m.group(1) == "-fn":
                # The next brace-delimited item after the comment: a function, a struct, a test.
                brace = source.code.find("{", source.line_starts[line - 1])
                if brace >= 0:
                    allow_span.append((line, source.line_of(source.braces.get(brace, brace)), rules))
            else:
                target = line
                if not source.line_text(line).strip():  # comment on its own line: applies to the next code line
                    target = line + 1
                    while target in source.comments and not source.line_text(target).strip():
                        target += 1
                allow_line.setdefault(line, set()).update(rules)
                allow_line.setdefault(target, set()).update(rules)

    def allowed(finding: Finding) -> bool:
        if finding.rule in allow_file or finding.rule in allow_line.get(finding.line, set()):
            return True
        return any(first <= finding.line <= last and finding.rule in rules for first, last, rules in allow_span)

    kept = [f for f in source.findings if not allowed(f)]
    return sorted(set(kept + extra), key=lambda f: (f.line, f.rule))


def lint_text(path: str, text: str, path_heuristics: bool = True) -> list[Finding]:
    source = SourceFile(path, text, path_heuristics)
    check_file(source)
    check_patterns(source)
    check_functions(source)
    check_structs(source)
    return apply_suppressions(source)


def collect(paths: list[str]) -> list[Path]:
    files = []
    for raw in paths:
        path = Path(raw)
        if path.is_dir():
            files += [f for f in sorted(path.rglob("*.zig")) if not set(f.parts) & SKIPPED_DIRECTORIES]
        elif path.is_file():
            files.append(path)
    return files


def main() -> int:
    parser = argparse.ArgumentParser(description="Mechanical-sympathy linter for Zig.")
    parser.add_argument("paths", nargs="*")
    parser.add_argument("--list-rules", action="store_true", help="print the rule catalog and exit")
    parser.add_argument("--strict", action="store_true", help="treat warnings as errors")
    parser.add_argument("--allow", action="append", default=[], help="rule to switch off everywhere (repeatable)")
    parser.add_argument("--no-path-heuristics", action="store_true", help="do not treat *test*/*bench* files as test code")
    args = parser.parse_args()
    if args.list_rules:
        for rule, (topic, text) in sorted(RULES.items(), key=lambda item: (item[1][0], item[0])):
            print(f"{topic:>2}  {rule:<32} {'warning' if rule in WARNINGS else 'error':<8} {text}")
        return 0
    if not args.paths:
        parser.error("give at least one file or directory")

    findings: list[Finding] = []
    for file in collect(args.paths):
        findings += lint_text(str(file), file.read_text(encoding="utf-8", errors="replace"), not args.no_path_heuristics)
    findings = [f for f in findings if f.rule not in args.allow]

    errors = 0
    for finding in findings:
        level = "error" if args.strict else finding.level
        errors += level == "error"
        where = f"{finding.path}:{finding.line}"
        print(f"{where}: {level}: [{finding.rule}] {finding.message}")
    if findings:
        print(f"perf_tidy: {errors} error(s), {len(findings) - errors} warning(s)", file=sys.stderr)
    return 1 if errors else 0


if __name__ == "__main__":
    sys.exit(main())
