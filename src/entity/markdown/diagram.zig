//! Block diagrams of a Markdown fence (```` ```mermaid ````): the Mermaid flowchart subset a model
//! writes, parsed and laid out into boxes, straight lines, arrow heads and labels in caller
//! memory. Pure; the view (`prose.zig`) draws the rows.
//!
//! Subset: `flowchart`/`graph` with a direction (TD TB LR; BT and RL read as TB and LR), nodes
//! `id`, `id[text]` and the other bracket shapes, edges `-->` `---` `-.->` `==>` with `|text|` or
//! `-- text -->`, chains, `&`, comments. `subgraph` and styling lines are left out of the
//! picture. Anything else is refused (`parse` is false) and the fence stays code: a diagram is
//! whole or not drawn.
//!
//! Layout (Sugiyama's steps): an edge that closes a cycle is feedback, kept out of the ranks;
//! a node's rank is its longest path; an edge over several ranks gets a point in each, one of
//! which holds its label; ranks are ordered by their neighbours' mean, then pulled straight.
//! Each bend has a track of its own between two ranks, so no two lines lie on each other, and
//! feedback runs outside the ranks, so no line crosses a box. Coordinates are laid out along the
//! direction (`along`) and across it (`cross`), and turned at the end.

const std = @import("std");
const assert = std.debug.assert;

pub const NODES_MAX = 48;
const EDGES_MAX = 96;
/// Nodes and the points of long edges.
const ITEMS_MAX = 320;
const LINES_MAX = 1024;
/// Characters of a label's line before it is broken at a blank.
const WRAP = 22;
/// Lines of one label.
pub const ROWS_MAX = 6;

pub const Dir = enum { down, right };
pub const Shape = enum { box, round, diamond };
pub const Node = struct { id: []const u8, label: []const u8, shape: Shape = .box };
pub const Edge = struct {
    from: u16,
    to: u16,
    label: []const u8 = "",
    dashed: bool = false,
    arrow: bool = true,
};

pub const Rect = struct { x: f32, y: f32, w: f32, h: f32 };
pub const Line = struct { r: Rect, dashed: bool };
/// An arrow head's tip and where it points.
pub const Head = struct { x: f32, y: f32, to: enum { up, down, left, right } };
pub const Text = struct { r: Rect, label: []const u8 };

/// The parsed flowchart and where its parts lie. About 120 KB; kept by the caller.
pub const Diagram = struct {
    dir: Dir = .down,
    nodes: [NODES_MAX]Node = undefined,
    n: u16 = 0,
    edges: [EDGES_MAX]Edge = undefined,
    e: u16 = 0,

    // ---- the layout's rows
    box: [NODES_MAX]Rect = undefined,
    lines: [LINES_MAX]Line = undefined,
    nlines: u16 = 0,
    heads: [EDGES_MAX]Head = undefined,
    nheads: u16 = 0,
    texts: [EDGES_MAX]Text = undefined,
    ntexts: u16 = 0,
    size: [2]f32 = .{ 0, 0 },

    // ---- its scratch
    back: [EDGES_MAX]bool = undefined,
    rank: [NODES_MAX]u16 = undefined,
    item: [ITEMS_MAX]Item = undefined,
    items: u16 = 0,
    seg: [ITEMS_MAX + EDGES_MAX]Seg = undefined,
    segs: u16 = 0,
    at: [ITEMS_MAX]u16 = undefined,
    start: [NODES_MAX * 2 + 2]u16 = undefined,
    ranks: u16 = 0,
};

/// A node, or a point of a long edge (`edge`; its label's when `labelled`), in a rank: its
/// middle across and its sizes.
const Item = struct {
    rank: u16,
    cross: f32 = 0,
    w: f32 = 0,
    h: f32 = 0,
    edge: u16 = NONE,
    labelled: bool = false,
    key: f32 = 0,
};
/// A piece of an edge from an item to one of the next rank.
const Seg = struct { a: u16, b: u16, edge: u16, xa: f32 = 0, xb: f32 = 0 };
const NONE = std.math.maxInt(u16);

// ---- parse ----

/// Whether fence word `info` names a diagram.
pub fn isDiagram(info: []const u8) bool {
    const w = std.mem.sliceTo(info, ' ');
    return std.ascii.eqlIgnoreCase(w, "mermaid") or std.ascii.eqlIgnoreCase(w, "diagram");
}

