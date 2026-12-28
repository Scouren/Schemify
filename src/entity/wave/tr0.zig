//! HSPICE's ASCII waveform files (`.option post=2`: `.tr0` transient, `.ac0` AC, `.sw0` DC): bytes
//! in, one `RawPlot` per sweep block out. One file, or several written one after the other, is
//! read. The layout is learned from files HSPICE wrote for our own decks
//! (tests/fixtures/wave/*.hspice.cir), no other source:
//!
//! - Header: 80-column lines up to the one holding the end mark `$&%#`, read as one string
//!   with the line breaks removed. Its first 24 characters are digits: `[0..4]` the variable
//!   count N (scale included), `[4..8]` a count added to it, `[8..12]` the sweep parameter
//!   count S (0 or 1). Then banner text, then words: the block count, N type codes, N names,
//!   S sweep names, `$&%#`. The scale's code names the analysis (1 time, 2 frequency, 3 a
//!   swept source); other columns are 1 voltage, 8 current. Names drop the closing `)`.
//! - Data: fixed 13-column numbers, running on across lines. A block is the S sweep values,
//!   then rows (scale, then each column; AC columns as `re, im`), then `1e30` where the next
//!   row's scale would be; the next block starts on the next line.
//!
//! Total, as `parseRaw` is: any bytes give plots or a `RawError`.

const std = @import("std");
const assert = std.debug.assert;
const text = @import("../text/text.zig");
const plot = @import("plot.zig");
const reader = @import("reader.zig");

const Allocator = std.mem.Allocator;
const Diag = plot.Diag;
const Error = plot.Error;
const RawPlot = plot.RawPlot;
const Variable = plot.Variable;
const Lines = text.lines.Lines;

/// The header's end mark.
const end_mark = "$&%#";
/// Width of one number in the data lines.
const field = 13;
/// A block's end mark, written where the next row's scale would be.
const block_end: f64 = 1e30;
/// Most variables one file declares: the counts are four digits.
const vars_max = 9999 * 2;

/// What a file's header declares; names live in the caller's arena.
const File = struct {
    name: []const u8,
    vars: []const Variable,
    complex: bool,
    /// Sweep values that open each block.
    sweeps: usize,
};

/// True when `bytes` opens like an HSPICE ASCII file: 24 digits (a SPICE3 raw file opens
/// with `Title:`).
pub fn sniff(bytes: []const u8) bool {
    assert(bytes.len < std.math.maxInt(usize));
    if (bytes.len < 24) return false;
    for (bytes[0..24]) |b| {
        if (!std.ascii.isDigit(b)) return false;
    }
    assert(!std.mem.startsWith(u8, bytes, "Title:"));
    return true;
}

/// Reads every file in `bytes` (one after another) into `plots`, each sweep block a plot.
/// `Header` for a header without its end mark or with counts its words do not match;
/// `Values` (with the point reached) for a value that is no number or a block cut short.
pub fn parse(
    gpa: Allocator,
    bytes: []const u8,
    d: *Diag,
    plots: *std.ArrayList(RawPlot),
) Error!void {
    assert(bytes.len >= 24);
    assert(sniff(bytes));
    if (text.utf8.validate(bytes) != null) return d.header("not ASCII", .{});
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var rows: std.ArrayList(f64) = .empty;
    defer rows.deinit(gpa);
    var lines = text.lines.lines(bytes);
    // Bounded: each pass consumes a line at least, or ends.
    while (peek(&lines)) |l| {
        if (text.unicode.trim(l).len == 0) {
            _ = lines.next();
            continue;
        }
        const before = plots.items.len;
        const file = try header(arena.allocator(), &lines, d);
        try blocks(gpa, &lines, &file, &rows, d, plots);
        if (plots.items.len == before) return d.values(0); // a header with no block
    }
    if (plots.items.len == 0) return error.NoPlots;
}

fn peek(lines: *const Lines) ?[]const u8 {
    assert(lines.rest.len < std.math.maxInt(usize));
    assert(lines.rest.len < std.math.maxInt(usize));
    var copy = lines.*;
    return copy.next();
}

