//! A `prose` node's Markdown drawn as blocks: the `markdown` unit parses the node's value each
//! frame and each block becomes LCGF leaves. A run with inline styles is one `Frame.textSpans`
//! leaf: bold, italic and code are font faces (`FONTS`), links are underlined, math
//! sub/superscripts without a Unicode form are smaller. Headings, items, quotes, code fences,
//! display math (centred), tables (columns by their widest cell, `columnWidths`), rules, footnotes
//! and pictures (`pictures.zig`, scaled down to the pane) each have their own boxes.
//!
//! Memory: the caller's `Scratch` (in the chrome): the parse and one block's inline text are
//! reused per block; the style runs of styled leaves must outlive the frame's build, so they
//! accumulate over a frame and are reset by the first prose node of the next one (seen as the
//! context's styled-leaf table being empty). A frame past `RUNS_MAX` runs, or past the
//! window's 64 styled leaves (`lcgf_app`'s `spanned_rows`, not an option), draws the rest
//! plain. Text past a buffer is cut (`markdown.Sink`).
// ponytail: the source is parsed again every frame the node is built (microseconds for a doc
// block); keying the parse by the value's symbol skips it when frames get busy.

const std = @import("std");
const assert = std.debug.assert;
const lcgf = @import("lcgf");
const lcgf_app = @import("lcgf_app");
const md = @import("../../entity/markdown/markdown.zig");
const ui_fonts = @import("ui_fonts");
const pictures = @import("pictures.zig");
const select = @import("select.zig");

const Frame = lcgf.frame.Frame;
const Style = lcgf.types.Style;
const TextStyle = lcgf.types.TextStyle;
const Color = lcgf.types.Color;
const Font = lcgf.types.Font;
const Run = lcgf.protocol.Span;

/// The window's faces, font k of a run the k-th (`lcgf_app.Options.fonts`): the UI face, a
/// monospace, bold, italic, and the math faces (italic, upright, big operators). Embedding
/// them turns off the system's default faces, so the monospace is here too; in a plain run a
/// character none of them has still falls back to the system's.
// ponytail: a run with style spans draws each character in its span's face only (LCGF 0.3.0
// `Stack` rich rows have no fallback chain), so a character that face lacks is blank (≠,
// which no KaTeX face has; µ in bold). The faces are picked to cover the math table; the
// fix is LCGF's (fallback inside rich rows), reported.
pub const FONTS = [_]lcgf_app.text.File{
    .{ .bytes = ui_fonts.noto },
    .{ .bytes = ui_fonts.mono },
    .{ .bytes = ui_fonts.bold },
    .{ .bytes = ui_fonts.italic },
    .{ .bytes = ui_fonts.math_italic },
    .{ .bytes = ui_fonts.katex },
    .{ .bytes = ui_fonts.big },
};
/// Font 1: monospace.
pub const MONO: Font = @fromBackingInt(1);
/// Font 2: bold.
pub const BOLD: Font = @fromBackingInt(2);
/// Font 3: italic.
pub const ITALIC: Font = @fromBackingInt(3);
/// Font 4: math italic (letters, lowercase Greek).
const MATH_ITALIC: Font = @fromBackingInt(4);
/// Font 5: math upright (digits, operators, symbols).
pub const MATH: Font = @fromBackingInt(5);
/// Font 6: big math operators.
const MATH_BIG: Font = @fromBackingInt(6);

/// Blocks of one node parsed; a longer source is cut.
const BLOCKS_MAX = 512;
/// Bytes of one block's text.
pub const TEXT_MAX = 16 << 10;
/// Style spans of one block.
const SPANS_MAX = 1024;
/// Style runs of one frame's styled leaves.
const RUNS_MAX = 2048;
/// Table rows drawn.
pub const ROWS_MAX = 64;
/// Footnotes listed per node.
const NOTES_MAX = 32;

/// A heading's size over the body's, by level.
const HEADING = [6]f32{ 1.6, 1.35, 1.2, 1.1, 1, 1 };
/// A math script with no Unicode form, over its run's size.
const SMALL_SCALE = 0.72;

