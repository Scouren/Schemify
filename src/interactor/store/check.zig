//! `schemify plugin check`: a package folder → the problems the index repository's checks and its
//! reviewers would find, each one line naming its file. The entry is built as for a preview, so the
//! index's own parser checks every field; on top come the rules a parser cannot see: grant reasons,
//! README rules, media sizes and PNG, the licence file, and that a theme holds no code and removes
//! no node the editor needs. The theme walk visits each directory's entries in name order.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const ops = @import("store_ops.zig");
const author = @import("author.zig");
const media = @import("media.zig");
const store = ops.store;
const platform = ops.platform;
const sheets = @import("../packages/packages.zig").sheets;
const ui = @import("../../entity/ui/ui.zig");
const toolcenter = @import("../../entity/toolcenter/toolcenter.zig");
const Context = ops.Context;

/// The editor's own layout nodes a theme may restyle but never remove; `core.*` is refused
/// whatever the record.
// ponytail: the skeleton by hand; read it from the editor's table if that table moves.
const REQUIRED_NODES = [_][]const u8{
    "window", "center", "work", "canvas", "dock.left", "dock.right", "dock.bottom",
};
/// Shortest grant reason, bytes: a reason says what the plugin does with the capability.
const REASON_MIN = 12;
/// Bytes of the `skill` file (the plugin host's `load.SKILL_MAX`).
const HEADER_MAX = 1 << 10;
/// Most entries the theme walk visits.
const WALK_MAX = 100_000;

const List = std.ArrayList([]const u8);

/// Every problem in the package at `dir` (absolute), as of `day`; empty when it would pass
/// the index's checks.
pub fn check(
    ctx: *const Context,
    a: Allocator,
    git: []const u8,
    dir: []const u8,
    day: i32,
) Allocator.Error![]const []const u8 {
    var out: List = .empty;
    const entry = switch (try author.entry(ctx, a, git, dir, .local, day)) {
        .ok => |b| b.entry,
        .err => |e| {
            try out.append(a, e);
            return out.items;
        },
    };
    const release = entry.releases[0];
    for (release.grants) |g| {
        const echo = std.mem.eql(u8, std.mem.trim(u8, g.reason, &std.ascii.whitespace), g.word);
        if (g.reason.len < REASON_MIN or echo) try out.append(a, try std.fmt.allocPrint(
            a,
            "listing: grant {s}: say what the plugin does with it (at least {d} bytes)",
            .{ g.word, REASON_MIN },
        ));
    }
    if (entry.kind != .pdk and entry.shown.facts.len != 0) {
        try out.append(a, "listing: fact lines are a PDK entry's (kind pdk)");
    }
    try mediaRules(ctx, a, &entry, &out);
    try readmeRules(ctx, a, dir, &entry, &out);
    try licenceFile(ctx, a, dir, entry.license, &out);
    if (entry.kind == .theme) try theme(ctx, a, dir, &out) else {
        // `entry` read the manifest already; a package with no module has none to check.
        const m = switch (try ops.packages.manifest(ctx, a, dir)) {
            .ok => |m| m,
            .err => |e| {
                try out.append(a, e);
                return out.items;
            },
        };
        try ops.packages.skills.check(ctx, a, dir, m.header.len > 0, &out);
        if (m.header.len > 0) switch (try platform.fs.read(ctx.io, a, m.header)) {
            .ok => |text| if (text.len > HEADER_MAX) {
                try out.append(a, "the manifest's `skill` file is over the 1 KiB the prompt takes");
            },
            .err => |e| try out.append(a, e),
        };
        if (m.programs.len > 0) try programs(ctx, a, m.programs, &out);
        if (m.tools.len > 0) try tools(ctx, a, m.tools, &out);
        if (m.tab.len > 0) try tab(ctx, a, m.tab_title, m.tab, &out);
        const ships = m.shipsModule(ctx);
        const bytes = if (!ships) "" else switch (try platform.fs.read(ctx.io, a, m.module)) {
            .ok => |b| b,
            .err => "",
        };
        if (ships and !std.mem.startsWith(u8, bytes, "\x00asm")) {
            try out.append(a, try std.fmt.allocPrint(
                a,
                "file://{s}: not a wasm module (build it first)",
                .{m.module},
            ));
        }
    }
    for (out.items) |l| assert(std.mem.indexOfScalar(u8, l, '\n') == null);
    assert(entry.releases.len == 1);
    return out.items;
}

