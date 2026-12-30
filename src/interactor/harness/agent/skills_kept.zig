//! What the person decided about each skill, and when it was last used:
//! `<state>/prompt/skills`, one line each, `<on|off> <ms> <name> <where>` (`where`: `own`,
//! `agents`, `plugin`, or the project's directory). A line that does not parse is none; a file that
//! cannot be read turns nothing off. Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const platform = @import("../../platform/platform.zig");
const call_mod = @import("../tools/call.zig");
const skills = @import("skills.zig");
const Skill = skills.Skill;

/// The file, in the state directory.
const FILE = "prompt/skills";
/// Rows kept; past it the one used longest ago goes, an `off` last.
const ROWS_MAX = 512;

/// One line.
pub const Row = struct { on: bool, ms: u64, name: []const u8, where: []const u8 };

fn pathOf(h: *const call_mod.Harness, a: Allocator) Allocator.Error!?[]const u8 {
    const ctx = h.ports.ctx orelse return null;
    const dir = try platform.env.stateDir(ctx, a) orelse return null;
    return try std.fs.path.join(a, &.{ dir, FILE });
}

fn whereOf(h: *const call_mod.Harness, s: *const Skill) []const u8 {
    return switch (s.source) {
        .own => "own",
        .agents => "agents",
        .claude => "claude",
        .plugin => "plugin",
        .project => h.ports.root,
    };
}

/// The rows as the file has them now, in `a`.
pub fn read(h: *const call_mod.Harness, a: Allocator) Allocator.Error![]Row {
    var out: std.ArrayList(Row) = .empty;
    const path = try pathOf(h, a) orelse return out.items;
    const bytes = switch (try platform.fs.read(h.ports.ctx.?.io, a, path)) {
        .ok => |b| b,
        .err => return out.items,
    };
    var lines = std.mem.tokenizeScalar(u8, bytes, '\n');
    while (lines.next()) |l| {
        if (out.items.len == ROWS_MAX) break;
        var w = std.mem.splitScalar(u8, l, ' ');
        const on = w.first();
        const ms = std.fmt.parseInt(u64, w.next() orelse "", 10) catch continue;
        const name = w.next() orelse continue;
        if (!std.mem.eql(u8, on, "on") and !std.mem.eql(u8, on, "off")) continue;
        try out.append(a, .{ .on = on.len == 2, .ms = ms, .name = name, .where = w.rest() });
    }
    assert(out.items.len <= ROWS_MAX);
    return out.items;
}

/// Says on `s` what `rows` know of it.
pub fn mark(h: *const call_mod.Harness, rows: []const Row, s: *Skill) void {
    const where = whereOf(h, s);
    for (rows) |r| {
        if (!std.mem.eql(u8, r.name, s.name) or !std.mem.eql(u8, r.where, where)) continue;
        s.on = r.on;
        s.used_ms = r.ms;
        return;
    }
}

/// The person turns `s` on or off; null, or why that could not be kept.
pub fn setOn(
    h: *const call_mod.Harness,
    a: Allocator,
    s: *const Skill,
    on: bool,
) Allocator.Error!?[]const u8 {
    var row: Skill = s.*;
    row.on = on;
    return put(h, a, &row);
}

/// `s`'s text goes to the model now.
pub fn usedNow(h: *const call_mod.Harness, a: Allocator, s: *const Skill) Allocator.Error!void {
    const ctx = h.ports.ctx orelse return;
    if (try pathOf(h, a) == null) return; // nothing is remembered in this run
    var row: Skill = s.*;
    row.used_ms = @intCast(@max(std.Io.Timestamp.now(ctx.io, .real).toMilliseconds(), 1));
    if (try put(h, a, &row)) |why| std.log.warn("skills: {s}", .{why});
}

fn put(h: *const call_mod.Harness, a: Allocator, s: *const Skill) Allocator.Error!?[]const u8 {
    const path = try pathOf(h, a) orelse return "there is no state directory";
    const where = whereOf(h, s);
    if (std.mem.indexOfScalar(u8, where, '\n') != null) return "the project's path has a line end";
    var rows: std.ArrayList(Row) = .fromOwnedSlice(try read(h, a));
    for (rows.items, 0..) |r, i| {
        if (!std.mem.eql(u8, r.name, s.name) or !std.mem.eql(u8, r.where, where)) continue;
        _ = rows.orderedRemove(i);
        break;
    }
    if (rows.items.len == ROWS_MAX) {
        var old: usize = 0;
        for (rows.items, 0..) |r, i| {
            const o = rows.items[old];
            if (r.on != o.on) {
                if (r.on) old = i;
            } else if (r.ms < o.ms) old = i;
        }
        _ = rows.orderedRemove(old);
    }
    try rows.append(a, .{ .on = s.on, .ms = s.used_ms, .name = s.name, .where = where });
    var out: std.ArrayList(u8) = .empty;
    for (rows.items) |r| {
        const on: []const u8 = if (r.on) "on" else "off";
        try out.print(a, "{s} {d} {s} {s}\n", .{ on, r.ms, r.name, r.where });
    }
    assert(rows.items.len <= ROWS_MAX);
    return platform.fs.writeAtomic(h.ports.ctx.?.io, a, path, out.items);
}
