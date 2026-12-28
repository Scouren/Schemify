//! The lock file of a `pip` program: the Python packages of its environment, each at one version
//! with the sha256 of its files. It looks like a pip requirements file, and pip must never read it:
//! in one of those an option (`--no-binary :all:`, `--index-url`, `-r`) or an address
//! (`name @ https://…`) makes pip run a package's own build code, or fetch from elsewhere. So it is
//! read here, and pip is given what `write` makes of the rows.
//!
//!     # a comment
//!     numpy==2.1.0 \
//!         --hash=sha256:<64 hex digits> \
//!         --hash=sha256:<64 hex digits>
//!
//! Anything else is refused and its line named. Every package is listed (nothing unlisted is asked
//! for). Pure; texts in the caller's arena.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

/// Longest file read.
pub const TEXT_MAX: usize = 256 << 10;
/// Most packages of one environment, and most files of one package.
pub const ROWS_MAX = 512;
const HASHES_MAX = 256;
const WORD_MAX = 128;

/// One package.
pub const Row = struct { name: []const u8, version: []const u8, hashes: []const []const u8 };

/// The rows, or `line <n>: <why>`.
pub const Read = union(enum) { ok: []const Row, err: []const u8 };

/// Reads `src`.
pub fn read(a: Allocator, src: []const u8) Allocator.Error!Read {
    if (src.len > TEXT_MAX) return .{ .err = "the lock file is over 256 KiB" };
    var rows: std.ArrayList(Row) = .empty;
    var words: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, src, '\n');
    var n: usize = 0;
    var first: usize = 0;
    while (it.next()) |raw| {
        n += 1;
        var l = std.mem.trimEnd(u8, raw, "\r");
        if (std.mem.indexOfScalar(u8, l, '#')) |i| {
            if (i == 0 or l[i - 1] == ' ' or l[i - 1] == '\t') l = l[0..i];
        }
        l = std.mem.trim(u8, l, " \t");
        const more = l.len > 0 and l[l.len - 1] == '\\';
        if (more) l = l[0 .. l.len - 1];
        if (words.items.len == 0) first = n;
        var w = std.mem.tokenizeAny(u8, l, " \t");
        while (w.next()) |x| try words.append(a, x);
        if (more and it.peek() != null) continue;
        if (words.items.len == 0) continue;
        const why = try package(a, words.items, &rows) orelse {
            words.clearRetainingCapacity();
            continue;
        };
        return .{ .err = try std.fmt.allocPrint(a, "line {d}: {s}", .{ first, why }) };
    }
    if (rows.items.len == 0) return .{ .err = "the lock file lists no package" };
    assert(rows.items.len <= ROWS_MAX);
    return .{ .ok = rows.items };
}

/// The requirements file pip is given: these rows and nothing else.
pub fn write(a: Allocator, rows: []const Row) Allocator.Error![]const u8 {
    assert(rows.len > 0);
    var out: std.ArrayList(u8) = .empty;
    for (rows) |r| {
        assert(r.hashes.len > 0);
        try out.print(a, "{s}=={s}", .{ r.name, r.version });
        for (r.hashes) |h| try out.print(a, " --hash=sha256:{s}", .{h});
        try out.append(a, '\n');
    }
    return out.items;
}

/// Adds the package of one logical line; why not, or null.
fn package(a: Allocator, words: []const []const u8, rows: *std.ArrayList(Row)) !?[]const u8 {
    assert(words.len > 0);
    const w = words[0];
    if (w[0] == '-') return "an option: a lock file lists packages only";
    const at = std.mem.indexOf(u8, w, "==") orelse return NOT;
    const r: Row = .{ .name = w[0..at], .version = w[at + 2 ..], .hashes = words[1..] };
    if (!plain(r.name, "._-") or !plain(r.version, "._-+!")) return NOT;
    for (rows.items) |o| if (same(o.name, r.name)) return "the same package twice";
    if (r.hashes.len == 0) return "no --hash=sha256:<64 hex digits>";
    if (r.hashes.len > HASHES_MAX) return "more than 256 hashes";
    if (rows.items.len == ROWS_MAX) return "more than 512 packages";
    const hashes = try a.alloc([]const u8, r.hashes.len);
    for (hashes, r.hashes) |*o, x| {
        const h = std.mem.cutPrefix(u8, x, "--hash=sha256:") orelse
            return "after the version only --hash=sha256:<64 hex digits> may follow";
        if (h.len != 64) return "a sha256 is 64 hex digits";
        for (h) |c| if (!std.ascii.isDigit(c) and (c < 'a' or c > 'f')) {
            return "a sha256 is 64 hex digits, in lower case";
        };
        o.* = h;
    }
    try rows.append(a, .{ .name = r.name, .version = r.version, .hashes = hashes });
    return null;
}

