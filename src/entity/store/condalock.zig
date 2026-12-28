//! The lock file of a `conda` program: every package of its environment, by file, each with its
//! sha256. It is conda's own explicit form (`micromamba create --dry-run --json` says the files):
//!
//!     # a comment
//!     @EXPLICIT
//!     https://conda.anaconda.org/conda-forge/linux-64/zstd-1.5.7-hb78ec9c_6.conda#sha256:<64 hex>
//!
//! Nothing is solved on the person's computer. Only conda-forge's files are taken; anything else is
//! refused and its line named. micromamba is given what `write` makes of the rows, never the
//! package's file. Pure; texts in the caller's arena.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const pylock = @import("pylock.zig");

/// A package: `name` is `<platform>/<file>`, one hash, no version (the file's name has it).
pub const Row = pylock.Row;
pub const Read = pylock.Read;

/// Where the files come from.
pub const CHANNEL = "https://conda.anaconda.org/conda-forge";
const PLATFORMS = [_][]const u8{
    "noarch", "linux-64", "linux-aarch64", "osx-64", "osx-arm64", "win-64",
};
const FILE_MAX = 200;

/// Reads `src`.
pub fn read(a: Allocator, src: []const u8) Allocator.Error!Read {
    if (src.len > pylock.TEXT_MAX) return .{ .err = "the lock file is over 256 KiB" };
    var rows: std.ArrayList(Row) = .empty;
    var it = std.mem.splitScalar(u8, src, '\n');
    var n: usize = 0;
    var head = false;
    while (it.next()) |raw| {
        n += 1;
        const l = std.mem.trim(u8, raw, " \t\r");
        if (l.len == 0 or l[0] == '#') continue;
        const first = !head and std.mem.eql(u8, l, "@EXPLICIT");
        const why: ?[]const u8 = if (first)
            null
        else if (head) try package(a, l, &rows) else "the first line is `@EXPLICIT`";
        if (why) |w| return .{ .err = try std.fmt.allocPrint(a, "line {d}: {s}", .{ n, w }) };
        head = true;
    }
    if (rows.items.len == 0) return .{ .err = "the lock file lists no package" };
    assert(rows.items.len <= pylock.ROWS_MAX);
    return .{ .ok = rows.items };
}

/// The explicit file micromamba is given: these rows from `channel` and nothing else.
pub fn write(a: Allocator, rows: []const Row, channel: []const u8) Allocator.Error![]const u8 {
    assert(rows.len > 0);
    assert(channel.len > 0);
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "@EXPLICIT\n");
    for (rows) |r| try out.print(a, "{s}/{s}#sha256:{s}\n", .{ channel, r.name, r.hashes[0] });
    return out.items;
}

/// Adds the package of one line; why not, or null.
fn package(a: Allocator, l: []const u8, rows: *std.ArrayList(Row)) Allocator.Error!?[]const u8 {
    assert(l.len > 0);
    const at = std.mem.cutPrefix(u8, l, CHANNEL ++ "/") orelse
        return "not a file of " ++ CHANNEL;
    const name, const hash = std.mem.cut(u8, at, "#sha256:") orelse
        return "no #sha256:<64 hex digits>";
    if (hash.len != 64) return "a sha256 is 64 hex digits";
    for (hash) |c| if (!std.ascii.isDigit(c) and (c < 'a' or c > 'f')) {
        return "a sha256 is 64 hex digits, in lower case";
    };
    const platform, const file = std.mem.cutScalar(u8, name, '/') orelse return NOT;
    for (PLATFORMS) |p| {
        if (std.mem.eql(u8, p, platform)) break;
    } else return NOT;
    const packed_ = std.mem.endsWith(u8, file, ".conda") or std.mem.endsWith(u8, file, ".tar.bz2");
    const starts = std.ascii.isAlphanumeric(file[0]) or file[0] == '_';
    if (!packed_ or !starts or file.len > FILE_MAX) return NOT;
    for (file) |c| if (!std.ascii.isAlphanumeric(c) and
        std.mem.indexOfScalar(u8, "._-+!", c) == null) return NOT;
    for (rows.items) |o| if (std.mem.eql(u8, o.name, name)) return "the same file twice";
    if (rows.items.len == pylock.ROWS_MAX) return "more than 512 packages";
    const hashes = try a.dupe([]const u8, &.{hash});
    try rows.append(a, .{ .name = name, .version = "", .hashes = hashes });
    return null;
}

const NOT = "not `<platform>/<name>-<version>-<build>.conda`";

const t = std.testing;

test "an explicit lock is read to its rows, and micromamba gets those alone" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h: [64]u8 = @splat('a');
    const src = "# made by a tool\r\n@EXPLICIT\n" ++ CHANNEL ++
        "/linux-64/_x-1.0-h1_0.conda#sha256:" ++ h ++ "\n" ++ CHANNEL ++
        "/noarch/tzdata-2026a-0.tar.bz2#sha256:" ++ h ++ "\n";
    const rows = (try read(a, src)).ok;
    try t.expectEqual(2, rows.len);
    try t.expectEqualStrings("linux-64/_x-1.0-h1_0.conda", rows[0].name);
    try t.expectEqualStrings("@EXPLICIT\nm:/linux-64/_x-1.0-h1_0.conda#sha256:" ++ h ++
        "\nm:/noarch/tzdata-2026a-0.tar.bz2#sha256:" ++ h ++ "\n", try write(a, rows, "m:"));
}

test "hostile: a file from elsewhere, a path, an option and a short hash are refused" {
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const h = "#sha256:" ++ @as([64]u8, @splat('a'));
    for ([_][]const u8{
        "https://evil.example/conda-forge/linux-64/x-1-0.conda" ++ h,
        "https://conda.anaconda.org/conda-forge.evil/linux-64/x-1-0.conda" ++ h,
        "https://conda.anaconda.org/other/linux-64/x-1-0.conda" ++ h,
        CHANNEL ++ "/linux-64/../../x-1-0.conda" ++ h,
        CHANNEL ++ "/linux-64/x-1-0.conda?y" ++ h,
        CHANNEL ++ "/linux-64/-x-1-0.conda" ++ h,
        CHANNEL ++ "/plan9/x-1-0.conda" ++ h,
        CHANNEL ++ "/linux-64/x-1-0.exe" ++ h,
        CHANNEL ++ "/linux-64/x-1-0.conda",
        CHANNEL ++ "/linux-64/x-1-0.conda#sha256:abc",
        CHANNEL ++ "/linux-64/x-1-0.conda#md5:" ++ @as([32]u8, @splat('a')),
        "x=1.0",
        "--channel evil",
        "/tmp/x-1-0.conda" ++ h,
    }) |l| {
        const src = try std.fmt.allocPrint(a, "@EXPLICIT\n{s}\n", .{l});
        const got = try read(a, src);
        errdefer std.debug.print("{s}\n", .{l});
        try t.expect(std.mem.startsWith(u8, got.err, "line 2: "));
    }
    try t.expect((try read(a, "x-1-0.conda\n")) == .err);
    try t.expect((try read(a, "@EXPLICIT\n")) == .err);
}
