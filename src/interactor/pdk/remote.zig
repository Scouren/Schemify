//! Remote PDKs over ssh, the pure parts: the committed `pdks.remote` records and their grammar, the
//! trust list, the exact argv of every scan step, and the readers of `pdk-scan` output and of the
//! fallback script's frames.
//!
//! The kit never leaves its host: scan output stays in memory, only the cells a scan
//! returns are written (by `scan.zig`), and no message quotes scan bytes beyond the scan's
//! own error text. Every text and row lives in the caller's arena.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const text = @import("../../abi/abi.zig").text;
const recipe_mod = @import("recipe.zig");
const Res = @import("../platform/platform.zig").Res;

/// The committed remote configuration, at the project root.
pub const REMOTES = "pdks.remote";
/// The destinations this user trusts, in the user state directory (never in a project).
pub const TRUSTED = "pdk-trusted";
/// Where each remote family's scanned cells are cached.
pub const CACHE = ".schemify/pdk-manager/remote";
/// Most records `pdks.remote` holds.
pub const REMOTES_MAX = 64;
/// Most bytes of a destination or a models path.
pub const DEST_MAX = 1024;
/// Most fetch rounds of the fallback (the scanner's include depth).
pub const ROUNDS_MAX = 16;
/// Most files the fallback fetches, and most cells a scan returns.
pub const FILES_MAX = 4096;
/// Bytes of quoted paths one fetch round passes.
pub const ARGV_PATHS_MAX = 6 << 10;
/// Most bytes of frames the fallback holds in memory.
pub const FRAMES_MAX = 64 << 20;
/// The model dialects `pdk-scan` reads.
pub const DIALECTS = [_][]const u8{ "spice", "hspice", "spectre" };

/// One `remote <family> <dest> models <relpath> dialect <d> [section <s>]` record.
pub const Remote = struct {
    /// `[a-z][a-z0-9_]{0,31}`, never a built-in family.
    family: []const u8,
    /// `[user@]host:/path` (`destRefusal`).
    dest: []const u8,
    /// The corner library, relative to the destination's path.
    models: []const u8,
    /// One of `DIALECTS`.
    dialect: []const u8,
    /// The models file's section, if it has sections.
    section: ?[]const u8 = null,

    /// `[user@]host`: the ssh destination. The record must be validated.
    pub fn host(r: *const Remote) []const u8 {
        const at = std.mem.indexOfScalar(u8, r.dest, ':').?;
        return r.dest[0..at];
    }

    /// The kit's absolute path on the host.
    pub fn root(r: *const Remote) []const u8 {
        const at = std.mem.indexOfScalar(u8, r.dest, ':').?;
        assert(r.dest[at + 1] == '/');
        return r.dest[at + 1 ..];
    }

    /// The corner library's absolute path on the host.
    pub fn entry(r: *const Remote, a: Allocator) Allocator.Error![]const u8 {
        return std.fmt.allocPrint(a, "{s}/{s}", .{ r.root(), r.models });
    }
};

/// One cell file of a scan.
pub const File = struct { name: []const u8, bytes: []const u8 };

/// One `pdk-scan` result (protocol 1).
pub const Scan = struct {
    /// The kit's version, 16 hex digits.
    version: []const u8 = "",
    /// `<cell>.shprim` files.
    files: std.ArrayList(File) = .empty,
    /// How many `issue` lines it printed (their text is scan data, never shown).
    issues: u32 = 0,
    /// The files a `--stdin` scan still needs (absolute paths on the host).
    needs: std.ArrayList([]const u8) = .empty,
};

/// The constant ssh options; nothing from the project is ever added.
pub const SSH = [_][]const u8{
    "ssh", "-T",                     "-x", "-a",
    "-o",  "BatchMode=yes",          "-o", "ConnectTimeout=10",
    "-o",  "ServerAliveInterval=15", "-o", "ServerAliveCountMax=2",
    "-o",  "ForwardAgent=no",        "-o", "ClearAllForwardings=yes",
    "-o",  "PermitLocalCommand=no",  "-o", "StrictHostKeyChecking=yes",
};

/// `.schemify/pdk-manager/remote/<family>`.
pub fn cacheDir(a: Allocator, family: []const u8) Allocator.Error![]const u8 {
    assert(validFamily(family));
    return std.fmt.allocPrint(a, CACHE ++ "/{s}", .{family});
}

