//! The `runs config` executors: `settings.set`, `config.read`, `config.stage`. The gate asks before
//! each write, every time: effect `settings` never becomes allow, and a `user_only` or
//! policy-locked option is denied (`call.zig` `gate`). `settings.set` writes through the loaded
//! config (`Config.setSetting`), then the scope's `lua/settings.lua`; `config.stage` is a staged
//! diff: the ask shows it (`diff`) and the yes writes the init file, after which the app reloads
//! the config (`Harness.config_writes` moves).

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const json = @import("../../../entity/json/json.zig");
const config = @import("../../../entity/config/config.zig");
const platform = @import("../../platform/platform.zig");
const toolcenter = @import("../../../entity/toolcenter/toolcenter.zig");
const call_mod = @import("call.zig");
const Harness = call_mod.Harness;
const Reply = call_mod.Reply;
const Tool = toolcenter.Tool;
const Args = toolcenter.Args;

/// An init file `config.read` and `config.stage` read at most.
const INIT_MAX: usize = 1 << 20;
/// Diff lines an ask shows.
const DIFF_MAX = 40;
/// Lines whose addition names a program or a grant: the card lists them.
const NOTED = [_][]const u8{
    "schemify.sim",      "schemify.tool",     "schemify.step",
    "schemify.pack.add", "schemify.pdk_root",
};

/// Runs a settings or init-file row after the gate (a write asked first).
pub fn run(h: *Harness, a: Allocator, t: *const Tool, args: Args) Allocator.Error!Reply {
    assert(t.runs == .config);
    if (eql(t.name, "settings.set")) return settingsSet(h, a, args);
    const scope = args.str("scope");
    const path = (try initPath(h, a, scope)) orelse return .{ .err = try std.fmt.allocPrint(
        a,
        "{s}: no {s} init file in this run",
        .{ t.name, scope },
    ) };
    const old = try readInit(h, a, path);
    if (eql(t.name, "config.read")) {
        var out: std.ArrayList(u8) = .empty;
        try out.appendSlice(a, "{\"scope\":");
        try json.writeStr(args.str("scope"), a, &out);
        try out.appendSlice(a, ",\"text\":");
        try json.writeStr(old, a, &out);
        try out.append(a, '}');
        return .{ .done = out.items };
    }
    const text = args.str("text");
    if (text.len > INIT_MAX) return .{ .err = "config.stage: the text is longer than 1 MiB" };
    if (try platform.fs.writeAtomic(h.ports.ctx.?.io, a, path, text)) |e| {
        return .{ .err = try std.fmt.allocPrint(a, "config.stage: {s}", .{e}) };
    }
    try @import("undo.zig").recordFile(h, path, "init.lua", .{ .bytes = old }, text);
    h.config_writes +%= 1;
    return .{ .done = "{\"written\":true,\"note\":\"the person accepted it; " ++
        "the config reloads\"}" };
}

/// The ask's card for `config.stage`: scope, label, the added and removed lines (`+`/`-`),
/// and each added line that names a program or a grant.
pub fn stageCard(h: *const Harness, a: Allocator, args: Args) Allocator.Error![]const u8 {
    const scope = args.str("scope");
    const path = try initPath(h, a, scope) orelse "";
    const old = if (path.len > 0) try readInit(h, a, path) else "";
    var out: std.ArrayList(u8) = .empty;
    try out.print(a, "change your {s} init file ({s})?", .{ scope, args.str("label") });
    var shown: usize = 0;
    var noted: std.ArrayList(u8) = .empty;
    for ([_]struct { []const u8, []const u8, u8 }{
        .{ old, args.str("text"), '-' },
        .{ args.str("text"), old, '+' },
    }) |side| {
        var it = std.mem.splitScalar(u8, side[0], '\n');
        // Bounded by the text's lines; each is looked up in the other text.
        while (it.next()) |l| {
            if (l.len == 0 or hasLine(side[1], l)) continue;
            if (shown < DIFF_MAX) try out.print(a, "\n{c} {s}", .{ side[2], l });
            shown += 1;
            if (side[2] == '+') for (NOTED) |n| if (std.mem.indexOf(u8, l, n) != null) {
                try noted.print(a, "\n  {s}", .{l});
                break;
            };
        }
    }
    if (shown > DIFF_MAX) try out.print(a, "\n… {d} more changed lines", .{shown - DIFF_MAX});
    if (noted.items.len > 0) try out.print(a, "\nIt names programs or grants:{s}", .{noted.items});
    assert(out.items.len > 0);
    return out.items;
}

/// Whether `config.stage` changes only options the agent may set itself (`settings.set`): the
/// init file before and after is nothing but comments and `schemify.opt.<key> = <literal>`
/// lines, and each option only the person sets (`user_only`) or a plugin declares is the same
/// in both. A file with any other Lua is a program: what it does cannot be judged by reading.
pub fn ordinary(h: *const Harness, a: Allocator, args: Args) Allocator.Error!bool {
    assert(eql(args.tool.name, "config.stage"));
    const path = (try initPath(h, a, args.str("scope"))) orelse return false;
    const before: []const u8 = switch (try platform.fs.read(h.ports.ctx.?.io, a, path)) {
        .ok => |b| b,
        .err => if (std.Io.Dir.cwd().statFile(h.ports.ctx.?.io, path, .{})) |_|
            return false
        else |e| if (e == error.FileNotFound) "" else return false,
    };
    const old = try settingsOnly(a, before) orelse return false;
    const new = try settingsOnly(a, args.str("text")) orelse return false;
    return try keeps(&old, &new) and try keeps(&new, &old);
}

