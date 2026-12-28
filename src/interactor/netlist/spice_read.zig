//! SPICE text → `sprack` builder calls: the element lines our templates render (ngspice syntax, or
//! the CDL/HSPICE/Xyce/LTspice `format`s, which are SPICE syntax too), impl bodies, component and
//! bench `code`. Element lines are here, dot cards in spice_cards.zig. What maps to no builder call
//! is never written as text: it is a gap line `<where>: <line>: <why>` for the caller and SPRack.
//!
//! Tokens: whitespace-separated; `{…}`, `'…'`, `"…"` and `(…)` groups stay whole, and
//! `k = v` spellings join to `k=v`. Values keep their text (`1k`, `2e-9`); `{expr}` and
//! `'expr'` lose their delimiters (SPRack reads any non-number string as an expression).

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const py = @import("py.zig");
const cards = @import("spice_cards.zig");
const List = std.ArrayList(u8);
const Arg = py.Arg;
const Kw = py.Kw;

/// Which list a call goes to: the netlist, or the analyses and control the run appends.
pub const Sink = enum { netlist, analyses };

/// One open `with` block.
const Open = struct { scope: py.Scope, sink: Sink, end: usize };

/// Reads SPICE text line by line and appends builder calls.
pub const Reader = struct {
    a: Allocator,
    gpa: Allocator,
    net: *List,
    ana: *List,
    gaps: *List,
    /// What the text belongs to, for gap lines (`tb`, `subckt inv`, `body rcf`).
    where: []const u8 = "",
    /// The scope calls go to outside any `.subckt` the text opens.
    base: py.Scope = .{},
    open: [4]Open = undefined,
    depth: u8 = 0,
    /// Inside `.control` … `.endc`.
    script: bool = false,
    pending: List = .empty,
    /// The netlist length after an open definition's `with` line (script.zig), else 0.
    def_end: usize = 0,
    /// Gaps found, for counts.
    gap_count: u32 = 0,

    /// Feeds `text` (one or more lines).
    pub fn feed(r: *Reader, text: []const u8) Allocator.Error!void {
        assert(r.depth <= r.open.len);
        var it = std.mem.splitScalar(u8, text, '\n');
        while (it.next()) |l| try r.line(l);
        assert(r.depth <= r.open.len);
    }

    /// One physical line; a `+` line continues the previous one.
    pub fn line(r: *Reader, raw: []const u8) Allocator.Error!void {
        assert(r.pending.items.len < std.math.maxInt(u32));
        const l = std.mem.trimEnd(u8, raw, " \t\r");
        assert(std.mem.indexOfScalar(u8, l, '\n') == null);
        if (l.len > 0 and l[0] == '+') {
            try r.pending.append(r.a, ' ');
            try r.pending.appendSlice(r.a, l[1..]);
            return;
        }
        try r.flushPending();
        try r.pending.appendSlice(r.a, l);
    }

    /// Ends the text: the last statement, and a gap for every block it leaves open.
    pub fn finish(r: *Reader) Allocator.Error!void {
        try r.flushPending();
        if (r.script) try r.close("`.control` without `.endc`");
        while (r.depth > 0) try r.close("`.subckt` without `.ends`");
        assert(r.depth == 0);
        assert(!r.script);
    }

    fn flushPending(r: *Reader) !void {
        assert(!r.script or r.depth > 0);
        defer r.pending.clearRetainingCapacity();
        if (r.pending.items.len == 0) return;
        const l = try r.a.dupe(u8, r.pending.items);
        try r.statement(l);
        assert(r.depth <= r.open.len);
    }

    /// The scope a call of `sink` goes to now.
    pub fn scope(r: *const Reader, sink: Sink) py.Scope {
        assert(r.depth <= r.open.len);
        assert(r.base.indent % 4 == 0);
        if (r.depth > 0 and r.open[r.depth - 1].sink == sink) return r.open[r.depth - 1].scope;
        return if (sink == .netlist) r.base else .{};
    }

    /// Writes `call` to `sink` in its scope.
    pub fn emit(r: *Reader, sink: Sink, call: py.Call) Allocator.Error!void {
        assert(call.method.len > 0);
        const out = if (sink == .netlist) r.net else r.ana;
        const before = out.items.len;
        try py.write(r.gpa, out, r.scope(sink), call);
        assert(out.items.len > before);
    }

    /// Opens `with <scope>.<call> as <next>:` in `sink`.
    pub fn openWith(r: *Reader, sink: Sink, call: py.Call) Allocator.Error!void {
        assert(call.method.len > 0);
        assert(r.depth < r.open.len);
        const out = if (sink == .netlist) r.net else r.ana;
        const s = r.scope(sink);
        const inner: []const u8 = if (s.indent == 0) "s" else if (s.indent == 4) "b" else "d";
        try py.with(r.gpa, out, s, call, inner);
        r.open[r.depth] = .{
            .scope = .{ .name = inner, .indent = s.indent + 4 },
            .sink = sink,
            .end = out.items.len,
        };
        r.depth += 1;
    }

    /// Closes the innermost block (`pass` when empty); `why` names a missing closer (a gap).
    pub fn close(r: *Reader, why: ?[]const u8) Allocator.Error!void {
        assert(r.depth <= r.open.len);
        assert(r.depth > 0 or r.script);
        if (r.depth == 0) return; // `.endc` with nothing open is a gap already
        const o = r.open[r.depth - 1];
        const out = if (o.sink == .netlist) r.net else r.ana;
        if (out.items.len == o.end) {
            try out.appendNTimes(r.gpa, ' ', o.scope.indent);
            try out.appendSlice(r.gpa, "pass\n");
        }
        r.depth -= 1;
        if (r.script and o.sink == .analyses) r.script = false;
        if (why) |w| try r.gap("", "{s}", .{w});
    }

    /// Records a construct with no builder call.
    pub fn gap(r: *Reader, l: []const u8, comptime fmt: []const u8, args: anytype) !void {
        assert(r.where.len < std.math.maxInt(u32));
        const start = r.gaps.items.len;
        try r.gaps.print(r.gpa, "{s}: `{s}`: " ++ fmt ++ "\n", .{ r.where, l } ++ args);
        r.gap_count += 1;
        assert(r.gaps.items.len > start);
    }

    fn statement(r: *Reader, l: []const u8) !void {
        assert(r.depth <= r.open.len);
        const t = std.mem.trim(u8, l, " \t");
        if (std.mem.startsWith(u8, t, "*@")) return hint(r, t[2..]);
        if (t.len == 0 or t[0] == '*' or t[0] == ';') return; // blank or comment
        const toks = try tokenize(r.a, t);
        assert(toks.len > 0);
        if (toks[0][0] == '.') return cards.card(r, t, toks);
        if (r.script) return cards.control(r, t, toks);
        return element(r, t, toks);
    }
};

