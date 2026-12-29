//! Markdown for `prose` nodes: the block structure and the inline markup of the subset, written
//! into caller buffers. Never fails: anything unrecognised is paragraph text, and what does not fit
//! a buffer is dropped (`Sink.full`).
//!
//! Subset: ATX headings, paragraphs, `*em*`/`_em_`, `**strong**`/`__strong__`, `` `code` ``
//! spans, fenced code blocks, `-`/`*`/`+`/`1.` items (two spaces of indent per level), `>`
//! quotes, `---` rules, pipe tables, links (their text, styled `LINK`), footnotes, images alone
//! on a line, backslash escapes, inline `$…$` and display `$$…$$` math (`math.zig`). `_`
//! emphasis never opens or closes inside a word, so `gm_id_in` stays literal.
//!
//! Blocks borrow the source: `body` is the raw lines a block covers (`join` makes a
//! paragraph's text of them), so `blocks` allocates nothing. Inline text goes to a `Sink`:
//! bytes plus ascending, non-overlapping style spans. Byte-wise scanning is UTF-8 safe since
//! every markup byte is ASCII; a non-ASCII byte counts as a word character for `_`.

const std = @import("std");
const assert = std.debug.assert;
pub const math = @import("math.zig");
/// Block diagrams of a code fence.
pub const diagram = @import("diagram.zig");

/// Lines of one source the parser looks at; longer sources are cut.
pub const LINES_MAX = 1 << 14;
/// Table columns parsed; extra cells are dropped.
pub const COLUMNS_MAX = 16;

/// Inline style bits of a `Span`.
pub const BOLD: u8 = 1;
/// Italic (emphasis, and math letters).
pub const ITALIC: u8 = 2;
/// A `code` span: monospace.
pub const CODE: u8 = 4;
/// The text of a link: underlined.
pub const LINK: u8 = 8;
/// A math sub- or superscript that has no Unicode form: smaller text.
pub const SMALL: u8 = 16;
/// Math (`math.zig`): the math faces (with `ITALIC`, the math italic one).
pub const MATH: u8 = 32;
/// A big math operator (∑, ∏, ∮): its own face.
pub const BIG: u8 = 64;

/// What a block is.
pub const Kind = enum(u8) { heading, para, item, quote, code, math, table, rule, note, image };

/// One block. `level`: a heading's 1-6, an item's nesting 0-7, a table's 1 when its first row
/// is a header. `head`: an ordered item's number (empty for a bullet), a code block's info
/// string, an image's alt text, a note's label. `body`: the source a block covers (a code
/// block's verbatim lines, display math's source, a table's rows, an image's path; the lines
/// of the others, which `join` turns into one line of inline markup).
pub const Block = struct {
    kind: Kind,
    level: u8 = 0,
    head: []const u8 = "",
    body: []const u8 = "",
};

/// Bytes `start..end` of a sink's text in style bits `style` (never 0).
pub const Span = struct { start: u32, end: u32, style: u8 };

