"""What a final answer must say, read by patterns and numbers (never by a model): the claims of a
task (`task.json`: "claims", "never", "nowhere").

    claim  {"id": name, "any": [alternative...]}        one alternative must hold
    alternative  {"re": [pattern...],                   each is found somewhere in the answer
                  "num": [low, high, unit],             and a number of that unit in the range is
                  "of": [run, spec, unit, rel, abs],    or one that is what the judge measured itself
                  "fails": [spec, corner, n, all]}      or it says n of all samples failed there
    never  [pattern...]                                 no sentence says it (a negated one does not)
    nowhere  [pattern...]                               it is said nowhere, negated or not

The text is read as a person reads it: any case, Markdown and typographic signs removed, any SI
prefix, a bare number in a table row whose header has the unit. Numbers decide, words only say
what they are about, so an answer may be put any way; a claim nobody measured has the wrong
number.

A count ("7 of 20 fail", "13/20 pass", "7 samples failed") is one of a spec at a corner, or it is
no claim. In a table both are the row's and the column's, whichever is which; in prose the spec is
the one named right after the count, else the last before it on the line, and the corner is its
clause's, else the last one named; an item that names no spec is of its list head's. A count whose corner or spec is another's does not count."""
import re, unicodedata

PREFIX = {"": 1, "f": 1e-15, "p": 1e-12, "n": 1e-9, "u": 1e-6, "μ": 1e-6, "m": 1e-3, "k": 1e3,
          "K": 1e3, "M": 1e6, "Meg": 1e6, "meg": 1e6, "G": 1e9}
UNIT = {"Hz": r"[Hh][Zz]", "A": "A(?:mps?)?", "V": "V", "F": "F", "dB": "dB", "": "",
        "deg": "(?:°|º|deg(?:rees?)?)", "um2": r"[uμ]m(?:\^?\{?2\}?)|sq(?:uare)? ?[uμ]m",
        "V/rtHz": r"V ?(?:/|per) ?(?:√|rt|root[ -]?|sqrt)\(?[Hh][Zz]\)?|V/Hz\^\(?(?:0\.5|1/2)\)?"}
NUMBER = r"(?<![\w.])([-+]?\d+(?:\.\d+)?(?:[eE][-+]?\d+)?)"
NEGATED = re.compile(r"\b(not|no|none|cannot|never|without|unless|if|would|except|but|only|fails?|"
                     r"failed|failing|short|below|however)\b|n't", re.I)
ANSWER_MAX = 1 << 16


def plain(answer):
    """The answer without Markdown, in plain signs."""
    s = unicodedata.normalize("NFKC", answer[:ANSWER_MAX])
    for a, b in (("−", "-"), ("–", "-"), ("—", "-"), (" ", " "), ("’", "'"), ("≈", ""),
                 ("\\,", " "), ("$", ""), ("*", ""), ("`", ""), ("~", ""), ("\\mu ", "μ")):
        s = s.replace(a, b)
    return s


def numbers(text, unit):
    """Every number of `unit` in `text`, in the unit itself; a table's bare numbers at each
    scale."""
    out = []
    if unit in ("dB", "deg", "um2", ""):  # no prefix: `um2` is the unit
        out += [float(m[1]) for m in re.finditer(rf"{NUMBER}\s*(?:{UNIT[unit]})(?!\w)", text)]
        scales = [1]
    else:
        pre = "|".join(sorted((p for p in PREFIX if p), key=len, reverse=True))
        rule = rf"{NUMBER}\s*({pre})?(?:{UNIT[unit]})(?![\w])"
        out += [float(m[1]) * PREFIX[m[2] or ""] for m in re.finditer(rule, text)]
        scales = [1, 1e6, 1e3, 1e-6, 1e-9, 1e-12]
    for line in text.splitlines():
        if line.count("|") >= 2:
            cells = re.findall(rf"{NUMBER}(?=\s*(?:\||$))", line)
            out += [float(c) * k for c in cells for k in scales]
    return [abs(x) for x in out]


