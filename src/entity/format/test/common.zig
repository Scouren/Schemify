//! Seeded generators shared by the integration tests: a u64 seed -> values, ids, coordinates and
//! noisy re-spellings of canonical text, plus parse/write helpers and fixture reading. Every draw
//! is in this order, so the same seed yields the same bytes (pinned by generated.golden). Text goes
//! to the caller's arena.

// tidy: allow-file(allocation-in-loop) test generator: allocates into a per-seed arena
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const text = @import("../../text/text.zig");
const format = @import("../format.zig");

/// splitmix64, the test `Rng`.
pub const Rng = struct {
    state: u64,

    /// Starts from `seed`.
    pub fn init(seed: u64) Rng {
        return .{ .state = seed };
    }

    /// One splitmix64 step.
    pub fn next(r: *Rng) u64 {
        r.state +%= 0x9e37_79b9_7f4a_7c15;
        var z = r.state;
        z = (z ^ (z >> 30)) *% 0xbf58_476d_1ce4_e5b9;
        z = (z ^ (z >> 27)) *% 0x94d0_49bb_1331_11eb;
        return z ^ (z >> 31);
    }

    /// A draw in `0..n` (`n > 0`).
    pub fn below(r: *Rng, n: u64) u64 {
        assert(n > 0);
        return r.next() % n;
    }

    /// True with `percent`% probability.
    pub fn chance(r: *Rng, percent: u64) bool {
        return r.below(100) < percent;
    }

    /// One of `xs`, uniformly.
    pub fn word(r: *Rng, xs: []const []const u8) []const u8 {
        return xs[@intCast(r.below(xs.len))];
    }

    /// Fisher-Yates from the back.
    pub fn shuffle(r: *Rng, comptime T: type, xs: []T) void {
        var i = xs.len;
        while (i > 1) {
            i -= 1;
            const j: usize = @intCast(r.below(i + 1));
            std.mem.swap(T, &xs[i], &xs[j]);
        }
    }
};

/// Pieces that stress quoting: whitespace, quotes, escapes, controls, `#`/`|`, Unicode.
const FRAGMENTS = [_][]const u8{
    "a",      "W",   "1u",        "0.5",       "-3",   " ",     "  ", "\"", "\\", "\n", "\t",
    "#",      "|",
    "µ",
    "{name}", "x y", "\r",        "\x00",      "\x7f",
    "é",
    "=",      "(",   "nfet_01v8", "\u{1f600}", "\\n",  "u{41}",
};

/// A string set.
pub const Set = std.StringHashMapUnmanaged(void);

/// A value of 0-3 fragments (possibly empty).
pub fn value(ar: Allocator, rng: *Rng) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    const n = rng.below(4);
    for (0..n) |_| try out.appendSlice(ar, rng.word(&FRAGMENTS));
    return out.items;
}

/// A value distinct from earlier ones of the same set.
pub fn uniqueValue(ar: Allocator, rng: *Rng, used: *Set) ![]const u8 {
    while (true) { // bound: retries until an unused value (sets stay tiny)
        const v = try value(ar, rng);
        const s = try std.fmt.allocPrint(ar, "{s}{d}", .{ v, rng.below(1000) });
        const got = try used.getOrPut(ar, s);
        if (!got.found_existing) return s;
    }
}

fn replaceBreaks(ar: Allocator, v: []const u8) ![]u8 {
    const out = try ar.dupe(u8, v);
    for (out) |*c| if (c.* == '\n' or c.* == '\r') {
        c.* = '~';
    };
    return out;
}

/// Text for a verbatim line: anything but CR/LF.
pub fn verbatimLine(ar: Allocator, rng: *Rng) ![]const u8 {
    return replaceBreaks(ar, try value(ar, rng));
}

/// Text after `#`: no CR/LF, no trailing whitespace.
pub fn comment(ar: Allocator, rng: *Rng) ![]const u8 {
    return std.mem.trimEnd(u8, try replaceBreaks(ar, try value(ar, rng)), " \t");
}