/// The package's marketplace tab: a title it cannot have, a page the app refuses.
fn tab(
    ctx: *const Context,
    a: Allocator,
    title: []const u8,
    path: []const u8,
    out: *List,
) Allocator.Error!void {
    assert(path.len > 0);
    if (store.tab.titleRefusal(title, false)) |why| {
        try out.append(a, try std.fmt.allocPrint(a, "tab \"{s}\": {s}", .{ title, why }));
    }
    const text = switch (try sheets.read(ctx, a, .tab, path)) {
        .ok => |b| b,
        .err => |e| return out.append(a, e),
    };
    const first = std.mem.startsWith(u8, text, store.tab.HEADER ++ "\n");
    if (!first) return out.append(a, "tab.records:1: line 1 must be `" ++ store.tab.HEADER ++ "`");
    switch (try store.tab.confine(a, "x", text, &.{})) {
        .ok => {},
        .err => |why| try out.append(a, try std.fmt.allocPrint(a, "{s}: {s}", .{ path, why })),
    }
}

/// The rows of the package's tools: what the app refuses of them.
fn tools(ctx: *const Context, a: Allocator, path: []const u8, out: *List) Allocator.Error!void {
    const text = switch (try sheets.read(ctx, a, .tools, path)) {
        .ok => |b| b,
        .err => |e| return out.append(a, e),
    };
    var d: toolcenter.Dynamic = .empty;
    defer d.deinit(a);
    switch (try d.add(a, 0, text, .read)) {
        .ok => {},
        .rejected => |r| try out.append(a, try std.fmt.allocPrint(a, "{s}: {s}", .{ path, r.why })),
    }
}

/// The package's `programs.records`: what the app refuses of it, and a script it does not ship.
fn programs(ctx: *const Context, a: Allocator, path: []const u8, out: *List) Allocator.Error!void {
    const text = switch (try sheets.read(ctx, a, .programs, path)) {
        .ok => |b| b,
        .err => |e| return out.append(a, e),
    };
    const rows = switch (try store.programs.read(a, text, &store.programs.OURS)) {
        .ok => |r| r,
        .err => |why| return out.append(a, why),
    };
    const dir = sheets.rootOf(path);
    for (rows) |r| for (r.ways) |w| {
        assert(w.script.len == 0 or !std.fs.path.isAbsolute(w.script));
        if (w.script.len == 0) continue;
        const script = try std.fs.path.join(a, &.{ dir, w.script });
        if (!platform.fs.exists(ctx.io, script)) {
            const f = "{s}: {s} is missing";
            try out.append(a, try std.fmt.allocPrint(a, f, .{ r.id, w.script }));
        } else if (w.method.locked()) {
            const lock = try ops.program_steps.readLock(ctx, a, w.method, script);
            if (lock == .err) {
                try out.append(a, try std.fmt.allocPrint(a, "{s}: {s}", .{ r.id, lock.err }));
            }
        }
        if (w.sha256.len > 0 and std.mem.startsWith(u8, w.url, "file:")) {
            const f = "{s}: a file:// address is only yours";
            try out.append(a, try std.fmt.allocPrint(a, f, .{r.id}));
        }
    };
}

fn licenceFile(
    ctx: *const Context,
    a: Allocator,
    dir: []const u8,
    license: []const u8,
    out: *List,
) Allocator.Error!void {
    assert(dir.len > 0);
    for ([_][]const u8{ "LICENSE", "LICENSE.md", "LICENSE.txt", "COPYING", "LICENSES" }) |f| {
        if (platform.fs.exists(ctx.io, try std.fs.path.join(a, &.{ dir, f }))) return;
    }
    assert(license.len > 0);
    try out.append(
        a,
        try std.fmt.allocPrint(a, "license {s}: no LICENSE file in the package", .{license}),
    );
}