/// The prose view's buffers (about 200 KB), kept between frames by the chrome.
pub const Scratch = struct {
    blocks: [BLOCKS_MAX]md.Block = undefined,
    line: [TEXT_MAX]u8 = undefined,
    text: [TEXT_MAX]u8 = undefined,
    spans: [SPANS_MAX]md.Span = undefined,
    notes: [NOTES_MAX][]const u8 = undefined,
    runs: [RUNS_MAX]Run = undefined,
    runs_len: u32 = 0,
    /// The code block whose Copy was clicked last, until the pointer leaves it (0: none).
    copied: u32 = 0,
    /// The link under the pointer.
    url: [2048]u8 = undefined,
    diagram: md.diagram.Diagram = .{},
};

/// What a source is: Markdown, one display formula (a `math` node), or text whose lines show as
/// they are: a program's output in monospace, a person's own words (`plain`) in the node's face.
pub const How = enum { markdown, formula, output, plain };

/// What one node draws: its source, its base text style, the window's pictures, and the room
/// the node had last frame (0: unknown) for pictures and table columns.
pub const Draw = struct {
    src: []const u8,
    base: TextStyle,
    pics: ?*const pictures.Pictures = null,
    width: f32 = 0,
    /// A fixed-height node: pictures fit it too.
    height: f32 = 0,
    how: How = .markdown,
    /// Its text can be selected: the selection, walked by the caller's `begin` and `end`, and
    /// the node's id, whose children the text boxes are.
    sel: ?*select.Select = null,
    id: lcgf.types.Id = .none,
    /// The colours of a `diff` fence's given and taken lines, and of a verdict alone in a table's
    /// cell (`verdicts`).
    good: ?Color = null,
    bad: ?Color = null,
    verdicts: bool = false,
    /// The colours of inline code and of links (the chat's). None: code has the text's, and a link
    /// is underlined.
    code: ?Color = null,
    link: ?Color = null,
    /// The fill of a button over a code block.
    lift: ?Color = null,
};

/// What the address of a link follows in the argument of the command that opens it.
pub const URL = "url?";

/// Draws `d`'s blocks into `f`'s open node (a column). Returns `URL` and the address of the link
/// under the pointer, until the next frame; "" none. Only a node whose text can be selected says
/// it, and has a Copy on its code blocks.
pub fn draw(f: *Frame, d0: Draw, sc: *Scratch) []const u8 {
    assert(d0.base.px > 0);
    var d = d0;
    d.base.wrap = true;
    const fresh = if (f.ctx.spanned) |k| k.len == 0 else true;
    if (fresh) sc.runs_len = 0;
    if (d.how != .markdown) {
        var p: Painter = .{ .f = f, .d = d, .sc = sc, .notes = &.{} };
        if (d.how == .formula) p.displayMath(d.src) else p.output(d.src);
        return "";
    }
    const bs = md.blocks(d.src, &sc.blocks);
    const notes = md.noteLabels(bs, &sc.notes);
    var p: Painter = .{ .f = f, .d = d, .sc = sc, .notes = notes };
    for (bs) |b| p.block(b);
    if (notes.len > 0) p.footnotes(bs);
    assert(sc.runs_len <= RUNS_MAX);
    return p.link;
}

/// Where the ids of code blocks begin, after those of the text boxes.
const CODE_IDS = 1 << 20;
/// Lines of a program's output in one text box.
const OUT_LINES = 20;

