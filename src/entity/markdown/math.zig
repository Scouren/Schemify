//! Math as one line of styled Unicode text: the LaTeX subset docs use, written into a `Sink` like
//! any inline run. Letters (and lowercase Greek) are italic, digits, operators and function names
//! upright; binary operators and relations get a space each side; `^`/`_` scripts become Unicode
//! super/subscript characters when every character has one (`g_m` → gₘ, `x^2` → x²), else smaller
//! text (`SMALL`); `\frac{a}{b}` is `a/b` (an operand with an operator in it gets parentheses);
//! `\sqrt{x}` is `√x`; `\text`, `\mathrm`, `\mathbf`, accents, `\left`/`\right` and the usual
//! symbols are known. Anything else (an unknown command, `&`, `\\`, `\begin`, an unbalanced brace)
//! refuses the whole formula: `render` returns false and the caller shows the source. Groups nest
//! at most `DEPTH_MAX` deep (a deeper formula is refused), so the recursion is bounded.
// ponytail: no 2D layout: fractions are not stacked, roots have no bar, scripts are not raised or
// lowered when they have no Unicode form, and matrices are refused. Upgrade path: the box layout
// drawn as positioned leaves.

const std = @import("std");
const assert = std.debug.assert;
const md = @import("markdown.zig");
const Sink = md.Sink;

/// Deepest group nesting `render` follows.
pub const DEPTH_MAX = 8;

const THIN = "\u{2009}";

/// Writes formula `src` (no `$`) into `s` in style `base` plus `MATH` (plus `ITALIC` on
/// letters, `BIG` on big operators; a script mapped to Unicode script characters is in
/// `base`, the UI face having them); false, with nothing written, when it is outside the
/// subset.
pub fn render(src: []const u8, s: *Sink, base: u8) bool {
    const m = s.mark();
    var p: Parser = .{ .src = src, .s = s };
    const ok = p.seq(.{ .style = base | md.MATH }) and p.at == src.len;
    if (!ok) s.rewind(m);
    assert(ok or s.len == m.len);
    return ok;
}

const Mode = struct {
    style: u8,
    depth: u8 = 0,
    /// Inside a script: operators get no spaces.
    tight: bool = false,
    /// Letters upright (`\mathrm`, `\text`).
    roman: bool = false,
};

/// What the last thing written was, for operator spacing: after an operand, an operator is
/// binary (spaced); at the start or after an operator or an opening bracket, unary.
const Prev = enum { none, open, op, ord };