/// Reads `src` into `d`; false when it is not wholly of the subset. Labels borrow `src`.
pub fn parse(src: []const u8, d: *Diagram) bool {
    d.n = 0;
    d.e = 0;
    var headed = false;
    var it = std.mem.tokenizeAny(u8, src, "\n;");
    while (it.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t\r");
        if (line.len == 0 or std.mem.startsWith(u8, line, "%%")) continue;
        if (!headed) {
            d.dir = header(line) orelse return false;
            headed = true;
            continue;
        }
        if (skipped(line)) continue;
        if (!statement(line, d)) return false;
    }
    assert(d.n <= NODES_MAX);
    assert(d.e <= EDGES_MAX);
    return headed and d.n > 0;
}

fn header(line: []const u8) ?Dir {
    var w = std.mem.tokenizeAny(u8, line, " \t");
    const kind = w.next() orelse return null;
    if (!std.mem.eql(u8, kind, "flowchart") and !std.mem.eql(u8, kind, "graph")) return null;
    const dir = w.next() orelse return .down;
    if (w.next() != null) return null;
    for ([_][]const u8{ "LR", "RL" }) |x| if (std.mem.eql(u8, dir, x)) return .right;
    for ([_][]const u8{ "TD", "TB", "BT" }) |x| if (std.mem.eql(u8, dir, x)) return .down;
    return null;
}

/// Lines that only group or style.
fn skipped(line: []const u8) bool {
    const w = line[0 .. std.mem.indexOfAny(u8, line, " \t") orelse line.len];
    const words = [_][]const u8{
        "subgraph", "end", "style", "classDef", "class", "linkStyle", "click", "direction",
    };
    for (words) |x| if (std.mem.eql(u8, w, x)) return true;
    return false;
}

const Cursor = struct {
    s: []const u8,
    i: usize = 0,

    fn blank(c: *Cursor) void {
        while (c.i < c.s.len and (c.s[c.i] == ' ' or c.s[c.i] == '\t')) c.i += 1;
    }
    fn peek(c: *const Cursor) u8 {
        return if (c.i < c.s.len) c.s[c.i] else 0;
    }
    fn run(c: *Cursor, set: []const u8) []const u8 {
        const from = c.i;
        while (c.i < c.s.len and std.mem.indexOfScalar(u8, set, c.s[c.i]) != null) c.i += 1;
        return c.s[from..c.i];
    }
};

/// `A & B -->|x| C --> D`.
fn statement(line: []const u8, d: *Diagram) bool {
    var c: Cursor = .{ .s = line };
    var left: [8]u16 = undefined;
    var nl = group(&c, d, &left) orelse return false;
    c.blank();
    while (c.i < line.len) {
        const l = link(&c) orelse return false;
        var right: [8]u16 = undefined;
        const nr = group(&c, d, &right) orelse return false;
        for (left[0..nl]) |a| for (right[0..nr]) |b| {
            if (d.e == EDGES_MAX) return false;
            d.edges[d.e] = l;
            d.edges[d.e].from = a;
            d.edges[d.e].to = b;
            d.e += 1;
        };
        left = right;
        nl = nr;
        c.blank();
    }
    return true;
}

fn group(c: *Cursor, d: *Diagram, out: *[8]u16) ?usize {
    var n: usize = 0;
    while (n < out.len) {
        out[n] = node(c, d) orelse return null;
        n += 1;
        c.blank();
        if (c.peek() != '&') return n;
        c.i += 1;
    }
    return null;
}

fn node(c: *Cursor, d: *Diagram) ?u16 {
    c.blank();
    const from = c.i;
    while (c.i < c.s.len) : (c.i += 1) {
        const b = c.s[c.i];
        if (!std.ascii.isAlphanumeric(b) and b != '_' and b < 0x80) break;
    }
    const id = c.s[from..c.i];
    if (id.len == 0) return null;
    const k: u16 = for (d.nodes[0..d.n], 0..) |x, i| {
        if (std.mem.eql(u8, x.id, id)) break @intCast(i);
    } else blk: {
        if (d.n == NODES_MAX) return null;
        d.nodes[d.n] = .{ .id = id, .label = id };
        d.n += 1;
        break :blk d.n - 1;
    };
    const open = c.peek();
    const shape: Shape = switch (open) {
        '[' => .box,
        '(' => .round,
        '{' => .diamond,
        else => return k,
    };
    const opens = c.run("[({");
    if (opens.len > 2) return null;
    const label = body(c) orelse return null;
    if (c.run("])}").len != opens.len) return null;
    d.nodes[k].label = label;
    d.nodes[k].shape = if (opens.len == 2 and open == '[' and opens[1] == '[') .box else shape;
    return k;
}