const Painter = struct {
    f: *Frame,
    d: Draw,
    sc: *Scratch,
    notes: []const []const u8,
    /// The link under the pointer, and the code blocks drawn.
    link: []const u8 = "",
    codes: u32 = 0,

    fn px(p: *const Painter) f32 {
        return p.d.base.px;
    }

    /// The base colour at alpha `a`: shades, bars and rules.
    fn faint(p: *const Painter, a: u8) Color {
        var c = p.d.base.color;
        c.a = a;
        return c;
    }

    fn block(p: *Painter, b: md.Block) void {
        const f = p.f;
        assert(b.kind != .heading or (b.level >= 1 and b.level <= 6));
        var ts = p.d.base;
        switch (b.kind) {
            .heading => {
                ts.px *= HEADING[b.level - 1];
                ts.font = BOLD;
                p.styledText(md.join(b, &p.sc.line), ts, wrapLeaf());
            },
            .para => p.styledText(md.join(b, &p.sc.line), ts, wrapLeaf()),
            .item => p.listItem(b),
            .quote => {
                _ = f.open(.none, .{ .dir = .x, .size = .{ .fill, .fit }, .gap = p.px() * 0.6 });
                _ = f.leaf(.none, .{ .size = .{ .px(3), .fill }, .fill = p.faint(0x66) });
                ts.font = ITALIC;
                p.styledText(md.join(b, &p.sc.line), ts, wrapLeaf());
                f.close();
            },
            .code => if (!md.diagram.isDiagram(b.head) or !p.diagram(b.body)) p.codeBlock(b),
            .math => p.displayMath(b.body),
            .table => p.table(b),
            .rule => _ = f.leaf(.none, .{ .size = .{ .fill, .px(1) }, .fill = p.faint(0x44) }),
            .note => {}, // listed at the end
            .image => p.picture(b.head, b.body),
        }
    }

    /// `src` (one line of inline markup) as one leaf in `ts` and its spans' styles.
    fn styledText(p: *Painter, src: []const u8, ts: TextStyle, s: Style) void {
        var sink: md.Sink = .{ .text = &p.sc.text, .spans = &p.sc.spans };
        md.inlines(src, p.notes, &sink);
        const k = if (p.d.sel) |x| x.leaf else 0;
        p.leaf(sink.written(), sink.styled(), ts, s);
        const at_ = if (p.d.sel) |x| x.over orelse return else return;
        if (at_.leaf != k) return;
        // Read again for the address: the pointer is on one leaf at most.
        sink = .{ .text = &p.sc.text, .spans = &p.sc.spans, .probe = at_.byte };
        md.inlines(src, p.notes, &sink);
        if (sink.target.len == 0) return;
        p.link = std.fmt.bufPrint(&p.sc.url, URL ++ "{s}", .{sink.target}) catch ""; // too long
    }

    /// One text leaf with `spans` turned into LCGF runs (from each span's start its style,
    /// back to `ts` at its end).
    fn leaf(p: *Painter, text: []const u8, spans: []const md.Span, ts: TextStyle, s: Style) void {
        const sc = p.sc;
        const first = sc.runs_len;
        var n: u32 = 0;
        for (spans, 0..) |sp, k| {
            if (first + n + 2 > RUNS_MAX) break; // out of runs: the rest is plain
            assert(sp.end <= text.len);
            sc.runs[first + n] = .{
                .start = sp.start,
                .style = tinted(p.d, styleOf(ts, sp.style), sp.style),
                .decoration = .{ .underline = sp.style & md.LINK != 0 and p.d.link == null },
            };
            n += 1;
            const next: ?u32 = if (k + 1 < spans.len) spans[k + 1].start else null;
            if (next != sp.end and sp.end < text.len) {
                sc.runs[first + n] = .{ .start = sp.end, .style = ts };
                n += 1;
            }
        }
        sc.runs_len = first + n;
        p.put(text, ts, sc.runs[first..][0..n], s);
    }

    /// One text leaf; in a node whose text can be selected, in a box with its selection bands.
    fn put(p: *Painter, text: []const u8, ts: TextStyle, runs: []const Run, s: Style) void {
        const sel = p.d.sel orelse {
            _ = p.f.textSpans(text, ts, runs, s);
            return;
        };
        sel.open(p.f, p.d.id.with(1 + sel.leaf), s, text, p.faint(0x48));
        sel.kept(p.f, p.f.textSpans(text, ts, runs, wrapLeaf()));
        p.f.close();
    }

    fn listItem(p: *Painter, b: md.Block) void {
        const f = p.f;
        const em = p.px();
        const indent = @as(f32, @floatFromInt(b.level)) * 1.5 * em;
        _ = f.open(.none, .{ .dir = .x, .size = .{ .fill, .fit }, .pad = .{ indent, 0, 0, 0 } });
        var buf: [16]u8 = undefined;
        const marker = if (b.head.len == 0)
            "\u{2022}"
        else
            std.fmt.bufPrint(&buf, "{s}.", .{b.head}) catch b.head;
        _ = f.textStyled(marker, p.d.base, .{ .size = .{ .px(1.6 * em), .fit } });
        p.styledText(md.join(b, &p.sc.line), p.d.base, wrapLeaf());
        f.close();
    }

    /// Text as it is, `OUT_LINES` lines a leaf.
    fn output(p: *Painter, src: []const u8) void {
        var ts = p.d.base;
        if (p.d.how == .output) ts.font = MONO;
        ts.wrap = true;
        var rest = src;
        while (rest.len > 0) {
            var to: usize = 0;
            for (0..OUT_LINES) |_| {
                to = if (std.mem.indexOfScalarPos(u8, rest, to, '\n')) |i| i + 1 else rest.len;
                if (to == rest.len) break;
            }
            p.put(std.mem.trimEnd(u8, rest[0..to], "\n"), ts, &.{}, wrapLeaf());
            rest = rest[to..];
        }
    }

    fn codeBlock(p: *Painter, b: md.Block) void {
        const body = b.body;
        const f = p.f;
        const pad = p.px() * 0.5;
        p.codes += 1;
        const id = p.d.id.with(CODE_IDS + p.codes);
        _ = f.open(id, .{
            .size = .{ .fill, .fit },
            .pad = .{ pad, pad, pad, pad },
            .fill = p.faint(0x14),
            .radius = 3,
        });
        defer f.close();
        var ts = p.d.base;
        if (p.d.sel != null and b.head.len > 0) {
            var small = ts;
            small.px = @round(ts.px * 0.8);
            small.color = p.faint(0x90);
            _ = f.textStyled(b.head, small, .{ .role = .label });
        }
        ts.font = MONO;
        ts.wrap = true;
        const diff = std.mem.eql(u8, b.head, "diff");
        p.put(body, ts, if (diff) p.diffRuns(body, ts) else &.{}, wrapLeaf());
        if (p.d.sel != null) p.copies(id, body);
    }

    /// Copy at the top right of code block `id`, the open one, while the pointer is in it.
    fn copies(p: *Painter, id: lcgf.types.Id, body: []const u8) void {
        const f = p.f;
        const r = f.lastRect(id);
        const v = f.in.pointer;
        const mine = p.sc.copied == @backingInt(id);
        if (v[0] < r.x0 or v[0] >= r.x1 or v[1] < r.y0 or v[1] >= r.y1) {
            if (mine) p.sc.copied = 0;
            return;
        }
        const wide = p.px() * 4;
        const high = p.px() * 1.6;
        // In a block of one line, on that line.
        const top = @min((r.y1 - r.y0 - high) / 2 - p.px() * 0.5, 0);
        const n = f.open(id.with(1), .{
            .float = true,
            .offset = .{ r.x1 - r.x0 - wide - p.px(), top },
            .size = .{ .px(wide), .px(high) },
            .main = .center,
            .cross = .center,
            .radius = 4,
            .fill = p.d.lift orelse p.faint(0x30),
        });
        const c = f.interact(n, .{ .hover = true, .click = true });
        var ts = p.d.base;
        ts.px = @round(ts.px * 0.85);
        ts.wrap = false;
        _ = f.textStyled(if (mine) "Copied" else "Copy", ts, .{ .role = .label });
        f.close();
        if (!c.clicked) return;
        f.ctx.platform.clipboard = body; // the node's value, which outlives the frame
        p.sc.copied = @backingInt(id);
        f.ctx.waker.post();
    }

    /// The runs of a diff's lines: those that begin with `+` or `-` in their colour. Past the
    /// frame's runs the rest is plain.
    fn diffRuns(p: *Painter, body: []const u8, ts: TextStyle) []const Run {
        const sc = p.sc;
        const good = p.d.good orelse return &.{};
        const bad = p.d.bad orelse return &.{};
        const first = sc.runs_len;
        var mark: u8 = ' ';
        var i: usize = 0;
        while (i < body.len) {
            const end = std.mem.indexOfScalarPos(u8, body, i, '\n') orelse body.len;
            const now: u8 = if (body[i] == '+' or body[i] == '-') body[i] else ' ';
            if (now != mark and sc.runs_len < RUNS_MAX) {
                var style = ts;
                if (now == '+') style.color = good;
                if (now == '-') style.color = bad;
                sc.runs[sc.runs_len] = .{ .start = @intCast(i), .style = style };
                sc.runs_len += 1;
                mark = now;
            }
            i = end + 1;
        }
        assert(sc.runs_len <= RUNS_MAX);
        return sc.runs[first..sc.runs_len];
    }

    /// The colour of a table's cell that is a verdict and nothing else; null: the text's own.
    fn verdict(p: *const Painter, cell: []const u8) ?Color {
        if (!p.d.verdicts) return null;
        const word = std.mem.trim(u8, cell, " ");
        for ([_][]const u8{ "fail", "triode", "unmeasured" }) |x| {
            if (std.mem.eql(u8, word, x)) return p.d.bad;
        }
        for ([_][]const u8{ "pass", "green" }) |x| {
            if (std.mem.eql(u8, word, x)) return p.d.good;
        }
        return null;
    }

    /// A block diagram: its boxes, lines, arrow heads and labels, each placed. Too wide for the
    /// room, its text shrinks, to 8 px. False: not one (its source is drawn as code).
    fn diagram(p: *Painter, src: []const u8) bool {
        const d = &p.sc.diagram;
        if (!md.diagram.parse(src, d)) return false;
        var em = p.px();
        if (!md.diagram.layout(d, em, p.d.width)) return false;
        for (0..4) |_| {
            if (p.d.width <= 0 or d.size[0] <= p.d.width or em <= 8) break;
            em = @max(8, em * @min(p.d.width / d.size[0], 0.97));
            if (!md.diagram.layout(d, em, p.d.width)) return false;
        }
        const f = p.f;
        _ = f.open(.none, .{ .size = .{ .px(@ceil(d.size[0])), .px(@ceil(d.size[1])) } });
        for (d.lines[0..d.nlines]) |l| {
            _ = f.leaf(.none, at(l.r, p.faint(if (l.dashed) 0x50 else 0xa0)));
        }
        for (d.box[0..d.n], d.nodes[0..d.n]) |r, n| {
            var s = at(r, p.faint(if (n.shape == .diamond) 0x28 else 0x14));
            s.border = 1;
            s.border_color = p.faint(0x90);
            s.radius = if (n.shape == .round) @floor(@min(r.w, r.h) / 2) else 4;
            p.lines(n.label, em, s);
        }
        for (d.texts[0..d.ntexts]) |x| p.lines(x.label, em, at(x.r, .transparent));
        for (d.heads[0..d.nheads]) |h| p.arrow(h);
        f.close();
        return true;
    }

    /// `label`'s lines in the middle of box `s`.
    fn lines(p: *Painter, label: []const u8, em: f32, s0: Style) void {
        var s = s0;
        s.main = .center;
        s.cross = .center;
        _ = p.f.open(.none, s);
        var buf: [md.diagram.ROWS_MAX][]const u8 = undefined;
        var ts = p.d.base;
        ts.px = em;
        ts.wrap = false;
        for (md.diagram.rows(label, &buf)) |line| _ = p.f.textStyled(line, ts, .{ .role = .label });
        p.f.close();
    }

    /// An arrow head: five bars, each 2 px wider than the one before it, from the tip back.
    fn arrow(p: *Painter, h: md.diagram.Head) void {
        for (0..5) |k| {
            const b: f32 = @floatFromInt(k);
            const w = 1.5 + 1.6 * b; // across
            const back = 1.5 * (b + 1);
            const r: md.diagram.Rect = switch (h.to) {
                .down => .{ .x = h.x - w / 2, .y = h.y - back, .w = w, .h = 1.5 },
                .up => .{ .x = h.x - w / 2, .y = h.y + back - 1.5, .w = w, .h = 1.5 },
                .right => .{ .x = h.x - back, .y = h.y - w / 2, .w = 1.5, .h = w },
                .left => .{ .x = h.x + back - 1.5, .y = h.y - w / 2, .w = 1.5, .h = w },
            };
            _ = p.f.leaf(.none, at(r, p.faint(0xd0)));
        }
    }

    /// `$$…$$`: centred, ×1.15; outside the math subset, its source in monospace.
    fn displayMath(p: *Painter, src: []const u8) void {
        const f = p.f;
        _ = f.open(.none, .{ .size = .{ .fill, .fit }, .cross = .center });
        var ts = p.d.base;
        ts.px *= 1.15;
        var sink: md.Sink = .{ .text = &p.sc.text, .spans = &p.sc.spans };
        if (md.math.render(src, &sink, 0)) {
            p.leaf(sink.written(), sink.styled(), ts, wrapLeaf());
        } else {
            ts.font = MONO;
            _ = f.textStyled(src, ts, wrapLeaf());
        }
        f.close();
    }

    /// An image line: the picture, at its size scaled down (never up) to the room; missing or
    /// refused, `[image: alt]` in italics.
    fn picture(p: *Painter, alt: []const u8, key: []const u8) void {
        const pic = if (p.d.pics) |ps| ps.get(key) else null;
        const got = pic orelse {
            var ts = p.d.base;
            ts.font = ITALIC;
            ts.wrap = true;
            var buf: [256]u8 = undefined;
            const shown = std.fmt.bufPrint(&buf, "[image: {s}]", .{alt}) catch "[image]";
            _ = p.f.textStyled(shown, ts, wrapLeaf());
            return;
        };
        assert(got.size[0] > 0);
        assert(got.size[1] > 0);
        var k: f32 = 1;
        if (p.d.width > 0) k = @min(k, p.d.width / got.size[0]);
        if (p.d.height > 0) k = @min(k, p.d.height / got.size[1]);
        _ = p.f.leaf(.none, .{
            .size = .{ .px(@floor(got.size[0] * k)), .px(@floor(got.size[1] * k)) },
            .texture = got.texture,
            .fill = .white,
        });
    }

    fn table(p: *Painter, b: md.Block) void {
        const f = p.f;
        var rows_buf: [ROWS_MAX][]const u8 = undefined;
        const rows = md.tableRows(b, &rows_buf);
        assert(b.kind == .table);
        var widths: [md.COLUMNS_MAX]f32 = undefined;
        const cols = columnWidths(rows, p.px(), p.d.width, &widths);
        const pad = p.px() * 0.4;
        _ = f.open(.none, .{ .size = .{ .fit, .fit } });
        for (rows, 0..) |row, r| {
            // Cells stretch to the row's tallest, so the grid lines meet.
            _ = f.open(.none, .{ .dir = .x, .size = .{ .fit, .fit } });
            var cells: [md.COLUMNS_MAX][]const u8 = undefined;
            const cs = md.cells(row, &cells);
            for (0..cols) |c| {
                _ = f.open(.none, .{
                    .size = .{ .px(widths[c]), .fill },
                    .pad = .{ pad, pad * 0.5, pad, pad * 0.5 },
                    .border = 1,
                    .border_color = p.faint(0x33),
                    .fill = if (r == 0 and b.level == 1) p.faint(0x10) else .transparent,
                });
                var ts = p.d.base;
                if (r == 0 and b.level == 1) ts.font = BOLD;
                if (c < cs.len) if (p.verdict(cs[c])) |color| {
                    ts.color = color;
                };
                p.styledText(if (c < cs.len) cs[c] else "", ts, wrapLeaf());
                f.close();
            }
            f.close();
        }
        f.close();
    }

    /// The notes under a short rule, numbered in definition order, at 0.9× the body size.
    fn footnotes(p: *Painter, bs: []const md.Block) void {
        const f = p.f;
        _ = f.leaf(.none, .{ .size = .{ .px(8 * p.px()), .px(1) }, .fill = p.faint(0x44) });
        var ts = p.d.base;
        ts.px *= 0.9;
        var num: usize = 0;
        for (bs) |b| if (b.kind == .note) {
            num += 1;
            var buf: [TEXT_MAX]u8 = undefined;
            const body = md.join(b, &p.sc.line);
            const line = std.fmt.bufPrint(&buf, "{d}. {s}", .{ num, body }) catch body;
            p.styledText(line, ts, wrapLeaf());
        };
        assert(num == p.notes.len or p.notes.len == NOTES_MAX);
    }
};