/// Where inline text goes: bytes and their style spans, in caller buffers.
pub const Sink = struct {
    text: []u8,
    spans: []Span,
    len: u32 = 0,
    n: u32 = 0,
    /// Something did not fit and was dropped (text past `text.len`, styles past `spans.len`).
    full: bool = false,
    /// A byte of the text: `target` is the address of the link it is in ("" none).
    probe: u32 = std.math.maxInt(u32),
    target: []const u8 = "",

    /// A point `rewind` can go back to.
    pub const Mark = struct { len: u32, n: u32 };

    /// Appends `bytes` in `style` (0: unstyled), merging with an adjacent span of the same
    /// style. Past the buffer the rest is dropped at a character boundary.
    pub fn emit(s: *Sink, bytes: []const u8, style: u8) void {
        assert(s.len <= s.text.len);
        assert(s.n <= s.spans.len);
        if (bytes.len == 0) return;
        const room = s.text.len - s.len;
        const take = if (bytes.len <= room) bytes.len else utf8Floor(bytes, room);
        if (take < bytes.len) s.full = true;
        if (take == 0) return;
        const start = s.len;
        @memcpy(s.text[start..][0..take], bytes[0..take]);
        s.len += @intCast(take);
        if (style == 0) return;
        if (s.n > 0 and s.spans[s.n - 1].end == start and s.spans[s.n - 1].style == style) {
            s.spans[s.n - 1].end = s.len;
            return;
        }
        if (s.n == s.spans.len) {
            s.full = true; // the text stays, unstyled
            return;
        }
        s.spans[s.n] = .{ .start = start, .end = s.len, .style = style };
        s.n += 1;
    }

    /// The current end, for `rewind`.
    pub fn mark(s: *const Sink) Mark {
        return .{ .len = s.len, .n = s.n };
    }

    /// Drops what was emitted after `m` (a span merged across `m` is cut back to it).
    pub fn rewind(s: *Sink, m: Mark) void {
        assert(m.len <= s.len);
        assert(m.n <= s.n);
        s.len = m.len;
        var n = m.n;
        while (n > 0 and s.spans[n - 1].end > m.len) : (n -= 1) {
            if (s.spans[n - 1].start < m.len) {
                s.spans[n - 1].end = m.len; // merged across the mark: cut back
                break;
            }
        }
        s.n = n;
    }

    /// The text emitted so far.
    pub fn written(s: *const Sink) []const u8 {
        return s.text[0..s.len];
    }

    /// The spans emitted so far.
    pub fn styled(s: *const Sink) []const Span {
        return s.spans[0..s.n];
    }
};

/// The longest prefix of `b` of at most `room` bytes that ends at a character boundary.
fn utf8Floor(b: []const u8, room: usize) usize {
    assert(room < b.len);
    var k = room;
    while (k > 0 and (b[k] & 0xc0) == 0x80) k -= 1;
    return k;
}

/// Rust's `str::lines` over `src`: split at `\n`, a trailing `\r` dropped, no last empty line.
pub const Lines = struct {
    src: []const u8,
    at: usize = 0,
    count: u32 = 0,

    /// The next line, without advancing; null past the end or past `LINES_MAX`.
    pub fn peek(l: *const Lines) ?[]const u8 {
        const line, _ = l.scan() orelse return null;
        return line;
    }

    /// The next line.
    pub fn next(l: *Lines) ?[]const u8 {
        const line, const after = l.scan() orelse return null;
        l.at = after;
        l.count += 1;
        assert(l.at <= l.src.len);
        return line;
    }

    /// The next line and where the one after it starts: one scan for the `\n`, which both
    /// `peek` and `next` need.
    fn scan(l: *const Lines) ?struct { []const u8, usize } {
        if (l.at >= l.src.len or l.count >= LINES_MAX) return null;
        const nl = std.mem.indexOfScalarPos(u8, l.src, l.at, '\n') orelse l.src.len;
        var line = l.src[l.at..nl];
        if (line.len > 0 and line[line.len - 1] == '\r') line = line[0 .. line.len - 1];
        return .{ line, @min(nl + 1, l.src.len) };
    }
};

const ws = " \t\r\n\x0b\x0c";

fn trim(s: []const u8) []const u8 {
    return std.mem.trim(u8, s, ws);
}

/// `src` from the start of `first` to the end of `last` (both slices of `src`).
fn between(src: []const u8, first: []const u8, last: []const u8) []const u8 {
    const a = @intFromPtr(first.ptr) - @intFromPtr(src.ptr);
    const b = @intFromPtr(last.ptr) - @intFromPtr(src.ptr) + last.len;
    assert(a <= b);
    assert(b <= src.len);
    return src[a..b];
}

/// Parses the blocks of `src` into `out`; a source with more blocks than `out` holds is cut.
/// Never fails. Cost: one pass over the lines.
pub fn blocks(src: []const u8, out: []Block) []Block {
    var l: Lines = .{ .src = src };
    var n: usize = 0;
    while (n < out.len) {
        const line = l.next() orelse break;
        const t = trim(line);
        if (t.len == 0) continue;
        out[n] = block(&l, line, t);
        n += 1;
    }
    assert(n <= out.len);
    assert(l.count <= LINES_MAX);
    return out[0..n];
}