/// A label up to its closing bracket; `"…"` may hold brackets.
fn body(c: *Cursor) ?[]const u8 {
    c.blank();
    if (c.peek() == '"') {
        const end = std.mem.indexOfScalarPos(u8, c.s, c.i + 1, '"') orelse return null;
        const out = c.s[c.i + 1 .. end];
        c.i = end + 1;
        c.blank();
        return out;
    }
    const end = std.mem.indexOfAnyPos(u8, c.s, c.i, "])}") orelse return null;
    const out = std.mem.trim(u8, c.s[c.i..end], " \t");
    c.i = end;
    return out;
}

fn link(c: *Cursor) ?Edge {
    var e: Edge = .{ .from = 0, .to = 0, .arrow = false };
    if (c.peek() == '<') c.i += 1;
    const first = c.run("-=.");
    if (first.len < 2) return null;
    e.dashed = std.mem.indexOfScalar(u8, first, '.') != null;
    if (!tip(c, &e) and first.len == 2) {
        // `-- text -->`: the text runs to the next stroke.
        const close: []const u8 = if (e.dashed) ".-" else first;
        const end = std.mem.indexOfPos(u8, c.s, c.i, close) orelse return null;
        e.label = unquote(std.mem.trim(u8, c.s[c.i..end], " \t"));
        c.i = end;
        _ = c.run("-=.");
        _ = tip(c, &e);
    }
    c.blank();
    if (c.peek() != '|') return e;
    const end = std.mem.indexOfScalarPos(u8, c.s, c.i + 1, '|') orelse return null;
    e.label = unquote(std.mem.trim(u8, c.s[c.i + 1 .. end], " \t"));
    c.i = end + 1;
    return e;
}

fn unquote(s: []const u8) []const u8 {
    return if (s.len >= 2 and s[0] == '"' and s[s.len - 1] == '"') s[1 .. s.len - 1] else s;
}

fn tip(c: *Cursor, e: *Edge) bool {
    if (c.peek() != '>') return false;
    c.i += 1;
    e.arrow = true;
    return true;
}

// ---- labels ----

/// The lines of `label` (broken at `<br>` and at blanks past `WRAP`), into `out`.
pub fn rows(label: []const u8, out: *[ROWS_MAX][]const u8) [][]const u8 {
    var n: usize = 0;
    var rest = label;
    while (n < ROWS_MAX) {
        const br = std.mem.indexOf(u8, rest, "<br") orelse rest.len;
        var line = std.mem.trim(u8, rest[0..br], " ");
        while (n + 1 < ROWS_MAX and chars(line) > WRAP) {
            const cut = std.mem.lastIndexOfScalar(u8, line[0..@min(line.len, WRAP)], ' ') orelse
                std.mem.indexOfScalar(u8, line, ' ') orelse break;
            out[n] = line[0..cut];
            n += 1;
            line = std.mem.trimStart(u8, line[cut..], " ");
        }
        out[n] = line;
        n += 1;
        if (br == rest.len) break;
        const gt = std.mem.indexOfScalarPos(u8, rest, br, '>') orelse break;
        rest = rest[gt + 1 ..];
    }
    assert(n >= 1);
    return out[0..n];
}

fn chars(s: []const u8) usize {
    return std.unicode.utf8CountCodepoints(s) catch s.len;
}

/// A label's room across and along.
fn reach(label: []const u8, em: f32, dir: Dir) [2]f32 {
    if (label.len == 0) return .{ 0, 0 };
    const x = extent(label, em);
    return if (dir == .down) x else .{ x[1], x[0] };
}

/// A line's height over its text size.
const LEAD = 1.35;

/// The room `label` takes at text size `em`.
// ponytail: from its characters, as `prose.columnWidths`; a measuring pass makes it exact.
fn extent(label: []const u8, em: f32) [2]f32 {
    var buf: [ROWS_MAX][]const u8 = undefined;
    const ls = rows(label, &buf);
    var w: usize = 0;
    for (ls) |l| w = @max(w, chars(l));
    const n: f32 = @floatFromInt(ls.len);
    return .{ @as(f32, @floatFromInt(w)) * 0.6 * em, n * LEAD * em };
}

// ---- layout ----

