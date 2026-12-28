//! What a Verilog-A or Verilog compiler says about a source, read from its log: each message with
//! its file and line. Two spellings, as the tools write them today:
//!
//! - OpenVAF and VerA: `error: <text>` (VerA: `error[E0314]: <text>`), then a line of its own with
//!   `--> <file>:<line>:<col>`. Their last line only counts the errors.
//! - Icarus: `<file>:<line>: error: <text>`, `<file>:<line>: syntax error`.
//!
//! Colour codes and other controls are dropped. Pure: a log in, messages out, none for a text that
//! is no such log. Every line is looked at once.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

/// How much it matters.
pub const Severity = enum { err, warning };

/// One message: `file` as the compiler named it, `col` 0 when it named none.
pub const Message = struct {
    severity: Severity,
    file: []const u8,
    line: u32,
    col: u32 = 0,
    text: []const u8,
};

/// Most messages read of one log.
const MESSAGES_MAX = 256;

// tidy: allow-fn(allocation-in-loop) a compiler's few lines, in the caller's arena
/// The messages of `log`, in its order, in `a`.
pub fn read(a: Allocator, log: []const u8) Allocator.Error![]const Message {
    var out: std.ArrayList(Message) = .empty;
    var said: ?struct { severity: Severity, text: []const u8 } = null; // waits for its place
    var lines = std.mem.splitScalar(u8, log, '\n');
    while (lines.next()) |raw| {
        if (out.items.len == MESSAGES_MAX) break;
        const l = std.mem.trim(u8, try plain(a, raw), " \t");
        if (headed(l)) |h| {
            said = .{ .severity = h[0], .text = h[1] };
        } else if (std.mem.startsWith(u8, l, "-->")) {
            const s = said orelse continue; // a second place of one message
            said = null;
            const at = place(std.mem.trim(u8, l["-->".len..], " ")) orelse continue;
            if (at.rest.len > 0) continue;
            try out.append(a, .{
                .severity = s.severity,
                .file = at.file,
                .line = at.line,
                .col = at.col,
                .text = s.text,
            });
        } else if (place(l)) |at| {
            if (at.col != 0 or !std.mem.startsWith(u8, at.rest, ": ")) continue;
            const h = headed(at.rest[2..]) orelse .{ .err, at.rest[2..] };
            const m: Message = .{ .severity = h[0], .file = at.file, .line = at.line, .text = h[1] };
            try out.append(a, m);
        }
    }
    assert(out.items.len <= MESSAGES_MAX);
    return out.items;
}

/// Whose log it is: a compiler's, or a simulator's that ran one, where only a message about a
/// Verilog-A or Verilog file is the compiler's.
pub const From = enum { compiler, simulator };

/// The first error of `log` as one line, `<file name>:<line>: <text>` and how many more there are;
/// null when the log names no place.
pub fn first(a: Allocator, log: []const u8, from: From) Allocator.Error!?[]const u8 {
    var one: ?Message = null;
    var more: usize = 0;
    for (try read(a, log)) |m| {
        if (m.severity != .err or (from == .simulator and !isSource(m.file))) continue;
        if (one == null) one = m else more += 1;
    }
    const m = one orelse return null;
    assert(m.line > 0);
    const name = std.fs.path.basename(m.file);
    if (more == 0) return try std.fmt.allocPrint(a, "{s}:{d}: {s}", .{ name, m.line, m.text });
    const args = .{ name, m.line, m.text, more };
    return try std.fmt.allocPrint(a, "{s}:{d}: {s} (and {d} more)", args);
}