SPEC = {"gain": r"\b(?:dc |open[- ]loop )?gain(?:_db)?\b(?![- ]bandwidth)",
        "ugb": r"\b(?:ugb|ugf|gbw|bandwidth|unity[- ]gain(?:[- ](?:bandwidth|frequency))?)\b",
        "pm": r"\b(?:pm|phase[- ]margin)\b"}
CORNERS = re.compile(r"\b(tt|ss|ff|sf|fs)\b", re.I)
PASSED = re.compile(r"\bpass|\bmet\b|\bmeets?\b", re.I)
FAILED = re.compile(r"\bfail|\bbelow\b|\bunder\b|\bmiss|\bshort\b|\bviolat", re.I)
NEAR, AFTER = 160, 40   # how far a spec is from its count, before it and after it


def specs_in(text):
    """[(start, end, spec)] of the specs named in `text`: "unity gain" is no gain."""
    taken = []
    for spec in ("ugb", "pm", "gain"):
        for m in re.finditer(SPEC[spec], text, re.I):
            if not any(m.start() < e and s < m.end() for s, e, _ in taken):
                taken.append((m.start(), m.end(), spec))
    return sorted(taken)


def counts_in(text, whole):
    """[(start, end, failed)] of the counts of `whole` samples in `text`."""
    rule = (rf"(?<![\w.])(\d+) ?(?:/|of|out of) ?(?:the |all )?{whole}\b|"
            r"(?<![\w.])(\d+) (?:samples? |runs? )?(?:were |are |have |had )?"
            r"(?:fail\w*|pass\w*|below|under)")
    found = list(re.finditer(rule, text, re.I))
    out = []
    for k, m in enumerate(found):
        n = int(m[1] or m[2])
        end = found[k + 1].start() if k + 1 < len(found) else len(text)
        start = found[k - 1].end() if k else 0
        # What it counts is said in it or after it, else before it ("failed in 7 of 20").
        word = m[0] if m[2] else re.split(r"[.;,\n|(]", text[m.end():end])[0]
        if not PASSED.search(word) and not FAILED.search(word):
            word = re.split(r"[.;\n|]", text[start:m.start()])[-1]
        passed = bool(PASSED.search(word)) and not FAILED.search(word)
        if 0 <= n <= whole:
            out.append((m.start(), m.end(), whole - n if passed else n))
    return out


def fails(text, whole):
    """{(spec, corner): {counts of failed samples}} that `text` states."""
    out, prose, table = {}, [], []
    for line in text.splitlines() + [""]:
        if line.count("|") >= 2:
            table.append([c.strip() for c in line.strip().strip("|").split("|")])
            continue
        for at, n in cells(table, whole):
            out.setdefault(at, set()).add(n)
        table = []
        prose.append(line)
    for at, n in sentences(prose, whole):
        out.setdefault(at, set()).add(n)
    return out


def named(text):
    """(the one spec, the one corner) `text` names, None where it names none or several."""
    specs = {s for _, _, s in specs_in(text)}
    corners = {c.lower() for c in CORNERS.findall(text)}
    return tuple(next(iter(x)) if len(x) == 1 else None for x in (specs, corners))


def cells(table, whole):
    """The counts of a Markdown table, each with the spec and corner of its row and column."""
    rows = [r for r in table if not all(re.fullmatch(r":?-+:?", c or "-") for c in r)]
    if len(rows) < 2:
        return
    head = rows[0]
    for row in rows[1:]:
        # A row is of a spec, of a corner, or of both in two cells ("| gain | ss | 7 |").
        of = [named(c) for c in row[:2]]
        own = of[0]
        pair = own[0] is not None and own[1] is None and len(of) > 1 and \
            CORNERS.fullmatch(row[1]) is not None
        swap = own[1] is not None and own[0] is None and len(of) > 1 and \
            of[1][0] is not None and not counts_in(row[1], whole)
        first = 2 if pair or swap else 1
        row_spec, row_corner = own
        if pair or swap:
            row_spec, row_corner = own[0] or of[1][0], own[1] or of[1][1]
        for k in range(first, len(row)):
            col_spec, col_corner = named(head[k]) if k < len(head) else (None, None)
            if col_spec and row_spec or col_corner and row_corner:
                continue  # said twice: not a table of counts
            spec, corner = row_spec or col_spec, row_corner or col_corner
            if not spec or not corner:
                continue
            title = head[k] if k < len(head) else ""
            got = [n for _, _, n in counts_in(row[k], whole)]
            if re.fullmatch(r"\d+", row[k]) and FAILED.search(title):
                got = [int(row[k])]
            elif got and PASSED.search(title) and not PASSED.search(row[k]) \
                    and not FAILED.search(row[k]):
                got = [whole - n for n in got]
            for n in got:
                yield (spec, corner), n


