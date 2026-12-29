//! The Settings overlay's rows: one row per core option, in section order (the row number the
//! `settings.*` commands name), each with its control and current value in one scope, and the Lua
//! literal a control's change writes. Pure over a loaded `Config`: no editor, no I/O.
//!
//! Row `r` is option `ORDER[r]` of `OPTIONS`; sections are the distinct `group`s in first
//! appearance order. A refused change is text (`Lit.bad`), never an error; allocation failure is
//! the only error. ponytail: plugin options (`contribute options`) have no rows yet; add them after
//! the core rows, when a plugin declares one.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const config = @import("../../entity/config/config.zig");
const commands = @import("../../entity/commands/cmd.zig");
const options = config.options;
const settings = config.settings;
const Cmd = commands.Cmd;
const OPTIONS = options.OPTIONS;

/// The settings file a control writes.
pub const Scope = settings.Scope;
/// The sections, in first-appearance order.
pub const GROUPS = blk: {
    @setEvalBranchQuota(20_000);
    var names: [OPTIONS.len][]const u8 = undefined;
    var n: usize = 0;
    for (OPTIONS) |o| {
        var seen = false;
        for (names[0..n]) |g| seen = seen or std.mem.eql(u8, g, o.group);
        if (!seen) {
            names[n] = o.group;
            n += 1;
        }
    }
    const out: [n][]const u8 = names[0..n].*;
    break :blk out;
};

/// Row to option: the options by section, in `OPTIONS` order within one.
pub const ORDER: [OPTIONS.len]u8 = blk: {
    @setEvalBranchQuota(20_000);
    var out: [OPTIONS.len]u8 = undefined;
    var k: usize = 0;
    for (GROUPS) |g| for (OPTIONS, 0..) |o, i| if (std.mem.eql(u8, o.group, g)) {
        out[k] = i;
        k += 1;
    };
    assert(k == OPTIONS.len);
    break :blk out;
};

/// A row's control and its current value.
const Control = union(enum) {
    check: bool,
    /// The value in Lua units and the range it clamps to.
    number: struct { text: []const u8, lo: f64, hi: f64 },
    /// `at`: the chosen word (null: none, when `unset` allows it).
    choice: struct { words: []const []const u8, at: ?usize, unset: bool },
    text: []const u8,
    layers: options.Colors,
    /// The canvas layers hidden, a bit each: a check box a layer.
    hidden: u22,
};

/// One option as the overlay shows it in one scope.
pub const Row = struct {
    spec: *const options.OptSpec,
    control: Control,
    /// Why this scope cannot change it.
    lock: ?[]const u8,
    /// A layer above this scope sets it.
    note: ?[]const u8,
    /// This scope's file holds it, or a menu or a key changed it since: `Reset` undoes both.
    modified: bool,
};

/// The `hidden` option.
const HIDDEN = options.find("hidden").?;

/// What a control's change writes: the literal, or why it is refused.
const Lit = union(enum) { ok: []const u8, bad: []const u8 };

/// The options as they are, and as the config alone has them (`settings_cmd.live`).
pub const Live = struct { now: options.Options, own: options.Options };

/// Row `r` (below `OPTIONS.len`) in `scope`, showing what is on now; its texts live in `a`.
// tidy: allow(too-many-parameters) the config, what is on, and the row
pub fn row(
    a: Allocator,
    c: *const config.Config,
    live: Live,
    scope: Scope,
    r: usize,
) Allocator.Error!Row {
    assert(r < OPTIONS.len);
    const i = ORDER[r];
    const spec = &OPTIONS[i];
    const set = struct {
        c: *const config.Config,
        i: usize,
        fn at(s: @This(), l: settings.Layer) bool {
            return s.c.table.opts_src[l.bit()] & (@as(u64, 1) << @intCast(s.i)) != 0;
        }
    }{ .c = c, .i = i };
    var lock: ?[]const u8 = c.table.policy.lockReason(i);
    var note: ?[]const u8 = null;
    if (lock == null) lock, note = locks(scope, spec.user_only, set);
    return .{
        .spec = spec,
        .control = if (i == HIDDEN)
            .{ .hidden = live.now.hidden }
        else
            try control(a, live.now.get(i), spec.kind),
        .lock = lock,
        .note = note,
        .modified = c.settings[@backingInt(scope)].get(spec.key) != null or
            !live.now.get(i).eql(live.own.get(i)),
    };
}