const Parser = struct {
    src: []const u8,
    s: *Sink,
    at: usize = 0,
    prev: Prev = .none,

    /// Atoms until the end or a `}` (left for the caller).
    fn seq(p: *Parser, m: Mode) bool {
        assert(m.depth <= DEPTH_MAX);
        while (p.at < p.src.len and p.src[p.at] != '}') {
            if (!p.atom(m)) return false;
        }
        assert(p.at <= p.src.len);
        return true;
    }

    fn emit(p: *Parser, bytes: []const u8, style: u8, prev: Prev) void {
        p.s.emit(bytes, style);
        p.prev = prev;
    }

    /// An operator: spaced when binary and not in a script.
    fn op(p: *Parser, sym: []const u8, m: Mode) void {
        const spaced = !m.tight and p.prev == .ord;
        if (spaced) p.s.emit(" ", m.style);
        p.s.emit(sym, m.style);
        if (spaced) p.s.emit(" ", m.style);
        p.prev = .op;
    }

    fn atom(p: *Parser, m: Mode) bool {
        const c = p.src[p.at];
        assert(c != '}');
        switch (c) {
            ' ', '\t', '\n', '\r' => p.at += 1,
            '{' => return p.group(m),
            '^', '_' => {
                p.at += 1;
                return p.script(c == '^', m);
            },
            '\\' => return p.command(m),
            '&', '#', '%' => return false,
            '~' => {
                p.at += 1;
                p.emit(" ", m.style, p.prev);
            },
            'a'...'z', 'A'...'Z' => {
                p.at += 1;
                const style = if (m.roman) m.style else m.style | md.ITALIC;
                p.emit(p.src[p.at - 1 .. p.at], style, .ord);
            },
            '+', '-', '=', '<', '>', '*' => {
                p.at += 1;
                const syms = [_][]const u8{ "+", "\u{2212}", "=", "<", ">", "\u{2217}" };
                const k = std.mem.indexOfScalar(u8, "+-=<>*", c).?;
                p.op(syms[k], m);
            },
            '(', '[' => {
                p.at += 1;
                p.emit(p.src[p.at - 1 .. p.at], m.style, .open);
            },
            '\'' => {
                p.at += 1;
                p.emit("\u{2032}", m.style, .ord);
            },
            else => {
                const len = std.unicode.utf8ByteSequenceLength(c) catch 1;
                const end = @min(p.at + len, p.src.len);
                p.emit(p.src[p.at..end], m.style, .ord);
                p.at = end;
            },
        }
        return true;
    }

    /// `{…}` at `at`.
    fn group(p: *Parser, m: Mode) bool {
        assert(p.src[p.at] == '{');
        if (m.depth >= DEPTH_MAX) return false;
        p.at += 1;
        var inner = m;
        inner.depth += 1;
        if (!p.seq(inner) or p.at >= p.src.len) return false;
        p.at += 1; // the `}`
        return true;
    }

    /// One argument: a group, a command or one character.
    fn arg(p: *Parser, m: Mode) bool {
        p.at = skip(p.src, p.at, std.ascii.isWhitespace);
        if (p.at >= p.src.len or p.src[p.at] == '}') return false;
        assert(p.at < p.src.len);
        return p.atom(m);
    }

    /// An argument in parentheses when it holds an operator (`\frac` and `\sqrt` operands).
    fn operand(p: *Parser, m: Mode) bool {
        const paren = p.argHasOperator();
        if (paren) p.emit("(", m.style, .open);
        if (!p.arg(m)) return false;
        if (paren) p.emit(")", m.style, .ord);
        return true;
    }

    /// Whether the group at `at` has an operator, a comma or a fraction in it.
    fn argHasOperator(p: *const Parser) bool {
        assert(p.at <= p.src.len);
        var k = skip(p.src, p.at, std.ascii.isWhitespace);
        if (k >= p.src.len or p.src[k] != '{') return false;
        var depth: usize = 0;
        const start = k;
        while (k < p.src.len) : (k += 1) {
            if (p.src[k] == '{') depth += 1;
            if (p.src[k] == '}') depth -= 1;
            if (depth == 0) break;
        }
        assert(k <= p.src.len);
        const inner = p.src[start..k];
        if (std.mem.indexOfAny(u8, inner, "+-=/,<>") != null) return true;
        for ([_][]const u8{ "\\cdot", "\\times", "\\pm", "\\mp", "\\frac", "\\le", "\\ge" }) |w| {
            if (std.mem.indexOf(u8, inner, w) != null) return true;
        }
        return false;
    }

    /// A script's argument: Unicode script characters when they all have one, else smaller.
    fn script(p: *Parser, sup: bool, m: Mode) bool {
        var inner = m;
        inner.style |= md.SMALL;
        inner.tight = true;
        const mark = p.s.mark();
        if (!p.arg(inner)) return false;
        var buf: [96]u8 = undefined;
        const mapped = mapScript(p.s.written()[mark.len..], sup, &buf) orelse return true;
        p.s.rewind(mark);
        p.s.emit(mapped, m.style & ~(md.MATH | md.SMALL));
        p.prev = .ord;
        return true;
    }

    fn command(p: *Parser, m: Mode) bool {
        assert(p.src[p.at] == '\\');
        p.at += 1;
        if (p.at >= p.src.len) return false;
        const c = p.src[p.at];
        if (!std.ascii.isAlphabetic(c)) {
            p.at += 1;
            const lit = "{}$_%#&";
            if (std.mem.indexOfScalar(u8, lit, c) != null) {
                p.emit(p.src[p.at - 1 .. p.at], m.style, if (c == '{') .open else .ord);
            } else if (std.mem.indexOfScalar(u8, ",:;> ", c) != null) {
                p.s.emit(if (c == ' ') " " else THIN, m.style);
            } else if (c == '|') {
                p.emit("\u{2225}", m.style, .ord);
            } else if (c != '!') return false;
            return true;
        }
        const start = p.at;
        p.at = skip(p.src, p.at, std.ascii.isAlphabetic);
        const name = p.src[start..p.at];
        assert(name.len > 0);
        if (symbol(name)) |sym| return p.putSymbol(sym, m);
        return p.structural(name, m);
    }

    fn putSymbol(p: *Parser, sym: Sym, m: Mode) bool {
        switch (sym.cls) {
            .ital => p.emit(sym.text, m.style | md.ITALIC, .ord),
            .ord => p.emit(sym.text, m.style, .ord),
            .op => p.op(sym.text, m),
            .open => p.emit(sym.text, m.style, .open),
            .big => p.emit(sym.text, m.style | md.BIG, .op),
            .func => {
                if (p.prev == .ord) p.s.emit(THIN, m.style);
                p.emit(sym.text, m.style, .op);
                p.s.emit(THIN, m.style);
            },
        }
        return true;
    }

    /// The commands that take arguments or change the mode.
    fn structural(p: *Parser, name: []const u8, m: Mode) bool {
        const eql = std.mem.eql;
        assert(name.len > 0);
        assert(p.at <= p.src.len);
        if (eql(u8, name, "frac") or eql(u8, name, "dfrac") or eql(u8, name, "tfrac")) {
            if (!p.operand(m)) return false;
            p.emit("/", m.style, .op);
            return p.operand(m);
        }
        if (eql(u8, name, "sqrt")) {
            if (p.at < p.src.len and p.src[p.at] == '[') return false;
            p.emit("\u{221a}", m.style, .open);
            return p.operand(m);
        }
        var roman = m;
        roman.roman = true;
        if (eql(u8, name, "text") or eql(u8, name, "textrm") or eql(u8, name, "mbox")) {
            return p.text(m);
        }
        if (eql(u8, name, "mathrm") or eql(u8, name, "operatorname")) return p.arg(roman);
        if (eql(u8, name, "mathbf") or eql(u8, name, "boldsymbol") or eql(u8, name, "bm")) {
            roman.style |= md.BOLD;
            return p.arg(roman);
        }
        if (eql(u8, name, "mathit")) return p.arg(m);
        for (ACCENTS) |a| if (eql(u8, name, a[0])) {
            if (!p.arg(m)) return false;
            p.s.emit(a[1], m.style);
            return true;
        };
        if (eql(u8, name, "left") or eql(u8, name, "right")) {
            if (p.at < p.src.len and p.src[p.at] == '.') p.at += 1;
            return true;
        }
        for (DROPPED) |d| if (eql(u8, name, d)) return true;
        if (eql(u8, name, "quad")) p.s.emit("\u{2003}", m.style);
        if (eql(u8, name, "qquad")) p.s.emit("\u{2003}\u{2003}", m.style);
        return eql(u8, name, "quad") or eql(u8, name, "qquad");
    }

    /// `\text{…}`: the braces' bytes as they are, upright.
    fn text(p: *Parser, m: Mode) bool {
        p.at = skip(p.src, p.at, isBlank);
        if (p.at >= p.src.len or p.src[p.at] != '{') return false;
        const end = std.mem.indexOfScalarPos(u8, p.src, p.at, '}') orelse return false;
        const body = p.src[p.at + 1 .. end];
        if (std.mem.indexOfScalar(u8, body, '{') != null) return false;
        p.emit(body, m.style, .ord);
        p.at = end + 1;
        assert(p.at <= p.src.len);
        return true;
    }
};

