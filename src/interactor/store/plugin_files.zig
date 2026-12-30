//! The person's plugin files, `lua/plugins/*.lua` of the config root, as the Marketplace reads and
//! changes them. Each returns a spec, or a list of them, and may hold any Lua around it: they are
//! read by running them in a config of their own that is thrown away. A change touches the fields
//! that change in the file that names the plugin, or writes a file of its own; what a person wrote
//! around them stays. Every change is read back before it is written: one that would not say what
//! was asked is refused, with the file to edit by hand.
//!
//! The store file of before (`lua/store.lua`) is read under them; the first change moves its specs
//! into files and leaves its bundles. Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const config = @import("../../entity/config/config.zig");
const platform = @import("../platform/platform.zig");
const lua_edit = @import("../spines/lua_edit.zig");

const Context = platform.Context;
const PackSpec = config.table.PackSpec;
const StoreFile = config.store.StoreFile;
const fs = platform.fs;

/// How a file the Marketplace adds begins.
const NEW = "-- From the Marketplace, and yours to change: it edits only the lines it must.\n" ++
    "---@type schemify.Pack\nreturn {\n}\n";
/// The longest row kept on one line; past it a table has a word a line.
const LINE_MAX = 96;

/// What the plugin files under config root `root` say, in `a`.
pub fn read(ctx: *const Context, a: Allocator, root: []const u8) Allocator.Error!StoreFile {
    assert(root.len > 0);
    return parse(ctx, a, root, try filesOf(ctx, a, root));
}

fn filesOf(ctx: *const Context, a: Allocator, root: []const u8) Allocator.Error![]config.File {
    const none = try std.fs.path.join(a, &.{ root, "lua/plugins/.none" }); // no init file
    const all = (try platform.config_files.sources(ctx.io, a, root, none, null)).files;
    return a.dupe(config.File, all);
}

fn parse(
    ctx: *const Context,
    a: Allocator,
    root: []const u8,
    files: []const config.File,
) Allocator.Error!StoreFile {
    const src: config.Sources = .{ .root = root, .files = files };
    const env: config.Env = .{
        .home = ctx.environ.get("HOME"),
        .userprofile = ctx.environ.get("USERPROFILE"),
    };
    var said: std.ArrayList(config.Request) = .empty; // the start says them
    var c = try config.Config.load(ctx.gpa, .user, &src, env, a, &said);
    defer c.deinit();
    for (said.items) |r| switch (r) {
        .notify => |n| c.store.broken = c.store.broken or n.level == .err,
        .command => {},
    };
    return c.store.dupe(a);
}

/// A number that changes when a plugin file, or the store file of before, does.
pub fn stamp(ctx: *const Context, a: Allocator, root: []const u8) Allocator.Error!u64 {
    assert(root.len > 0);
    var h = std.hash.Wyhash.init(0);
    const dir = try std.fs.path.join(a, &.{ root, config.store.DIR });
    var paths: std.ArrayList([]const u8) = .empty;
    try paths.append(a, try std.fs.path.join(a, &.{ root, config.store.FILE }));
    if (fs.isDir(ctx.io, dir)) for (try fs.children(ctx.io, a, dir)) |name| {
        if (std.mem.endsWith(u8, name, ".lua")) {
            try paths.append(a, try std.fs.path.join(a, &.{ dir, name }));
        }
    };
    for (paths.items) |p| {
        const st = std.Io.Dir.cwd().statFile(ctx.io, p, .{}) catch continue;
        h.update(p);
        h.update(std.mem.asBytes(&st.mtime.nanoseconds));
        h.update(std.mem.asBytes(&st.size));
    }
    return h.final();
}

/// Makes the plugin files under `root` say `next`. Null, or why not: nothing is written then.
pub fn save(
    ctx: *const Context,
    a: Allocator,
    root: []const u8,
    next: *const StoreFile,
) Allocator.Error!?[]const u8 {
    assert(root.len > 0);
    const files = try filesOf(ctx, a, root);
    const now = try parse(ctx, a, root, files);
    var edit: Edit = .{ .a = a };
    for (files) |f| try edit.files.append(a, f);
    for (next.specs.items) |*s| if (!says(&now, next, s)) {
        const file = try homeOf(a, &now, s.name);
        try edit.set(file, try fieldsOf(a, s, next.isOff(s.name)));
    };
    for (next.off.items) |name| {
        if (hasSpec(next, name)) continue; // with its spec, above
        const home = now.fileOf(name);
        const moved = home == null or std.mem.eql(u8, home.?, config.store.FILE);
        if (now.isOff(name) and !moved) continue;
        const file = try homeOf(a, &now, name);
        try edit.set(file, &.{
            .{ .name = "builtin", .lua = try quoted(a, name) },
            .{ .name = "enabled", .lua = "false" },
        });
    }
    for (now.homes.items) |h| if (!next.names(h.name)) {
        if (!std.mem.eql(u8, h.file, config.store.FILE)) try edit.remove(h.file);
    };
    try edit.old(next);
    // Read back what it would say.
    const got = try parse(ctx, a, root, edit.files.items);
    if (got.broken and !now.broken) return "that would leave an error in your plugin files";
    if (try differs(a, &got, next, &now)) |why| return why;
    return edit.write(ctx, root);
}

