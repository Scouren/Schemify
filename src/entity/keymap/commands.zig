//! The one command table that menus, the keymap, plugins, the CLI, JSON-RPC and the agent all name:
//! the static core rows (`commands.Cmd`), plus plugin rows (rebuilt when the plugin composition
//! changes) and the user config's user commands.
//!
//! Tables: `plugin` (names sorted and unique, `owner` parallel, ≤ `PLUGIN_COMMANDS_MAX`) and
//! `user` (sorted, unique, each starting uppercase, ≤ `USER_COMMANDS_MAX`). Names live in a
//! byte pool per table, addressed by end offsets, so a table is three flat columns. Every
//! core name starts lowercase, so a user command never shadows one. `epoch` bumps on every
//! change. Lookups are binary searches, once per command request. Allocation failure is the
//! only error; a broken invariant is an assert.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const commands = @import("../commands/cmd.zig");
const Cmd = commands.Cmd;

/// Plugin command rows kept (architecture: commands capacity 2^12).
const PLUGIN_COMMANDS_MAX = 1 << 12;
/// User commands of the user config.
pub const USER_COMMANDS_MAX = 1024;
/// A plugin's id on the wire.
const PluginId = u32;

/// `(old, current)` command names, one row per rename. The palette and menus list command rows,
/// never this table, so an old name is never shown.
const RENAMED = [_][2][]const u8{.{ "cktimg.import", "netlist.import" }};

comptime {
    for (RENAMED) |a| for (RENAMED) |b| assert(!std.mem.eql(u8, a[0], b[1])); // no chains
}

/// The prefix of the core layer's nodes, styles and commands: a package names none of them.
pub const CORE_PREFIX = "core.";

/// Whether command `name`, its argument suffix and an old name included, answers for the person:
/// a consent command, a settings write, or any name of the core layer. What the dispatcher
/// refuses a plugin (`Caller.plugin`), no node, key or command row of a package may name either:
/// a click on it would be the person's.
pub fn personOnly(name: []const u8) bool {
    assert(name.len < 1 << 30);
    if (std.mem.startsWith(u8, current(name), CORE_PREFIX)) return true;
    const core_rows: Commands = .{};
    const target, _ = core_rows.resolveArg(name);
    return switch (target) {
        .core => |c| c.needsUser() or c.writesSettings(),
        .plugin, .user, .unknown => false,
    };
}

/// Where a command name dispatches to.
pub const Target = union(enum) {
    /// A core command.
    core: Cmd,
    /// A plugin's command, delivered as a command event to its owner.
    plugin: PluginId,
    /// A user command of the user config: runs its Lua function.
    user,
    /// Nobody implements it (a binding to a command not built yet).
    unknown,
};

/// One composed `commands` record a plugin contributed: its key (`command <name> …`) and
/// the plugin that owns it, in composition order.
/// `tab`: a button's of the marketplace tab that shows (`TAB_PREFIX`).
pub const PluginRecord = struct { key: []const u8, owner: PluginId, tab: bool = false };

/// What the commands of a package's marketplace tab start with (`ptab.<package>.`). Only the app
/// makes such a row: a plugin that declares one would take another's clicks.
pub const TAB_PREFIX = "ptab.";
/// The owner of the commands of a page the app itself answers: one of a package with no module.
pub const APP: PluginId = std.math.maxInt(PluginId);