/// Whether `f` may name a remote family: `[a-z][a-z0-9_]{0,31}`.
pub fn validFamily(f: []const u8) bool {
    if (f.len < 1 or f.len > 32 or !std.ascii.isLower(f[0])) return false;
    for (f) |c| if (!std.ascii.isLower(c) and !std.ascii.isDigit(c) and c != '_') return false;
    return true;
}

fn userOk(u: []const u8) bool {
    if (u.len < 1 or u.len > 32) return false;
    if (!std.ascii.isLower(u[0]) and u[0] != '_') return false;
    for (u) |c| if (!std.ascii.isLower(c) and !std.ascii.isDigit(c) and
        std.mem.indexOfScalar(u8, "._-", c) == null) return false;
    return true;
}

fn hostOk(h: []const u8) bool {
    if (h.len < 1 or h.len > 253 or !std.ascii.isAlphanumeric(h[0])) return false;
    for (h) |c| if (!std.ascii.isAlphanumeric(c) and c != '.' and c != '-') return false;
    return true;
}

/// Why `dest` is not `[user@]host:/path`, or null.
pub fn destRefusal(dest: []const u8) ?[]const u8 {
    const colon = std.mem.indexOfScalar(u8, dest, ':');
    const login = if (colon) |c| dest[0..c] else dest;
    const path = if (colon) |c| dest[c + 1 ..] else "";
    const at = std.mem.indexOfScalar(u8, login, '@');
    const user: ?[]const u8 = if (at) |i| login[0..i] else null;
    const host = if (at) |i| login[i + 1 ..] else login;
    if (dest.len > DEST_MAX) return "a destination is at most 1024 bytes";
    if (user != null and !userOk(user.?)) return "the user is [a-z_][a-z0-9._-]{0,31}";
    if (!hostOk(host))
        return "the host is a name or an ~/.ssh/config alias ([A-Za-z0-9][A-Za-z0-9.-]*)";
    if (!absOk(path)) return "the path is absolute, of [A-Za-z0-9._+-] segments, never . or ..";
    return null;
}

/// Why `r` cannot be a record, or null (the grammar of every field), in `a`.
pub fn remoteRefusal(a: Allocator, r: *const Remote) Allocator.Error!?[]const u8 {
    if (!validFamily(r.family)) return "a remote family is [a-z][a-z0-9_]{0,31}";
    if (recipe_mod.recipe(r.family) != null)
        return try std.fmt.allocPrint(a, "`{s}` is a built-in family", .{r.family});
    if (destRefusal(r.dest)) |why| return try std.fmt.allocPrint(a, "`{s}`: {s}", .{ r.dest, why });
    if (!relOk(r.models)) return try std.fmt.allocPrint(
        a,
        "models `{s}`: a relative path of [A-Za-z0-9._+-] segments",
        .{r.models},
    );
    if (!recipe_mod.contains(&DIALECTS, r.dialect))
        return try std.fmt.allocPrint(a, "dialect `{s}`: spice, hspice or spectre", .{r.dialect});
    if (r.section) |s| if (s.len > 64 or !segOk(s)) return "a section is a [A-Za-z0-9._+-] word";
    return null;
}

/// Whether `r` passes `remoteRefusal` (no allocation: the refusal texts are not built).
pub fn valid(r: *const Remote) bool {
    var buf: [2 * DEST_MAX + 128]u8 = undefined;
    var fba = std.heap.FixedBufferAllocator.init(&buf);
    const why = remoteRefusal(fba.allocator(), r) catch return false;
    return why == null;
}

/// Parses `pdks.remote` (blank lines and `#` comments skipped). Strict: one bad record
/// refuses the whole file (`pdks.remote line <n>: <why>`).
pub fn parseRemotes(a: Allocator, src: []const u8) Allocator.Error!Res([]const Remote) {
    var rows: std.ArrayList(Remote) = .empty;
    var it = text.RustLines{ .rest = src };
    var n: usize = 0;
    while (it.next()) |ln| {
        n += 1;
        var w: [10][]const u8 = undefined;
        var count: usize = 0;
        var words = std.mem.tokenizeAny(u8, ln, " \t\r\x0b\x0c");
        while (words.next()) |x| : (count += 1) if (count < w.len) {
            w[count] = x;
        };
        if (count == 0 or w[0][0] == '#') continue;
        const shape = (count == 7 or (count == 9 and std.mem.eql(u8, w[7], "section"))) and
            std.mem.eql(u8, w[0], "remote") and std.mem.eql(u8, w[3], "models") and
            std.mem.eql(u8, w[5], "dialect");
        const why: ?[]const u8 = blk: {
            if (!shape) break :blk "expected remote <family> <dest> models <path> dialect <d> " ++
                "[section <s>]";
            const r: Remote = .{
                .family = w[1],
                .dest = w[2],
                .models = w[4],
                .dialect = w[6],
                .section = if (count == 9) w[8] else null,
            };
            if (try remoteRefusal(a, &r)) |e| break :blk e;
            for (rows.items) |x| if (std.mem.eql(u8, x.family, r.family))
                break :blk try std.fmt.allocPrint(a, "`{s}` is listed twice", .{r.family});
            if (rows.items.len >= REMOTES_MAX) break :blk "more than 64 records";
            try rows.append(a, r);
            break :blk null;
        };
        if (why) |e| return .{
            .err = try std.fmt.allocPrint(a, REMOTES ++ " line {d}: {s}", .{ n, e }),
        };
    }
    assert(rows.items.len <= REMOTES_MAX);
    return .{ .ok = rows.items };
}