/// The first line of a simulator's `log` that complains, and the indented one under it (what it
/// is about); null when none does. What comes later mostly follows from it.
pub fn complaint(a: Allocator, log: []const u8) Allocator.Error!?[]const u8 {
    const words = [_][]const u8{
        "error",    "fatal",     "can't find", "cannot", "could not", "unknown", "undefined",
        "singular", "too small",
    };
    var lines = std.mem.splitScalar(u8, log, '\n');
    while (lines.next()) |raw| {
        const l = std.mem.trim(u8, try plain(a, raw), " \t\r");
        const bad = for (words) |w| {
            if (std.ascii.findIgnoreCase(l, w) != null) break true;
        } else false;
        if (!bad or std.ascii.findIgnoreCase(l, "no error") != null) continue;
        const next = lines.peek() orelse return l;
        if (next.len == 0 or (next[0] != ' ' and next[0] != '\t')) return l;
        const under = std.mem.trim(u8, try plain(a, next), " \t\r");
        return try std.fmt.allocPrint(a, "{s} {s}", .{ l, under });
    }
    return null;
}

test "a simulator's first complaint is its reason, with the line it is about" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const ngspice = "Note: No compatibility mode selected!\n" ++
        "warning, can't find model 'nch' from line\n    mm2 d g 0 0 nch w=1u l=1u\n" ++
        "Error on line 4 or its substitute:\nError: circuit not parsed.\n" ++
        "Note: no resource usage information for 'time',\n\tor no active circuit available\n";
    const want = "warning, can't find model 'nch' from line mm2 d g 0 0 nch w=1u l=1u";
    try std.testing.expectEqualStrings(want, (try complaint(a, ngspice)).?);
    try std.testing.expectEqual(null, try complaint(a, "Circuit: x\n0 errors? no errors\n"));
}

fn isSource(file: []const u8) bool {
    const ext = std.fs.path.extension(file);
    return for ([_][]const u8{ ".va", ".vams", ".v", ".sv", ".vh", ".svh" }) |x| {
        if (std.ascii.eqlIgnoreCase(x, ext)) break true;
    } else false;
}

/// `error: <text>`, `error[<code>]: <text>` and the same with `warning`.
fn headed(l: []const u8) ?struct { Severity, []const u8 } {
    for ([_]struct { []const u8, Severity }{ .{ "error", .err }, .{ "warning", .warning } }) |w| {
        if (!std.mem.startsWith(u8, l, w[0])) continue;
        var rest = l[w[0].len..];
        if (std.mem.startsWith(u8, rest, "[")) {
            rest = rest[(std.mem.indexOfScalar(u8, rest, ']') orelse return null) + 1 ..];
        }
        if (!std.mem.startsWith(u8, rest, ": ") or rest.len == 2) return null;
        return .{ w[1], rest[2..] };
    }
    return null;
}

const Place = struct { file: []const u8, line: u32, col: u32, rest: []const u8 };

/// `<file>:<line>` or `<file>:<line>:<col>` at the start of `l`, and what follows. A file name may
/// hold a colon itself (`C:\x.va`): the first one with a line number behind it counts.
fn place(l: []const u8) ?Place {
    var from: usize = 1;
    while (std.mem.indexOfScalarPos(u8, l, @min(from, l.len), ':')) |colon| : (from = colon + 1) {
        const line, const n = number(l[colon + 1 ..]) orelse continue;
        if (line == 0) continue;
        var end = colon + 1 + n;
        var col: u32 = 0;
        if (end < l.len and l[end] == ':') if (number(l[end + 1 ..])) |c| {
            col = c[0];
            end += 1 + c[1];
        };
        assert(end <= l.len);
        return .{ .file = l[0..colon], .line = line, .col = col, .rest = l[end..] };
    }
    return null;
}

/// The number `s` starts with, and its digits.
fn number(s: []const u8) ?struct { u32, usize } {
    var n: usize = 0;
    while (n < s.len and std.ascii.isDigit(s[n])) n += 1;
    if (n == 0) return null;
    return .{ std.fmt.parseInt(u32, s[0..n], 10) catch return null, n };
}