/// Each media file's cap, pin and PNG signature, and (the icon) its 256 × 256 size.
fn mediaRules(
    ctx: *const Context,
    a: Allocator,
    entry: *const store.Entry,
    out: *List,
) Allocator.Error!void {
    const Item = struct { m: store.Media, cap: usize, icon: bool };
    const s = &entry.shown;
    assert(entry.releases.len > 0);
    var all: std.ArrayList(Item) = .empty;
    if (s.icon) |m| try all.append(a, .{ .m = m, .cap = store.ICON_MAX, .icon = true });
    if (s.banner) |m| try all.append(a, .{ .m = m, .cap = store.BANNER_MAX, .icon = false });
    for (s.screenshots) |x| try all.append(
        a,
        .{ .m = x.media, .cap = store.SHOT_MAX, .icon = false },
    );
    for (s.images) |m| try all.append(a, .{ .m = m, .cap = store.SHOT_MAX, .icon = false });
    for (all.items) |it| switch (try media.media(ctx, a, &it.m, it.cap, null)) {
        .err => |e| try out.append(a, e),
        .ok => |b| if (it.icon and !std.meta.eql(pngSize(b), .{ store.ICON_PX, store.ICON_PX })) {
            try out.append(
                a,
                try std.fmt.allocPrint(a, "{s}: the icon is not 256 × 256", .{it.m.url}),
            );
        },
    };
    assert(all.items.len <= 2 + s.screenshots.len + s.images.len);
}

/// README rules: no raw HTML; every image alone on its line and listed as an `image`.
fn readmeRules(
    ctx: *const Context,
    a: Allocator,
    dir: []const u8,
    entry: *const store.Entry,
    out: *List,
) Allocator.Error!void {
    const path = try std.fs.path.join(a, &.{ dir, author.README });
    const text = switch (try platform.fs.read(ctx.io, a, path)) {
        .ok => |b| b,
        .err => "",
    };
    const base = entry.readme orelse "";
    assert(dir.len > 0);
    var fence = false;
    var it = store.lines(text);
    var n: u32 = 0;
    var plain: std.ArrayList(u8) = .empty; // one line's text outside backticks, reused
    while (it.next()) |line| {
        n += 1;
        const t = std.mem.trim(u8, line, &std.ascii.whitespace);
        if (std.mem.startsWith(u8, t, "```")) fence = !fence;
        if (fence) continue;
        plain.clearRetainingCapacity();
        var parts = std.mem.splitScalar(u8, t, '`');
        var odd = false;
        while (parts.next()) |p| : (odd = !odd) if (!odd) try plain.appendSlice(a, p);
        const at = try std.fmt.allocPrint(a, author.README ++ ":{d}", .{n});
        if (htmlTag(plain.items)) try out.append(a, try std.fmt.allocPrint(
            a,
            "{s}: raw HTML is not shown in the store; use markdown",
            .{at},
        ));
        const alone = std.mem.startsWith(u8, t, "![") and std.mem.endsWith(u8, t, ")");
        if (std.mem.indexOf(u8, plain.items, "![") != null and !alone) {
            try out.append(
                a,
                try std.fmt.allocPrint(a, "{s}: an image shows only alone on its line", .{at}),
            );
        }
        const cut = if (alone) std.mem.lastIndexOf(u8, t, "](") else null;
        if (cut) |c| {
            assert(c >= 2);
            assert(c + 2 < t.len);
            const link = t[c + 2 .. t.len - 1];
            const full = try store.resolve(a, base, link);
            const listed = for (entry.shown.images) |m| {
                if (full != null and std.mem.eql(u8, m.url, full.?)) break true;
            } else false;
            if (std.mem.indexOf(u8, link, "://") != null or !listed) {
                try out.append(a, try std.fmt.allocPrint(
                    a,
                    "{s}: images come from the package: list `image {s}` in listing",
                    .{ at, link },
                ));
            }
        }
    }
}

fn htmlTag(plain: []const u8) bool {
    assert(plain.len < 1 << 32);
    for (plain, 0..) |c, i| {
        if (c != '<' or i + 1 >= plain.len) continue;
        assert(i + 1 < plain.len);
        const b = plain[i + 1];
        if (std.ascii.isAlphabetic(b) or b == '/' or b == '!') return true;
    }
    return false;
}