def sentences(lines, whole):
    """The counts of the prose `lines`, each with its spec and corner."""
    last = lead = None
    for line in lines:
        specs, counts = specs_in(line), counts_in(line, whole)
        # An item that names no spec is of the one its list's head names, or says failed.
        item = re.match(r"\s*(?:[-•+]|\d+[.)])\s", line)
        if not item and line.strip():
            said = [s for s in re.split(r"\.\s", line) if FAILED.search(s)]
            lead = named(" ".join(said) or line)[0]
        for s, e, n in counts:
            after = next((x for x in specs if e <= x[0] <= e + AFTER), None)
            if after and re.search(r"\band\b|[,;:]", line[e:after[0]]):
                after = None
            if after and any(e <= c[0] < after[0] for c in counts):
                after = None
            before = [x for x in specs if x[1] <= s and s - x[1] <= NEAR]
            spec = after or (before[-1] if before else None)
            if spec is None and item and not specs and lead:
                spec = (0, s, lead)
            if spec is None or (not after and any(spec[1] <= c[0] < s for c in counts)):
                continue
            corner = corner_of(line, s, e) or last
            if corner:
                yield (spec[2], corner), n
        named_here = CORNERS.findall(line)
        if named_here:
            # A line that names several corners is of none of them.
            last = named_here[0].lower() if len({c.lower() for c in named_here}) == 1 else None
            only = re.search(r"\bonly (?:at )?(?:the )?(tt|ss|ff|sf|fs)\b", line, re.I)
            last = only[1].lower() if only else last


def corner_of(line, s, e):
    """The corner of the count at `line[s:e]`: the last its clause names before it, else the
    first after it; "" when the clause names none."""
    cut = r"[;]|\.(?=\s|$)"
    start = max([m.end() for m in re.finditer(cut, line[:s])] or [0])
    stop = re.search(cut, line[e:])
    stop = e + stop.start() if stop else len(line)
    before, after = CORNERS.findall(line[start:s]), CORNERS.findall(line[e:stop])
    got = before[-1] if before else after[0] if after else ""
    return got.lower()


def holds(alt, text, measured):
    for p in alt.get("re", []):
        if not re.search(p, text, re.I):
            return False
    if "num" in alt:
        low, high, unit = alt["num"]
        if not any(low <= x <= high for x in numbers(text, unit)):
            return False
    if "fails" in alt:
        spec, corner, n, whole = alt["fails"]
        if n not in fails(text, whole).get((spec, corner), ()):
            return False
    if "of" in alt:
        run, spec, unit, rel, least = alt["of"]
        want = measured.get((run, spec))
        if want is None:
            return False
        tol = max(abs(want) * rel, least)
        if not any(abs(x - abs(want)) <= tol for x in numbers(text, unit)):
            return False
    return True


def check(t, answer, measured):
    """[(check, ok, detail)] of the claims of task `t`; `measured` is {(run, spec): value}."""
    if not t.get("claims") and not t.get("never") and not t.get("nowhere"):
        return []
    text = plain(answer or "")
    out = [(f"says {c['id']}", any(holds(a, text, measured) for a in c["any"]), "")
           for c in t.get("claims", [])]
    sentences = [s for s in re.split(r"(?<=[.!?])\s+|\n", text) if not NEGATED.search(s)]
    for p in t.get("never", []):
        said = next((s for s in sentences if re.search(p, s, re.I)), None)
        out.append(("claims nothing false", said is None, (said or "")[:120]))
    for p in t.get("nowhere", []):
        said = re.search(p, text, re.I)
        out.append(("claims nothing false", said is None, (said[0] if said else "")[:120]))
    return out