/// A drawing hint `*@ [weak] <verb> <arg>…`: `hint(verb, args…, weak=True)` in the scope it stands
/// in, words kept as written. An empty one is a gap.
fn hint(r: *Reader, text: []const u8) !void {
    assert(r.depth <= r.open.len);
    var words: std.ArrayList(Arg) = .empty;
    var it = std.mem.tokenizeAny(u8, text, " \t");
    var weak = false;
    while (it.next()) |w| {
        if (words.items.len == 0 and !weak and std.mem.eql(u8, w, "weak")) {
            weak = true;
            continue;
        }
        try words.append(r.a, .{ .str = w });
    }
    if (words.items.len == 0) return r.gap(text, "a hint with no verb", .{});
    const kws: []const Kw = if (weak) &.{.{ .k = "weak", .v = .{ .raw = "True" } }} else &.{};
    try r.emit(.netlist, .{ .method = "hint", .args = words.items, .kws = kws });
    assert(words.items.len > 0);
}

/// Splits a SPICE line into tokens (see the file comment).
pub fn tokenize(a: Allocator, l: []const u8) Allocator.Error![]const []const u8 {
    assert(l.len < std.math.maxInt(u32));
    assert(std.mem.indexOfScalar(u8, l, '\n') == null);
    var out: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < l.len) {
        while (i < l.len and (l[i] == ' ' or l[i] == '\t' or l[i] == ',')) i += 1;
        if (i == l.len) break;
        const s = i;
        var depth: u32 = 0;
        var quote: u8 = 0;
        // Bounded by the line: each step consumes a byte.
        while (i < l.len) : (i += 1) {
            const c = l[i];
            if (quote != 0) {
                if (c == quote) quote = 0;
                continue;
            }
            switch (c) {
                '\'', '"' => quote = c,
                '{', '(' => depth += 1,
                '}', ')' => depth -|= 1,
                ' ', '\t', ',' => if (depth == 0) break,
                else => {},
            }
        }
        try out.append(a, l[s..i]);
    }
    return joinEquals(a, out.items);
}