/// `src` as a settings file; null when a line is anything else. Lua ends a line at `\r` too,
/// and a `--[` comment may span lines: neither is read here.
fn settingsOnly(a: Allocator, src: []const u8) Allocator.Error!?config.settings.Settings {
    if (src.len > INIT_MAX or !std.unicode.utf8ValidateSlice(src)) return null;
    if (std.mem.indexOfScalar(u8, src, '\r') != null) return null;
    if (std.mem.indexOf(u8, src, "--[") != null) return null;
    var why: std.ArrayList([]const u8) = .empty;
    const s = try config.settings.Settings.parse(a, src, .release, &why);
    assert(s.len() <= config.settings.ROWS_MAX);
    return if (why.items.len == 0) s else null;
}

/// Whether every row of `x` the person alone decides has the same value in `y`.
fn keeps(x: *const config.settings.Settings, y: *const config.settings.Settings) !bool {
    for (x.keys.items, x.literals.items) |key, lit| {
        const row = config.options.find(key);
        if (row != null and !config.options.OPTIONS[row.?].user_only) continue;
        if (!eql(lit, y.get(key) orelse return false)) return false;
    }
    assert(x.keys.items.len == x.literals.items.len);
    return true;
}

/// The ask's card for `settings.set`: key, old → new, scope.
pub fn setCard(h: *const Harness, a: Allocator, args: Args) Allocator.Error![]const u8 {
    const scope = scopeOf(args.str("scope"));
    const key = args.str("key");
    const file = if (h.ports.config) |c| &c.settings[@backingInt(scope)] else null;
    const old: []const u8 = if (file) |f| f.get(key) orelse "(unset)" else "?";
    return std.fmt.allocPrint(a, "set {s} in your {s} settings: {s} → {s}?", .{
        key, @tagName(scope), old, args.optStr("value") orelse "(reset)",
    });
}

fn settingsSet(h: *Harness, a: Allocator, args: Args) Allocator.Error!Reply {
    assert(h.ports.ctx != null);
    assert(args.tool.runs == .config);
    const cfg = h.ports.config orelse return .{ .err = "settings.set: no config in this run" };
    const scope = scopeOf(args.str("scope"));
    const dir = h.ports.config_dirs[@backingInt(scope)];
    if (dir.len == 0) return .{ .err = try std.fmt.allocPrint(a, "settings.set: no {s} " ++
        "settings file in this run", .{@tagName(scope)}) };
    const key = args.str("key");
    const before = cfg.settings[@backingInt(scope)].get(key);
    // The checkpoint's copy of the old literal, taken before the write.
    const old = if (before) |b| try a.dupe(u8, b) else null;
    const value = args.optStr("value");
    if (try cfg.setSetting(scope, key, value, a)) |why| {
        // settings.list shows a word without Lua's quotes: taken as written there too.
        const v = value orelse "";
        const bare = v.len > 0 and std.mem.indexOfAny(u8, v, "\"'\\\n") == null;
        const quoted = if (bare) try std.fmt.allocPrint(a, "\"{s}\"", .{v}) else v;
        if (!bare or try cfg.setSetting(scope, key, quoted, a) != null) {
            return .{ .err = try std.fmt.allocPrint(a, "settings.set: {s} (settings.list gives " ++
                "each option's type)", .{why}) };
        }
    }
    if (try persistSettings(h, a, scope, key)) |e| {
        return .{ .err = try std.fmt.allocPrint(a, "settings.set: {s}", .{e}) };
    }
    const now = cfg.settings[@backingInt(scope)].get(key);
    try @import("undo.zig").recordSetting(h, scope, key, old, now);
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "{\"key\":");
    try json.writeStr(key, a, &out);
    try out.print(a, ",\"scope\":\"{s}\",\"value\":", .{@tagName(scope)});
    if (args.optStr("value")) |v| try json.writeStr(v, a, &out) else try out.appendSlice(a, "null");
    try out.append(a, '}');
    return .{ .done = out.items };
}

/// Writes the loaded config's value of `key` to `scope`'s settings file, whose other lines stay;
/// the failure text or null.
pub fn persistSettings(
    h: *Harness,
    a: Allocator,
    scope: config.settings.Scope,
    key: []const u8,
) Allocator.Error!?[]const u8 {
    const cfg = h.ports.config orelse return "no config in this run";
    const dir = h.ports.config_dirs[@backingInt(scope)];
    if (dir.len == 0) return "no settings file in this run";
    const io = h.ports.ctx.?.io;
    const path = try std.fs.path.join(a, &.{ dir, config.settings.FILE });
    const old = switch (try platform.fs.read(io, a, path)) {
        .ok => |b| b,
        .err => "", // none yet
    };
    const now = cfg.settings[@backingInt(scope)].get(key);
    return platform.fs.writeAtomic(io, a, path, try config.settings.edit(a, a, old, key, now));
}

fn scopeOf(word: []const u8) config.settings.Scope {
    return if (eql(word, "project")) .project else .user;
}

/// `<dir>/init.lua` of `scope`'s directory; null when the run has none.
fn initPath(h: *const Harness, a: Allocator, scope: []const u8) Allocator.Error!?[]const u8 {
    const dir = h.ports.config_dirs[@backingInt(scopeOf(scope))];
    if (dir.len == 0 or h.ports.ctx == null) return null;
    return try std.fs.path.join(a, &.{ dir, "init.lua" });
}

/// The init file's text; "" when missing.
fn readInit(h: *const Harness, a: Allocator, path: []const u8) Allocator.Error![]const u8 {
    return switch (try platform.fs.read(h.ports.ctx.?.io, a, path)) {
        .ok => |b| b[0..@min(b.len, INIT_MAX)],
        .err => "",
    };
}

fn hasLine(text: []const u8, line: []const u8) bool {
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |l| if (eql(l, line)) return true;
    return false;
}

fn eql(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
}
