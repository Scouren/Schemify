//! Leaf impl body text in, its port list out (format rank 5 `body <impl>`): the ordered
//! `(name, dir)` a Verilog / Verilog-A `module` header or a SPICE `.subckt` line declares. One pass
//! to tokens, one over the tokens; everything in the caller's arena. IEEE (ANSI and non-ANSI port
//! lists). Whitespace is ASCII.

// tidy: allow-file(allocation-in-loop) one parse of one body: every list and name lives in the
// caller's arena, freed at once

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../doc/doc.zig");
const PinDir = doc.PinDir;

/// Most ports a body may declare: the `pins` table capacity.
pub const PORTS_MAX: usize = 1 << 12;

/// Why a body has no readable port list, at 1-based `line` (`line {line}: {why}`).
const PortError = struct { line: u32, why: []const u8 };

/// One declared port: its name with the range as written (`d[7:0]`), and its line in the body.
/// `stated` is false when nothing says its direction: `dir` is `inout` then, and an undeclared
/// port's width is not known either.
pub const Port = struct { name: []const u8, dir: PinDir, line: u32 = 1, stated: bool = false };

/// The ports, or why there are none.
pub const Result = union(enum) { ok: []const Port, err: PortError };

/// One `module` or `.subckt` of a text: its name as written, its line and its ports.
pub const Module = struct { name: []const u8, line: u32, ports: []const Port };

const Tok = struct { text: []const u8, line: u32 };

const Fail = error{Port} || Allocator.Error;

const Ctx = struct {
    arena: Allocator,
    failure: PortError = .{ .line = 1, .why = "" },
    ports: std.ArrayList(Port) = .empty,

    fn fail(c: *Ctx, line: u32, comptime f: []const u8, args: anytype) Fail {
        assert(line >= 1);
        c.failure = .{ .line = line, .why = try std.fmt.allocPrint(c.arena, f, args) };
        return error.Port;
    }

    fn push(c: *Ctx, name: []const u8, dir: PinDir, line: u32) Fail!void {
        assert(name.len > 0);
        assert(line >= 1); // lines count from one
        for (c.ports.items) |p| if (std.mem.eql(
            u8,
            p.name,
            name,
        )) return c.fail(line, "duplicate port {s}", .{name});
        if (c.ports.items.len == PORTS_MAX) return c.fail(
            line,
            "more than {d} ports",
            .{PORTS_MAX},
        );
        try c.ports.append(c.arena, .{ .name = name, .dir = dir, .line = line });
        assert(c.ports.items.len <= PORTS_MAX);
    }
};

/// Reads the ports an impl body of language `lang` declares, in port order: `verilog` and
/// `veriloga` (the first `module`; a port with no direction declaration is `inout`),
/// `spice` (the first `.subckt`, `+` continuations, up to `params:` or `name=value`).
pub fn implPorts(arena: Allocator, lang: []const u8, text: []const u8) Allocator.Error!Result {
    var c: Ctx = .{ .arena = arena };
    const m = first(&c, lang, text) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Port => return .{ .err = c.failure },
    };
    assert(m.ports.len <= PORTS_MAX);
    for (m.ports) |p| assert(p.name.len > 0);
    return .{ .ok = m.ports };
}

fn first(c: *Ctx, lang: []const u8, text: []const u8) Fail!Module {
    if (eq(lang, "verilog") or eq(lang, "veriloga")) {
        const toks = try tokens(c.arena, text);
        const at = nextModule(toks, 0) orelse return c.fail(1, "no module", .{});
        return verilogModule(c, toks, at);
    }
    if (!eq(lang, "spice")) return c.fail(1, "a {s} impl declares no ports", .{lang});
    const lines = try logicalLines(c.arena, text);
    const at = nextSubckt(lines, 0) orelse return c.fail(1, "no .subckt line", .{});
    return spiceModule(c, lines[at]);
}