const NOT = "not `name==version`: no address, path, marker, extra or range";

/// Whether `s` is a letter or digit, then letters, digits and `more`.
fn plain(s: []const u8, more: []const u8) bool {
    if (s.len == 0 or s.len > WORD_MAX or !std.ascii.isAlphanumeric(s[0])) return false;
    for (s) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(u8, more, c) == null) {
        return false;
    };
    return true;
}

/// Whether two names are one package to pip (`-`, `_`, `.` and case are alike).
fn same(x: []const u8, y: []const u8) bool {
    if (x.len != y.len) return false;
    for (x, y) |c, d| {
        const p = if (c == '_' or c == '.') '-' else std.ascii.toLower(c);
        const q = if (d == '_' or d == '.') '-' else std.ascii.toLower(d);
        if (p != q) return false;
    }
    return true;
}

const t = std.testing;

test "a lock file is read to its rows, and pip gets those alone" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h: [64]u8 = @splat('a');
    const g: [64]u8 = @splat('1');
    const src = "# made by a tool\r\n\nnumpy==2.1.0 \\\r\n    --hash=sha256:" ++ h ++ " \\\n" ++
        "    --hash=sha256:" ++ g ++ "  # wheels\nzc.x_y==1!2.0+cpu --hash=sha256:" ++ h ++ "\n";
    const rows = (try read(a, src)).ok;
    try t.expectEqual(2, rows.len);
    try t.expectEqualStrings("numpy==2.1.0 --hash=sha256:" ++ h ++ " --hash=sha256:" ++ g ++
        "\nzc.x_y==1!2.0+cpu --hash=sha256:" ++ h ++ "\n", try write(a, rows));
}

test "hostile: every other line of a requirements file is refused and named" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = " --hash=sha256:" ++ @as([64]u8, @splat('a'));
    const ok = "good==1.0" ++ h ++ "\n";
    for ([_][]const u8{
        "--no-binary :all:",                "--no-binary=:all:",
        "--index-url https://evil.example", "-i https://evil.example",
        "--extra-index-url https://x.y",    "--find-links /tmp",
        "-f /tmp",                          "-r other.txt",
        "--requirement other.txt",          "-c other.txt",
        "-e .",                             "--editable .",
        "--trusted-host evil.example",      "--pre",
        "--config-settings x=y",            "x @ file:///tmp/x.tar.gz" ++ h,
        "x @ https://evil.example/x.zip",   "x@https://evil.example/x.zip" ++ h,
        "https://evil.example/x.tar.gz",    "git+https://evil.example/x" ++ h,
        "./x-1.0.tar.gz" ++ h,              "/tmp/x==1.0" ++ h,
        "x==1.0",                           "x" ++ h,
        "x>=1.0" ++ h,                      "x===1.0" ++ h,
        "x==1.*" ++ h,                      "x==1.0,>0" ++ h,
        "x[extra]==1.0" ++ h,               "x==1.0; python_version>\"3\"" ++ h,
        "x==1.0 ; os_name==\"nt\"" ++ h,    "x==${HOME}" ++ h,
        "x==1.0" ++ h ++ " --no-binary=x",  "x==1.0 --hash=md5:00",
        "x==1.0 --hash=sha256:abc",         "x==1.0 --global-option=y" ++ h,
        "x==1.0" ++ h ++ "\\\n--pre",       "x==1.0 \\\n -r other.txt",
        "good==2.0" ++ h,                   "GOOD==1.0" ++ h,
        "x==1.0\x0c--pre" ++ h,             "\\\n--no-binary :all:",
        "# hidden \\\n--pre",
    }) |bad| {
        errdefer std.debug.print("{s}\n", .{bad});
        const got = try read(a, try std.mem.concat(a, u8, &.{ ok, bad, "\n" }));
        try t.expect(got == .err);
        try t.expect(std.mem.startsWith(u8, got.err, "line "));
    }
    try t.expect(try read(a, "# nothing\n") == .err);
    try t.expect(try read(a, try a.alloc(u8, TEXT_MAX + 1)) == .err);
}
