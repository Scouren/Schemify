//! `spectre_source(s)`: a SPICE independent-source specification (`dc 1 ac 1 0 pulse(0 1.8 1n …)`)
//! → Spectre `vsource`/`isource` parameters (`dc=1 mag=1 phase=0 type=pulse val0=0 …`). Numbers are
//! rewritten in canonical text (the two languages' SI suffixes disagree: SPICE `M` is milli).
//! Failures are X009 naming the spec (span 0..0, spanned at the call by the evaluator).

const std = @import("std");
const assert = std.debug.assert;
const text = @import("../text/text.zig");
const expr = @import("expr.zig");
const num_text = @import("num_text.zig");

const unicode = text.unicode;
const Diag = expr.Diag;

const Func = struct { spice: []const u8, spectre_type: []const u8, params: []const []const u8 };

const funcs = [_]Func{
    .{
        .spice = "pulse",
        .spectre_type = "pulse",
        .params = &.{ "val0", "val1", "delay", "rise", "fall", "width", "period" },
    },
    .{
        .spice = "sin",
        .spectre_type = "sine",
        .params = &.{ "sinedc", "ampl", "freq", "delay", "damp", "sinephase" },
    },
    .{
        .spice = "exp",
        .spectre_type = "exp",
        .params = &.{ "val0", "val1", "td1", "tau1", "td2", "tau2" },
    },
    .{ .spice = "pwl", .spectre_type = "pwl", .params = &.{} },
};

/// Most tokens one specification may hold.
const tokens_max = 1 << 16;

/// X009 `spectre_source: cannot translate {spec:?}: {why}`.
fn bad(spec: []const u8, d: *Diag, comptime why: []const u8, args: anytype) expr.Error {
    assert(spec.len > 0);
    const q = unicode.DebugStr{ .s = spec };
    return d.fail(.X009, .{}, "spectre_source: cannot translate {f}: " ++ why, .{q} ++ args);
}

fn keyword(tok: []const u8) bool {
    assert(tok.len > 0);
    if (std.ascii.eqlIgnoreCase(tok, "dc") or std.ascii.eqlIgnoreCase(tok, "ac")) return true;
    for (funcs) |f| if (std.ascii.eqlIgnoreCase(tok, f.spice)) return true;
    return false;
}

fn isValue(tok: []const u8) bool {
    assert(tok.len > 0);
    return !std.mem.eql(u8, tok, "(") and !std.mem.eql(u8, tok, ")") and !keyword(tok);
}

/// Appends one value: canonical number text, or an ASCII identifier verbatim.
fn value(
    spec: []const u8,
    tok: []const u8,
    out: *std.ArrayList(u8),
    gpa: std.mem.Allocator,
    d: *Diag,
) expr.Error!void {
    assert(isValue(tok));
    switch (num_text.parseNum(tok)) {
        .ok => |x| return num_text.appendNum(out, gpa, x),
        .err => {},
    }
    for (tok, 0..) |c, k| {
        if (!(c == '_' or std.ascii.isAlphabetic(c) or (k > 0 and std.ascii.isDigit(c)))) {
            return bad(spec, d, "`{s}` is not a number", .{tok});
        }
    }
    const before = out.items.len;
    try out.appendSlice(gpa, tok);
    assert(out.items.len == before + tok.len);
}

// tidy: allow-fn(allocation-in-loop) one token per word piece; amortized appends
/// Splits on Unicode whitespace and `,`, cutting each word at `(` and `)`.
fn tokenize(
    gpa: std.mem.Allocator,
    spec: []const u8,
    toks: *std.ArrayList([]const u8),
    d: *Diag,
) expr.Error!void {
    var i: usize = 0;
    var word_start: usize = 0;
    while (i <= spec.len) {
        const sep_len: usize = if (i == spec.len) 1 else blk: {
            const c = unicode.decode(spec, i);
            break :blk if (unicode.isWhitespace(c[0]) or c[0] == ',') c[1] else 0;
        };
        if (sep_len == 0) {
            i += unicode.decode(spec, i)[1];
            continue;
        }
        var rest = spec[word_start..i];
        while (rest.len > 0) {
            const cut = std.mem.indexOfAny(u8, rest, "()") orelse rest.len;
            const n = if (cut == 0) 1 else cut;
            try toks.append(gpa, rest[0..n]);
            rest = rest[n..];
        }
        if (toks.items.len > tokens_max) return bad(spec, d, "too long", .{});
        i += sep_len;
        word_start = i;
    }
    assert(word_start >= spec.len);
    assert(toks.items.len <= tokens_max);
}