/// Writes `pdks.remote`: a comment naming the record, then one record per family.
pub fn writeRemotes(a: Allocator, rows: []const Remote) Allocator.Error![]const u8 {
    var t: std.ArrayList(u8) = .empty;
    try t.appendSlice(a, "# remote <family> <[user@]host:/path> models <path> dialect " ++
        "<spice|hspice|spectre> [section <s>]\n");
    for (rows) |r| {
        assert(valid(&r));
        try t.print(
            a,
            "remote {s} {s} models {s} dialect {s}",
            .{ r.family, r.dest, r.models, r.dialect },
        );
        if (r.section) |s| try t.print(a, " section {s}", .{s});
        try t.append(a, '\n');
    }
    assert(t.items[t.items.len - 1] == '\n');
    return t.items;
}

/// The trusted destinations, once each (lines that are not destinations are skipped);
/// at most `REMOTES_MAX * 4` lines read.
pub fn parseTrusted(a: Allocator, src: []const u8) Allocator.Error![]const []const u8 {
    var v: std.ArrayList([]const u8) = .empty;
    var it = text.RustLines{ .rest = src };
    var n: usize = 0;
    while (it.next()) |ln| : (n += 1) {
        if (n >= REMOTES_MAX * 4) break;
        const d = std.mem.trim(u8, ln, " \t\r\x0b\x0c");
        if (destRefusal(d) == null and !recipe_mod.contains(v.items, d)) try v.append(a, d);
    }
    assert(v.items.len <= REMOTES_MAX * 4);
    return v.items;
}

/// Writes the trusted list, once each, in order.
pub fn writeTrusted(a: Allocator, dests: []const []const u8) Allocator.Error![]const u8 {
    var t: std.ArrayList(u8) = .empty;
    for (dests, 0..) |d, i| if (!recipe_mod.contains(dests[0..i], d)) {
        try t.appendSlice(a, d);
        try t.append(a, '\n');
    };
    assert(t.items.len == 0 or t.items[t.items.len - 1] == '\n');
    return t.items;
}

/// The agent probe: `ssh … -- <host> schemify-interop pdk-scan --protocol`.
pub fn probeArgv(a: Allocator, r: *const Remote) Allocator.Error![]const []const u8 {
    return sshArgv(a, r, &.{ "schemify-interop", "pdk-scan", "--protocol" });
}

/// Agent mode: `ssh … -- <host> schemify-interop pdk-scan --root '<path>' --entry
/// '<models>' --dialect '<d>' [--section '<s>'] --lib '<family>'`.
pub fn agentArgv(a: Allocator, r: *const Remote) Allocator.Error![]const []const u8 {
    assert(valid(r));
    var w: std.ArrayList([]const u8) = .empty;
    try w.appendSlice(a, &.{ "schemify-interop", "pdk-scan", "--root", try quote(a, r.root()) });
    try w.appendSlice(
        a,
        &.{ "--entry", try quote(a, r.models), "--dialect", try quote(a, r.dialect) },
    );
    if (r.section) |s| try w.appendSlice(a, &.{ "--section", try quote(a, s) });
    try w.appendSlice(a, &.{ "--lib", try quote(a, r.family) });
    return sshArgv(a, r, w.items);
}

/// A fallback round: `ssh … -- <host> sh -s -- '<path>'…`, the script on stdin.
pub fn framesArgv(
    a: Allocator,
    r: *const Remote,
    paths: []const []const u8,
) Allocator.Error![]const []const u8 {
    assert(paths.len > 0);
    var w: std.ArrayList([]const u8) = .empty;
    try w.appendSlice(a, &.{ "sh", "-s", "--" });
    for (paths) |p| {
        assert(absOk(p));
        try w.append(a, try quote(a, p));
    }
    return sshArgv(a, r, w.items);
}

