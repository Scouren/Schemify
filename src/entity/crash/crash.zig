//! The pure half of local crash reports: the scrubber and the report text. The scrubber keeps what
//! locates a bug in Schemify's own code and drops what could be the user's or a kit's: paths
//! outside the binary's sources become `<path>`, design and kit file names `<file>`, quoted text
//! `<text>`, `name=value` values `<value>`, SPICE-looking lines `<kit text>`. One line in gives one
//! line out.
//!
//! Byte for byte the rules (whitespace is Rust's Unicode `char::is_whitespace`), plus one Zig rule:
//! a `.zig` source location is kept from its `src/` or `lib/std/` segment on. Text that is not
//! UTF-8 is scrubbed byte-wise, never refused.

const std = @import("std");
const assert = std.debug.assert;
const builtin = @import("builtin");
const Writer = std.Io.Writer;
const text = @import("../text/text.zig");

/// Bytes kept of one line (cut on a UTF-8 boundary).
pub const LINE_MAX = 300;
/// Lines kept of the panic message.
const MESSAGE_LINES_MAX = 32;
/// Lines kept of the backtrace.
const BACKTRACE_LINES_MAX = 256;
/// Extensions of design, kit and data files: a bare name with one is the user's (`<file>`).
const USER_EXTENSIONS = [30][]const u8{
    "shprim", "shcomp", "shbench", "project", "lock", "config", "journal", "techmap", "sch",
    "sym",    "sp",     "spi",     "spice",   "cir",  "net",    "lib",     "scs",     "va",
    "vams",   "v",      "sv",      "lua",     "raw",  "lic",    "csv",     "json",    "toml",
    "gds",    "oas",    "txt",
};

/// The OS and architecture words of the report (Rust's `consts::OS`, `consts::ARCH` for the
/// tier-1 targets).
pub const os = @tagName(builtin.os.tag);
pub const arch = @tagName(builtin.cpu.arch);

/// Writes `body` with user and kit data replaced, line by line (Rust's `str::lines`), each
/// line followed by `\n`. `home` (when longer than one byte) is replaced wherever it appears.
pub fn scrub(w: *Writer, body: []const u8, home: ?[]const u8) Writer.Error!void {
    var it = text.lines.lines(body);
    var n: u32 = 0;
    while (it.next()) |line| : (n += 1) {
        try scrubLine(w, line, home);
        try w.writeByte('\n');
    }
    assert(n <= body.len);
    assert(body.len == 0 or n > 0);
}

/// What one report says.
pub const Panic = struct {
    /// The binary's name: one word, no newline.
    app: []const u8,
    /// The build's version (`update.running`).
    version: []const u8,
    /// `file:line:col`, or empty.
    location: []const u8,
    message: []const u8,
    backtrace: []const u8,
    /// The user's home directory, replaced wherever it appears.
    home: ?[]const u8,
};

/// The report file's text: format line, app, version, OS, the panic's location and message
/// (at most 32 lines) and the backtrace (at most 256 lines), all scrubbed.
pub fn report(w: *Writer, p: Panic) Writer.Error!void {
    assert(p.app.len > 0);
    assert(std.mem.indexOfScalar(u8, p.app, '\n') == null);
    assert(p.version.len > 0);
    try w.print("schemify-crash 1\napp {s} {s}\nos {s} {s}\nat ", .{ p.app, p.version, os, arch });
    var loc = text.lines.lines(p.location);
    try scrub(w, loc.next() orelse "unknown", p.home);
    try w.writeAll("message\n");
    try indent(w, p.message, MESSAGE_LINES_MAX, p.home);
    try w.writeAll("backtrace\n");
    try indent(w, p.backtrace, BACKTRACE_LINES_MAX, p.home);
}

/// Rust's `char::is_whitespace` at `s[i]`: the byte length of the whitespace character
/// there, else 0. A byte that does not start valid UTF-8 is not whitespace.
fn whitespaceLen(s: []const u8, i: usize) u3 {
    assert(i < s.len);
    const n = std.unicode.utf8ByteSequenceLength(s[i]) catch return 0;
    if (i + n > s.len) return 0;
    const c = std.unicode.utf8Decode(s[i..][0..n]) catch return 0;
    assert(n <= 4);
    return if (text.unicode.isWhitespace(c)) n else 0;
}

// ---- private ----

/// `body`'s first `max` lines, each scrubbed and indented by two spaces.
fn indent(w: *Writer, body: []const u8, max: u32, home: ?[]const u8) Writer.Error!void {
    assert(max > 0);
    var it = text.lines.lines(body);
    var n: u32 = 0;
    while (n < max) : (n += 1) {
        const line = it.next() orelse break;
        var buf: [LINE_MAX * 16]u8 = undefined;
        var one: Writer = .fixed(&buf);
        // tidy: allow(swallowed-error) `buf` holds 16 bytes per input byte, more than 7 needed
        scrubLine(&one, chopCr(line), home) catch unreachable;
        try w.writeAll("  ");
        try w.writeAll(chopCr(one.buffered()));
        try w.writeByte('\n');
    }
    assert(n <= max);
}