/// Sorted, distinct names in one byte pool: name `i` is `bytes[end[i-1]..end[i]]`.
pub const Names = struct {
    bytes: std.ArrayList(u8) = .empty,
    end: std.ArrayList(u32) = .empty,

    /// The number of names.
    pub fn len(n: *const Names) usize {
        assert(n.end.items.len <= PLUGIN_COMMANDS_MAX);
        assert(n.end.items.len == 0 or n.end.items[n.end.items.len - 1] == n.bytes.items.len);
        return n.end.items.len;
    }

    /// Name `i`.
    pub fn get(n: *const Names, i: usize) []const u8 {
        assert(i < n.end.items.len);
        const start = if (i == 0) 0 else n.end.items[i - 1];
        assert(start <= n.end.items[i]);
        assert(n.end.items[i] <= n.bytes.items.len);
        return n.bytes.items[start..n.end.items[i]];
    }

    /// The row of `name`, by binary search.
    pub fn find(n: *const Names, name: []const u8) ?usize {
        assert(n.end.items.len <= PLUGIN_COMMANDS_MAX);
        var lo: usize = 0;
        var hi: usize = n.len();
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            switch (std.mem.order(u8, n.get(mid), name)) {
                .lt => lo = mid + 1,
                .gt => hi = mid,
                .eq => return mid,
            }
        }
        assert(lo <= n.len());
        return null;
    }

    fn clear(n: *Names) void {
        assert(n.end.items.len <= PLUGIN_COMMANDS_MAX);
        n.bytes.clearRetainingCapacity();
        n.end.clearRetainingCapacity();
        assert(n.len() == 0);
    }

    fn append(n: *Names, gpa: Allocator, name: []const u8) Allocator.Error!void {
        assert(n.len() == 0 or std.mem.order(u8, n.get(n.len() - 1), name) == .lt);
        try n.bytes.appendSlice(gpa, name);
        try n.end.append(gpa, @intCast(n.bytes.items.len));
        assert(std.mem.eql(u8, n.get(n.len() - 1), name));
    }

    fn deinit(n: *Names, gpa: Allocator) void {
        assert(@sizeOf(PluginId) == 4);
        assert(PLUGIN_COMMANDS_MAX > 0);
        n.bytes.deinit(gpa);
        n.end.deinit(gpa);
    }
};