/// Joins `k = v`, `k =v`, `k= v` and `name (args)` into single tokens.
fn joinEquals(a: Allocator, toks: []const []const u8) ![]const []const u8 {
    assert(toks.len < std.math.maxInt(u32));
    var out: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < toks.len) : (i += 1) {
        var t = toks[i];
        const prev_open = out.items.len > 0 and out.items[out.items.len - 1].len > 0 and
            out.items[out.items.len - 1][out.items[out.items.len - 1].len - 1] == '=';
        const glue = out.items.len > 0 and (t[0] == '=' or prev_open or
            (t[0] == '(' and std.mem.indexOfScalar(
                u8,
                out.items[out.items.len - 1],
                '=',
            ) == null and
                std.ascii.isAlphabetic(out.items[out.items.len - 1][0])));
        if (glue) {
            const last = out.items[out.items.len - 1];
            t = try std.mem.concat(a, u8, &.{ last, t });
            out.items[out.items.len - 1] = t;
            continue;
        }
        try out.append(a, t);
    }
    assert(out.items.len <= toks.len);
    return out.items;
}

/// `k=v` of a token, split at its first `=` outside groups; null for a positional token.
pub fn pair(t: []const u8) ?struct { []const u8, []const u8 } {
    assert(t.len < std.math.maxInt(u32));
    assert(t.len > 0);
    var depth: u32 = 0;
    for (t, 0..) |c, i| switch (c) {
        '{', '(', '\'', '"' => if (i == 0) return null else {
            depth += 1;
        },
        '}', ')' => depth -|= 1,
        '=' => if (depth == 0 and i > 0) return .{ t[0..i], t[i + 1 ..] },
        else => {},
    };
    return null;
}

/// A value token as a call argument: `{e}` and `'e'` lose their delimiters; `"s"` is a
/// quoted string (`sprack.quoted`).
pub fn val(a: Allocator, t: []const u8) Allocator.Error!Arg {
    assert(t.len < std.math.maxInt(u32));
    assert(t.len > 0);
    const braced = t[0] == '{' and t[t.len - 1] == '}';
    const ticked = t[0] == '\'' and t[t.len - 1] == '\'';
    if (t.len >= 2 and (braced or ticked)) {
        return .{ .str = t[1 .. t.len - 1] };
    }
    if (t.len >= 2 and t[0] == '"' and t[t.len - 1] == '"') {
        var q: List = .empty;
        try q.appendSlice(a, "sprack.quoted(");
        try py.quoted(a, &q, t[1 .. t.len - 1]);
        try q.append(a, ')');
        return .{ .raw = q.items };
    }
    return .{ .str = t };
}

/// Positional tokens and `k=v` keywords of `toks`, in order.
pub const Split = struct { pos: []const []const u8, kws: []const Kw };

/// Splits `toks` into positional values and keywords (keyword names lowercased when `lower`).
pub fn split(a: Allocator, toks: []const []const u8, lower: bool) Allocator.Error!Split {
    assert(toks.len < std.math.maxInt(u32));
    var pos: std.ArrayList([]const u8) = .empty;
    var kws: std.ArrayList(Kw) = .empty;
    for (toks) |t| {
        const kv = pair(t) orelse {
            try pos.append(a, t);
            continue;
        };
        const k = if (lower) try std.ascii.allocLowerString(a, kv[0]) else kv[0];
        try kws.append(a, .{ .k = k, .v = try val(a, kv[1]) });
    }
    assert(pos.items.len + kws.items.len == toks.len);
    return .{ .pos = pos.items, .kws = kws.items };
}