/// Lays `d` out at text size `em` in `room` px (0: any): along its own direction, else the other
/// when only that fits. False when it has too many parts to place.
pub fn layout(d: *Diagram, em: f32, room: f32) bool {
    assert(em > 0);
    if (!place(d, em, d.dir)) return false;
    if (room <= 0 or d.size[0] <= room) return true;
    const wide = d.size[0];
    const other: Dir = if (d.dir == .down) .right else .down;
    if (!place(d, em, other)) return false;
    if (d.size[0] < wide) return true;
    return place(d, em, d.dir);
}

fn place(d: *Diagram, em: f32, dir: Dir) bool {
    d.nlines = 0;
    d.nheads = 0;
    d.ntexts = 0;
    feedback(d);
    if (!rankNodes(d)) return false;
    if (!itemize(d, em, dir)) return false;
    order(d);
    straighten(d, em);
    return route(d, em, dir);
}

/// Marks the edges that close a cycle: those into a node still on the search's stack.
fn feedback(d: *Diagram) void {
    var state: [NODES_MAX]enum { new, open, done } = @splat(.new);
    var stack: [NODES_MAX]struct { v: u16, e: u16 } = undefined;
    @memset(d.back[0..d.e], false);
    for (0..d.n) |root| {
        if (state[root] != .new) continue;
        var depth: usize = 1;
        stack[0] = .{ .v = @intCast(root), .e = 0 };
        state[root] = .open;
        while (depth > 0) {
            const top = &stack[depth - 1];
            if (top.e == d.e) {
                state[top.v] = .done;
                depth -= 1;
                continue;
            }
            const k = top.e;
            top.e += 1;
            if (d.edges[k].from != top.v) continue;
            const to = d.edges[k].to;
            switch (state[to]) {
                .open => d.back[k] = true,
                .done => {},
                .new => {
                    state[to] = .open;
                    stack[depth] = .{ .v = to, .e = 0 };
                    depth += 1;
                },
            }
        }
    }
}

/// Each node's longest path from a source; twice that when an edge has a label, which then has a
/// rank of its own.
fn rankNodes(d: *Diagram) bool {
    @memset(d.rank[0..d.n], 0);
    for (0..d.n) |_| for (d.edges[0..d.e], d.back[0..d.e]) |e, b| {
        if (!b) d.rank[e.to] = @max(d.rank[e.to], d.rank[e.from] + 1);
    };
    const labels = for (d.edges[0..d.e], d.back[0..d.e]) |e, b| {
        if (!b and e.label.len > 0) break true;
    } else false;
    d.ranks = 0;
    for (d.rank[0..d.n]) |*r| {
        if (labels) r.* *= 2;
        d.ranks = @max(d.ranks, r.* + 1);
    }
    return d.ranks + 1 < d.start.len;
}

fn itemize(d: *Diagram, em: f32, dir: Dir) bool {
    d.items = 0;
    d.segs = 0;
    for (d.nodes[0..d.n], 0..) |n, i| {
        const x = extent(n.label, em);
        const slant: f32 = if (n.shape == .diamond) 1.4 else 1;
        const w = @max(x[0] * slant + 1.6 * em, 4 * em);
        const h = x[1] * slant + 0.9 * em;
        d.item[i] = .{ .rank = d.rank[i], .w = w, .h = h };
        if (dir == .right) std.mem.swap(f32, &d.item[i].w, &d.item[i].h);
    }
    d.items = d.n;
    for (d.edges[0..d.e], 0..) |e, k| {
        if (d.back[k]) continue;
        const lo = d.rank[e.from];
        const hi = d.rank[e.to];
        assert(lo < hi);
        var prev = e.from;
        const mid = (lo + hi) / 2;
        for (lo + 1..hi) |r| {
            if (d.items == ITEMS_MAX) return false;
            const labelled = e.label.len > 0 and r == mid;
            var it: Item = .{ .rank = @intCast(r), .edge = @intCast(k), .labelled = labelled };
            it.w = 0.8 * em;
            if (labelled) {
                const x = extent(e.label, em);
                it.w = x[0] + 0.6 * em;
                it.h = x[1];
                if (dir == .right) std.mem.swap(f32, &it.w, &it.h);
            }
            d.item[d.items] = it;
            if (!segment(d, prev, d.items, @intCast(k))) return false;
            prev = d.items;
            d.items += 1;
        }
        if (!segment(d, prev, e.to, @intCast(k))) return false;
    }
    // The ranks' lists.
    var n: u16 = 0;
    for (0..d.ranks) |r| {
        d.start[r] = n;
        for (d.item[0..d.items], 0..) |it, i| if (it.rank == r) {
            d.at[n] = @intCast(i);
            n += 1;
        };
    }
    d.start[d.ranks] = n;
    assert(n == d.items);
    return true;
}