/// The first index at or after `at` where `src` stops satisfying `keep`.
fn skip(src: []const u8, at: usize, keep: fn (u8) bool) usize {
    var k = at;
    while (k < src.len and keep(src[k])) k += 1;
    return k;
}

fn isBlank(c: u8) bool {
    return c == ' ';
}

/// Commands that change only spacing or size, which one line of text has no use for.
const DROPPED = [_][]const u8{
    "big",          "Big",       "bigg",   "Bigg",     "bigl",        "bigr", "Bigl", "Bigr",
    "displaystyle", "textstyle", "limits", "nolimits", "scriptstyle",
};

/// Accent commands and the combining character each appends to its argument.
const ACCENTS = [_]struct { []const u8, []const u8 }{
    .{ "hat", "\u{0302}" },      .{ "widehat", "\u{0302}" }, .{ "bar", "\u{0304}" },
    .{ "overline", "\u{0305}" }, .{ "vec", "\u{20d7}" },     .{ "dot", "\u{0307}" },
    .{ "ddot", "\u{0308}" },     .{ "tilde", "\u{0303}" },   .{ "widetilde", "\u{0303}" },
};

/// How a symbol sits: an italic or upright operand, a spaced operator, an opening bracket, a
/// big operator (∑), a function name (upright, a thin space after).
const Cls = enum { ital, ord, op, open, big, func };
const Sym = struct { name: []const u8, text: []const u8, cls: Cls };