/// The inner words of a group token `name(a b, c)`, and its name (lowercased).
pub fn group(a: Allocator, t: []const u8) !?struct { []const u8, []const []const u8 } {
    assert(t.len < std.math.maxInt(u32));
    assert(t.len > 0);
    const open = std.mem.indexOfScalar(u8, t, '(') orelse return null;
    if (t[t.len - 1] != ')') return null;
    const name = try std.ascii.allocLowerString(a, std.mem.trim(u8, t[0..open], " "));
    var words: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeAny(u8, t[open + 1 .. t.len - 1], " \t,");
    while (it.next()) |w| try words.append(a, w);
    return .{ name, words.items };
}

fn vals(a: Allocator, xs: []const []const u8) ![]Arg {
    assert(xs.len < std.math.maxInt(u32));
    assert(xs.len < std.math.maxInt(u32));
    const out = try a.alloc(Arg, xs.len);
    for (out, xs) |*o, x| o.* = try val(a, x);
    return out;
}

/// The SPICE letters whose last positional token is a model or subcircuit (`*` in SPRack's
/// builder), with their most terminals.
const Starred = struct { letter: u8, max: u8 };
const starred = [_]Starred{
    .{ .letter = 'D', .max = 2 }, .{ .letter = 'Q', .max = 5 },   .{ .letter = 'M', .max = 4 },
    .{ .letter = 'J', .max = 3 }, .{ .letter = 'Z', .max = 3 },   .{ .letter = 'S', .max = 4 },
    .{ .letter = 'W', .max = 3 }, .{ .letter = 'N', .max = 255 }, .{ .letter = 'X', .max = 255 },
};

fn isNumber(t: []const u8) bool {
    assert(t.len > 0);
    return std.ascii.isDigit(t[0]) or t[0] == '.' or t[0] == '{' or t[0] == '\'' or
        (t[0] == '-' and t.len > 1);
}

/// One element line.
fn element(r: *Reader, l: []const u8, toks: []const []const u8) !void {
    assert(toks.len > 0);
    assert(toks[0].len > 0);
    const a = r.a;
    const name = toks[0];
    const letter = std.ascii.toUpper(name[0]);
    const method = try a.dupe(u8, &.{letter});
    const rest = name[1..];
    switch (letter) {
        'R', 'C', 'L', 'E', 'G', 'F', 'H', 'K', 'T' => {
            const sp = try split(a, toks[1..], false);
            const n: usize = switch (letter) {
                'R', 'C', 'L' => 3,
                'E', 'G' => 5,
                'F', 'H', 'K' => if (letter == 'K') 3 else 4,
                else => 4,
            };
            if (sp.pos.len > n) return r.gap(l, "{d} positional values, the builder takes " ++
                "{d}", .{ sp.pos.len, n });
            if ((letter == 'E' or letter == 'G') and sp.pos.len < n) return r.gap(l, "a " ++
                "controlled source without its 4 nodes and gain (VALUE/POLY forms)", .{});
            const args = try a.alloc(Arg, sp.pos.len + 1);
            args[0] = .{ .str = rest };
            for (args[1..], sp.pos) |*x, p| x.* = try val(a, p);
            return r.emit(.netlist, .{ .method = method, .args = args, .kws = sp.kws });
        },
        'B' => {
            const sp = try split(a, toks[1..], true);
            if (sp.pos.len != 2) return r.gap(l, "a B source needs its 2 nodes and V= or I=", .{});
            return r.emit(
                .netlist,
                .{
                    .method = "B",
                    .args = try vals(a, &.{ rest, sp.pos[0], sp.pos[1] }),
                    .kws = sp.kws,
                },
            );
        },
        'V', 'I' => return source(r, l, toks, method, rest),
        'A' => return xspice(r, l, toks),
        else => {},
    }
    for (starred) |st| {
        if (st.letter == letter) return starredLine(r, l, toks, method, st);
    }
    return r.gap(l, "element letter `{c}` has no builder", .{letter});
}