fn segment(d: *Diagram, a: u16, b: u16, edge: u16) bool {
    if (d.segs == d.seg.len) return false;
    d.seg[d.segs] = .{ .a = a, .b = b, .edge = edge };
    d.segs += 1;
    return true;
}

fn rankOf(d: *Diagram, r: usize) []u16 {
    return d.at[d.start[r]..d.start[r + 1]];
}

/// Sorts each rank by the mean place of its neighbours in the rank before it, then after it.
fn order(d: *Diagram) void {
    for (0..d.ranks) |r| for (rankOf(d, r), 0..) |i, k| {
        d.item[i].cross = @floatFromInt(k);
    };
    for (0..8) |pass| {
        const down = pass % 2 == 0;
        for (0..d.ranks) |k| {
            const r = if (down) k else d.ranks - 1 - k;
            for (rankOf(d, r)) |i| d.item[i].key = mean(d, i, down) orelse d.item[i].cross;
            std.mem.sort(u16, rankOf(d, r), @as(*const Diagram, d), struct {
                fn less(x: *const Diagram, a: u16, b: u16) bool {
                    return x.item[a].key < x.item[b].key;
                }
            }.less);
            for (rankOf(d, r), 0..) |i, p| d.item[i].cross = @floatFromInt(p);
        }
    }
}

/// The mean place of `i`'s neighbours before it (`up`) or after it.
fn mean(d: *const Diagram, i: u16, up: bool) ?f32 {
    var sum: f32 = 0;
    var n: f32 = 0;
    for (d.seg[0..d.segs]) |s| {
        const other = if (up and s.b == i) s.a else if (!up and s.a == i) s.b else continue;
        sum += d.item[other].cross;
        n += 1;
    }
    return if (n > 0) sum / n else null;
}

/// Places each rank's items across: pulled to their neighbours' mean, never closer than a gap.
/// The mean of the placement pushed right and the one pushed left keeps the gaps.
fn straighten(d: *Diagram, em: f32) void {
    const gap = 1.4 * em;
    for (0..d.ranks) |r| {
        var x: f32 = 0;
        for (rankOf(d, r)) |i| {
            d.item[i].cross = x + d.item[i].w / 2;
            x += d.item[i].w + gap;
        }
        for (rankOf(d, r)) |i| d.item[i].cross -= x / 2;
    }
    var left: [ITEMS_MAX]f32 = undefined;
    for (0..16) |pass| {
        const down = pass % 2 == 0;
        for (0..d.ranks) |k| {
            const r = if (down) k else d.ranks - 1 - k;
            const is = rankOf(d, r);
            for (is) |i| d.item[i].key = mean(d, i, down) orelse d.item[i].cross;
            for (is, 0..) |i, p| {
                left[p] = d.item[i].key;
                if (p > 0) left[p] = @max(left[p], left[p - 1] + apart(d, is[p - 1], i, gap));
            }
            var q = is.len;
            var right: f32 = 0;
            while (q > 0) : (q -= 1) {
                const i = is[q - 1];
                const want = d.item[i].key;
                right = if (q == is.len) want else @min(want, right - apart(d, i, is[q], gap));
                d.item[i].cross = (left[q - 1] + right) / 2;
            }
        }
    }
    var lo: f32 = std.math.inf(f32);
    for (d.item[0..d.items]) |it| lo = @min(lo, it.cross - it.w / 2);
    for (d.item[0..d.items]) |*it| it.cross -= lo;
}

fn apart(d: *const Diagram, a: u16, b: u16, gap: f32) f32 {
    return (d.item[a].w + d.item[b].w) / 2 + gap;
}