/// The block that starts at `line` (trimmed: `t`), consuming its other lines from `l`.
fn block(l: *Lines, line: []const u8, t: []const u8) Block {
    assert(t.len > 0);
    const src = l.src;
    if (std.mem.startsWith(u8, t, "```") or std.mem.startsWith(u8, t, "~~~")) {
        const fence = t[0..3];
        var first: ?[]const u8 = null;
        var last: []const u8 = "";
        while (l.next()) |x| {
            if (std.mem.startsWith(u8, std.mem.trimStart(u8, x, ws), fence)) break;
            if (first == null) first = x;
            last = x;
        }
        const body = if (first) |f| between(src, f, last) else "";
        return .{ .kind = .code, .head = trim(t[3..]), .body = body };
    }
    if (std.mem.startsWith(u8, t, "$$")) return displayMath(l, t[2..]);
    if (heading(t)) |h| return .{ .kind = .heading, .level = h.level, .body = h.text };
    if (isRule(t)) return .{ .kind = .rule };
    if (t[0] == '|') return table(l, t);
    if (noteDef(t)) |d| {
        var last = d.text;
        while (l.peek()) |x| {
            const xt = trim(x);
            const indent = x.len - std.mem.trimStart(u8, x, ws).len;
            if (xt.len == 0 or indent < 2 or startsBlock(xt)) break;
            last = xt;
            _ = l.next();
        }
        return .{ .kind = .note, .head = d.label, .body = between(src, d.text, last) };
    }
    if (imageLine(t)) |im| return .{ .kind = .image, .head = im.alt, .body = im.path };
    if (item(line)) |it| {
        const indent = line.len - std.mem.trimStart(u8, line, ws).len;
        var last = it.text;
        while (l.peek()) |x| {
            const xt = trim(x);
            const deeper = x.len - std.mem.trimStart(u8, x, ws).len > indent;
            if (xt.len == 0 or !deeper or item(x) != null or startsBlock(xt)) break;
            last = xt;
            _ = l.next();
        }
        const body = between(src, it.text, last);
        return .{ .kind = .item, .level = it.depth, .head = it.marker, .body = body };
    }
    const quote = t[0] == '>';
    var last = t;
    while (l.peek()) |x| {
        const xt = trim(x);
        if (quote) {
            if (xt.len == 0 or xt[0] != '>') break;
        } else if (xt.len == 0 or startsBlock(xt) or item(x) != null) break;
        last = xt;
        _ = l.next();
    }
    return .{ .kind = if (quote) .quote else .para, .body = between(src, t, last) };
}

/// A `$$` block whose first line goes on with `rest`: one line, or up to a line ending `$$`.
fn displayMath(l: *Lines, rest: []const u8) Block {
    if (rest.len >= 2 and std.mem.endsWith(u8, rest, "$$")) {
        return .{ .kind = .math, .body = trim(rest[0 .. rest.len - 2]) };
    }
    var last = rest;
    while (l.next()) |x| {
        const xt = trim(x);
        if (std.mem.endsWith(u8, xt, "$$")) {
            last = xt[0 .. xt.len - 2];
            break;
        }
        last = xt;
    }
    assert(@intFromPtr(last.ptr) >= @intFromPtr(rest.ptr));
    return .{ .kind = .math, .body = trim(between(l.src, rest, last)) };
}

/// The pipe table starting at `t`: its rows, and whether a separator row makes a header.
fn table(l: *Lines, t: []const u8) Block {
    assert(t[0] == '|');
    var last = t;
    var rows: u32 = 1;
    var sep = false;
    while (l.peek()) |x| {
        const xt = trim(x);
        if (xt.len == 0 or xt[0] != '|') break;
        if (rows == 1) {
            var buf: [COLUMNS_MAX][]const u8 = undefined;
            sep = true;
            for (cells(xt, &buf)) |c| sep = sep and isSeparator(c);
        }
        rows += 1;
        last = xt;
        _ = l.next();
    }
    return .{ .kind = .table, .level = @intFromBool(sep), .body = between(l.src, t, last) };
}

/// The rows of table `b` (its separator row left out), cut at `out.len`.
pub fn tableRows(b: Block, out: [][]const u8) [][]const u8 {
    assert(b.kind == .table);
    var l: Lines = .{ .src = b.body };
    var n: usize = 0;
    var k: usize = 0;
    while (l.next()) |row| : (k += 1) {
        if (b.level == 1 and k == 1) continue;
        if (n == out.len) break;
        out[n] = trim(row);
        n += 1;
    }
    assert(n <= out.len);
    return out[0..n];
}