const SetTaken = struct {
    used: *const Set,
    /// Whether `c` is in the set.
    pub fn isTaken(t: SetTaken, c: []const u8) bool {
        return t.used.contains(c);
    }
};

/// A fresh 6-char id not in `used`, added to it.
pub fn newId(ar: Allocator, rng: *Rng, used: *Set) ![]const u8 {
    var ids: format.IdRng = .init(rng.next());
    const id = format.freshId(&ids, SetTaken{ .used = used });
    const s = try ar.dupe(u8, &id.bytes);
    try used.put(ar, s, {});
    return s;
}

/// Milli-unit coordinate: mostly on a 10-unit grid, sometimes any i32.
pub fn coord(rng: *Rng) i32 {
    if (rng.chance(80)) return (@as(i32, @intCast(rng.below(200))) - 100) * 10_000;
    return @bitCast(@as(u32, @truncate(rng.next())));
}

/// One of the 8 orientations.
pub fn orient(rng: *Rng) format.Orient {
    return @fromBackingInt(@intCast(rng.below(8)));
}

/// One record chunk of canonical text: comments, the record line, indented lines.
pub const Chunk = struct { start: u32, end: u32 };

/// Canonical text split into chunks (lines without blank ones; `lines` holds them all).
pub const Chunks = struct {
    lines: []const []const u8,
    chunks: []const Chunk,

    /// The lines of chunk `i`.
    pub fn get(c: Chunks, i: usize) []const []const u8 {
        return c.lines[c.chunks[i].start..c.chunks[i].end];
    }
};

/// Splits canonical text into chunks (comments + record line + indented lines).
pub fn chunks(ar: Allocator, t: []const u8) !Chunks {
    var ls: std.ArrayList([]const u8) = .empty;
    var cs: std.ArrayList(Chunk) = .empty;
    var pending: u32 = 0;
    var it = text.lines.lines(t);
    while (it.next()) |line| {
        if (line.len == 0) continue;
        if (line[0] == ' ') {
            assert(cs.items.len > 0);
            try ls.append(ar, line);
            cs.items[cs.items.len - 1].end += 1;
            pending = @intCast(ls.items.len);
            continue;
        }
        try ls.append(ar, line);
        if (line[0] != '#') {
            try cs.append(ar, .{ .start = pending, .end = @intCast(ls.items.len) });
            pending = @intCast(ls.items.len);
        }
    }
    if (pending < ls.items.len) try cs.append(
        ar,
        .{ .start = pending, .end = @intCast(ls.items.len) },
    );
    return .{ .lines = ls.items, .chunks = cs.items };
}

/// The record word of a chunk (first non-comment line).
pub fn chunkWord(chunk: []const []const u8) []const u8 {
    for (chunk) |l| {
        if (l.len > 0 and l[0] == '#') continue;
        return l[0 .. std.mem.indexOfScalar(u8, l, ' ') orelse l.len];
    }
    return "";
}

