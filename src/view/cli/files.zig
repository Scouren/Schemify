//! The file verbs: design files on disk -> canonical files (`fmt`), a merged file and a record diff
//! (`diff`). No project is loaded: each verb reads only the files it names.
//!
//! Every text and document lives in the command's arena. Failure: a read or write error
//! prints its text and is exit 2; a parse error prints `<path>:<diagnostic>` and is exit 1.

const std = @import("std");
const assert = std.debug.assert;
const format = @import("../../entity/format/format.zig");
const platform = @import("../../interactor/platform/platform.zig");
const cli = @import("cli.zig");

const Cli = cli.Cli;

/// `fmt [--check] <file>...`: parse -> canonical write, in place unless `--check`. A file
/// that does not parse is reported and skipped; a read or write failure stops at once.
pub fn fmt(c: *const Cli, words: []const []const u8) !u8 {
    var check = false;
    var n: usize = 0;
    for (words) |w| {
        if (std.mem.eql(u8, w, "--check")) check = true else n += 1;
    }
    if (n == 0) return c.usageError();
    var worst: u8 = cli.OK;
    for (words) |path| {
        if (std.mem.eql(u8, path, "--check")) continue;
        const bytes = (try read(c, path)) orelse return cli.USAGE_ERROR;
        var doc = (try parse(c, path, bytes)) orelse {
            worst = @max(worst, cli.DESIGN_ERROR);
            continue;
        };
        const canonical = try format.write(c.a, &doc);
        if (std.mem.eql(u8, canonical, bytes)) continue;
        if (check) {
            try c.err.print("{s}: not in canonical form\n", .{path});
            worst = @max(worst, cli.DESIGN_ERROR);
        } else if (!try write(c, path, canonical)) return cli.USAGE_ERROR;
    }
    assert(worst <= cli.DESIGN_ERROR);
    return worst;
}

/// `merge-driver O A B [P]`: the semantic three-way merge; the result replaces A, as git
/// expects. Exit 1 when conflict blocks remain, or when a side does not parse (A is then
/// left untouched).
pub fn mergeDriver(c: *const Cli, words: []const []const u8) !u8 {
    assert(c.cwd.len > 0);
    assert(words.len < 1 << 16);
    if (words.len < 3) return c.usageError();
    const shown = if (words.len > 3) words[3] else words[1];
    // Every side is read (and every failure printed) before any is refused.
    var bytes: [3]?[]const u8 = undefined;
    for (&bytes, words[0..3]) |*b, p| b.* = try read(c, p);
    for (bytes) |b| if (b == null) return cli.USAGE_ERROR;
    var docs: [3]?format.Document = undefined;
    for (&docs, bytes) |*d, b| d.* = try parse(c, shown, b.?);
    for (docs) |d| if (d == null) return cli.DESIGN_ERROR;
    var merged: std.ArrayList(u8) = .empty;
    const conflicts = try format.merge3(c.a, &docs[0].?, &docs[1].?, &docs[2].?, &merged);
    if (!try write(c, words[1], merged.items)) return cli.USAGE_ERROR;
    if (conflicts > 0) {
        try c.err.print("{s}: {d} conflicting record(s)\n", .{ shown, conflicts });
        return cli.DESIGN_ERROR;
    }
    return cli.OK;
}

/// `diff A B`: one line per added (`+`), removed (`-`) or changed (`~`) record. Exit 1 when
/// the files differ, like `diff(1)`.
pub fn diff(c: *const Cli, words: []const []const u8) !u8 {
    if (words.len != 2) return c.usageError();
    const ab = try read(c, words[0]);
    const bb = try read(c, words[1]);
    if (ab == null or bb == null) return cli.USAGE_ERROR;
    const ad = try parse(c, words[0], ab.?);
    const bd = try parse(c, words[1], bb.?);
    if (ad == null or bd == null) return cli.DESIGN_ERROR;
    var out: std.ArrayList(u8) = .empty;
    try format.diffText(c.a, &ad.?, &bd.?, &out);
    try c.out.writeAll(out.items);
    return if (out.items.len == 0) cli.OK else cli.DESIGN_ERROR;
}

// ---- private ----

/// The file's bytes, or null after printing the read error.
fn read(c: *const Cli, path: []const u8) !?[]const u8 {
    assert(c.cwd.len > 0);
    switch (try platform.fs.read(c.ctx.io, c.a, path)) {
        .ok => |b| return b,
        .err => |e| {
            try c.err.print("{s}\n", .{e});
            return null;
        },
    }
}

/// The parsed document, or null after printing each diagnostic as `<path>:<diag>`.
fn parse(c: *const Cli, path: []const u8, bytes: []const u8) !?format.Document {
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    const doc = format.parse(c.a, bytes, &diags) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Invalid => {
            assert(diags.items.len > 0);
            for (diags.items) |d| try c.err.print("{s}:{f}\n", .{ path, d });
            return null;
        },
    };
    return doc;
}

/// Writes atomically; false after printing the error.
fn write(c: *const Cli, path: []const u8, bytes: []const u8) !bool {
    assert(bytes.len > 0);
    const e = (try platform.fs.writeAtomic(c.ctx.io, c.a, path, bytes)) orelse return true;
    try c.err.print("{s}\n", .{e});
    return false;
}