/// Every `module` or `.subckt` of an impl body of language `lang`, in its order, those whose
/// header does not read left out; none for another language.
pub fn modules(arena: Allocator, lang: []const u8, text: []const u8) Allocator.Error![]Module {
    var out: std.ArrayList(Module) = .empty;
    const spice = eq(lang, "spice");
    if (!spice and !eq(lang, "verilog") and !eq(lang, "veriloga")) return &.{};
    const toks: []const Tok = if (spice) &.{} else try tokens(arena, text);
    const lines: []const Logical = if (spice) try logicalLines(arena, text) else &.{};
    var from: usize = 0;
    while (if (spice) nextSubckt(lines, from) else nextModule(toks, from)) |at| : (from = at + 1) {
        assert(at >= from);
        var c: Ctx = .{ .arena = arena };
        const m = if (spice) spiceModule(&c, lines[at]) else verilogModule(&c, toks, at);
        try out.append(arena, m catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Port => continue,
        });
    }
    return out.items;
}

const WS = " \t\r\n\x0b\x0c";

/// A SPICE line with its `+` continuations, at the line it starts on.
const Logical = struct { line: u32, text: std.ArrayList(u8) };

fn logicalLines(arena: Allocator, text: []const u8) Allocator.Error![]const Logical {
    var logical: std.ArrayList(Logical) = .empty;
    var it = std.mem.splitScalar(u8, text, '\n');
    var k: u32 = 0;
    while (it.next()) |raw0| : (k += 1) {
        const raw = std.mem.trimStart(u8, raw0, WS);
        const cut = std.mem.indexOfAny(u8, raw, ";$") orelse raw.len;
        const line = std.mem.trimEnd(u8, raw[0..cut], WS);
        if (line.len == 0 or line[0] == '*') continue;
        if (line[0] == '+' and logical.items.len > 0) {
            const prev = &logical.items[logical.items.len - 1].text;
            try prev.append(arena, ' ');
            try prev.appendSlice(arena, line[1..]);
            continue;
        }
        var l: std.ArrayList(u8) = .empty;
        try l.appendSlice(arena, line);
        try logical.append(arena, .{ .line = k + 1, .text = l });
    }
    assert(logical.items.len <= text.len);
    return logical.items;
}

fn nextSubckt(lines: []const Logical, from: usize) ?usize {
    assert(from <= lines.len);
    for (lines[from..], from..) |l, k| {
        var w = std.mem.tokenizeAny(u8, l.text.items, WS);
        if (w.next()) |word| if (std.ascii.eqlIgnoreCase(word, ".subckt")) return k;
    }
    return null;
}

fn spiceModule(c: *Ctx, sub: Logical) Fail!Module {
    assert(c.ports.items.len == 0);
    var words = std.mem.tokenizeAny(u8, sub.text.items, WS);
    _ = words.next();
    const name = words.next() orelse return c.fail(sub.line, ".subckt without a name", .{});
    while (words.next()) |w| {
        if (std.ascii.eqlIgnoreCase(
            w,
            "params:",
        ) or std.mem.indexOfScalar(u8, w, '=') != null) break;
        try c.push(w, .inout, sub.line);
    }
    for (c.ports.items) |p| assert(p.dir == .inout);
    return .{ .name = name, .line = sub.line, .ports = c.ports.items };
}

fn nextModule(toks: []const Tok, from: usize) ?usize {
    assert(from <= toks.len);
    return for (toks[from..], from..) |t, i| {
        if (eq(t.text, "module") or eq(t.text, "macromodule")) break i;
    } else null;
}