/// The files as a change leaves them.
const Edit = struct {
    a: Allocator,
    files: std.ArrayList(config.File) = .empty,
    /// The files written, and those taken away.
    changed: std.ArrayList([]const u8) = .empty,
    gone: std.ArrayList([]const u8) = .empty,

    fn at(e: *Edit, path: []const u8) ?*config.File {
        for (e.files.items) |*f| if (std.mem.eql(u8, f.path, path)) return f;
        return null;
    }

    fn put(e: *Edit, path: []const u8, bytes: []const u8) Allocator.Error!void {
        if (e.at(path)) |f| f.bytes = bytes else {
            try e.files.append(e.a, .{ .path = path, .bytes = bytes });
        }
        for (e.changed.items) |c| if (std.mem.eql(u8, c, path)) return;
        try e.changed.append(e.a, path);
    }

    /// Sets `fields` of the spec file `path` returns, a new file when it is not there.
    fn set(e: *Edit, path: []const u8, fields: []const lua_edit.Field) Allocator.Error!void {
        const text = if (e.at(path)) |f| f.bytes else NEW;
        try e.put(path, try lua_edit.setFields(e.a, text, fields));
    }

    fn remove(e: *Edit, path: []const u8) Allocator.Error!void {
        for (e.files.items, 0..) |f, i| if (std.mem.eql(u8, f.path, path)) {
            _ = e.files.orderedRemove(i);
            return e.gone.append(e.a, path);
        };
    }

    /// The store file of before keeps its bundles alone.
    fn old(e: *Edit, next: *const StoreFile) Allocator.Error!void {
        const path = config.store.FILE;
        if (next.bundles.items.len == 0) return e.remove(path);
        var text: std.ArrayList(u8) = .empty;
        try config.store.write(e.a, &.{ .bundles = next.bundles }, &text);
        if (e.at(path)) |f| if (std.mem.eql(u8, f.bytes, text.items)) return;
        try e.put(path, text.items);
    }

    /// Writes the changed files, then takes the others away; null, or the first that failed.
    fn write(e: *Edit, ctx: *const Context, root: []const u8) Allocator.Error!?[]const u8 {
        for (e.changed.items) |p| {
            const f = e.at(p) orelse continue;
            const path = try std.fs.path.join(e.a, &.{ root, p });
            if (try fs.writeAtomic(ctx.io, e.a, path, f.bytes)) |why| return why;
        }
        for (e.gone.items) |p| {
            const path = try std.fs.path.join(e.a, &.{ root, p });
            if (try fs.remove(ctx.io, e.a, path)) |why| return why;
        }
        return null;
    }
};

/// The file that says `name`; the Marketplace's own for one that none says yet.
fn homeOf(a: Allocator, now: *const StoreFile, name: []const u8) Allocator.Error![]const u8 {
    const home = now.fileOf(name) orelse return config.store.fileFor(a, name);
    return if (std.mem.eql(u8, home, config.store.FILE)) config.store.fileFor(a, name) else home;
}

fn find(f: *const StoreFile, name: []const u8) ?*const PackSpec {
    for (f.specs.items) |*s| if (std.mem.eql(u8, s.name, name)) return s;
    return null;
}

fn hasSpec(f: *const StoreFile, name: []const u8) bool {
    return find(f, name) != null;
}

/// Whether a plugin file (not the store file of before) says spec `s` of `next` already.
fn says(now: *const StoreFile, next: *const StoreFile, s: *const PackSpec) bool {
    const home = now.fileOf(s.name) orelse return false;
    if (std.mem.eql(u8, home, config.store.FILE)) return false;
    if (now.isOff(s.name) != next.isOff(s.name)) return false;
    const was = find(now, s.name) orelse return false;
    return same(was, s);
}

/// Whether two specs install the same and are granted the same: what the Marketplace changes.
fn same(x: *const PackSpec, y: *const PackSpec) bool {
    if (!sameSource(&x.source, &y.source) or x.grant.len != y.grant.len) return false;
    for (x.grant, y.grant) |p, q| if (!std.mem.eql(u8, p, q)) return false;
    const b = x.bundle orelse "";
    return std.mem.eql(u8, b, y.bundle orelse "");
}