/// A theme holds no module and its records remove no node the editor needs.
fn theme(ctx: *const Context, a: Allocator, dir: []const u8, out: *List) Allocator.Error!void {
    var stack: List = .empty;
    try stack.append(a, dir);
    var seen: usize = 0;
    while (stack.pop()) |d| {
        for (try platform.fs.children(ctx.io, a, d)) |name| {
            seen += 1;
            assert(seen < WALK_MAX);
            const p = try std.fs.path.join(a, &.{ d, name });
            const skip = std.mem.eql(u8, name, ".git") or std.mem.eql(u8, name, "target") or
                std.mem.eql(u8, name, "node_modules");
            if (!skip and platform.fs.isDir(ctx.io, p)) {
                try stack.append(a, p);
            } else if (std.mem.endsWith(u8, name, ".wasm")) {
                try out.append(a, try std.fmt.allocPrint(a, "{s}: a theme holds no code", .{p}));
            } else {
                const many = std.mem.eql(u8, std.fs.path.basename(d), sheets.THEMES) and
                    std.mem.endsWith(u8, name, ".lua");
                const lua = many or std.mem.eql(u8, name, "theme.lua");
                if (lua or std.mem.endsWith(u8, name, ".records")) try records(ctx, a, p, out);
            }
        }
    }
    assert(stack.items.len == 0);
}

/// One records file's lines the app would drop (`ui.refusal`), and those that remove a node the
/// editor needs.
fn records(ctx: *const Context, a: Allocator, path: []const u8, out: *List) Allocator.Error!void {
    assert(path.len > 0);
    const text = switch (try sheets.read(ctx, a, .ui, path)) {
        .ok => |b| b,
        .err => |e| return out.append(a, e),
    };
    // A line of a Lua file's records is no line of the file: the record says which row it is.
    const lua = std.mem.endsWith(u8, path, ".lua");
    var strings: ui.Strings = .{};
    defer strings.deinit(a);
    var it = store.lines(text);
    var n: u32 = 0;
    while (it.next()) |line| {
        n += 1;
        assert(n <= text.len);
        var w = std.mem.tokenizeAny(u8, line, &std.ascii.whitespace);
        const first = w.next() orelse "";
        const id = w.next() orelse "";
        if (std.mem.startsWith(u8, id, "core.")) {
            try out.append(a, try std.fmt.allocPrint(
                a,
                "{s}: `core.` nodes are the editor's; the record is dropped",
                .{try whereIn(a, path, n, line, lua)},
            ));
        } else if (std.mem.eql(u8, first, "remove") and required(id)) {
            try out.append(a, try std.fmt.allocPrint(
                a,
                "{s}: removes `{s}`, which the editor needs",
                .{ try whereIn(a, path, n, line, lua), id },
            ));
        } else if (try dropped(a, &strings, line)) |r| {
            var buf: [512]u8 = undefined;
            const why = r.text(&strings, &buf);
            const at = try whereIn(a, path, n, line, lua);
            try out.append(a, try std.fmt.allocPrint(a, "{s}: {s}", .{ at, why }));
        }
    }
}

/// `<path>:<line>`, or for a Lua file `<path>: <the row>`.
fn whereIn(a: Allocator, path: []const u8, n: u32, row: []const u8, lua: bool) ![]const u8 {
    if (!lua) return std.fmt.allocPrint(a, "{s}:{d}", .{ path, n });
    return std.fmt.allocPrint(a, "{s}: `{s}`", .{ path, std.mem.trim(u8, row, " ") });
}

/// Why the app drops `line`, read on its own: an attribute as a node's (a style's names nothing
/// that is refused).
fn dropped(a: Allocator, strings: *ui.Strings, line: []const u8) Allocator.Error!?ui.Refusal {
    const attr = line.len > 0 and std.ascii.isWhitespace(line[0]);
    const text = if (attr) try std.mem.concat(a, u8, &.{ "node a panel\n", line }) else line;
    var c: ui.Contribution = .{};
    defer c.deinit(a);
    var rejects: std.ArrayList(ui.Reject) = .empty;
    ui.records.parse(a, strings, text, &c, &rejects) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.CapacityExceeded => return null, // the app takes no such file either
    };
    for (c.edits.items) |edit| if (ui.refusal(strings, edit)) |r| return r;
    return null;
}

fn required(id: []const u8) bool {
    for (REQUIRED_NODES) |x| if (std.mem.eql(u8, x, id)) return true;
    return false;
}

/// A PNG's width and height from its IHDR chunk; zeros when it has none.
pub fn pngSize(b: []const u8) [2]u32 {
    if (b.len < 24 or !std.mem.eql(u8, b[12..16], "IHDR")) return .{ 0, 0 };
    assert(b.len >= 24);
    const w = std.mem.readInt(u32, b[16..20], .big);
    const h = std.mem.readInt(u32, b[20..24], .big);
    assert(std.mem.eql(u8, b[12..16], "IHDR"));
    return .{ w, h };
}