/// `l` without escape sequences (`ESC [ … letter`) and other controls, in `a`.
fn plain(a: Allocator, l: []const u8) Allocator.Error![]const u8 {
    const out = try a.alloc(u8, l.len);
    var n: usize = 0;
    var i: usize = 0;
    while (i < l.len) : (i += 1) {
        if (l[i] == 0x1b and i + 1 < l.len and l[i + 1] == '[') {
            i += 2;
            while (i < l.len and !std.ascii.isAlphabetic(l[i])) i += 1;
        } else if (l[i] == '\t' or !std.ascii.isControl(l[i])) {
            out[n] = l[i];
            n += 1;
        }
    }
    assert(n <= l.len);
    return out[0..n];
}

const t = std.testing;

fn fixture(a: Allocator, name: []const u8) ![]const u8 {
    const path = try std.fmt.allocPrint(a, "tests/fixtures/run/compilers/{s}.log", .{name});
    return std.Io.Dir.cwd().readFileAlloc(t.io, path, a, .limited(1 << 20));
}

test "recorded logs: OpenVAF, VerA and Icarus name the line of each error" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const Want = struct { []const u8, []const struct { u32, u32, []const u8 }, []const u8 };
    const token = "unexpected token 'end'; expected ';'";
    const bind = "Unable to bind wire/reg/memory ";
    for ([_]Want{
        .{
            "openvaf",
            &.{ .{ 9, 3, token }, .{ 7, 20, "'gmm' was not found in the current scope" } },
            "bad.va:9: " ++ token ++ " (and 1 more)",
        },
        .{
            "vera",
            &.{.{ 7, 20, "unknown identifier: `gmm`" }},
            "bad2.va:7: unknown identifier: `gmm`",
        },
        .{
            "icarus",
            &.{
                .{ 3, 0, bind ++ "`b' in `d'" }, .{ 3, 0, "Unable to elaborate r-value: ~(b)" },
                .{ 4, 0, bind ++ "`c' in `d'" }, .{ 4, 0, "Unable to elaborate r-value: c" },
            },
            "e.v:3: " ++ bind ++ "`b' in `d' (and 3 more)",
        },
        .{ "icarus_syntax", &.{.{ 3, 0, "syntax error" }}, "d.v:3: syntax error" },
    }) |w| {
        const log = try fixture(a, w[0]);
        const got = try read(a, log);
        try t.expectEqual(w[1].len, got.len);
        for (w[1], got) |x, g| {
            try t.expectEqual(x[0], g.line);
            try t.expectEqual(x[1], g.col);
            try t.expectEqualStrings(x[2], g.text);
            try t.expectEqual(Severity.err, g.severity);
        }
        try t.expectEqualStrings(w[2], (try first(a, log, .compiler)).?);
    }
}

test "warnings are no reason, a Windows path keeps its colon, and any other text has none" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const win = "warning: w\n --> C:\\p\\m.va:2:1\nerror: e\n --> C:\\p\\m.va:3:4\n";
    const got = try read(a, win);
    try t.expectEqual(@as(usize, 2), got.len);
    try t.expectEqual(Severity.warning, got[0].severity);
    try t.expectEqualStrings("C:\\p\\m.va", got[1].file);
    const one = "error: e\n --> m.va:3:4\n";
    try t.expectEqualStrings("m.va:3: e", (try first(a, one, .simulator)).?);
    // A simulator's own lines are not a compiler's.
    const other = "Error: netlist.cir:3: no such node\nx.lib:7: error: no section\n";
    try t.expectEqual(null, try first(a, other, .simulator));
    for ([_][]const u8{
        "",             "Segmentation fault",       "error: could not compile `x.va`",
        "--> a.va:1:1", "\x1b[",                    "error: x\n --> nowhere",
        "a.va:0: x",    "a.va:99999999999: x",      "warning: only\n --> a.va:1:1",
        ":1: x",        "12:30: the time of a log", "error[",
    }) |none| {
        try t.expectEqual(null, try first(a, none, .simulator));
    }
    const long: [1 << 16]u8 = @splat(':');
    try t.expectEqual(null, try first(a, &long, .compiler));
}