/// The module whose keyword is token `m`.
fn verilogModule(c: *Ctx, toks: []const Tok, m: usize) Fail!Module {
    assert(c.ports.items.len == 0);
    const line0 = toks[m].line;
    if (m + 1 >= toks.len or !isIdent(
        toks[m + 1].text,
    )) return c.fail(line0, "module without a name", .{});
    var i = m + 2;
    if (i < toks.len and eq(toks[i].text, "#")) {
        if (i + 1 >= toks.len or !eq(
            toks[i + 1].text,
            "(",
        )) return c.fail(line0, "# without a parameter list", .{});
        i = close(toks, i + 1) orelse return c.fail(line0, "unterminated parameter list", .{});
    }
    var ansi: std.ArrayList(bool) = .empty;
    if (i < toks.len and eq(toks[i].text, "(")) {
        const j = close(toks, i) orelse return c.fail(line0, "unterminated port list", .{});
        try header(c, toks[i + 1 .. j - 1], &ansi);
        i = j;
    }
    const rest = toks[@min(i, toks.len)..];
    const end = for (rest, 0..) |t, k| {
        if (eq(t.text, "endmodule")) break k;
    } else rest.len;
    var s: usize = 0;
    for (rest[0..end], 0..) |t, k| {
        if (!eq(t.text, ";")) continue;
        try statement(c, rest[s..k], ansi.items);
        s = k + 1;
    }
    try statement(c, rest[s..end], ansi.items);
    assert(c.ports.items.len == ansi.items.len);
    for (c.ports.items, ansi.items) |*p, stated| p.stated = stated;
    return .{ .name = toks[m + 1].text, .line = line0, .ports = c.ports.items };
}

/// The header's port list: ANSI items with directions (carried to bare names) or bare
/// names (inout until a later declaration).
fn header(c: *Ctx, list: []const Tok, ansi: *std.ArrayList(bool)) Fail!void {
    assert(c.ports.items.len == 0);
    assert(ansi.items.len == 0);
    var carry: ?struct { PinDir, []const u8 } = null;
    var parts: std.ArrayList([]const Tok) = .empty;
    try items(c.arena, list, &parts);
    for (parts.items) |item| {
        if (item.len == 0) continue;
        var dir: ?PinDir = null;
        for (item) |t| if (dirOf(t.text)) |d| {
            dir = d;
            break;
        };
        const rn = try rangeAndName(c.arena, item);
        const name = rn.name orelse return c.fail(item[0].line, "port without a name", .{});
        if (dirOf(name.text) != null) return c.fail(item[0].line, "port without a name", .{});
        var d: PinDir = .inout;
        var range = rn.range;
        var declared = false;
        if (dir) |dd| {
            carry = .{ dd, rn.range };
            d = dd;
            declared = true;
        } else if (carry != null and item.len == 1) {
            d = carry.?[0];
            range = carry.?[1];
            declared = true;
        }
        try c.push(try std.fmt.allocPrint(c.arena, "{s}{s}", .{ name.text, range }), d, name.line);
        try ansi.append(c.arena, declared);
    }
    assert(ansi.items.len == c.ports.items.len);
}

/// A non-ANSI declaration (`input [1:0] a, b;`) updating undeclared header ports.
fn statement(c: *Ctx, stmt: []const Tok, ansi: []bool) Fail!void {
    assert(ansi.len == c.ports.items.len);
    if (stmt.len == 0) return;
    const dir = dirOf(stmt[0].text) orelse return;
    assert(c.ports.items.len <= PORTS_MAX);
    const range = (try rangeAndName(c.arena, stmt)).range;
    var parts: std.ArrayList([]const Tok) = .empty;
    try items(c.arena, stmt[1..], &parts);
    for (parts.items) |piece| {
        const name = (try rangeAndName(c.arena, piece)).name orelse continue;
        for (c.ports.items, 0..) |p, k| {
            if (!eq(p.name, name.text)) continue;
            if (!ansi[k]) {
                c.ports.items[k] = .{
                    .name = try std.fmt.allocPrint(c.arena, "{s}{s}", .{ name.text, range }),
                    .dir = dir,
                    .line = p.line,
                };
                ansi[k] = true;
            }
            break;
        }
    }
}

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn isWs(ch: u8) bool {
    return std.mem.indexOfScalar(u8, WS, ch) != null;
}