fn symbol(name: []const u8) ?Sym {
    for (SYMBOLS) |s| if (std.mem.eql(u8, s.name, name)) return s;
    for (FUNCS) |f| if (std.mem.eql(u8, f, name)) return .{ .name = f, .text = f, .cls = .func };
    return null;
}

const FUNCS = [_][]const u8{
    "sin",  "cos",  "tan",  "cot",    "sec",    "csc", "arcsin", "arccos", "arctan",
    "sinh", "cosh", "tanh", "log",    "ln",     "lg",  "exp",    "max",    "min",
    "sup",  "inf",  "lim",  "liminf", "limsup", "det", "dim",    "ker",    "deg",
    "arg",  "gcd",  "Pr",   "bmod",   "mod",
};

fn s_(name: []const u8, text: []const u8, cls: Cls) Sym {
    return .{ .name = name, .text = text, .cls = cls };
}

const SYMBOLS = [_]Sym{
    s_("alpha", "α", .ital),
    s_("beta", "β", .ital),
    s_("gamma", "γ", .ital),
    s_("delta", "δ", .ital),
    s_("epsilon", "ϵ", .ital),
    s_("varepsilon", "ε", .ital),
    s_("zeta", "ζ", .ital),
    s_("eta", "η", .ital),
    s_("theta", "θ", .ital),
    s_("vartheta", "ϑ", .ital),
    s_("iota", "ι", .ital),
    s_("kappa", "κ", .ital),
    s_("lambda", "λ", .ital),
    s_("mu", "μ", .ital),
    s_("nu", "ν", .ital),
    s_("xi", "ξ", .ital),
    s_("pi", "π", .ital),
    s_("varpi", "ϖ", .ital),
    s_("rho", "ρ", .ital),
    s_("varrho", "ϱ", .ital),
    s_("sigma", "σ", .ital),
    s_("varsigma", "ς", .ital),
    s_("tau", "τ", .ital),
    s_("upsilon", "υ", .ital),
    s_("phi", "ϕ", .ital),
    s_("varphi", "φ", .ital),
    s_("chi", "χ", .ital),
    s_("psi", "ψ", .ital),
    s_("omega", "ω", .ital),
    s_("Gamma", "Γ", .ord),
    s_("Delta", "Δ", .ord),
    s_("Theta", "Θ", .ord),
    s_("Lambda", "Λ", .ord),
    s_("Xi", "Ξ", .ord),
    s_("Pi", "Π", .ord),
    s_("Sigma", "Σ", .ord),
    s_("Upsilon", "Υ", .ord),
    s_("Phi", "Φ", .ord),
    s_("Psi", "Ψ", .ord),
    s_("Omega", "Ω", .ord),
    s_("pm", "±", .op),
    s_("mp", "∓", .op),
    s_("times", "×", .op),
    s_("cdot", "⋅", .op),
    s_("div", "÷", .op),
    s_("ast", "∗", .op),
    s_("star", "⋆", .op),
    s_("circ", "∘", .op),
    s_("bullet", "∙", .op),
    s_("oplus", "⊕", .op),
    s_("otimes", "⊗", .op),
    s_("cup", "∪", .op),
    s_("cap", "∩", .op),
    s_("wedge", "∧", .op),
    s_("vee", "∨", .op),
    s_("setminus", "∖", .op),
    s_("leq", "≤", .op),
    s_("le", "≤", .op),
    s_("geq", "≥", .op),
    s_("ge", "≥", .op),
    s_("neq", "≠", .op),
    s_("ne", "≠", .op),
    s_("approx", "≈", .op),
    s_("sim", "∼", .op),
    s_("simeq", "≃", .op),
    s_("cong", "≅", .op),
    s_("equiv", "≡", .op),
    s_("propto", "∝", .op),
    s_("ll", "≪", .op),
    s_("gg", "≫", .op),
    s_("in", "∈", .op),
    s_("notin", "∉", .op),
    s_("ni", "∋", .op),
    s_("subset", "⊂", .op),
    s_("supset", "⊃", .op),
    s_("subseteq", "⊆", .op),
    s_("supseteq", "⊇", .op),
    s_("to", "→", .op),
    s_("rightarrow", "→", .op),
    s_("leftarrow", "←", .op),
    s_("gets", "←", .op),
    s_("leftrightarrow", "↔", .op),
    s_("Rightarrow", "⇒", .op),
    s_("Leftarrow", "⇐", .op),
    s_("Leftrightarrow", "⇔", .op),
    s_("implies", "⟹", .op),
    s_("iff", "⟺", .op),
    s_("mapsto", "↦", .op),
    s_("perp", "⊥", .op),
    s_("parallel", "∥", .op),
    s_("mid", "∣", .op),
    s_("coloneqq", "≔", .op),
    s_("triangleq", "≜", .op),
    s_("infty", "∞", .ord),
    s_("partial", "∂", .ord),
    s_("nabla", "∇", .ord),
    s_("forall", "∀", .ord),
    s_("exists", "∃", .ord),
    s_("emptyset", "∅", .ord),
    s_("varnothing", "∅", .ord),
    s_("ell", "ℓ", .ord),
    s_("hbar", "ℏ", .ord),
    s_("Re", "ℜ", .ord),
    s_("Im", "ℑ", .ord),
    s_("aleph", "ℵ", .ord),
    s_("angle", "∠", .ord),
    s_("degree", "°", .ord),
    s_("prime", "′", .ord),
    s_("ldots", "…", .ord),
    s_("dots", "…", .ord),
    s_("cdots", "⋯", .ord),
    s_("vdots", "⋮", .ord),
    s_("ddots", "⋱", .ord),
    s_("langle", "⟨", .open),
    s_("rangle", "⟩", .ord),
    s_("lfloor", "⌊", .open),
    s_("rfloor", "⌋", .ord),
    s_("lceil", "⌈", .open),
    s_("rceil", "⌉", .ord),
    s_("lvert", "|", .open),
    s_("rvert", "|", .ord),
    s_("vert", "|", .ord),
    s_("Vert", "∥", .ord),
    s_("neg", "¬", .ord),
    s_("lnot", "¬", .ord),
    s_("top", "⊤", .ord),
    s_("bot", "⊥", .ord),
    s_("dagger", "†", .ord),
    s_("uparrow", "↑", .ord),
    s_("downarrow", "↓", .ord),
    s_("sum", "∑", .big),
    s_("prod", "∏", .big),
    s_("int", "∫", .big),
    s_("iint", "∬", .big),
    s_("oint", "∮", .big),
    s_("coprod", "∐", .big),
    s_("bigcup", "⋃", .big),
    s_("bigcap", "⋂", .big),
};