/// A `pdkscan <v>` line's version word and what follows it.
pub const Protocol = struct { version: []const u8, rest: []const u8 };

/// The first `pdkscan <v>` line (output before it, a login banner, is skipped).
pub fn protocol(out: []const u8) ?Protocol {
    var rest = out;
    while (line(&rest)) |l| {
        if (std.mem.startsWith(u8, l, "pdkscan ")) return .{ .version = l[8..], .rest = rest };
    }
    return null;
}

/// Reads `pdk-scan` output (protocol 1). Messages never quote scan bytes beyond the scan's
/// own error text (≤ 160 chars).
pub fn parseScan(a: Allocator, out: []const u8) Allocator.Error!Res(Scan) {
    const p = protocol(out) orelse return .{ .err = "no pdk-scan output" };
    if (!std.mem.eql(u8, p.version, "1"))
        return .{ .err = "another pdk-scan protocol: update schemify-interop" };
    var rest = p.rest;
    var s: Scan = .{};
    while (true) { // until `end`: each turn consumes a line of the bounded output

        const l = line(&rest) orelse return .{ .err = "truncated pdk-scan output" };
        if (!std.unicode.utf8ValidateSlice(l)) return .{ .err = "pdk-scan: a record is not UTF-8" };
        const sp = std.mem.indexOfScalar(u8, l, ' ');
        const word = if (sp) |i| l[0..i] else l;
        const arg = if (sp) |i| l[i + 1 ..] else "";
        if (word.len == 0) continue;
        if (std.mem.eql(u8, word, "end")) break;
        if (std.mem.eql(u8, word, "version") and s.version.len == 0 and arg.len == 16) {
            for (arg) |b| if (!std.ascii.isHex(b)) return .{ .err = "pdk-scan: a bad version" };
            s.version = arg;
        } else if (std.mem.eql(u8, word, "file")) {
            if (try fileRecord(a, &s, arg, &rest)) |e| return .{ .err = e };
        } else if (std.mem.eql(u8, word, "issue")) {
            s.issues += 1;
        } else if (std.mem.eql(u8, word, "need") and s.needs.items.len < FILES_MAX) {
            try s.needs.append(a, arg);
        } else if (std.mem.eql(u8, word, "error")) {
            return .{ .err = try scanError(a, arg) };
        } else return .{ .err = "pdk-scan: an unknown record" };
    }
    if (s.version.len == 0) return .{ .err = "pdk-scan: no version" };
    assert(s.files.items.len <= FILES_MAX);
    return .{ .ok = s };
}

/// One `file <name> <len>` record and its bytes, taken off `rest`; the refusal or null.
fn fileRecord(
    a: Allocator,
    s: *Scan,
    arg: []const u8,
    rest: *[]const u8,
) Allocator.Error!?[]const u8 {
    const sp = std.mem.lastIndexOfScalar(u8, arg, ' ') orelse return "pdk-scan: a bad file record";
    const name = arg[0..sp];
    const len = text.parseRustInt(
        usize,
        arg[sp + 1 ..],
    ) orelse return "pdk-scan: a bad file length";
    const cell = if (std.mem.endsWith(u8, name, ".shprim")) name[0 .. name.len - 7] else "";
    if (cell.len == 0 or std.mem.indexOf(u8, name, "..") != null or !segOk(name))
        return "pdk-scan: a cell name that is not <cell>.shprim";
    if (len > rest.len) return "truncated pdk-scan output";
    if (s.files.items.len >= FILES_MAX) return "pdk-scan: too many or repeated cells";
    for (
        s.files.items,
    ) |f| if (std.mem.eql(u8, f.name, name)) return "pdk-scan: too many or repeated cells";
    try s.files.append(a, .{ .name = name, .bytes = rest.*[0..len] });
    rest.* = rest.*[len..];
    assert(s.files.items.len <= FILES_MAX);
    return null;
}

/// `pdk-scan: <the error's first value, ≤ 160 chars>`.
fn scanError(a: Allocator, arg: []const u8) Allocator.Error![]const u8 {
    var vals = text.values(arg);
    const v = vals.next(a) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Parse => null,
    };
    const t = if (v) |x| x.bytes else "";
    var end: usize = 0;
    var chars: usize = 0;
    while (end < t.len and chars < 160) : (chars += 1) {
        end += std.unicode.utf8ByteSequenceLength(t[end]) catch 1;
    }
    return std.fmt.allocPrint(a, "pdk-scan: {s}", .{t[0..@min(end, t.len)]});
}