/// A box placed at `r` in its parent, filled with `fill`.
fn at(r: md.diagram.Rect, fill: Color) Style {
    return .{
        .float = true,
        .offset = .{ r.x, r.y },
        .size = .{ .px(r.w), .px(r.h) },
        .fill = fill,
    };
}

/// A text leaf that wraps at its parent's width.
fn wrapLeaf() Style {
    return .{ .role = .label, .shrink = true, .size = .{ .fill, .fit } };
}

/// `ts` with span style bits `bits`: code monospace, bold over italic, math in the math faces,
/// small scripts smaller.
fn styleOf(ts: TextStyle, bits: u8) TextStyle {
    var out = ts;
    if (bits & md.ITALIC != 0) out.font = ITALIC;
    if (bits & md.MATH != 0) out.font = if (bits & md.ITALIC != 0) MATH_ITALIC else MATH;
    if (bits & md.BIG != 0) out.font = MATH_BIG;
    if (bits & md.BOLD != 0) out.font = BOLD;
    if (bits & md.CODE != 0) out.font = MONO;
    if (bits & md.SMALL != 0) out.px *= SMALL_SCALE;
    assert(out.px > 0);
    return out;
}

/// Style `ts` of a span of `bits` in the colour node `d` gives such spans.
fn tinted(d: Draw, ts: TextStyle, bits: u8) TextStyle {
    var out = ts;
    if (bits & md.CODE != 0) out.color = d.code orelse ts.color;
    if (bits & md.LINK != 0) out.color = d.link orelse ts.color;
    assert(out.px == ts.px);
    return out;
}