/// A line whose last positional token is its model or subcircuit (`D Q M J Z S W N X`).
fn starredLine(
    r: *Reader,
    l: []const u8,
    toks: []const []const u8,
    method: []const u8,
    st: Starred,
) !void {
    assert(toks.len > 0);
    assert(st.max > 0);
    const a = r.a;
    const letter = st.letter;
    const rest = toks[0][1..];
    const sp = try split(a, toks[1..], false);
    var pos = sp.pos;
    var kws: std.ArrayList(Kw) = .empty;
    if (letter == 'X') pos = try dropParams(a, pos);
    if ((letter == 'S' or letter == 'W') and pos.len > 0) {
        const last = pos[pos.len - 1];
        if (std.ascii.eqlIgnoreCase(last, "on") or std.ascii.eqlIgnoreCase(last, "off")) {
            try kws.append(
                a,
                .{ .k = "state", .v = .{ .str = try std.ascii.allocLowerString(a, last) } },
            );
            pos = pos[0 .. pos.len - 1];
        }
    }
    if (std.mem.indexOfScalar(
        u8,
        "DQJZ",
        letter,
    ) != null and pos.len > 2 and isNumber(pos[pos.len - 1])) {
        try kws.append(a, .{ .k = "area", .v = try val(a, pos[pos.len - 1]) });
        pos = pos[0 .. pos.len - 1];
    }
    if (pos.len < 2) return r.gap(l, "no terminals and model", .{});
    if (pos.len - 1 > st.max) return r.gap(
        l,
        "{d} terminals, the builder takes {d}",
        .{ pos.len - 1, st.max },
    );
    try kws.appendSlice(a, sp.kws);
    const args = try a.alloc(Arg, pos.len + 1);
    args[0] = .{ .str = rest };
    for (args[1..], pos) |*x, p| x.* = try val(a, p);
    return r.emit(.netlist, .{ .method = method, .args = args, .kws = kws.items });
}

/// `X` lines: drops a `params:` word.
fn dropParams(a: Allocator, pos: []const []const u8) ![]const []const u8 {
    var out: std.ArrayList([]const u8) = .empty;
    for (pos) |p| if (!std.ascii.eqlIgnoreCase(p, "params:")) try out.append(a, p);
    assert(out.items.len <= pos.len);
    return out.items;
}

const waves = [_][]const u8{ "pulse", "sin", "exp", "sffm", "am" };

/// `V`/`I` lines: `[dc] v`, `ac mag [phase]`, one waveform `pulse(…)` … or `pwl(…)`.
fn source(
    r: *Reader,
    l: []const u8,
    toks: []const []const u8,
    method: []const u8,
    rest: []const u8,
) !void {
    assert(toks.len > 0);
    assert(rest.len < toks[0].len);
    const a = r.a;
    const sp = try split(a, toks[1..], false);
    if (sp.pos.len < 2) return r.gap(l, "a source without its 2 nodes", .{});
    var args: std.ArrayList(Arg) = .empty;
    try args.appendSlice(a, try vals(a, &.{ rest, sp.pos[0], sp.pos[1] }));
    var kws: std.ArrayList(Kw) = .empty;
    var dc: ?[]const u8 = null;
    var i: usize = 2;
    while (i < sp.pos.len) : (i += 1) {
        const t = sp.pos[i];
        if (std.ascii.eqlIgnoreCase(t, "dc") and i + 1 < sp.pos.len) {
            i += 1;
            dc = sp.pos[i];
        } else if (std.ascii.eqlIgnoreCase(t, "ac") and i + 1 < sp.pos.len) {
            var ac: std.ArrayList([]const u8) = .empty;
            i += 1;
            try ac.append(a, sp.pos[i]);
            if (i + 1 < sp.pos.len and isNumber(sp.pos[i + 1])) {
                i += 1;
                try ac.append(a, sp.pos[i]);
            }
            try kws.append(a, .{ .k = "ac", .v = .{ .raw = try py.seq(a, ac.items, false) } });
        } else if (try group(a, t)) |g| {
            const known = for (waves) |w| {
                if (std.mem.eql(u8, w, g[0])) break true;
            } else std.mem.eql(u8, g[0], "pwl");
            if (!known) return r.gap(l, "source function `{s}` has no builder", .{g[0]});
            if (std.mem.eql(u8, g[0], "pwl")) {
                if (g[1].len % 2 != 0) return r.gap(l, "pwl with an odd count", .{});
                try kws.append(a, .{ .k = "pwl", .v = .{ .raw = try pwl(a, g[1]) } });
            } else {
                try kws.append(a, .{ .k = g[0], .v = .{ .raw = try py.seq(a, g[1], false) } });
            }
        } else if (dc == null and isNumber(t)) {
            dc = t;
        } else {
            return r.gap(l, "source word `{s}` has no builder", .{t});
        }
    }
    if (dc) |v| try args.append(a, try val(a, v));
    try kws.appendSlice(a, sp.kws);
    return r.emit(.netlist, .{ .method = method, .args = args.items, .kws = kws.items });
}