/// Identifiers, numbers and one-character punctuation; comments, strings, attributes and
/// directive lines dropped (their newlines counted).
fn tokens(arena: Allocator, text: []const u8) Allocator.Error![]const Tok {
    var out: std.ArrayList(Tok) = .empty;
    var i: usize = 0;
    var line: u32 = 1;
    while (i < text.len) {
        const start = i;
        i = tokenEnd(text, i);
        assert(i > start); // every arm consumes a byte: at most text.len steps
        const t = text[start..i];
        const keep = std.mem.trim(u8, t, WS).len > 0 and !std.mem.startsWith(u8, t, "//") and
            !std.mem.startsWith(u8, t, "/*") and !std.mem.startsWith(u8, t, "(*") and
            t[0] != '`' and t[0] != '"';
        if (keep) try out.append(
            arena,
            .{ .text = t, .line = line },
        ) else line += @intCast(std.mem.count(u8, t, "\n"));
    }
    assert(out.items.len <= text.len);
    return out.items;
}

fn tokenEnd(text: []const u8, i: usize) usize {
    assert(i < text.len);
    const b = text;
    const ch = b[i];
    const next = if (i + 1 < b.len) b[i + 1] else 0;
    if (isWs(ch)) return i + 1;
    if (ch == '/' and next == '/') return eol(text, i);
    if (ch == '/' and next == '*') return skipTo(text, i + 2, "*/");
    if (ch == '(' and next == '*' and !(i + 2 < b.len and b[i + 2] == ')')) return skipTo(
        text,
        i + 2,
        "*)",
    );
    if (ch == '`') return eol(text, i);
    if (ch == '"') return skipTo(text, i + 1, "\"");
    if (ch == '\\') {
        var k = i;
        while (k < b.len and !isWs(b[k])) k += 1;
        return k;
    }
    if (std.ascii.isAlphanumeric(ch) or ch == '_' or ch == '\'') {
        var n: usize = 0;
        while (i + n < b.len and (std.ascii.isAlphanumeric(
            b[i + n],
        ) or std.mem.indexOfScalar(u8, "_$'.", b[i + n]) != null)) n += 1;
        if (!(std.ascii.isDigit(ch) or ch == '\'')) {
            if (std.mem.indexOfScalar(u8, b[i..][0..n], '.')) |dot| n = dot;
        }
        return i + n;
    }
    const len = std.unicode.utf8ByteSequenceLength(ch) catch 1;
    return @min(i + len, b.len);
}

fn eol(text: []const u8, i: usize) usize {
    assert(i <= text.len);
    return if (std.mem.indexOfScalar(u8, text[i..], '\n')) |k| i + k else text.len;
}

fn skipTo(text: []const u8, i: usize, end: []const u8) usize {
    assert(i <= text.len);
    assert(end.len > 0);
    return if (std.mem.indexOf(u8, text[i..], end)) |k| i + k + end.len else text.len;
}

fn dirOf(word: []const u8) ?PinDir {
    if (eq(word, "input")) return .in;
    if (eq(word, "output")) return .out;
    if (eq(word, "inout")) return .inout;
    return null;
}

fn isIdent(t: []const u8) bool {
    return t.len > 0 and (std.ascii.isAlphabetic(t[0]) or t[0] == '_' or t[0] == '\\');
}

fn isOpen(t: []const u8) bool {
    return eq(t, "(") or eq(t, "[") or eq(t, "{");
}

fn isClose(t: []const u8) bool {
    return eq(t, ")") or eq(t, "]") or eq(t, "}");
}

/// Index one past the bracket closing the one at `open`, or null when the tokens end.
fn close(toks: []const Tok, open: usize) ?usize {
    assert(isOpen(toks[open].text));
    var depth: usize = 0;
    for (toks[open..], open..) |t, k| {
        if (isOpen(t.text)) depth += 1 else if (isClose(t.text)) {
            depth -= 1;
            if (depth == 0) return k + 1;
        }
    }
    assert(depth > 0);
    return null;
}