/// Reads one header (lines through the end mark).
fn header(arena: Allocator, lines: *Lines, d: *Diag) Error!File {
    var hb: std.ArrayList(u8) = .empty;
    // Bounded by the input: each pass consumes a line.
    while (lines.next()) |l| {
        try hb.appendSlice(arena, l);
        if (std.mem.indexOf(u8, l, end_mark) != null) break;
    }
    const h = hb.items;
    const end = std.mem.indexOf(u8, h, end_mark) orelse
        return d.header("no `$&%#` ending the header", .{});
    const a = count(h, 0, 4);
    const b = count(h, 4, 8);
    const sweeps = count(h, 8, 12) orelse return d.header("the counts are not digits", .{});
    if (a == null or b == null) return d.header("the counts are not digits", .{});
    const n = a.? + b.?;
    if (n == 0 or sweeps > 1) return d.header(
        "{d} variables, {d} sweep parameters",
        .{ n, sweeps },
    );
    assert(n <= vars_max);
    if (end < 24 or !boundary(h, 24)) return d.header("the end mark inside the counts", .{});
    var words: std.ArrayList([]const u8) = .empty;
    var at: usize = 0;
    while (reader.nextWord(h[24..end], &at)) |w| try words.append(arena, w);
    const need = 2 * n + sweeps;
    if (words.items.len < need) return d.header("fewer words than {d} variables need", .{n});
    const types_at = words.items.len - need;
    const types = words.items[types_at..][0..n];
    const names = words.items[types_at + n ..][0..n];
    const codes = try arena.alloc(u16, n);
    for (types, codes) |t, *c| {
        c.* = text.int.parse(u16, t, 10) catch {
            const joined = try std.mem.join(arena, " ", types);
            return d.header("type codes `{s}`", .{joined});
        };
    }
    const scale: plot.VarKind, const name: []const u8, const complex = switch (codes[0]) {
        1 => .{ .time, "Transient Analysis", false },
        2 => .{ .frequency, "AC Analysis", true },
        3 => .{ .voltage, "DC transfer characteristic", false },
        else => |c| return d.header("scale type {d}", .{c}),
    };
    const vars = try arena.alloc(Variable, n);
    for (vars, names, codes, 0..) |*v, nm, code, k| {
        const kind: plot.VarKind = if (k == 0) scale else switch (code) {
            1 => .voltage,
            8 => .current,
            else => .other,
        };
        v.* = .{ .name = try closed(arena, nm), .kind = kind };
    }
    assert(vars[0].kind == scale);
    return .{ .name = name, .vars = vars, .complex = complex, .sweeps = sweeps };
}

/// Rust `h.get(lo..hi)?.parse::<usize>()`.
fn count(h: []const u8, lo: usize, hi: usize) ?usize {
    assert(hi - lo == 4);
    assert(lo < hi);
    if (hi > h.len or !boundary(h, lo) or !boundary(h, hi)) return null;
    return text.int.parse(usize, h[lo..hi], 10) catch null;
}

/// True when byte `i` of UTF-8 `s` starts a char (or is its end).
fn boundary(s: []const u8, i: usize) bool {
    assert(s.len < std.math.maxInt(usize));
    return i == s.len or (i < s.len and (s[i] & 0xc0) != 0x80);
}

/// Reads the blocks after a header, up to the next file or the end, into `plots`. `rows`
/// is scratch: row-major samples of the block being read.
fn blocks(
    gpa: Allocator,
    lines: *Lines,
    file: *const File,
    rows: *std.ArrayList(f64),
    d: *Diag,
    plots: *std.ArrayList(RawPlot),
) Error!void {
    const n = file.vars.len;
    assert(n > 0);
    const width = if (file.complex) 1 + 2 * (n - 1) else n;
    // Bounded by the input: each pass consumes a block's lines, or ends.
    while (peek(lines)) |l| {
        if (text.unicode.trim(l).len == 0 or sniff(l)) break;
        rows.clearRetainingCapacity();
        var skip = file.sweeps;
        var ended = false;
        while (!ended) {
            const raw = lines.next() orelse break;
            const line = trimEnd(raw);
            const done: u32 = @intCast(rows.items.len / width);
            if (line.len % field != 0) return d.values(done);
            var k: usize = 0;
            while (k < line.len) : (k += field) {
                if (ended) return d.values(done); // data after the block's end
                const x = number(line[k..][0..field]) orelse return d.values(done);
                if (skip > 0) {
                    skip -= 1; // ponytail: the sweep value is dropped; a step label later
                } else if (rows.items.len % width == 0 and x >= block_end) {
                    ended = true;
                } else {
                    // tidy: allow(allocation-in-loop) amortized growth of one reused buffer
                    try rows.append(gpa, x);
                }
            }
        }
        const done: u32 = @intCast(rows.items.len / width);
        if (!ended or rows.items.len % width != 0 or done == 0) return d.values(done);
        try plots.ensureUnusedCapacity(gpa, 1);
        plots.appendAssumeCapacity(try toPlot(gpa, file, rows.items, width, d));
    }
}