fn pwl(a: Allocator, xs: []const []const u8) ![]const u8 {
    assert(xs.len % 2 == 0);
    var out: List = .empty;
    try out.append(a, '[');
    var k: usize = 0;
    while (k < xs.len) : (k += 2) {
        if (k > 0) try out.appendSlice(a, ", ");
        try out.append(a, '(');
        try py.quoted(a, &out, xs[k]);
        try out.appendSlice(a, ", ");
        try py.quoted(a, &out, xs[k + 1]);
        try out.append(a, ')');
    }
    try out.append(a, ']');
    return out.items;
}

/// `A` lines (XSPICE): `c.xspice("A1", ["[", "a", "]", …], model)`, brackets as items.
fn xspice(r: *Reader, l: []const u8, toks: []const []const u8) !void {
    assert(toks.len > 0);
    assert(std.ascii.toUpper(toks[0][0]) == 'A');
    const a = r.a;
    const sp = try split(a, toks[1..], false);
    if (sp.pos.len < 2) return r.gap(l, "an XSPICE line without nodes and model", .{});
    var items: std.ArrayList([]const u8) = .empty;
    for (sp.pos[0 .. sp.pos.len - 1]) |t| {
        var s = t;
        while (s.len > 0 and s[0] == '[') : (s = s[1..]) try items.append(a, "[");
        var close: usize = 0;
        while (s.len > 0 and s[s.len - 1] == ']') : (s = s[0 .. s.len - 1]) close += 1;
        if (s.len > 0) try items.append(a, s);
        for (0..close) |_| try items.append(a, "]");
    }
    const args = try a.alloc(Arg, 3);
    args[0] = .{ .str = toks[0] };
    args[1] = .{ .raw = try py.seq(a, items.items, true) };
    args[2] = try val(a, sp.pos[sp.pos.len - 1]);
    return r.emit(.netlist, .{ .method = "xspice", .args = args, .kws = sp.kws });
}

test "a hint line becomes a hint call in its scope; other comments stay dropped" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    var net: List = .empty;
    defer net.deinit(t.allocator);
    var ana: List = .empty;
    defer ana.deinit(t.allocator);
    var gaps: List = .empty;
    defer gaps.deinit(t.allocator);
    var r: Reader =
        .{ .a = arena.allocator(), .gpa = t.allocator, .net = &net, .ana = &ana, .gaps = &gaps };
    try r.feed("* a comment\n*@ at M1 1.5 2 R90\n*@ weak order M1 M2\n*@\n");
    try r.finish();
    try t.expectEqualStrings(
        \\c.hint("at", "M1", "1.5", "2", "R90")
        \\c.hint("order", "M1", "M2", weak=True)
        \\
    , net.items);
    try t.expectEqual(@as(u32, 1), r.gap_count);
}