/// The trimmed cells of table row `t`, at most `COLUMNS_MAX` and `out.len`.
pub fn cells(t: []const u8, out: [][]const u8) [][]const u8 {
    var inner = std.mem.trimStart(u8, t, "|");
    if (inner.len > 0 and inner[inner.len - 1] == '|') inner = inner[0 .. inner.len - 1];
    var it = std.mem.splitScalar(u8, inner, '|');
    var n: usize = 0;
    while (it.next()) |c| {
        if (n == out.len or n == COLUMNS_MAX) break;
        out[n] = trim(c);
        n += 1;
    }
    assert(n <= COLUMNS_MAX);
    return out[0..n];
}

fn isSeparator(c: []const u8) bool {
    const d = std.mem.trim(u8, c, ":");
    if (d.len == 0) return false;
    for (d) |b| if (b != '-') return false;
    return true;
}

/// The text of block `b` as one line of inline markup in `out` (cut at `out.len`): its lines
/// trimmed and joined by spaces, a quote's `>` markers dropped.
pub fn join(b: Block, out: []u8) []const u8 {
    assert(b.kind != .code);
    assert(b.kind != .table);
    var l: Lines = .{ .src = b.body };
    var s: Sink = .{ .text = out, .spans = &.{} };
    while (l.next()) |line| {
        var x = trim(line);
        if (b.kind == .quote and x.len > 0 and x[0] == '>') x = trim(x[1..]);
        if (x.len == 0 and b.kind != .quote) continue;
        if (s.len > 0) s.emit(" ", 0);
        s.emit(x, 0);
    }
    assert(s.len <= out.len);
    return s.written();
}

const Heading = struct { level: u8, text: []const u8 };

fn heading(t: []const u8) ?Heading {
    var level: usize = 0;
    while (level < t.len and t[level] == '#') level += 1;
    const rest = t[level..];
    if (level < 1 or level > 6 or !(rest.len == 0 or rest[0] == ' ')) return null;
    const text = std.mem.trimEnd(u8, std.mem.trimEnd(u8, trim(rest), "#"), ws);
    assert(text.len < t.len);
    return .{ .level = @intCast(level), .text = text };
}

fn isRule(t: []const u8) bool {
    assert(t.len > 0);
    const c = t[0];
    if (c != '-' and c != '*' and c != '_') return false;
    var count: usize = 0;
    for (t) |b| {
        if (b == ' ') continue;
        if (b != c) return false;
        count += 1;
    }
    return count >= 3;
}

fn startsBlock(t: []const u8) bool {
    assert(t.len > 0);
    return std.mem.startsWith(u8, t, "```") or std.mem.startsWith(u8, t, "~~~") or
        std.mem.startsWith(u8, t, "$$") or t[0] == '|' or t[0] == '>' or
        heading(t) != null or isRule(t) or noteDef(t) != null or imageLine(t) != null;
}

const NoteDef = struct { label: []const u8, text: []const u8 };

/// A footnote definition line `[^label]: text`; labels have no spaces or brackets.
fn noteDef(t: []const u8) ?NoteDef {
    if (!std.mem.startsWith(u8, t, "[^")) return null;
    const k = std.mem.indexOf(u8, t[2..], "]:") orelse return null;
    const label = t[2..][0..k];
    if (label.len == 0 or std.mem.indexOfAny(u8, label, " \t[") != null) return null;
    return .{ .label = label, .text = trim(t[2 + k + 2 ..]) };
}

/// The parts of a one-image line.
const ImageLine = struct { alt: []const u8, path: []const u8 };

/// A line that is exactly one image, `![alt](path)` (a title after the path is ignored).
pub fn imageLine(t: []const u8) ?ImageLine {
    if (!std.mem.startsWith(u8, t, "![") or !std.mem.endsWith(u8, t, ")")) return null;
    const inner = t[2 .. t.len - 1];
    const cut = std.mem.indexOf(u8, inner, "](") orelse return null;
    const alt = inner[0..cut];
    const target = inner[cut + 2 ..];
    if (std.mem.indexOfScalar(u8, alt, ']') != null) return null;
    if (std.mem.indexOfScalar(u8, target, ')') != null) return null;
    var words = std.mem.tokenizeAny(u8, target, ws);
    const path = words.next() orelse return null;
    assert(path.len > 0);
    return .{ .alt = alt, .path = path };
}