/// The `commands` table's session rows: plugin commands and user commands.
pub const Commands = struct {
    plugin: Names = .{},
    /// The owner of each plugin row, parallel to `plugin`.
    owner: std.ArrayList(PluginId) = .empty,
    user: Names = .{},
    /// Bumped on every change of either table.
    epoch: u32 = 0,

    /// Frees both tables.
    pub fn deinit(t: *Commands, gpa: Allocator) void {
        assert(@sizeOf(PluginId) == 4);
        assert(PLUGIN_COMMANDS_MAX > 0);
        t.plugin.deinit(gpa);
        t.owner.deinit(gpa);
        t.user.deinit(gpa);
        t.* = undefined;
    }

    /// Rebuilds the plugin rows from the composed `commands` records whose key starts with
    /// `command `; records past `PLUGIN_COMMANDS_MAX` are dropped, and those named as a command
    /// that answers for the person (`personOnly`): a row would take its click. When two plugins
    /// declare one name, the later record in composition order wins. `scratch` holds the sort and
    /// is the caller's to reset.
    pub fn setPluginRows(
        t: *Commands,
        gpa: Allocator,
        scratch: Allocator,
        records: []const PluginRecord,
    ) Allocator.Error!void {
        const Row = struct { name: []const u8, owner: PluginId, at: u32 };
        var rows: std.ArrayList(Row) = .empty;
        try rows.ensureTotalCapacity(scratch, @min(records.len, PLUGIN_COMMANDS_MAX));
        for (records, 0..) |r, i| {
            if (rows.items.len == PLUGIN_COMMANDS_MAX) break;
            if (!std.mem.startsWith(u8, r.key, "command ")) continue;
            const name = r.key["command ".len..];
            if (personOnly(name)) continue;
            if (std.mem.startsWith(u8, name, TAB_PREFIX) and !r.tab) continue;
            rows.appendAssumeCapacity(.{ .name = name, .owner = r.owner, .at = @intCast(i) });
        }
        std.mem.sort(Row, rows.items, {}, struct {
            fn lt(_: void, a: Row, b: Row) bool {
                return switch (std.mem.order(u8, a.name, b.name)) {
                    .lt => true,
                    .gt => false,
                    .eq => a.at > b.at, // the latest record first, so it is the one kept
                };
            }
        }.lt);
        t.plugin.clear();
        t.owner.clearRetainingCapacity();
        for (rows.items, 0..) |r, i| {
            if (i > 0 and std.mem.eql(u8, rows.items[i - 1].name, r.name)) continue;
            try t.plugin.append(gpa, r.name);
            try t.owner.append(gpa, r.owner);
        }
        t.epoch +%= 1;
        assert(t.plugin.len() == t.owner.items.len);
        assert(t.plugin.len() <= PLUGIN_COMMANDS_MAX);
    }

    /// Replaces the user command rows with `names` (sorted here); a no-op when unchanged.
    /// Asserts each starts with an uppercase ASCII letter (the config validates them), that
    /// they are distinct, and that there are at most `USER_COMMANDS_MAX`.
    pub fn setUserRows(
        t: *Commands,
        gpa: Allocator,
        scratch: Allocator,
        names: []const []const u8,
    ) Allocator.Error!void {
        assert(names.len <= USER_COMMANDS_MAX);
        const rows = try scratch.dupe([]const u8, names);
        std.mem.sort([]const u8, rows, {}, lessName);
        if (sameNames(&t.user, rows)) return;
        t.user.clear();
        for (rows) |r| {
            assert(r.len > 0);
            assert(std.ascii.isUpper(r[0]));
            try t.user.append(gpa, r);
        }
        t.epoch +%= 1;
        assert(t.user.len() == names.len);
    }

    /// Resolves a name: a user command first, then a plugin row, which wins over a core command of
    /// the same name, then a core command. A renamed command's old name resolves as its current
    /// one.
    pub fn resolve(t: *const Commands, name: []const u8) Target {
        assert(t.user.len() <= USER_COMMANDS_MAX);
        assert(t.plugin.len() == t.owner.items.len);
        const n = current(name);
        if (t.user.find(n) != null) return .user;
        if (t.plugin.find(n)) |i| return .{ .plugin = t.owner.items[i] };
        if (commands.lookup(n)) |c| return .{ .core = c };
        return .unknown;
    }

    /// Resolves a name that may carry an argument suffix: an exact row first (argument
    /// empty), else `<core name>.<word>` for a command that takes a suffix, or `<plugin
    /// command>.<word>` for any plugin command, with `<word>` as the argument
    /// (`layers.set_current.3` → set_layer, `"3"`). The argument is a slice of `name`.
    pub fn resolveArg(t: *const Commands, name: []const u8) struct { Target, []const u8 } {
        assert(t.plugin.len() == t.owner.items.len);
        const exact = t.resolve(name);
        if (exact != .unknown) return .{ exact, "" };
        const dot = std.mem.lastIndexOfScalar(u8, name, '.') orelse return .{ .unknown, "" };
        const word = name[dot + 1 ..];
        if (word.len == 0) return .{ .unknown, "" };
        assert(std.mem.indexOfScalar(u8, word, '.') == null);
        return switch (t.resolve(name[0..dot])) {
            .core => |c| if (c.takesSuffix()) .{ .{ .core = c }, word } else .{ .unknown, "" },
            .plugin => |id| .{ .{ .plugin = id }, word },
            .user, .unknown => .{ .unknown, "" },
        };
    }
};

/// The current name of command `name`: its rename's target, else `name` itself.
// ponytail: linear scan of a one-row table; sort and binary-search past a few dozen rows.
pub fn current(name: []const u8) []const u8 {
    assert(RENAMED.len >= 1);
    for (RENAMED) |r| {
        if (std.mem.eql(u8, r[0], name)) {
            assert(r[1].len > 0);
            return r[1];
        }
    }
    return name;
}

fn lessName(_: void, a: []const u8, b: []const u8) bool {
    assert(a.len < 1 << 20);
    assert(b.len < 1 << 20);
    return std.mem.order(u8, a, b) == .lt;
}

fn sameNames(have: *const Names, rows: []const []const u8) bool {
    assert(rows.len <= USER_COMMANDS_MAX);
    assert(have.len() <= USER_COMMANDS_MAX);
    if (have.len() != rows.len) return false;
    for (rows, 0..) |r, i| if (!std.mem.eql(u8, have.get(i), r)) return false;
    return true;
}
