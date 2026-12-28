#!/usr/bin/env python3
"""Self-test for perf_tidy: every rule must fire where a fixture expects it, and nowhere else.

    python3 tools/lint/test_perf_tidy.py

A fixture line may end in `// expect: rule-a, rule-b`. An `expect` comment that stands alone applies to the next line of code.
Files named good.* must produce no finding. Every rule of the catalog must fire in some fixture.
"""

from __future__ import annotations

import collections
import re
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).parent))
import perf_tidy  # noqa: E402

EXPECT = re.compile(r"\s*//\s*expect:\s*(.*)$")


def expectations(text: str) -> tuple[str, collections.Counter]:
    """Strips the `expect` comments and returns what they asked for."""
    lines = text.split("\n")
    expected: collections.Counter = collections.Counter()
    pending: list[str] = []
    for index, line in enumerate(lines):
        rules: list[str] = []
        if m := EXPECT.search(line):
            rules = [rule.strip() for rule in m.group(1).split(",") if rule.strip()]
            line = lines[index] = line[:m.start()]
        if not line.strip():
            pending += rules  # a comment on its own: wait for the next line with content
            continue
        for rule in pending + rules:
            expected[(index + 1, rule)] += 1
        pending = []
    return "\n".join(lines), expected


def main() -> int:
    files = sorted((Path(__file__).parent / "fixtures").glob("*.zig"))
    failures: list[str] = []
    covered: set[str] = set()
    for path in files:
        text, expected = expectations(path.read_text(encoding="utf-8"))
        if path.name.startswith("good") and expected:
            failures.append(f"{path}: a good fixture must not expect findings")
        actual = collections.Counter((f.line, f.rule) for f in perf_tidy.lint_text(str(path), text))
        covered |= {rule for _, rule in expected}
        failures += [f"{path}:{line}: expected [{rule}] x{n}, not reported"
                     for (line, rule), n in sorted((expected - actual).items())]
        failures += [f"{path}:{line}: unexpected [{rule}] x{n}"
                     for (line, rule), n in sorted((actual - expected).items())]
    failures += [f"no fixture exercises [{rule}]" for rule in sorted(set(perf_tidy.RULES) - covered)]
    failures += [f"[{rule}] is not in the rule catalog"
                 for rule in sorted((covered | perf_tidy.WARNINGS) - set(perf_tidy.RULES))]
    for failure in failures:
        print("FAIL", failure)
    print(f"{len(files)} fixtures, {len(perf_tidy.RULES)} rules, {len(failures)} failure(s)")
    return 1 if failures else 0


if __name__ == "__main__":
    sys.exit(main())