fn chopCr(s: []const u8) []const u8 {
    return if (std.mem.endsWith(u8, s, "\r")) s[0 .. s.len - 1] else s;
}

/// One line (no `\n`) scrubbed: at most `LINE_MAX` input bytes; each gives at most 7 output
/// bytes (an unclosed `"` is `"<text>`), plus the `<path>`s of `home`.
fn scrubLine(w: *Writer, full: []const u8, home: ?[]const u8) Writer.Error!void {
    assert(std.mem.indexOfScalar(u8, full, '\n') == null);
    var end = @min(full.len, LINE_MAX);
    // Bounded: at most three continuation bytes are stepped over.
    while (end < full.len and end > 0 and full[end] & 0xc0 == 0x80) end -= 1;
    const cut = full[0..end];
    if (kitLine(cut)) return w.writeAll("<kit text>");
    var homed: [LINE_MAX * 6]u8 = undefined;
    const line = replaceHome(cut, home, &homed);
    var i: usize = 0;
    // Bounded by the line: each pass consumes at least one byte.
    while (i < line.len) {
        const c = line[i];
        if (c == '"' or c == '`') {
            i = try quoted(w, line, i);
            continue;
        }
        const len = tokenLen(line[i..]);
        if (len == 0) {
            const n = std.unicode.utf8ByteSequenceLength(c) catch 1;
            const step = @min(n, line.len - i);
            try w.writeAll(line[i..][0..step]);
            i += step;
            continue;
        }
        try token(w, line[i..][0..len]);
        i += len;
    }
    assert(i == line.len);
}

/// Writes the quoted span opening at `line[at]` and returns the index after it.
fn quoted(w: *Writer, line: []const u8, at: usize) Writer.Error!usize {
    const q = line[at];
    assert(q == '"' or q == '`');
    const close = std.mem.indexOfScalarPos(u8, line, at + 1, q);
    const inner = line[at + 1 .. close orelse line.len];
    const kept = [_][]const u8{ "None", "Some", "Ok", "Err" };
    var keep = q == '`' and std.mem.indexOf(u8, inner, "::") != null;
    for (kept) |k| keep = keep or (q == '`' and std.mem.eql(u8, inner, k));
    try w.writeByte(q);
    try w.writeAll(if (keep) inner else "<text>");
    if (close != null) try w.writeByte(q);
    const next = if (close) |k| k + 1 else line.len;
    assert(next > at);
    return next;
}

/// Bytes up to the first whitespace or ``"`()[]{},;`` character.
fn tokenLen(s: []const u8) usize {
    assert(s.len > 0);
    var i: usize = 0;
    // Bounded by `s`: each pass steps one byte.
    while (i < s.len) : (i += 1) {
        if (std.mem.indexOfScalar(u8, "\"`()[]{},;", s[i]) != null) break;
        if (whitespaceLen(s, i) > 0) break;
    }
    assert(i <= s.len);
    return i;
}

fn replaceHome(line: []const u8, home: ?[]const u8, buf: []u8) []const u8 {
    assert(line.len <= LINE_MAX);
    const h = home orelse return line;
    if (h.len <= 1) return line;
    var n: usize = 0;
    var i: usize = 0;
    // Bounded by the line: each pass consumes one byte or one `home`.
    while (i < line.len) {
        if (std.mem.startsWith(u8, line[i..], h)) {
            @memcpy(buf[n..][0..6], "<path>");
            n += 6;
            i += h.len;
        } else {
            buf[n] = line[i];
            n += 1;
            i += 1;
        }
    }
    assert(n <= buf.len);
    return buf[0..n];
}

/// A SPICE or Spectre card, continuation or comment: kit model text, never kept.
// ponytail: keyword heuristics; a kit line without a dot card or a keyword passes, but its
// `name=value` parameters are still scrubbed by `token`.
fn kitLine(line: []const u8) bool {
    assert(line.len <= LINE_MAX);
    var i: usize = 0;
    // Bounded by the line: each pass steps over one whitespace character.
    while (i < line.len) {
        const n = whitespaceLen(line, i);
        if (n == 0) break;
        i += n;
    }
    const t = line[i..];
    if (t.len == 0) return false;
    if (t[0] == '+' or t[0] == '*') return true;
    if (t[0] == '.' and t.len > 1 and std.ascii.isAlphabetic(t[1])) return true;
    const spectre = [_][]const u8{
        "model ", "subckt ", "parameters ", "include ", "simulator ", "section ",
    };
    for (spectre) |k| if (std.ascii.startsWithIgnoreCase(t, k)) return true;
    const inline_ = [_][]const u8{
        ".model", ".subckt", ".lib ", ".include", ".inc ", ".param", ".ends",
    };
    for (inline_) |k| if (std.ascii.findIgnoreCase(t, k) != null) return true;
    assert(t.len > 0);
    return false;
}