/// Splits `toks` at depth-0 commas into `out`.
fn items(
    arena: Allocator,
    toks: []const Tok,
    out: *std.ArrayList([]const Tok),
) Allocator.Error!void {
    var depth: i32 = 0;
    var from: usize = 0;
    for (toks, 0..) |t, k| {
        if (isOpen(
            t.text,
        )) depth += 1 else if (isClose(
            t.text,
        )) depth -= 1 else if (eq(t.text, ",") and depth == 0) {
            try out.append(arena, toks[from..k]);
            from = k + 1;
        }
    }
    try out.append(arena, toks[from..]);
    assert(out.items.len > 0);
    assert(from <= toks.len);
}

/// The first `[...]` of `toks` as text (`[3:0]`), and the last identifier outside brackets.
fn rangeAndName(
    arena: Allocator,
    toks: []const Tok,
) Allocator.Error!struct { range: []const u8, name: ?Tok } {
    var range: std.ArrayList(u8) = .empty;
    var name: ?Tok = null;
    var depth: i32 = 0;
    var first_done = false;
    for (toks) |t| {
        if (eq(t.text, "[")) {
            depth += 1;
        } else if (eq(t.text, "]")) {
            depth -= 1;
            if (depth == 0 and !first_done) {
                try range.append(arena, ']');
                first_done = true;
            }
        } else if (eq(t.text, "=") and depth == 0) break;
        if (depth > 0 and !first_done) {
            try range.appendSlice(arena, t.text);
        } else if (depth == 0 and !eq(t.text, "]") and isIdent(t.text)) name = t;
    }
    assert(range.items.len == 0 or range.items[0] == '[');
    return .{ .range = range.items, .name = name };
}

const testing = std.testing;

fn expectPorts(lang: []const u8, text: []const u8, want: []const Port) !void {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const r = try implPorts(arena.allocator(), lang, text);
    if (r == .err) std.debug.print("{s}: line {d}: {s}\n", .{ text, r.err.line, r.err.why });
    const got = r.ok;
    try testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| {
        try testing.expectEqualStrings(w.name, g.name);
        try testing.expectEqual(w.dir, g.dir);
    }
}

test "verilog headers" {
    try expectPorts(
        "verilog",
        "module m (input a, output [3:0] d, inout c);\nendmodule",
        &.{
            .{ .name = "a", .dir = .in },
            .{ .name = "d[3:0]", .dir = .out },
            .{ .name = "c", .dir = .inout },
        },
    );
    try expectPorts(
        "verilog",
        "(* keep *) module m #(parameter W = 4, parameter string S = \"x)\")\n" ++
            "(input wire [W-1:0] a, b, output reg y = 0);\nendmodule",
        &.{
            .{ .name = "a[W-1:0]", .dir = .in },
            .{ .name = "b[W-1:0]", .dir = .in },
            .{ .name = "y", .dir = .out },
        },
    );
    try expectPorts(
        "verilog",
        "// header\n`include \"disciplines.vams\"\n`define X 1\n/* module fake(q); */\n" ++
            "module m(a, b, c);\n  input a;\n  output [1:0] b;\nendmodule\nmodule n(z); endmodule",
        &.{
            .{ .name = "a", .dir = .in },
            .{ .name = "b[1:0]", .dir = .out },
            .{ .name = "c", .dir = .inout },
        },
    );
    try expectPorts(
        "veriloga",
        "`include \"disciplines.vams\"\nmodule res(p, n);\n  electrical p, n;\n" ++
            "  parameter real r = 1k;\n  analog begin\n    V(p, n) <+ r * I(p, n);\n" ++
            "  end\nendmodule",
        &.{ .{ .name = "p", .dir = .inout }, .{ .name = "n", .dir = .inout } },
    );
    try expectPorts(
        "veriloga",
        "module amp(inout electrical vdd, input electrical in, output electrical out);\nendmodule",
        &.{
            .{ .name = "vdd", .dir = .inout },
            .{ .name = "in", .dir = .in },
            .{ .name = "out", .dir = .out },
        },
    );
    try expectPorts("verilog", "module empty;\nendmodule", &.{});
}