// tidy: allow-fn(allocation-in-loop) the output grows with the spec; amortized appends
/// Translates `spec` (`[[dc] v] [ac mag [phase]] [fn(args)]`, parts in any order, each once,
/// keywords case-insensitive) onto `out`. An empty spec appends nothing.
pub fn source(
    gpa: std.mem.Allocator,
    spec: []const u8,
    out: *std.ArrayList(u8),
    d: *Diag,
) expr.Error!void {
    var toks: std.ArrayList([]const u8) = .empty;
    defer toks.deinit(gpa);
    try tokenize(gpa, spec, &toks, d);
    const t = toks.items;
    const start = out.items.len;
    var seen_dc = false;
    var seen_ac = false;
    var seen_tran = false;
    var i: usize = 0;
    while (i < t.len) {
        const part_start = i;
        const tok = t[i];
        if (std.ascii.eqlIgnoreCase(tok, "dc") or (isValue(tok) and !seen_dc and i == 0)) {
            const v = if (std.ascii.eqlIgnoreCase(tok, "dc")) i + 1 else i;
            if (v >= t.len or !isValue(t[v])) return bad(spec, d, "dc needs a value", .{});
            if (seen_dc) return bad(spec, d, "two dc values", .{});
            seen_dc = true;
            try sep(out, gpa, start);
            try out.appendSlice(gpa, "dc=");
            try value(spec, t[v], out, gpa, d);
            i = v + 1;
        } else if (std.ascii.eqlIgnoreCase(tok, "ac")) {
            if (seen_ac) return bad(spec, d, "two ac parts", .{});
            seen_ac = true;
            if (i + 1 >= t.len or !isValue(t[i + 1])) return bad(
                spec,
                d,
                "ac needs a magnitude",
                .{},
            );
            try sep(out, gpa, start);
            try out.appendSlice(gpa, "mag=");
            try value(spec, t[i + 1], out, gpa, d);
            i += 2;
            if (i < t.len and isValue(t[i])) {
                try out.appendSlice(gpa, " phase=");
                try value(spec, t[i], out, gpa, d);
                i += 1;
            }
        } else if (findFunc(tok)) |f| {
            if (seen_tran) return bad(spec, d, "two transient functions", .{});
            seen_tran = true;
            const part: Part = .{ .gpa = gpa, .spec = spec, .out = out, .start = start, .d = d };
            i = try transient(part, t, i, f);
        } else {
            return bad(spec, d, "unexpected `{s}`", .{tok});
        }
        assert(i > part_start);
    }
    assert(i == t.len);
}

fn findFunc(tok: []const u8) ?*const Func {
    for (&funcs) |*f| if (std.ascii.eqlIgnoreCase(tok, f.spice)) return f;
    return null;
}

fn sep(out: *std.ArrayList(u8), gpa: std.mem.Allocator, start: usize) !void {
    assert(out.items.len >= start);
    if (out.items.len > start) try out.append(gpa, ' ');
}

/// What a part writes with: the spec (for messages), the output and its start.
const Part = struct {
    gpa: std.mem.Allocator,
    spec: []const u8,
    out: *std.ArrayList(u8),
    start: usize,
    d: *Diag,
};

