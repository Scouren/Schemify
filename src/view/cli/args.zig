//! Argument words -> the flags of the design verbs. Pure: every slice borrows the caller's argv,
//! lists live in the caller's arena. A usage error is null; the verb prints `USAGE` + `DEV_USAGE`,
//! exit 2.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../../entity/doc/doc.zig");

/// The flags `check`, `netlist` and `run` share; each verb reads the ones it lists.
// tidy: allow(bool-heavy-struct) one per command, read once: cold argument data
const DesignArgs = struct {
    cell: []const u8 = "",
    dialect: ?[]const u8 = null,
    configs: []const []const u8 = &.{},
    corners: []const []const u8 = &.{},
    sweeps: []const []const u8 = &.{},
    montecarlo: ?[]const u8 = null,
    sets: []const doc.Assignment = &.{},
    out: ?[]const u8 = null,
    allow_errors: bool = false,
    jobs: ?u16 = null,
    /// `--python`: write the netlist as a SPRack Python script.
    python: bool = false,
    /// `--trust`: trust the project, so its pinned wrappers run.
    trust: bool = false,
    /// `--grammar`: the `.spgrammar` file the script writes (kept only with that suffix).
    grammar: ?[]const u8 = null,
};

/// `tree`'s arguments: the file, the `--config`s in order, `--json`.
const TreeArgs = struct { file: []const u8, configs: []const []const u8, json: bool };

/// Parses the shared design flags; null for an unknown flag, a missing value, a second
/// cell, a `--set` without `=`, a `--jobs` that is not a u16 above 0, or no cell at all.
pub fn design(a: Allocator, args: []const []const u8) Allocator.Error!?DesignArgs {
    assert(args.len < 1 << 16);
    var d: DesignArgs = .{};
    var configs: std.ArrayList([]const u8) = .empty;
    var corners: std.ArrayList([]const u8) = .empty;
    var sweeps: std.ArrayList([]const u8) = .empty;
    var sets: std.ArrayList(doc.Assignment) = .empty;
    var cell: ?[]const u8 = null;
    var i: usize = 0;
    // Bounded by `args`: every pass consumes at least one word.
    while (i < args.len) : (i += 1) {
        const w = args[i];
        const takes = valued(w);
        const v: []const u8 = if (takes) blk: {
            i += 1;
            if (i == args.len) return null;
            break :blk args[i];
        } else "";
        if (eq(w, "--dialect")) d.dialect = v else if (eq(w, "--config")) {
            try configs.append(a, v);
        } else if (eq(w, "--corner")) try corners.append(a, v) else if (eq(w, "--sweep")) {
            try sweeps.append(a, v);
        } else if (eq(w, "--mc")) d.montecarlo = v else if (eq(w, "--set")) {
            const at = std.mem.indexOfScalar(u8, v, '=') orelse return null;
            try sets.append(a, .{ .name = v[0..at], .value = v[at + 1 ..] });
        } else if (eq(w, "-o")) d.out = v else if (eq(w, "--allow-errors")) {
            d.allow_errors = true;
        } else if (eq(w, "--python")) d.python = true else if (eq(w, "--trust")) {
            d.trust = true;
        } else if (eq(w, "--grammar")) {
            d.grammar = if (std.mem.endsWith(u8, v, ".spgrammar")) v else null;
        } else if (eq(w, "--jobs")) {
            const n = std.fmt.parseInt(u16, v, 10) catch return null;
            if (n == 0) return null;
            d.jobs = n;
        } else if (w.len > 0 and w[0] == '-') return null else if (cell == null) {
            cell = w;
        } else return null;
    }
    d.cell = cell orelse return null;
    d.configs = configs.items;
    d.corners = corners.items;
    d.sweeps = sweeps.items;
    d.sets = sets.items;
    assert(d.configs.len + d.corners.len + d.sweeps.len <= args.len);
    return d;
}

/// Parses `tree`'s arguments; null as `design`.
pub fn tree(a: Allocator, args: []const []const u8) Allocator.Error!?TreeArgs {
    assert(args.len < 1 << 16);
    var file: ?[]const u8 = null;
    var configs: std.ArrayList([]const u8) = .empty;
    var json = false;
    var i: usize = 0;
    // Bounded by `args`: every pass consumes at least one word.
    while (i < args.len) : (i += 1) {
        const w = args[i];
        if (eq(w, "--config")) {
            i += 1;
            if (i == args.len) return null;
            try configs.append(a, args[i]);
        } else if (eq(w, "--json")) json = true else if (w.len > 0 and w[0] == '-') {
            return null;
        } else if (file == null) file = w else return null;
    }
    assert(configs.items.len <= args.len);
    return .{ .file = file orelse return null, .configs = configs.items, .json = json };
}

// ---- private ----

/// The flags that take a value.
fn valued(w: []const u8) bool {
    const words = [_][]const u8{
        "--dialect", "--config", "--corner", "--sweep", "--mc", "--set", "-o", "--grammar",
        "--jobs",
    };
    for (words) |x| if (eq(w, x)) return true;
    return false;
}

fn eq(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
}

test "design flags parse in any order" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const t = std.testing;
    const d = (try design(a, &.{
        "c.shcomp",  "--config", "x", "--config", "y", "--set", "A=1=2", "--jobs", "3",
        "--grammar", "g.txt",
    })).?;
    try t.expectEqualStrings("c.shcomp", d.cell);
    try t.expectEqual(2, d.configs.len);
    try t.expectEqualStrings("1=2", d.sets[0].value);
    try t.expectEqual(3, d.jobs.?);
    try t.expect(d.grammar == null); // not a .spgrammar: silently ignored
    const bads = [_][]const []const u8{
        &.{},                     &.{ "a", "b" },            &.{ "a", "--set", "x" },
        &.{ "a", "--jobs", "0" }, &.{ "a", "--jobs", "-1" }, &.{ "a", "--bogus" },
        &.{ "a", "--config" },
    };
    for (bads) |b| try t.expect(try design(a, b) == null);
    const tr = (try tree(a, &.{ "t.shbench", "--json", "--config", "c" })).?;
    try t.expect(tr.json);
    try t.expectEqualStrings("c", tr.configs[0]);
    try t.expect(try tree(a, &.{ "a", "b" }) == null);
}