/// The ranks' places along, then every line.
fn route(d: *Diagram, em: f32, dir: Dir) bool {
    const step = trackGap(em);
    ports(d);
    // Channel r lies before rank r: its tracks, and where the ranks lie after them.
    var tracks: [NODES_MAX * 2 + 2]f32 = @splat(0);
    for (d.seg[0..d.segs]) |s| if (@abs(s.xa - s.xb) >= 1) {
        tracks[d.item[s.b].rank] += 1;
    };
    for (d.edges[0..d.e], d.back[0..d.e]) |e, b| if (b) {
        tracks[d.rank[e.from] + 1] += 1;
        tracks[d.rank[e.to]] += 1;
    };
    var top: [NODES_MAX * 2 + 2]f32 = undefined; // channel r's start
    var y: f32 = 0;
    for (0..d.ranks + 1) |r| {
        top[r] = y;
        const edge = r == 0 or r == d.ranks;
        if (!edge or tracks[r] > 0) y += (tracks[r] + 1) * step + (if (r < d.ranks) em else 0);
        if (r == d.ranks) break;
        var tall: f32 = 0;
        for (rankOf(d, r)) |i| tall = @max(tall, d.item[i].h);
        // A feedback edge's label lies beside the rank it goes back to: lines only cross between
        // ranks, so none crosses it.
        for (d.edges[0..d.e], d.back[0..d.e]) |e, b| if (b and d.rank[e.to] == r) {
            tall = @max(tall, reach(e.label, em, dir)[1]);
        };
        for (rankOf(d, r)) |i| d.item[i].key = y + tall / 2; // its middle, along
        y += tall;
    }
    var wide: f32 = 0;
    for (d.item[0..d.items]) |it| wide = @max(wide, it.cross + it.w / 2);
    for (0..d.n) |i| {
        const it = d.item[i];
        d.box[i] = turned(dir, it.cross - it.w / 2, it.key - it.h / 2, it.w, it.h);
    }
    for (d.item[d.n..d.items]) |it| if (it.labelled) {
        const r = turned(dir, it.cross - it.w / 2, it.key - it.h / 2, it.w, it.h);
        text(d, r, d.edges[it.edge].label);
    };
    var used: [NODES_MAX * 2 + 2]f32 = @splat(0);
    for (d.seg[0..d.segs]) |s| {
        const e = d.edges[s.edge];
        const a = d.item[s.a];
        const b = d.item[s.b];
        const from = a.key + a.h / 2;
        const to = b.key - b.h / 2;
        const solid = !e.dashed;
        if (@abs(s.xa - s.xb) < 1) {
            if (!stroke(d, dir, s.xb, from, s.xb, to, solid)) return false;
        } else {
            used[b.rank] += 1;
            const turn = top[b.rank] + used[b.rank] * step;
            if (!stroke(d, dir, s.xa, from, s.xa, turn, solid)) return false;
            if (!stroke(d, dir, s.xa, turn, s.xb, turn, solid)) return false;
            if (!stroke(d, dir, s.xb, turn, s.xb, to, solid)) return false;
        }
        // The stroke goes on through a point of the edge that shows nothing.
        if (b.edge == NONE) {
            if (e.arrow) head(d, dir, s.xb, to);
        } else if (!b.labelled) {
            if (!stroke(d, dir, s.xb, to, s.xb, b.key + b.h / 2, solid)) return false;
        }
    }
    if (!routeBack(d, dir, em, &top, &used, &wide)) return false;
    d.size = if (dir == .down) .{ wide + 2, y + 2 } else .{ y + 2, wide + 2 };
    return true;
}

/// Feedback edges: each leaves its box into the channel after the rank, runs down a lane right
/// of everything (`wide`, widened by each lane and label), and re-enters by the channel before
/// its target. `top` is each channel's start, `used` its tracks taken so far.
fn routeBack(d: *Diagram, dir: Dir, em: f32, top: []const f32, used: []f32, wide: *f32) bool {
    assert(top.len == used.len);
    const step = trackGap(em);
    var side = wide.* + 1.2 * em;
    for (d.edges[0..d.e], 0..) |e, k| if (d.back[k]) {
        const a = d.item[e.from];
        const b = d.item[e.to];
        used[a.rank + 1] += 1;
        const out = top[a.rank + 1] + used[a.rank + 1] * step;
        used[b.rank] += 1;
        const in = top[b.rank] + used[b.rank] * step;
        const xa = a.cross + a.w * 0.3;
        const xb = b.cross + b.w * 0.3;
        const solid = !e.dashed;
        if (!stroke(d, dir, xa, a.key + a.h / 2, xa, out, solid)) return false;
        if (!stroke(d, dir, xa, out, side, out, solid)) return false;
        if (!stroke(d, dir, side, out, side, in, solid)) return false;
        if (!stroke(d, dir, side, in, xb, in, solid)) return false;
        if (!stroke(d, dir, xb, in, xb, b.key - b.h / 2, solid)) return false;
        if (e.arrow) head(d, dir, xb, b.key - b.h / 2);
        if (e.label.len > 0) {
            const x = reach(e.label, em, dir);
            text(d, turned(dir, side + 0.5 * em, b.key - x[1] / 2, x[0], x[1]), e.label);
            side += x[0] + 0.5 * em;
        }
        side += em;
        wide.* = side;
    };
    return true;
}