// tidy: allow-fn(allocation-in-loop) the output grows with the arguments; amortized appends
/// One `fn(args)` part at token `i`; returns the token after its `)`.
fn transient(w: Part, t: []const []const u8, i: usize, f: *const Func) expr.Error!usize {
    assert(i < t.len);
    assert(f.spectre_type.len > 0);
    const tok = t[i];
    if (i + 1 >= t.len or !std.mem.eql(u8, t[i + 1], "(")) {
        return bad(w.spec, w.d, "`{s}` needs its arguments in parentheses", .{tok});
    }
    const close = for (t[i + 2 ..], i + 2..) |a, k| {
        if (std.mem.eql(u8, a, ")")) break k;
    } else return bad(w.spec, w.d, "unclosed `(`", .{});
    const args = t[i + 2 .. close];
    for (args) |a| if (!isValue(a)) return bad(w.spec, w.d, "`{s}` inside `{s}(…)`", .{ a, tok });
    const n = args.len;
    const pwl = std.mem.eql(u8, f.spectre_type, "pwl");
    if (n < 2 or (pwl and n % 2 != 0) or (f.params.len > 0 and n > f.params.len)) {
        if (pwl) return bad(w.spec, w.d, "`{s}` takes time-value pairs, got {d}", .{ tok, n });
        return bad(
            w.spec,
            w.d,
            "`{s}` takes 2 to {d} arguments, got {d}",
            .{ tok, f.params.len, n },
        );
    }
    try sep(w.out, w.gpa, w.start);
    try w.out.appendSlice(w.gpa, "type=");
    try w.out.appendSlice(w.gpa, f.spectre_type);
    if (pwl) {
        try w.out.appendSlice(w.gpa, " wave=[");
        for (args, 0..) |a, k| {
            if (k > 0) try w.out.append(w.gpa, ' ');
            try value(w.spec, a, w.out, w.gpa, w.d);
        }
        try w.out.append(w.gpa, ']');
    } else {
        for (f.params[0..n], args) |p, a| {
            try w.out.append(w.gpa, ' ');
            try w.out.appendSlice(w.gpa, p);
            try w.out.append(w.gpa, '=');
            try value(w.spec, a, w.out, w.gpa, w.d);
        }
    }
    assert(close + 1 > i);
    return close + 1;
}

fn ok(spec: []const u8) ![]u8 {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var d: Diag = .init(arena.allocator());
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(std.testing.allocator);
    try source(std.testing.allocator, spec, &out, &d);
    return out.toOwnedSlice(std.testing.allocator);
}

fn expectOk(spec: []const u8, want: []const u8) !void {
    const got = try ok(spec);
    defer std.testing.allocator.free(got);
    try std.testing.expectEqualStrings(want, got);
}

test "translates every part" {
    try expectOk("", "");
    try expectOk("0.9", "dc=0.9");
    try expectOk("DC 1.8 AC 1", "dc=1.8 mag=1");
    try expectOk("dc 0 ac 1 90", "dc=0 mag=1 phase=90");
    try expectOk("ac 1", "mag=1");
    try expectOk("vdd", "dc=vdd");
    try expectOk(
        "pulse(0 1.8 1n 10p 10p 5n 10n)",
        "type=pulse val0=0 val1=1.8 delay=1e-9 rise=1e-11 fall=1e-11 width=5e-9 period=1e-8",
    );
    try expectOk(
        "dc 0.9 sin(0.9, 1m, 1meg)",
        "dc=0.9 type=sine sinedc=0.9 ampl=0.001 freq=1000000",
    );
    try expectOk(
        "exp(0 1 1n 2n 5n 1n)",
        "type=exp val0=0 val1=1 td1=1e-9 tau1=2e-9 td2=5e-9 tau2=1e-9",
    );
    try expectOk("PWL (0 0 1n 1.8)", "type=pwl wave=[0 0 1e-9 1.8]");
    try expectOk("dc 2M", "dc=0.002");
}

test "refuses what spectre cannot say" {
    const specs = [_][]const u8{
        "sffm(0 1 1k 5 100)", "pwl(0 0 1n)", "pwl(0 0 1n 1 r=0)", "pulse(0 1 0 1n 1n 5n 10n 3)",
        "sin(0)",             "dc 1 dc 2",   "ac",                "pulse 0 1",
        "pulse(0 1",          "dc 1 'a*2'",  "1 2",
    };
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for (specs) |spec| {
        var d: Diag = .init(arena.allocator());
        var out: std.ArrayList(u8) = .empty;
        defer out.deinit(std.testing.allocator);
        try std.testing.expectError(error.Expr, source(std.testing.allocator, spec, &out, &d));
        try std.testing.expectEqual(expr.Code.X009, d.code);
        try std.testing.expect(std.mem.indexOf(u8, d.msg, "spectre_source") != null);
    }
}
