//! The writes the editor makes to a loaded config outside Lua: the settings overlay (`setSetting`),
//! the store's tools rows (`setTool`, `removeTool`), "Save layout as…" (`saveLayout`) and the
//! organisation's policy (`impose`). A refusal is a text, nothing changed then.

const std = @import("std");
const assert = std.debug.assert;

const config = @import("config.zig");
const table = @import("table.zig");
const options = @import("options.zig");
const settings = @import("settings.zig");
const policy = @import("policy.zig");
const tools = @import("tools.zig");
const layout = @import("layout.zig");
const programs = @import("programs.zig");

const Allocator = std.mem.Allocator;
const Config = config.Config;

/// Sets (`literal`) or removes (null) `key`'s row of `scope`'s settings file and the
/// option's value to what the layers then give. The caller writes the file.
pub fn setSetting(
    c: *Config,
    scope: settings.Scope,
    key: []const u8,
    literal: ?[]const u8,
    scratch: Allocator,
) !?[]const u8 {
    assert(c.settings[0].len() <= settings.ROWS_MAX);
    const a = c.arena_state.allocator();
    const row = options.find(key);
    if (scope == .project and row != null and options.OPTIONS[row.?].user_only) {
        return try std.fmt.allocPrint(
            scratch,
            "{s}: only your own init.lua sets it",
            .{key},
        );
    }
    if (row) |r| {
        if (literal) |l| {
            if (settings.value(
                l,
                options.OPTIONS[r].kind,
                c.env.build,
            )) |v| if (try c.table.policy.checkOpt(scratch, r, v)) |e| return e;
        } else if (c.table.policy.lockReason(r)) |why| {
            return try std.fmt.allocPrint(
                scratch,
                "{s}: {s}",
                .{ options.OPTIONS[r].key, why },
            );
        }
    }
    const file = &c.settings[@backingInt(scope)];
    if (literal) |l| {
        if (try file.set(a, key, l, c.env.build)) |e| return try scratch.dupe(u8, e);
    } else _ = file.remove(key);
    const layer = scope.layer();
    c.table.epoch +%= 1;
    const r = row orelse {
        try settings.setPlugin(a, &c.table, key, layer, literal);
        return null;
    };
    const bit = @as(u64, 1) << @intCast(r);
    const bits = &c.table.opts_src[layer.bit()];
    bits.* = (bits.* & ~bit) | (if (literal != null) bit else 0);
    const kind = options.OPTIONS[r].kind;
    const v: ?options.OptValue = switch (c.table.layerOf(r)) {
        .project => null,
        .project_settings => settings.value(c.settings[1].get(key).?, kind, c.env.build),
        .user => c.user_opts.get(r),
        .user_settings => settings.value(c.settings[0].get(key).?, kind, c.env.build),
        .default => options.Options.defaults(c.env.build).get(r),
    };
    if (v) |val| c.table.opts.set(r, val);
    var notes: std.ArrayList([]const u8) = .empty;
    const p = c.table.policy;
    try p.impose(scratch, &c.table, &notes);
    c.table.opts.assertInDomain();
    return null;
}

/// Sets `row` in the tools file and the table at once; the refusal or null.
pub fn setTool(c: *Config, row: tools.Row, scratch: Allocator) !?[]const u8 {
    const k = row.key();
    for (c.table.from_init.items) |o| if (o.eql(k)) return "set in init.lua: change it there";
    const a = c.arena_state.allocator();
    if (try tools.rowRefusal(scratch, &row)) |why| return why;
    // The caller's texts are a frame's: the table keeps the row as its file would give it back.
    var one: tools.Tools = .{};
    assert(try one.set(scratch, row) == null);
    var line: std.ArrayList(u8) = .empty;
    try one.write(scratch, &line);
    var notes: std.ArrayList([]const u8) = .empty;
    const kept = (try tools.Tools.parse(a, try a.dupe(u8, line.items), &notes)).rows.items[0];
    if (try c.tools.set(a, kept)) |e| return try scratch.dupe(u8, e);
    try tools.setIn(a, &c.table, &kept, .{ .home = c.env.home, .userprofile = c.env.userprofile });
    c.table.assertInvariants();
    return null;
}