/// The distance between the lines of one channel.
fn trackGap(em: f32) f32 {
    return 0.7 * em;
}

/// Where each segment meets its boxes: side by side, in the order of their other ends.
fn ports(d: *Diagram) void {
    for (d.seg[0..d.segs], 0..) |*s, k| {
        s.xa = port(d, k, true);
        s.xb = port(d, k, false);
    }
}

fn port(d: *const Diagram, k: usize, out: bool) f32 {
    const s = d.seg[k];
    const me = if (out) s.a else s.b;
    const it = d.item[me];
    if (it.edge != NONE) return it.cross;
    const mine = d.item[if (out) s.b else s.a].cross;
    var n: f32 = 0;
    var before: f32 = 0;
    for (d.seg[0..d.segs], 0..) |x, j| {
        if ((if (out) x.a else x.b) != me) continue;
        n += 1;
        const other = d.item[if (out) x.b else x.a].cross;
        if (other < mine or (other == mine and j < k)) before += 1;
    }
    if (n == 1) return it.cross;
    const pitch = it.w * 0.6 / n;
    return it.cross + (before - (n - 1) / 2) * pitch;
}

fn turned(dir: Dir, x: f32, y: f32, w: f32, h: f32) Rect {
    return if (dir == .down) .{ .x = x, .y = y, .w = w, .h = h } else .{ .x = y, .y = x, .w = h, .h = w };
}

/// Line width, px.
pub const STROKE = 1.5;

fn stroke(d: *Diagram, dir: Dir, x0: f32, y0: f32, x1: f32, y1: f32, solid: bool) bool {
    assert(x0 == x1 or y0 == y1);
    if (d.nlines == LINES_MAX) return false;
    const half = STROKE / 2.0;
    const r = turned(dir, @min(x0, x1) - half, @min(y0, y1) - half, @abs(x1 - x0) + STROKE, @abs(y1 - y0) + STROKE);
    d.lines[d.nlines] = .{ .r = r, .dashed = !solid };
    d.nlines += 1;
    return true;
}

fn head(d: *Diagram, dir: Dir, x: f32, y: f32) void {
    assert(d.nheads < EDGES_MAX);
    d.heads[d.nheads] = if (dir == .down)
        .{ .x = x, .y = y, .to = .down }
    else
        .{ .x = y, .y = x, .to = .right };
    d.nheads += 1;
}

fn text(d: *Diagram, r: Rect, label: []const u8) void {
    assert(d.ntexts < EDGES_MAX);
    d.texts[d.ntexts] = .{ .r = r, .label = label };
    d.ntexts += 1;
}

// ---- tests ----

const t = std.testing;

fn overlap(a: Rect, b: Rect) bool {
    return a.x + a.w > b.x + 0.01 and b.x + b.w > a.x + 0.01 and
        a.y + a.h > b.y + 0.01 and b.y + b.h > a.y + 0.01;
}

/// What "displayed correctly" means: boxes and labels lie apart, inside the picture; no line
/// runs through a box or a label; every arrow head touches the box it names.
fn sound(d: *const Diagram) !void {
    const inner = 1.0;
    var all: [NODES_MAX + EDGES_MAX]Rect = undefined;
    var n: usize = 0;
    for (d.box[0..d.n]) |r| {
        all[n] = r;
        n += 1;
    }
    for (d.texts[0..d.ntexts]) |x| {
        all[n] = x.r;
        n += 1;
    }
    for (all[0..n], 0..) |a, i| {
        try t.expect(a.x >= -0.01 and a.y >= -0.01);
        try t.expect(a.x + a.w <= d.size[0] + 0.01 and a.y + a.h <= d.size[1] + 0.01);
        for (all[i + 1 .. n]) |b| try t.expect(!overlap(a, b));
        const in: Rect = .{ .x = a.x + inner, .y = a.y + inner, .w = a.w - 2 * inner, .h = a.h - 2 * inner };
        for (d.lines[0..d.nlines]) |l| try t.expect(!overlap(in, l.r));
    }
    for (d.heads[0..d.nheads]) |h| {
        const near: Rect = .{ .x = h.x - 1, .y = h.y - 1, .w = 2, .h = 2 };
        const hit = for (d.box[0..d.n]) |b| {
            if (overlap(near, b)) break true;
        } else false;
        try t.expect(hit);
    }
}