/// One block's row-major samples as a plot (AC: the scale's imaginary part is 0).
fn toPlot(
    gpa: Allocator,
    file: *const File,
    rows: []const f64,
    width: usize,
    d: *Diag,
) Error!RawPlot {
    assert(width >= file.vars.len);
    assert(rows.len % width == 0);
    const n = file.vars.len;
    const pts = rows.len / width;
    const re = try gpa.alloc(f64, n * pts);
    const im = gpa.alloc(f64, if (file.complex) n * pts else 0) catch |e| {
        gpa.free(re);
        return e;
    };
    for (0..pts) |p| {
        const row = rows[p * width ..][0..width];
        re[p] = row[0];
        if (file.complex) {
            im[p] = 0;
            for (1..n) |k| {
                re[k * pts + p] = row[2 * k - 1];
                im[k * pts + p] = row[2 * k];
            }
        } else {
            for (1..n) |k| re[k * pts + p] = row[k];
        }
    }
    return RawPlot.fromColumns(gpa, file.name, file.vars, re, im, d);
}

/// One 13-column number, finite only.
fn number(f: []const u8) ?f64 {
    assert(f.len > 0);
    assert(f.len <= field);
    if (text.utf8.validate(f) != null) return null;
    const x = reader.parseF64(text.unicode.trim(f)) orelse return null;
    return if (std.math.isFinite(x)) x else null;
}

/// Rust `str::trim_end` (Unicode White_Space) of valid UTF-8.
fn trimEnd(s: []const u8) []const u8 {
    assert(s.len < std.math.maxInt(usize));
    var b = s.len;
    while (b > 0) {
        var start = b - 1;
        while (s[start] & 0xc0 == 0x80) start -= 1;
        if (!text.unicode.isWhitespace(text.unicode.decode(s, start)[0])) break;
        b = start;
    }
    assert(b <= s.len);
    return s[0..b];
}

/// `name` lowercased (ASCII) with the closing parentheses HSPICE leaves off.
fn closed(arena: Allocator, name: []const u8) error{OutOfMemory}![]const u8 {
    assert(name.len > 0);
    const open = std.mem.count(u8, name, "(");
    const shut = std.mem.count(u8, name, ")");
    const extra = open -| shut;
    const s = try arena.alloc(u8, name.len + extra);
    _ = std.ascii.lowerString(s[0..name.len], name);
    @memset(s[name.len..], ')');
    assert(std.mem.count(u8, s, ")") >= open);
    return s;
}

test "names and numbers" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("v(out)", try closed(a, "v(out"));
    try std.testing.expectEqualStrings("i(x1.rinner)", try closed(a, "i(x1.rinner"));
    try std.testing.expectEqualStrings("0:v2", try closed(a, "0:v2"));
    try std.testing.expectEqual(@as(?f64, 1.0), number("0.1000000E+01"));
    try std.testing.expectEqual(@as(?f64, -3.007519e-4), number("-.3007519E-03"));
    try std.testing.expectEqual(@as(?f64, 1e-120), number("0.100000E-119"));
    try std.testing.expectEqual(@as(?f64, -3e105), number("-.300000E+106"));
    try std.testing.expectEqual(@as(?f64, 1e30), number("0.1000000E+31"));
    try std.testing.expectEqual(@as(?f64, null), number("   nan       "));
    try std.testing.expect(!sniff("Title: x\n"));
}