// tidy: allow-fn(recursion) an index entry's pin is never an index entry: one level
fn sameSource(x: *const config.table.Source, y: *const config.table.Source) bool {
    if (std.meta.activeTag(x.*) != std.meta.activeTag(y.*)) return false;
    return switch (x.*) {
        .git => |g| std.mem.eql(u8, g.url, y.git.url) and
            std.mem.eql(u8, g.rev orelse "", y.git.rev orelse ""),
        .url => |u| std.mem.eql(u8, u.url, y.url.url) and std.mem.eql(u8, u.sha256, y.url.sha256),
        .path => |p| std.mem.eql(u8, p, y.path),
        .builtin => |b| std.mem.eql(u8, b, y.builtin),
        .file => |f| std.mem.eql(u8, f.path, y.file.path) and
            std.mem.eql(u8, f.sha256, y.file.sha256),
        .index => |i| std.mem.eql(u8, i.version, y.index.version) and
            sameSource(i.fetch, y.index.fetch),
    };
}

/// Why files that say `got` do not say `next`, naming the file to edit; null when they do.
fn differs(
    a: Allocator,
    got: *const StoreFile,
    next: *const StoreFile,
    now: *const StoreFile,
) Allocator.Error!?[]const u8 {
    const f = "{s} is written in a way the Marketplace cannot change: edit {s} in it yourself";
    for (next.specs.items) |*s| {
        const is = find(got, s.name);
        if (is != null and same(is.?, s) and got.isOff(s.name) == next.isOff(s.name)) continue;
        return try std.fmt.allocPrint(a, f, .{ try homeOf(a, now, s.name), s.name });
    }
    for (next.off.items) |name| if (!got.isOff(name)) {
        return try std.fmt.allocPrint(a, f, .{ try homeOf(a, now, name), name });
    };
    // A file of several plugins went with one of them, or keeps the one to take out.
    for (now.homes.items) |h| if (got.names(h.name) != next.names(h.name)) {
        return try std.fmt.allocPrint(a, f, .{ h.file, h.name });
    };
    return null;
}

const Field = lua_edit.Field;

/// The fields of spec `s` as its file has them; null where it has none of that name.
// tidy: allow-fn(allocation-in-loop) a handful of grants
fn fieldsOf(a: Allocator, s: *const PackSpec, off: bool) Allocator.Error![]const Field {
    var version: ?[]const u8 = null;
    var index: ?[]const u8 = null;
    const from = switch (s.source) {
        .index => |i| blk: {
            index = s.name;
            version = i.version;
            break :blk i.fetch.*;
        },
        else => s.source,
    };
    var src: ?[]const u8 = null;
    var rev: ?[]const u8 = null;
    var url: ?[]const u8 = null;
    var sha: ?[]const u8 = null;
    var file: ?[]const u8 = null;
    var path: ?[]const u8 = null;
    var builtin: ?[]const u8 = null;
    switch (from) {
        .git => |g| {
            src = g.url;
            rev = g.rev;
        },
        .url => |u| {
            url = u.url;
            sha = u.sha256;
        },
        .file => |f| {
            file = f.path;
            sha = f.sha256;
        },
        .path => |p| path = p,
        .builtin => |b| builtin = b,
        .index => unreachable, // an index entry pins one of the others
    }
    // One whose source does not say its name says it itself.
    const named = index == null and builtin == null;
    var out: std.ArrayList(Field) = .empty;
    for ([_]struct { []const u8, ?[]const u8 }{
        .{ "builtin", builtin }, .{ "index", index },     .{ "name", if (named) s.name else null },
        .{ "version", version }, .{ "src", src },         .{ "rev", rev },
        .{ "url", url },         .{ "file", file },       .{ "path", path },
        .{ "sha256", sha },      .{ "bundle", s.bundle },
    }) |f| try out.append(a, .{
        .name = f[0],
        .lua = if (f[1]) |v| try quoted(a, v) else null,
    });
    try out.append(a, .{ .name = "grant", .lua = try words(a, s.grant) });
    try out.append(a, .{ .name = "enabled", .lua = if (off) "false" else null });
    return out.items;
}

fn quoted(a: Allocator, v: []const u8) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try config.settings.quote(a, &out, v);
    return out.items;
}

/// `list` as a Lua table of strings, one to a line when they are long; null for none.
fn words(a: Allocator, list: []const []const u8) Allocator.Error!?[]const u8 {
    if (list.len == 0) return null;
    const row = "  grant = ".len + 4;
    var wide: usize = row;
    for (list) |w| wide += w.len + 4;
    var out: std.ArrayList(u8) = .empty;
    const many = wide > LINE_MAX;
    try out.appendSlice(a, if (many) "{\n" else "{ ");
    for (list, 0..) |w, i| {
        if (many) try out.appendSlice(a, "    ") else if (i > 0) try out.appendSlice(a, ", ");
        try config.settings.quote(a, &out, w);
        if (many) try out.appendSlice(a, ",\n");
    }
    try out.appendSlice(a, if (many) "  }" else " }");
    return out.items;
}