const CHAIN =
    \\flowchart LR
    \\  IN([Vin]) -->|gain 12 dB| A["OTA (gm = 1 mS)"]
    \\  A --> B{Enough?}
    \\  B -- yes --> OUT[Out]
    \\  B -. no .-> A
    \\  OUT -->|feedback| IN
;

test "a flowchart: nodes, shapes, labels, dashes, and a loop drawn as feedback" {
    var d: Diagram = .{};
    try t.expect(parse(CHAIN, &d));
    try t.expectEqual(@as(u16, 4), d.n);
    try t.expectEqual(@as(u16, 5), d.e);
    try t.expectEqualStrings("OTA (gm = 1 mS)", d.nodes[1].label);
    try t.expectEqual(Shape.diamond, d.nodes[2].shape);
    try t.expectEqualStrings("gain 12 dB", d.edges[0].label);
    try t.expectEqualStrings("yes", d.edges[2].label);
    try t.expectEqualStrings("no", d.edges[3].label);
    try t.expect(d.edges[3].dashed and d.edges[3].arrow and !d.edges[2].dashed);
    for ([_]f32{ 0, 380 }) |room| {
        try t.expect(layout(&d, 13, room));
        try t.expectEqual(@as(u16, 5), d.nheads);
        try t.expectEqual(@as(u16, 4), d.ntexts);
        try sound(&d);
    }
}

test "layouts are sound for every shape of graph, both ways round" {
    var prng: std.Random.DefaultPrng = .init(7);
    const r = prng.random();
    var buf: [8192]u8 = undefined;
    for (0..400) |k| {
        var w: std.Io.Writer = .fixed(&buf);
        try w.writeAll(if (k % 2 == 0) "graph TD\n" else "graph LR\n");
        const n = r.intRangeAtMost(u32, 1, 14);
        for (0..n) |i| try w.print("N{d}[{s}]\n", .{ i, if (i % 3 == 0) "a longer name of a block here" else "bias" });
        for (0..r.intRangeAtMost(u32, 0, 22)) |_| {
            const label = if (r.boolean()) "|vout|" else "";
            try w.print("N{d} -->{s} N{d}\n", .{ r.uintLessThan(u32, n), label, r.uintLessThan(u32, n) });
        }
        var d: Diagram = .{};
        try t.expect(parse(w.buffered(), &d));
        if (layout(&d, 13, 0)) sound(&d) catch |e| {
            std.debug.print("case {d}:\n{s}\n", .{ k, w.buffered() });
            return e;
        };
    }
}

test "what is not wholly of the subset is refused, and stays code" {
    var d: Diagram = .{};
    for ([_][]const u8{
        "",             "sequenceDiagram\nA->>B: hi", "flowchart LR",          "graph XY\nA-->B",
        "graph\nA -->", "graph\nA[open --> B",        "graph\nA --> B --> !x", "graph\nA-B",
        "graph\n[x]",   "graph\nA -->|x B",
    }) |s| try t.expect(!parse(s, &d));
    for ([_][]const u8{ "graph\nA", "graph TD\nA & B --> C & D", "graph LR\nsubgraph x\nA-->B\nend\nstyle A fill:#f00" }) |s| {
        try t.expect(parse(s, &d));
        try t.expect(layout(&d, 13, 0));
        try sound(&d);
    }
    try t.expect(isDiagram("mermaid") and isDiagram("Mermaid x") and !isDiagram("zig"));
}

test "any bytes parse or are refused, never past the tables" {
    var prng: std.Random.DefaultPrng = .init(11);
    const r = prng.random();
    const alphabet = "ABC12 \n-->=.|[](){}\"&;<br>%_o\xc3\xb5";
    var buf: [600]u8 = undefined;
    for (0..4000) |_| {
        const head_text = "graph TD\n";
        @memcpy(buf[0..head_text.len], head_text);
        const n = r.uintLessThan(usize, buf.len - head_text.len);
        for (buf[head_text.len..][0..n]) |*b| b.* = alphabet[r.uintLessThan(usize, alphabet.len)];
        var d: Diagram = .{};
        if (parse(buf[0 .. head_text.len + n], &d)) _ = layout(&d, 13, 300);
    }
}

test "labels break at <br> and at blanks" {
    var out: [ROWS_MAX][]const u8 = undefined;
    const l = rows("Row DAC<br/>and a driver with a long name", &out);
    try t.expectEqual(@as(usize, 3), l.len);
    try t.expectEqualStrings("Row DAC", l[0]);
    try t.expectEqualStrings("and a driver with a", l[1]);
}