/// Column widths of a table, px, into `out`; returns the column count. Each column is as wide
/// as its widest cell unwrapped plus padding when the table fits `room` (0: unknown, fits);
/// else columns under an equal share keep their width and the rest share what is left in
/// proportion to theirs, each at least 3 em.
// ponytail: a cell's width is estimated from its characters (0.62 em each), not measured;
// a measuring pass over the shaper's runs makes columns exact.
fn columnWidths(rows: []const []const u8, em: f32, room: f32, out: *[md.COLUMNS_MAX]f32) usize {
    assert(em > 0);
    var cols: usize = 0;
    @memset(out, 0);
    for (rows) |row| {
        var cells: [md.COLUMNS_MAX][]const u8 = undefined;
        const cs = md.cells(row, &cells);
        cols = @max(cols, cs.len);
        for (cs, 0..) |c, k| {
            const chars = std.unicode.utf8CountCodepoints(c) catch c.len;
            out[k] = @max(out[k], @as(f32, @floatFromInt(chars)) * 0.62 * em + 0.8 * em);
        }
    }
    var total: f32 = 0;
    for (out[0..cols]) |*w| {
        w.* = @max(w.*, 3 * em);
        total += w.*;
    }
    if (room <= 0 or total <= room or cols == 0) return cols;
    const share = room / @as(f32, @floatFromInt(cols));
    var kept: f32 = 0;
    var rest: f32 = 0;
    for (out[0..cols]) |w| {
        if (w <= share) kept += w else rest += w;
    }
    const left = @max(room - kept, 0);
    for (out[0..cols]) |*w| if (w.* > share) {
        w.* = @max(w.* * left / rest, 3 * em);
    };
    assert(cols <= md.COLUMNS_MAX);
    return cols;
}