const SUP_FROM = "0123456789+=()ni";
const SUP_TO = [_][]const u8{
    "⁰",
    "¹",
    "²",
    "³",
    "⁴",
    "⁵",
    "⁶",
    "⁷",
    "⁸",
    "⁹",
    "⁺",
    "⁼",
    "⁽",
    "⁾",
    "ⁿ",
    "ⁱ",
};
const SUB_FROM = "0123456789+=()aeoxhklmnpst";
const SUB_TO = [_][]const u8{
    "₀",
    "₁",
    "₂",
    "₃",
    "₄",
    "₅",
    "₆",
    "₇",
    "₈",
    "₉",
    "₊",
    "₌",
    "₍",
    "₎",
    "ₐ",
    "ₑ",
    "ₒ",
    "ₓ",
    "ₕ",
    "ₖ",
    "ₗ",
    "ₘ",
    "ₙ",
    "ₚ",
    "ₛ",
    "ₜ",
};

/// `text` in Unicode super- (`sup`) or subscript characters in `buf`; null when a character
/// has none (or it does not fit).
fn mapScript(text: []const u8, sup: bool, buf: *[96]u8) ?[]const u8 {
    if (text.len == 0) return null;
    const from = if (sup) SUP_FROM else SUB_FROM;
    const to: []const []const u8 = if (sup) &SUP_TO else &SUB_TO;
    assert(from.len == to.len);
    var n: usize = 0;
    var i: usize = 0;
    while (i < text.len) {
        // The math minus is U+2212 (3 bytes); it maps like `-`.
        const minus = std.mem.startsWith(u8, text[i..], "\u{2212}");
        const out = if (minus)
            (if (sup) "⁻" else "₋")
        else if (std.mem.indexOfScalar(u8, from, text[i])) |k| to[k] else return null;
        if (n + out.len > buf.len) return null;
        @memcpy(buf[n..][0..out.len], out);
        n += out.len;
        i += if (minus) 3 else 1;
    }
    return buf[0..n];
}