const Item = struct { depth: u8, marker: []const u8, text: []const u8 };

/// A list item line: its depth, its number (empty for a bullet) and its text.
fn item(line: []const u8) ?Item {
    const t = std.mem.trimStart(u8, line, ws);
    const depth: u8 = @intCast(@min((line.len - t.len) / 2, 7));
    for ([_][]const u8{ "- ", "* ", "+ " }) |b| {
        if (!std.mem.startsWith(u8, t, b)) continue;
        return .{ .depth = depth, .marker = "", .text = trim(t[2..]) };
    }
    var digits: usize = 0;
    while (digits < t.len and std.ascii.isDigit(t[digits])) digits += 1;
    const rest = t[digits..];
    const dot = std.mem.startsWith(u8, rest, ". ") or std.mem.startsWith(u8, rest, ") ");
    if (digits < 1 or digits > 9 or !dot) return null;
    return .{ .depth = depth, .marker = t[0..digits], .text = trim(rest[2..]) };
}

/// The footnote labels of `bs`, in definition order (their numbers), cut at `out.len`.
pub fn noteLabels(bs: []const Block, out: [][]const u8) [][]const u8 {
    var n: usize = 0;
    for (bs) |b| if (b.kind == .note and n < out.len) {
        out[n] = b.head;
        n += 1;
    };
    assert(n <= out.len);
    return out[0..n];
}

/// A link `[text](target)` in a run: the indices of its `]` and `)`.
const Link = struct { close: usize, end: usize };

fn linkAt(src: []const u8, at: usize) ?Link {
    assert(src[at] == '[');
    const k = std.mem.indexOfScalarPos(u8, src, at, ']') orelse return null;
    if (k + 1 >= src.len or src[k + 1] != '(') return null;
    const e = std.mem.indexOfScalarPos(u8, src, k, ')') orelse return null;
    assert(at < k);
    assert(k + 1 < e);
    return .{ .close = k, .end = e };
}

fn isSpace(b: u8) bool {
    return std.mem.indexOfScalar(u8, ws, b) != null;
}

fn isWord(b: ?u8) bool {
    const c = b orelse return false;
    return std.ascii.isAlphanumeric(c) or c >= 0x80;
}

/// Writes the inline markup of `src` (one line, `join`'s) into `s`: text with the markup
/// removed and its style spans. `notes`: the block's footnote labels in number order, so
/// `[^label]` becomes its number in superscript digits (an unknown label stays literal). A
/// formula outside `math`'s subset shows as its source, never dropped.
pub fn inlines(src: []const u8, notes: []const []const u8, s: *Sink) void {
    var flags: u8 = 0;
    var link: ?Link = null;
    var linked: u32 = 0; // where its text began
    var i: usize = 0;
    while (i < src.len and !s.full) {
        if (link) |l| if (i >= l.close) {
            if (linked <= s.probe and s.probe < s.len) s.target = src[l.close + 2 .. l.end];
            link = null;
            flags &= ~LINK;
            if (i == l.close) {
                i = l.end + 1;
                continue;
            }
            // A code span or formula ran past the `]`: the target shows as text.
        };
        const c = src[i];
        const prev: ?u8 = if (i > 0) src[i - 1] else null;
        switch (c) {
            '\\' => if (i + 1 < src.len and std.ascii.isPrint(src[i + 1]) and
                !std.ascii.isAlphanumeric(src[i + 1]) and src[i + 1] != ' ')
            {
                s.emit(src[i + 1 .. i + 2], flags);
                i += 2;
                continue;
            },
            '`' => if (std.mem.indexOfScalarPos(u8, src, i + 1, '`')) |k| {
                s.emit(src[i + 1 .. k], flags | CODE);
                i = k + 1;
                continue;
            },
            '$' => if (formula(src, i, flags, s)) |to| {
                i = to;
                continue;
            },
            '*', '_' => {
                i = emphasis(src, i, prev, &flags, s);
                continue;
            },
            '[' => {
                if (noteRef(src, i, notes, flags, s)) |to| {
                    i = to;
                    continue;
                }
                if (link == null) if (linkAt(src, i)) |l| {
                    link = l;
                    linked = s.len;
                    flags |= LINK;
                    i += 1;
                    continue;
                };
            },
            // An image inside text shows its alt text; only one alone on a line is drawn.
            '!' => if (i + 1 < src.len and src[i + 1] == '[') if (linkAt(src, i + 1)) |l| {
                s.emit(src[i + 2 .. l.close], flags);
                i = l.end + 1;
                continue;
            },
            else => {},
        }
        const len = std.unicode.utf8ByteSequenceLength(c) catch 1;
        s.emit(src[i..@min(i + len, src.len)], flags);
        i += len;
    }
    assert(s.len <= s.text.len);
}

