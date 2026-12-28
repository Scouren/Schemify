//! The core command table as comptime data: one `Row` per `Cmd` variant, parsed at compile
//! time from `commands.tsv`.
//!
//! Invariants, all checked at compile time: names sorted (byte order) and unique, each
//! starting with a lowercase ASCII letter; every doc non-empty; every `needs_user` row has
//! effect `consent` and every `writes_settings` row effect `settings`. A malformed table is
//! a compile error; nothing fails at run time.

const std = @import("std");
const assert = std.debug.assert;
const format = @import("../format/format.zig");
const Cmd = @import("cmd.zig").Cmd;

/// The document kinds a command can act on (`format.FileKind`).
pub const FileKind = format.FileKind;

/// Core commands the table may hold: the sorted table stays small enough to binary-search
/// once per command request; `Cmd` is `u16`.
pub const CORE_MAX = 1024;

/// What a core command does, for the agent harness's default verdict: `view` and `spawn` are
/// allowed, `writes` and `leaves` ask, `commit`, `settings` and `consent` are denied.
pub const Effect = enum(u3) { view, spawn, writes, leaves, commit, settings, consent };

/// A set of design-file kinds; all clear means any kind.
pub const Kinds = bitpack struct(u3) {
    shcomp: bool = false,
    shprim: bool = false,
    shbench: bool = false,

    /// No restriction.
    pub const any: Kinds = .{};

    /// Whether the set restricts nothing.
    pub fn isAny(k: Kinds) bool {
        assert(@bitSizeOf(Kinds) == 3);
        return @as(u3, @bitCast(k)) == 0;
    }

    /// Whether a command with these kinds acts on a file of `kind`.
    pub fn accepts(k: Kinds, kind: FileKind) bool {
        assert(@bitSizeOf(Kinds) == 3);
        if (k.isAny()) return true;
        return switch (kind) {
            .shcomp => k.shcomp,
            .shprim => k.shprim,
            .shbench => k.shbench,
            else => false,
        };
    }
};

/// A row's yes/no columns and its file kinds, one byte.
pub const Flags = bitpack struct(u8) {
    needs_user: bool,
    takes_suffix: bool,
    writes_settings: bool,
    text_tab: bool,
    kinds: Kinds,
    _: u1 = 0,
};

/// One core command: its public name, Rust variant, its one-line doc, flags and harness effect.
/// Slices point into the embedded table.
pub const Row = struct {
    name: []const u8,
    variant: []const u8,
    doc: []const u8,
    flags: Flags,
    effect: Effect,
};

const TABLE = @embedFile("commands.tsv");
const HEADER = "name\tvariant\tneeds_user\ttakes_suffix\twrites_settings\tfile_kinds\t" ++
    "effect\ttext_tab\tdoc";

/// Every core command, in `Cmd` order (= name order).
pub const ROWS: [rowCount()]Row = parseRows();

comptime {
    assert(@sizeOf(Flags) == 1);
    assert(ROWS.len <= CORE_MAX);
    assert(CORE_MAX <= std.math.maxInt(u16) + 1);
}

/// The core command named exactly `name`, by binary search; null when none is.
pub fn lookup(name: []const u8) ?Cmd {
    assert(ROWS.len > 0);
    var lo: usize = 0;
    var hi: usize = ROWS.len;
    while (lo < hi) {
        const mid = lo + (hi - lo) / 2;
        switch (std.mem.order(u8, ROWS[mid].name, name)) {
            .lt => lo = mid + 1,
            .gt => hi = mid,
            .eq => return @fromBackingInt(@intCast(mid)),
        }
    }
    assert(lo <= ROWS.len);
    return null;
}