/// Sets (`step`) or removes (null) check `role`'s `schemify.step` row of `scope`'s tools file
/// (the user's `lua/tools.lua`, the project's) and the table's step to what the layers then
/// give: the project's over the user's. The caller writes the file. The refusal or null.
pub fn setStep(
    c: *Config,
    scope: settings.Scope,
    role: programs.Role,
    step: ?programs.Step,
    scratch: Allocator,
) !?[]const u8 {
    const i = role.checkIndex() orelse return "not a check";
    if (scope == .project and !c.project_ran) c.startProject(); // a project with no file yet
    const a = c.arena_state.allocator();
    const t = &c.table;
    const src = t.steps_src[i];
    const user = &c.user_layer;
    const project = src == .project or src == .project_settings;
    const locked: settings.Layer = if (scope == .user) .user else .project;
    if ((if (scope == .user and c.project_ran) user.steps_src[i] else src) == locked) {
        return if (scope == .user) "set in init.lua: change it there" else "set in the project's init file: change it there";
    }
    const file = if (scope == .user) &c.tools else &c.project_tools;
    var kept: ?programs.Step = null; // the caller's texts are a frame's: the table keeps copies
    if (step) |s| kept = .{
        .tool = try a.dupe(u8, s.tool),
        .deck = try a.dupe(u8, s.deck),
        .args = try a.dupe(u8, s.args),
        .host = try a.dupe(u8, s.host),
        .setup = try a.dupe(u8, s.setup),
    };
    if (kept) |s| {
        const row: tools.Row = .{ .step = .{ .role = role, .step = s } };
        if (try file.set(a, row)) |why| return try scratch.dupe(u8, why);
    } else _ = file.remove(.{ .step = role });
    const own: settings.Layer = if (kept == null) .default else scope.layer();
    if (scope == .user) {
        // The project's step, when it has one, still wins.
        if (c.project_ran) {
            user.steps[i] = kept;
            user.steps_src[i] = own;
        }
        if (!project) {
            t.steps[i] = kept;
            t.steps_src[i] = own;
        }
    } else if (kept != null) {
        t.steps[i] = kept;
        t.steps_src[i] = own;
    } else {
        t.steps[i] = user.steps[i];
        t.steps_src[i] = user.steps_src[i];
    }
    t.epoch +%= 1;
    t.assertInvariants();
    return null;
}

/// Removes `key`'s row from the tools file and the table; whether there was one.
pub fn removeTool(c: *Config, key: tools.Key) table.Res(bool) {
    for (c.table.from_init.items) |o| if (o.eql(key)) return .{
        .err = "set in init.lua: change it there",
    };
    const had = c.tools.remove(key);
    if (had) tools.unapply(&c.table, key);
    for (c.tools.rows.items) |*r| assert(!r.key().eql(key));
    return .{ .ok = had };
}

/// Saves `l` in the layouts file and the table at once; appends the file's new text to
/// `text`. The refusal or null.
pub fn saveLayout(
    c: *Config,
    l: layout.Layout,
    text: *std.ArrayList(u8),
    scratch: Allocator,
) !?[]const u8 {
    assert(c.saved_layouts.items.len <= layout.LAYOUTS_MAX);
    var saved: ?usize = null;
    for (c.saved_layouts.items, 0..) |s, i| if (std.mem.eql(u8, s.name, l.name)) {
        saved = i;
    };
    var row: ?usize = null;
    for (c.table.layouts.items, 0..) |s, i| if (std.mem.eql(u8, s.name, l.name)) {
        row = i;
    };
    if (row != null and saved == null) return try std.fmt.allocPrint(
        scratch,
        "layout `{s}` is defined in init.lua",
        .{l.name},
    );
    if (saved == null and c.table.layouts.items.len >= layout.LAYOUTS_MAX) {
        return "more than 64 layouts";
    }
    const a = c.arena_state.allocator();
    if (saved) |i| c.saved_layouts.items[i] = l else try c.saved_layouts.append(a, l);
    if (row) |i| c.table.layouts.items[i] = l else try c.table.layouts.append(a, l);
    try layout.write(scratch, c.saved_layouts.items, text);
    c.table.epoch +%= 1;
    c.table.assertInvariants();
    return null;
}

/// Forgets saved layout `name` in the layouts file and the table; appends the file's new text to
/// `text`. False, nothing changed, when none has that name (one of init.lua's is not the editor's).
pub fn removeLayout(
    c: *Config,
    name: []const u8,
    text: *std.ArrayList(u8),
    scratch: Allocator,
) !bool {
    const saved = for (c.saved_layouts.items, 0..) |l, i| {
        if (std.mem.eql(u8, l.name, name)) break i;
    } else return false;
    _ = c.saved_layouts.orderedRemove(saved);
    for (c.table.layouts.items, 0..) |l, i| if (std.mem.eql(u8, l.name, name)) {
        _ = c.table.layouts.orderedRemove(i);
        break;
    };
    try layout.write(scratch, c.saved_layouts.items, text);
    c.table.epoch +%= 1;
    c.table.assertInvariants();
    return true;
}

/// Lays `p` over the table now and keeps it; one note per change.
pub fn impose(
    c: *Config,
    p: policy.Policy,
    scratch: Allocator,
    notes: *std.ArrayList([]const u8),
) !void {
    try p.impose(scratch, &c.table, notes);
    c.table.policy = p;
    c.table.epoch +%= 1;
    for (p.forced.items) |f| assert(c.table.opts.get(f.row).eql(f.value));
}