/// The formula at `src[i] == '$'` written into `s`, and where the text goes on; null when it
/// is no formula (pandoc's rules: `$` opens before a non-space, a single `$` closes at a `$`
/// not escaped and not followed by a digit) or is outside the math subset.
fn formula(src: []const u8, i: usize, flags: u8, s: *Sink) ?usize {
    assert(src[i] == '$');
    const double = i + 1 < src.len and src[i + 1] == '$';
    const open: usize = if (double) 2 else 1;
    const body = src[i + open ..];
    var k: usize = 1;
    const close = while (k < body.len) : (k += 1) {
        if (body[k] != '$' or body[k - 1] == '\\') continue;
        const after: ?u8 = if (k + 1 < body.len) body[k + 1] else null;
        if (double and after == '$') break k;
        if (!double and !(after != null and std.ascii.isDigit(after.?))) break k;
    } else return null;
    if (body.len == 0 or isSpace(body[0])) return null;
    if (!math.render(body[0..close], s, flags)) return null;
    return i + open + close + open;
}

/// A run of `*` or `_` at `i`: toggles bold and italic where it may open or close them.
fn emphasis(src: []const u8, i: usize, prev: ?u8, flags: *u8, s: *Sink) usize {
    const c = src[i];
    var run: usize = 0;
    while (i + run < src.len and src[i + run] == c) run += 1;
    assert(run > 0);
    const next: ?u8 = if (i + run < src.len) src[i + run] else null;
    const can_open = next != null and !isSpace(next.?) and (c == '*' or !isWord(prev));
    const can_close = prev != null and !isSpace(prev.?) and (c == '*' or !isWord(next));
    var used: usize = 0;
    for ([_]struct { usize, u8 }{ .{ 2, BOLD }, .{ 1, ITALIC } }) |e| {
        if (run - used < e[0]) continue;
        const on = flags.* & e[1] != 0;
        if ((on and can_close) or (!on and can_open)) {
            flags.* ^= e[1];
            used += e[0];
        }
    }
    s.emit(src[i + used .. i + run], flags.*);
    return i + run;
}

/// `[^label]` at `i` for a known label: its number in superscript digits; where text goes on.
fn noteRef(src: []const u8, i: usize, notes: []const []const u8, flags: u8, s: *Sink) ?usize {
    if (i + 1 >= src.len or src[i + 1] != '^') return null;
    const k = std.mem.indexOfScalarPos(u8, src, i, ']') orelse return null;
    assert(k >= i + 2);
    const label = src[i + 2 .. k];
    for (notes, 1..) |n, num| if (std.mem.eql(u8, n, label)) {
        superscript(s, num, flags);
        return k + 1;
    };
    return null;
}

const SUPER_DIGITS = [_][]const u8{ "⁰", "¹", "²", "³", "⁴", "⁵", "⁶", "⁷", "⁸", "⁹" };

fn superscript(s: *Sink, n: usize, flags: u8) void {
    assert(n > 0);
    var buf: [20]u8 = undefined;
    var w = std.Io.Writer.fixed(&buf);
    w.print("{d}", .{n}) catch return; // 20 digits hold any usize
    for (w.buffered()) |d| s.emit(SUPER_DIGITS[d - '0'], flags);
}