test "column widths: natural when they fit, shared when they do not" {
    var w: [md.COLUMNS_MAX]f32 = undefined;
    const rows = [_][]const u8{ "| a | a long column of text here |", "| b | c |" };
    try std.testing.expectEqual(@as(usize, 2), columnWidths(&rows, 10, 0, &w));
    try std.testing.expectEqual(@as(f32, 30), w[0]); // 3 em
    const natural = w[1];
    try std.testing.expect(natural > 100);
    _ = columnWidths(&rows, 10, 120, &w);
    try std.testing.expectEqual(@as(f32, 30), w[0]);
    try std.testing.expectApproxEqAbs(@as(f32, 90), w[1], 0.01);
}

test "code and links take the node's colours, and keep the text's where it gives none" {
    const t = std.testing;
    const ts: TextStyle = .{ .px = 10, .color = .hex(0x111111ff) };
    const tan: Color = .hex(0xd7ba7dff);
    const blue: Color = .hex(0x6a9fcbff);
    const chat: Draw = .{ .src = "", .base = ts, .code = tan, .link = blue };
    try t.expectEqual(tan, tinted(chat, ts, md.CODE | md.BOLD).color);
    try t.expectEqual(blue, tinted(chat, ts, md.LINK | md.CODE).color);
    try t.expectEqual(ts.color, tinted(chat, ts, md.BOLD).color);
    const page: Draw = .{ .src = "", .base = ts };
    try t.expectEqual(ts.color, tinted(page, ts, md.CODE).color);
    try t.expectEqual(ts.color, tinted(page, ts, md.LINK).color);
}

test "styles: code wins, bold over italic, small scripts shrink" {
    const ts: TextStyle = .{ .px = 10 };
    try std.testing.expectEqual(MONO, styleOf(ts, md.CODE | md.BOLD).font);
    try std.testing.expectEqual(BOLD, styleOf(ts, md.BOLD | md.ITALIC).font);
    try std.testing.expectEqual(MATH_ITALIC, styleOf(ts, md.MATH | md.ITALIC).font);
    try std.testing.expectEqual(MATH_BIG, styleOf(ts, md.MATH | md.BIG).font);
    try std.testing.expectEqual(FONTS.len, @backingInt(MATH_BIG) + 1);
    try std.testing.expectApproxEqAbs(@as(f32, 7.2), styleOf(ts, md.SMALL).px, 0.001);
}