/// One whitespace-free token: kept, or replaced by what it could leak.
fn token(w: *Writer, t: []const u8) Writer.Error!void {
    assert(std.mem.indexOfAny(u8, t, " \t\n") == null);
    assert(t.len > 0);
    if (std.mem.indexOfAny(u8, t, "/\\") != null) {
        var buf: [LINE_MAX]u8 = undefined;
        return w.writeAll(sourceLocation(t, &buf) orelse "<path>");
    }
    if (t[0] == '~') return w.writeAll("<path>");
    if (std.mem.indexOfScalar(u8, t, '=')) |eq| {
        const name = t[0..eq];
        const value = t[eq + 1 ..];
        const named = name.len > 0 and (std.ascii.isAlphabetic(name[0]) or name[0] == '_');
        if (value.len > 0 and value[0] != '=' and named) return w.print("{s}=<value>", .{name});
    }
    const bare = std.mem.trimEnd(u8, t, ":.!?");
    if (std.mem.lastIndexOfScalar(u8, bare, '.')) |dot| {
        const ext = bare[dot + 1 ..];
        if (dot > 0 and userExtension(ext)) return w.writeAll("<file>");
    }
    return w.writeAll(t);
}

fn userExtension(ext: []const u8) bool {
    assert(USER_EXTENSIONS.len == 30);
    for (USER_EXTENSIONS) |e| if (std.ascii.eqlIgnoreCase(ext, e)) return true;
    return false;
}

/// A path into source the binary was built from, cut to its relative part (in `buf`): Schemify's
/// own, the standard library's (`/rustc/<hash>/library/…`), a registry crate's
/// (`…/registry/src/<index>/…`), or a `.zig` file from its `src/` or `lib/std/` segment. Anything
/// else is null.
fn sourceLocation(raw: []const u8, buf: *[LINE_MAX]u8) ?[]const u8 {
    assert(raw.len <= LINE_MAX);
    const t = buf[0..raw.len];
    for (raw, t) |c, *o| o.* = if (c == '\\') '/' else c;
    if (std.mem.indexOf(u8, t, "/rustc/")) |i| {
        const rest = t[i + "/rustc/".len ..];
        const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return null;
        const rel = rest[slash + 1 ..];
        if (!std.mem.startsWith(u8, rel, "library/")) return null;
        return sourceFile(rel, ".rs");
    }
    if (std.mem.indexOf(u8, t, "/registry/src/")) |i| {
        const rest = t[i + "/registry/src/".len ..];
        const slash = std.mem.indexOfScalar(u8, rest, '/') orelse return null;
        return sourceFile(rest[slash + 1 ..], ".rs");
    }
    if (std.mem.startsWith(u8, t, "./")) return sourceFile(t[2..], ".rs");
    if (segment(t, "crates/")) |at| return sourceFile(t[at..], ".rs");
    for ([_][]const u8{ "src/", "lib/std/" }) |seg| {
        if (segment(t, seg)) |at| if (sourceFile(t[at..], ".zig")) |kept| return kept;
    }
    return null;
}

/// The first `seg` at the start of `t` or after a `/`.
fn segment(t: []const u8, seg: []const u8) ?usize {
    assert(seg[seg.len - 1] == '/');
    assert(seg.len > 0);
    var from: usize = 0;
    // Bounded by `t`: each pass moves past one match.
    while (std.mem.indexOfPos(u8, t, from, seg)) |i| {
        if (i == 0 or t[i - 1] == '/') return i;
        from = i + seg.len;
    }
    return null;
}

/// `rel` when it is a clean `ext` file (`[A-Za-z0-9/_.-]`, no `..`) followed only by digits
/// and colons.
fn sourceFile(rel: []const u8, comptime ext: []const u8) ?[]const u8 {
    assert(rel.len <= LINE_MAX);
    const file = rel[0 .. std.mem.indexOfScalar(u8, rel, ':') orelse rel.len];
    const tail = rel[file.len..];
    if (!std.mem.endsWith(u8, file, ext)) return null;
    if (std.mem.indexOf(u8, file, "..") != null) return null;
    for (file) |b| {
        const ok = std.ascii.isAlphanumeric(b) or std.mem.indexOfScalar(u8, "/_-.", b) != null;
        if (!ok) return null;
    }
    for (tail) |b| if (!std.ascii.isDigit(b) and b != ':') return null;
    assert(file.len >= ext.len);
    return rel;
}