/// Re-spaces record and attribute lines outside quotes, re-indents attributes, adds trailing
/// whitespace and switches some line ends to CRLF.
pub fn messy(ar: Allocator, rng: *Rng, t: []const u8) ![]const u8 {
    assert(t.len == 0 or t[t.len - 1] == '\n');
    var out: std.ArrayList(u8) = try .initCapacity(ar, t.len * 2);
    var it = text.lines.lines(t);
    while (it.next()) |line| {
        const indent = std.mem.startsWith(u8, line, "  ");
        const body = if (indent) line[2..] else line;
        if (body.len > 0 and body[0] == '|') {
            try out.appendSlice(ar, rng.word(&.{ "  ", "\t", "    " }));
            try out.appendSlice(ar, body);
        } else if ((line.len > 0 and line[0] == '#') or line.len == 0) {
            try out.appendSlice(ar, rng.word(&.{ "", "  " }));
            try out.appendSlice(ar, line);
            if (line.len > 0) try out.appendSlice(ar, rng.word(&.{ "", " ", "\t " }));
        } else {
            if (indent) try out.appendSlice(ar, rng.word(&.{ "  ", "\t", "      ", " \t" }));
            var quoted = false;
            var escaped = false;
            for (body) |c| {
                if (!quoted and c == ' ') {
                    try out.appendSlice(ar, rng.word(&.{ " ", "  ", "\t", " \t " }));
                    continue;
                }
                try out.append(ar, c);
                if (escaped) {
                    escaped = false;
                } else if (c == '\\') {
                    escaped = true;
                } else if (c == '"') {
                    quoted = !quoted;
                }
            }
            try out.appendSlice(ar, rng.word(&.{ "", " ", "\t" }));
        }
        try out.appendSlice(ar, rng.word(&.{ "\n", "\r\n" }));
        if (rng.chance(10)) try out.append(ar, '\n');
    }
    return out.items;
}

/// Parses `t`, failing the test with every diagnostic when it does not parse.
pub fn parsed(gpa: Allocator, t: []const u8) !format.Document {
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    defer diags.deinit(gpa);
    return format.parse(gpa, t, &diags) catch |e| {
        if (e == error.Invalid) {
            var buf: [4096]u8 = undefined;
            var w: std.Io.Writer = .fixed(&buf);
            format.formatAll(diags.items, &w) catch |we| std.debug.print("({t})\n", .{we});
            std.debug.print("{s}\n---\n{s}\n", .{ w.buffered(), t });
        }
        return e;
    };
}

/// Parses `t`; null when it does not parse.
pub fn tryParse(gpa: Allocator, t: []const u8) !?format.Document {
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    defer diags.deinit(gpa);
    return format.parse(gpa, t, &diags) catch |e| switch (e) {
        error.Invalid => null,
        error.OutOfMemory => e,
    };
}

/// Returns the canonical text of `doc` (in `ar`).
pub fn written(ar: Allocator, doc: *const format.Document) ![]const u8 {
    return format.write(ar, doc);
}

/// A merge result.
pub const Merged = struct { text: []const u8, conflicts: u32 };

/// `merge3` into a fresh buffer in `ar`.
pub fn merged(
    ar: Allocator,
    o: *const format.Document,
    a: *const format.Document,
    b: *const format.Document,
) !Merged {
    var out: std.ArrayList(u8) = .empty;
    const conflicts = try format.merge3(ar, o, a, b, &out);
    return .{ .text = out.items, .conflicts = conflicts };
}

/// Reads `tests/fixtures/format/<name>` (tests run from the repository root).
pub fn fixture(gpa: Allocator, name: []const u8) ![]u8 {
    var buf: [512]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, "tests/fixtures/format/{s}", .{name});
    return std.Io.Dir.cwd().readFileAlloc(std.testing.io, path, gpa, .limited(64 << 20));
}

/// One golden entry: `#<key> <len>\n<bytes>\n`.
pub const Entry = struct { key: []const u8, value: []const u8 };

/// Iterates the entries of a golden file.
pub const Golden = struct {
    rest: []const u8,

    /// The next entry, or null at the end.
    pub fn next(g: *Golden) ?Entry {
        if (g.rest.len == 0) return null;
        assert(g.rest[0] == '#');
        const nl = std.mem.indexOfScalar(u8, g.rest, '\n').?;
        const head = g.rest[1..nl];
        const sp = std.mem.lastIndexOfScalar(u8, head, ' ').?;
        const len = std.fmt.parseInt(usize, head[sp + 1 ..], 10) catch return null;
        const v = g.rest[nl + 1 ..][0..len];
        assert(g.rest[nl + 1 + len] == '\n');
        g.rest = g.rest[nl + 2 + len ..];
        return .{ .key = head[0..sp], .value = v };
    }
};