/// Whether `snake` is the snake_case of the CamelCase `camel` (`VFlip` = `v_flip`).
pub fn snakeEql(camel: []const u8, snake: []const u8) bool {
    assert(camel.len > 0);
    var j: usize = 0;
    for (camel, 0..) |ch, i| {
        if (std.ascii.isUpper(ch) and i > 0) {
            if (j >= snake.len or snake[j] != '_') return false;
            j += 1;
        }
        if (j >= snake.len or snake[j] != std.ascii.toLower(ch)) return false;
        j += 1;
    }
    assert(j <= snake.len);
    return j == snake.len;
}

fn rowCount() usize {
    assert(TABLE.len > HEADER.len);
    @setEvalBranchQuota(1_000_000);
    const n = std.mem.count(u8, TABLE, "\n");
    assert(n > 1);
    return n - 1;
}

fn parseRows() [rowCount()]Row {
    assert(TABLE.len > HEADER.len);
    @setEvalBranchQuota(20_000_000);
    var rows: [rowCount()]Row = undefined;
    var lines = std.mem.splitScalar(u8, TABLE, '\n');
    if (!std.mem.eql(u8, lines.next().?, HEADER)) @compileError("commands.tsv: bad header");
    for (&rows, 0..) |*row, i| {
        row.* = parseRow(lines.next().?);
        if (i > 0 and std.mem.order(u8, rows[i - 1].name, row.name) != .lt) {
            @compileError("commands.tsv: names out of order at " ++ row.name);
        }
    }
    assert(std.mem.eql(u8, lines.next().?, ""));
    return rows;
}

fn parseRow(line: []const u8) Row {
    assert(line.len > 0);
    var cols = std.mem.splitScalar(u8, line, '\t');
    var row: Row = undefined;
    row.name = cols.next().?;
    row.variant = cols.next().?;
    row.flags = .{
        .needs_user = bit(cols.next().?),
        .takes_suffix = bit(cols.next().?),
        .writes_settings = bit(cols.next().?),
        .kinds = kinds(cols.next().?),
        .text_tab = false,
    };
    row.effect = effectOf(cols.next().?);
    row.flags.text_tab = bit(cols.next().?);
    row.doc = cols.next().?;
    if (cols.next() != null) @compileError("commands.tsv: extra column in " ++ row.name);
    if (!std.ascii.isLower(row.name[0])) @compileError("core name not lowercase: " ++ row.name);
    if (row.doc.len == 0) @compileError("undocumented command " ++ row.name);
    if (row.flags.needs_user and row.effect != .consent) {
        @compileError(row.name ++ ": a consent command is the user's");
    }
    if (row.flags.writes_settings and row.effect != .settings) {
        @compileError(row.name ++ ": a settings write is the user's");
    }
    assert(row.name.len > 0);
    return row;
}

fn bit(s: []const u8) bool {
    assert(s.len > 0);
    if (std.mem.eql(u8, s, "1")) return true;
    if (std.mem.eql(u8, s, "0")) return false;
    @compileError("commands.tsv: not a 0/1 flag: " ++ s);
}

fn kinds(s: []const u8) Kinds {
    assert(s.len > 0);
    var k: Kinds = .any;
    if (std.mem.eql(u8, s, "-")) return k;
    var it = std.mem.splitScalar(u8, s, ',');
    while (it.next()) |w| {
        if (std.mem.eql(u8, w, "shcomp")) {
            k.shcomp = true;
        } else if (std.mem.eql(u8, w, "shprim")) {
            k.shprim = true;
        } else if (std.mem.eql(u8, w, "shbench")) {
            k.shbench = true;
        } else @compileError("commands.tsv: unknown file kind " ++ w);
    }
    assert(!k.isAny());
    return k;
}

fn effectOf(s: []const u8) Effect {
    assert(s.len > 0);
    const names = @typeInfo(Effect).@"enum".field_names;
    inline for (names, 0..) |n, i| {
        if (s.len == n.len and std.ascii.toLower(s[0]) == n[0] and
            std.mem.eql(u8, s[1..], n[1..])) return @fromBackingInt(@intCast(i));
    }
    @compileError("commands.tsv: unknown effect " ++ s);
}