/// What `frameBody` found: the records between `sfyframe 1` and `end`, and their count.
const Frames = struct { body: []const u8, files: usize };

/// The records between the remote script's `sfyframe 1` header and its `end` trailer
/// (`f <len> <path>` + `len` bytes, `f 0 ! <path>`).
pub fn frameBody(out: []const u8) Res(Frames) {
    assert(out.len < std.math.maxInt(usize));
    var rest = out;
    while (true) { // until the header: each turn consumes a line
        const l = line(&rest) orelse return .{ .err = "the remote script printed no frames" };
        if (std.mem.eql(u8, l, "sfyframe 1")) break;
    }
    const body = rest;
    var n: usize = 0;
    while (true) { // until `end`: each turn consumes a line and its bytes
        assert(rest.len <= body.len);
        const start = body.len - rest.len;
        const l = line(&rest) orelse return .{ .err = "truncated frames" };
        if (std.mem.eql(u8, l, "end")) return .{ .ok = .{ .body = body[0..start], .files = n } };
        if (l.len == 0) continue;
        if (!std.mem.startsWith(u8, l, "f ") or !std.unicode.utf8ValidateSlice(l))
            return .{ .err = "a malformed frame" };
        const f = l[2..];
        const sp = std.mem.indexOfScalar(u8, f, ' ') orelse return .{ .err = "a malformed frame" };
        const len = text.parseRustInt(
            usize,
            f[0..sp],
        ) orelse return .{ .err = "a malformed frame" };
        if ((std.mem.startsWith(u8, f[sp + 1 ..], "! ") and len != 0) or len > rest.len)
            return .{ .err = "a malformed frame" };
        rest = rest[len..];
        n += 1;
    }
}

/// The paths of `needs` the next fallback round fetches: as many as fit in
/// `ARGV_PATHS_MAX` (the rest are asked for again by the next scan).
pub fn fetchPaths(root: []const u8, needs: []const []const u8) Res([]const []const u8) {
    var bytes: usize = 0;
    var n: usize = 0;
    for (needs) |p| {
        const under = std.mem.startsWith(u8, p, root) and p.len > root.len and p[root.len] == '/';
        if (!under or !absOk(p)) return .{ .err = "pdk-scan asked for a file outside the kit" };
        if (n > 0 and bytes + p.len + 3 > ARGV_PATHS_MAX) break;
        bytes += p.len + 3;
        n += 1;
    }
    assert(n <= needs.len);
    return .{ .ok = needs[0..n] };
}

/// A path segment: `[A-Za-z0-9._+-]+`, never `.` or `..`, never starting with `-`.
pub fn segOk(s: []const u8) bool {
    if (s.len == 0 or std.mem.eql(u8, s, ".") or std.mem.eql(u8, s, "..") or s[0] == '-')
        return false;
    for (s) |b| if (!std.ascii.isAlphanumeric(b) and std.mem.indexOfScalar(u8, "._+-", b) == null)
        return false;
    return true;
}

/// Segments joined by `/`, at most `DEST_MAX` bytes.
fn relOk(p: []const u8) bool {
    if (p.len > DEST_MAX) return false;
    var it = std.mem.splitScalar(u8, p, '/');
    while (it.next()) |s| if (!segOk(s)) return false;
    return true;
}

fn absOk(p: []const u8) bool {
    return p.len > 0 and p[0] == '/' and relOk(p[1..]);
}

/// `'w'`: a grammar-checked word for the remote shell.
fn quote(a: Allocator, w: []const u8) Allocator.Error![]const u8 {
    assert(std.mem.indexOfScalar(u8, w, '\'') == null);
    return std.fmt.allocPrint(a, "'{s}'", .{w});
}

/// `ssh <constant options> -- <user@host> <words>`.
fn sshArgv(
    a: Allocator,
    r: *const Remote,
    words: []const []const u8,
) Allocator.Error![]const []const u8 {
    assert(valid(r));
    var out: std.ArrayList([]const u8) = .empty;
    try out.appendSlice(a, &SSH);
    try out.appendSlice(a, &.{ "--", r.host() });
    try out.appendSlice(a, words);
    assert(out.items.len == SSH.len + 2 + words.len);
    return out.items;
}

/// Splits the next `\n`-terminated line off `rest`.
pub fn line(rest: *[]const u8) ?[]const u8 {
    const at = std.mem.indexOfScalar(u8, rest.*, '\n') orelse return null;
    const l = rest.*[0..at];
    rest.* = rest.*[at + 1 ..];
    return l;
}