test "math: letters italic, operators spaced, scripts as Unicode, fractions inline" {
    var text: [256]u8 = undefined;
    var spans: [32]md.Span = undefined;
    var s: Sink = .{ .text = &text, .spans = &spans };
    try std.testing.expect(render("g_m = \\frac{2 I_D}{V_{ov}}", &s, 0));
    try std.testing.expectEqualStrings("gₘ = 2I" ++ "D/V" ++ "ov", s.written());
    try std.testing.expectEqual(md.ITALIC | md.MATH, s.styled()[0].style); // g
    const small = md.ITALIC | md.SMALL | md.MATH;
    var smalls: usize = 0;
    for (s.styled()) |sp| smalls += @intFromBool(sp.style == small);
    try std.testing.expectEqual(@as(usize, 2), smalls); // D, ov
    s = .{ .text = &text, .spans = &spans };
    try std.testing.expect(render("x^2 + \\alpha \\leq \\frac{a+b}{c}", &s, 0));
    try std.testing.expectEqualStrings("x² + α ≤ (a + b)/c", s.written());
    s = .{ .text = &text, .spans = &spans };
    try std.testing.expect(render("-x \\cdot \\sqrt{y} \\sin\\theta", &s, 0));
    try std.testing.expectEqualStrings("\u{2212}x ⋅ √y\u{2009}sin\u{2009}θ", s.written());
    s = .{ .text = &text, .spans = &spans };
    try std.testing.expect(render("\\text{gm/id} = 10\\,\\mathrm{V}^{-1}", &s, 0));
    try std.testing.expectEqualStrings("gm/id = 10\u{2009}V⁻¹", s.written());
}

test "math: refused formulas write nothing" {
    var text: [64]u8 = undefined;
    var spans: [8]md.Span = undefined;
    var s: Sink = .{ .text = &text, .spans = &spans };
    s.emit("ab", md.BOLD);
    const bad = [_][]const u8{
        "\\unknown x", "a & b", "{x", "x}", "\\begin{matrix}", "\\sqrt[3]{x}",
    };
    for (bad) |f| {
        try std.testing.expect(!render(f, &s, 0));
        try std.testing.expectEqualStrings("ab", s.written());
        try std.testing.expectEqual(@as(u32, 1), s.n);
    }
    // Nesting past DEPTH_MAX is refused, not followed.
    try std.testing.expect(!render("{{{{{{{{{x}}}}}}}}}", &s, 0));
    try std.testing.expect(render("{{{x}}}", &s, 0));
}