test "spice subckts" {
    try expectPorts(
        "spice",
        "* comment\n.SUBCKT inv in out\n+ vdd vss params: w=1u\nM1 out in vss vss n\n.ends",
        &.{
            .{ .name = "in", .dir = .inout },
            .{ .name = "out", .dir = .inout },
            .{ .name = "vdd", .dir = .inout },
            .{ .name = "vss", .dir = .inout },
        },
    );
    try expectPorts(
        "spice",
        ".subckt r a b r=1k ; trailing\n.ends",
        &.{ .{ .name = "a", .dir = .inout }, .{ .name = "b", .dir = .inout } },
    );
    try expectPorts("spice", ".subckt lone\n.ends", &.{});
}

test "every module of a text, with lines and what is stated" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const v = try modules(a, "veriloga", "// m\nmodule one(a,\n  b);\n  input a;\nendmodule\n" ++
        "module bad(a, a); endmodule\nmodule \\two (output x); endmodule");
    try testing.expectEqual(2, v.len);
    try testing.expectEqualStrings("one", v[0].name);
    try testing.expectEqual(2, v[0].line);
    try testing.expectEqual(3, v[0].ports[1].line);
    try testing.expect(v[0].ports[0].stated and !v[0].ports[1].stated and v[1].ports[0].stated);
    try testing.expectEqualStrings("\\two", v[1].name);
    const s = try modules(a, "spice", ".subckt one a\n.ends\n.subckt\n.SUBCKT two a\n+ b\n.ends");
    try testing.expectEqual(2, s.len);
    try testing.expectEqual(4, s[1].line);
    try testing.expectEqual(2, s[1].ports.len);
    try testing.expectEqual(0, (try modules(a, "schematic", "module m(a);")).len);
}

test "errors name the line" {
    const cases = [_]struct { []const u8, []const u8, u32, []const u8 }{
        .{ "verilog", "// nothing\n", 1, "no module" },
        .{ "verilog", "\nmodule m (a, b\n", 2, "unterminated port list" },
        .{ "verilog", "module m #(parameter p = 1\n", 1, "unterminated parameter list" },
        .{ "verilog", "module m (a,\n b,\n a);\nendmodule", 3, "duplicate port a" },
        .{ "veriloga", "module m (input [1:0]);\nendmodule", 1, "port without a name" },
        .{ "verilog", "module", 1, "module without a name" },
        .{ "spice", "R1 a b 1k\n", 1, "no .subckt line" },
        .{ "spice", "\n.subckt x a\n+ a\n", 2, "duplicate port a" },
        .{ "spice", ".subckt\n", 1, ".subckt without a name" },
        .{ "schematic", "", 1, "a schematic impl declares no ports" },
    };
    for (cases) |cs| {
        var arena: std.heap.ArenaAllocator = .init(testing.allocator);
        defer arena.deinit();
        const r = try implPorts(arena.allocator(), cs[0], cs[1]);
        try testing.expectEqual(cs[2], r.err.line);
        try testing.expectEqualStrings(cs[3], r.err.why);
    }
}

test "port count is bounded" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var text: std.ArrayList(u8) = .empty;
    try text.appendSlice(a, ".subckt big");
    for (0..PORTS_MAX + 1) |k| try text.print(a, " p{d}", .{k});
    const r = try implPorts(a, "spice", text.items);
    try testing.expect(std.mem.startsWith(u8, r.err.why, "more than"));
    text.shrinkRetainingCapacity(std.mem.lastIndexOfScalar(u8, text.items, ' ').?);
    try testing.expectEqual(PORTS_MAX, (try implPorts(a, "spice", text.items)).ok.len);
}