/// The lock and the note of an option in `scope`, given which layers assigned it.
fn locks(scope: Scope, user_only: bool, set: anytype) struct { ?[]const u8, ?[]const u8 } {
    const project = set.at(.project_settings) or set.at(.project);
    return switch (scope) {
        .user => if (set.at(.user))
            .{ "set in init.lua", null }
        else
            .{ null, if (project) "the project sets it" else null },
        .project => if (user_only)
            .{ "only your own config sets it", null }
        else if (set.at(.project))
            .{ "set in the project's init file", null }
        else
            .{ null, null },
    };
}

/// A core option's control showing `v`.
fn control(a: Allocator, v: options.OptValue, kind: options.OptKind) Allocator.Error!Control {
    assert(kind != .colors or v == .colors);
    switch (v) {
        .bool => |b| return .{ .check = b },
        .colors => |cs| return .{ .layers = cs },
        else => {},
    }
    switch (kind) {
        .number => |n| {
            var t: std.ArrayList(u8) = .empty;
            try options.textOf(a, &t, v, kind);
            const s: f64 = @floatFromInt(n.scale);
            return .{ .number = .{
                .text = t.items,
                .lo = @as(f64, @floatFromInt(n.min)) / s,
                .hi = @as(f64, @floatFromInt(n.max)) / s,
            } };
        },
        .word => |w| return .{ .choice = .{
            .words = w.words,
            .at = switch (v) {
                .int => |i| std.math.cast(usize, i),
                else => null,
            },
            .unset = w.unset,
        } },
        else => {
            var t: std.ArrayList(u8) = .empty;
            try options.textOf(a, &t, v, kind);
            return .{ .text = t.items };
        },
    }
}

/// `<row>` or `<row>-<n>` as numbers (null: not a number).
pub fn rowArg(arg: []const u8) struct { ?usize, ?usize } {
    const dash = std.mem.indexOfScalar(u8, arg, '-');
    const head = arg[0 .. dash orelse arg.len];
    const word = if (dash) |d| std.fmt.parseInt(usize, arg[d + 1 ..], 10) catch null else null;
    return .{ std.fmt.parseInt(usize, head, 10) catch null, word };
}

/// The Lua literal control change `cmd` writes for `r`: a toggle, a picked word, a field's
/// text (a number clamped into its range), a layer colour (`word`: the layer).
pub fn literal(a: Allocator, r: Row, cmd: Cmd, word: ?usize, text: []const u8) !Lit {
    assert(r.spec.key.len > 0);
    var out: std.ArrayList(u8) = .empty;
    switch (r.control) {
        .check => |b| if (cmd == .settings_toggle) {
            return .{ .ok = if (b) "false" else "true" };
        },
        .choice => |c| if (cmd == .settings_pick) {
            const w = word orelse return .{ .bad = "no such choice" };
            if (w < c.words.len) {
                try settings.quote(a, &out, c.words[w]);
                return .{ .ok = out.items };
            }
            if (c.unset and w == c.words.len) return .{ .ok = "nil" };
            return .{ .bad = "no such choice" };
        },
        .number => |n| if (cmd == .settings_set) {
            const x = std.fmt.parseFloat(f64, text) catch return .{ .bad = "not a number" };
            if (!std.math.isFinite(x)) return .{ .bad = "not a number" };
            const v = options.numberValue(std.math.clamp(x, n.lo, n.hi), r.spec.kind) orelse
                return .{ .bad = "out of range" };
            try options.textOf(a, &out, v, r.spec.kind);
            return .{ .ok = out.items };
        },
        .text => if (cmd == .settings_set) {
            if (std.mem.indexOfScalar(u8, text, '\t') != null or settings.hasControlButTab(text))
                return .{ .bad = "no control characters" };
            try settings.quote(a, &out, text);
            return .{ .ok = out.items };
        },
        .layers => |cs| if (cmd == .settings_color) return layer(a, cs, word, text),
        .hidden => |now| if (cmd == .settings_toggle) {
            const l = word orelse return .{ .bad = "no such layer" };
            if (l == 0 or l >= config.table.USER_LAYERS) return .{ .bad = "no such layer" };
            const bit = @as(u22, 1) << @intCast(l);
            return .{ .ok = try std.fmt.allocPrint(a, "{d}", .{now ^ bit}) };
        },
    }
    return .{ .bad = try std.fmt.allocPrint(a, "{s} does not fit this option", .{cmd.name()}) };
}

