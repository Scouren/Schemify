//! Shared helpers of the config tests: `run` a source as `init.lua`, the error texts of a request
//! list, a fixed `View`.
// tidy: allow-file(print-in-loop) diagnostics printed only when a test fails
// tidy: allow-file(missing-assertion) test harness: the expectations are its assertions
// tidy: allow-file(nested-growable) test harness: per-case lists, freed with the arena

// tidy: allow-file(missing-reserve) test helpers: small inputs, the test arena
const std = @import("std");
pub const config = @import("../config.zig");

pub const Config = config.Config;
pub const Request = config.Request;
pub const gpa = std.testing.allocator;

/// A config and the requests its load queued, with the arena both live in.
pub const Run = struct {
    arena: *std.heap.ArenaAllocator,
    cfg: Config,
    out: std.ArrayList(Request),

    pub fn deinit(r: *Run) void {
        r.cfg.deinit();
        r.arena.deinit();
        gpa.destroy(r.arena);
    }

    pub fn scratch(r: *Run) std.mem.Allocator {
        return r.arena.allocator();
    }

    /// Requests of the next call: a fresh list in the run's arena.
    pub fn fresh(r: *Run) *std.ArrayList(Request) {
        r.out = .empty;
        return &r.out;
    }
};

/// Runs `src` as an init file with no config root.
pub fn run(src: []const u8) !Run {
    return runIn(src, null, &.{});
}

/// Runs `src` as `<root>/init.lua` with `files` under the root.
pub fn runIn(src: []const u8, root: ?[]const u8, files: []const config.File) !Run {
    const arena = try gpa.create(std.heap.ArenaAllocator);
    arena.* = .init(gpa);
    errdefer {
        arena.deinit();
        gpa.destroy(arena);
    }
    var out: std.ArrayList(Request) = .empty;
    const cfg = try Config.fromSource(gpa, src, root, files, arena.allocator(), &out);
    return .{ .arena = arena, .cfg = cfg, .out = out };
}

/// The texts of the error notifications in `out`.
pub fn errors(a: std.mem.Allocator, out: []const Request) ![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    for (out) |r| if (r == .notify and r.notify.level == .err) try list.append(a, r.notify.text);
    return list.items;
}

/// The texts of the non-error notifications in `out`.
pub fn notes(a: std.mem.Allocator, out: []const Request) ![]const []const u8 {
    var list: std.ArrayList([]const u8) = .empty;
    for (out) |r| if (r == .notify and r.notify.level != .err) try list.append(a, r.notify.text);
    return list.items;
}

/// Asserts `got` equals `want`, printing both on a difference.
pub fn expectTexts(want: []const []const u8, got: []const []const u8) !void {
    const same = want.len == got.len and for (want, got) |w, g| {
        if (!std.mem.eql(u8, w, g)) break false;
    } else true;
    if (same) return;
    std.debug.print("want:\n", .{});
    for (want) |w| std.debug.print("  {s}\n", .{w});
    std.debug.print("got:\n", .{});
    for (got) |g| std.debug.print("  {s}\n", .{g});
    return error.TestExpectedEqual;
}

/// A well-formed `sha256` for `url` package specs.
pub const SHA = "9f2c000000000000000000000000000000000000000000000000000000000001";

/// Fails, printing them, when `out` holds any request.
pub fn expectNoRequests(out: []const Request) !void {
    if (out.len == 0) return;
    for (out) |r| switch (r) {
        .notify => |n| std.debug.print("notify {t}: {s}\n", .{ n.level, n.text }),
        .command => |c| std.debug.print("command {s} {s}\n", .{ c.name, c.args }),
    };
    return error.TestUnexpectedRequests;
}

/// Asserts `tb` is the empty config's table (Rust `Table::default()`).
pub fn expectDefault(tb: *const config.Table) !void {
    try std.testing.expect(tb.opts.eql(&config.options.Options{}));
    try std.testing.expectEqual(0, tb.opts_set);
    try std.testing.expectEqualDeep([4]u64{ 0, 0, 0, 0 }, tb.opts_src);
    try std.testing.expectEqual(0, tb.keymaps.len);
    for (tb.sims) |s| try std.testing.expect(s == null);
    for (tb.steps) |s| try std.testing.expect(s == null);
    const lens = [_]usize{
        tb.plugin_opts.items.len,
        tb.hosts.items.len,
        tb.pdk_roots.items.len,
        tb.custom.items.len,
        tb.from_init.items.len,
        tb.packs.items.len,
        tb.builtins_off.items.len,
        tb.bundles.items.len,
        tb.hooks.items.len,
        tb.groups.items.len,
        tb.commands.items.len,
        tb.layouts.items.len,
    };
    for (lens) |n| try std.testing.expectEqual(0, n);
}