/// The colours literal with layer `word` set to `text` (`rrggbb`; empty clears it).
fn layer(a: Allocator, cs: options.Colors, word: ?usize, text: []const u8) !Lit {
    const l = word orelse return .{ .bad = "no such layer" };
    if (l >= cs.len) return .{ .bad = "no such layer" };
    var next = cs;
    const hex = std.mem.trimStart(u8, text, "#");
    next[l] = if (hex.len == 0)
        null
    else if (hex.len == 6)
        std.fmt.parseInt(u32, hex, 16) catch return .{ .bad = "a colour is rrggbb" }
    else
        return .{ .bad = "a colour is rrggbb" };
    var out: std.ArrayList(u8) = .empty;
    try settings.literal(a, .{ .colors = next }, .colors, &out);
    return .{ .ok = out.items };
}

/// What the rows whose key says too little are called.
const TITLES = [_][2][]const u8{
    .{ "hidden", "Visible layers" }, .{ "light", "Light canvas" }, .{ "ui_zoom", "Interface size" },
};

/// `show_grid` as `Show grid`.
pub fn title(a: Allocator, key: []const u8) Allocator.Error![]const u8 {
    assert(key.len > 0);
    for (TITLES) |t| if (std.mem.eql(u8, key, t[0])) return a.dupe(u8, t[1]);
    const out = try a.dupe(u8, key);
    for (out) |*c| {
        if (c.* == '_' or c.* == '-') c.* = ' ';
    }
    out[0] = std.ascii.toUpper(out[0]);
    return out;
}

test "controls write the literals the settings file reads back" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const snap = &OPTIONS[options.find("snap").?];
    const num: Row = .{
        .spec = snap,
        .control = try control(a, .{ .int = 10_000 }, snap.kind),
        .lock = null,
        .note = null,
        .modified = false,
    };
    const eq = std.testing.expectEqualStrings;
    try eq("2.5", (try literal(a, num, .settings_set, null, "2.5")).ok);
    try eq("0.001", (try literal(a, num, .settings_set, null, "0")).ok);
    try eq("1000000", (try literal(a, num, .settings_set, null, "5e9")).ok);
    try eq("not a number", (try literal(a, num, .settings_set, null, "x")).bad);
    const check: Row = .{
        .spec = snap,
        .control = .{ .check = true },
        .lock = null,
        .note = null,
        .modified = false,
    };
    try eq("false", (try literal(a, check, .settings_toggle, null, "")).ok);
    const layers: Row = .{
        .spec = snap,
        .control = .{ .layers = @splat(null) },
        .lock = null,
        .note = null,
        .modified = false,
    };
    try eq("{ [3] = \"ff8000\" }", (try literal(a, layers, .settings_color, 3, "#ff8000")).ok);
    try eq("Show grid", try title(a, "show_grid"));
    try std.testing.expectEqual(@as(usize, 3), rowArg("3-7")[0].?);
    try std.testing.expectEqual(@as(?usize, 7), rowArg("3-7")[1]);
    try std.testing.expectEqual(OPTIONS.len, ORDER.len);
}
