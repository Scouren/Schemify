//! Capabilities: manifest grants in -> `Grants`; a grant set and an I/O request in -> allow or
//! deny. Pure, so the import path and the property test share one decision. Invariant: the `spawn`
//! bit is set exactly when `spawn` lists a binary (same for `read`).
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const abi = @import("../../abi/abi.zig");
const IoOp = @import("requests.zig").IoOp;
const project_file = @import("../spines/project_file.zig");

/// Longest project-relative path, in bytes.
const path_bytes_max: usize = 4096;

/// Capabilities granted to one plugin: a bit per `Cap`, plus the exact binaries of
/// `spawn:<binary>` and the variables of `read:<NAME>` grants (owned copies).
pub const Grants = struct {
    caps: u8 = 0,
    spawn: std.ArrayList([]const u8) = .empty,
    read_env: std.ArrayList([]const u8) = .empty,

    /// Parses manifest grants; duplicates collapse. `error.Parse` for any grant
    /// `abi.parseGrant` refuses.
    pub fn parse(
        gpa: Allocator,
        grants: []const []const u8,
    ) (error{Parse} || Allocator.Error)!Grants {
        var g: Grants = .{};
        errdefer g.deinit(gpa);
        for (grants) |grant| {
            const parsed = abi.parseGrant(grant) orelse return error.Parse;
            g.caps |= bit(parsed.cap);
            const list = switch (parsed.cap) {
                .spawn => &g.spawn,
                .read => &g.read_env,
                else => continue,
            };
            if (contains(list.items, parsed.arg)) continue;
            // tidy: allow(allocation-in-loop) owned copy of each argument, once per load
            try list.append(gpa, try gpa.dupe(u8, parsed.arg));
        }
        assert(g.has(.spawn) == (g.spawn.items.len > 0));
        assert(g.has(.read) == (g.read_env.items.len > 0));
        return g;
    }

    /// Frees the lists.
    pub fn deinit(g: *Grants, gpa: Allocator) void {
        assert(g.has(.spawn) == (g.spawn.items.len > 0));
        for (g.spawn.items) |s| gpa.free(s);
        for (g.read_env.items) |s| gpa.free(s);
        g.spawn.deinit(gpa);
        g.read_env.deinit(gpa);
        g.* = .{};
    }

    /// The grants as manifest words, in `a`.
    pub fn words(g: *const Grants, a: Allocator) Allocator.Error![]const []const u8 {
        var out: std.ArrayList([]const u8) = .empty;
        for (std.enums.values(abi.Cap)) |c| switch (c) {
            .spawn, .read => {},
            else => if (g.has(c)) try out.append(a, c.wireName()),
        };
        for (g.spawn.items) |s| try out.append(a, try std.mem.concat(a, u8, &.{ "spawn:", s }));
        for (g.read_env.items) |s| try out.append(a, try std.mem.concat(a, u8, &.{ "read:", s }));
        assert(out.items.len >= g.spawn.items.len + g.read_env.items.len);
        return out.items;
    }

    /// Returns whether `cap` is granted (for `spawn`: for at least one binary).
    pub fn has(g: *const Grants, cap: abi.Cap) bool {
        assert(@backingInt(cap) < 8);
        return g.caps & bit(cap) != 0;
    }

    /// Whether spawning exactly `binary` is granted.
    pub fn maySpawn(g: *const Grants, binary: []const u8) bool {
        const granted = contains(g.spawn.items, binary);
        assert(!granted or g.has(.spawn));
        return granted;
    }

    /// Whether reading under environment variable `name` is granted.
    pub fn mayReadEnv(g: *const Grants, name: []const u8) bool {
        const granted = contains(g.read_env.items, name);
        assert(!granted or g.has(.read));
        return granted;
    }
};

fn bit(cap: abi.Cap) u8 {
    const shift: u3 = @intCast(@backingInt(cap));
    const b = @as(u8, 1) << shift;
    assert(b != 0);
    return b;
}

fn contains(list: []const []const u8, item: []const u8) bool {
    for (list) |listed| if (std.mem.eql(u8, listed, item)) return true;
    return false;
}

/// Decides whether `g` allows an I/O request. `error.Parse` for the wrong number of
/// arguments (one for fs and fetch, at least one for spawn, none for the clipboard);
/// `error.Denied` without the capability, for a path that is not project-relative, or an
/// `argv[0]` that is not exactly a granted binary.
pub fn authorize(g: *const Grants, op: IoOp, args: []const []const u8) error{ Parse, Denied }!void {
    assert(g.has(.spawn) == (g.spawn.items.len > 0));
    const arity_ok = switch (op) {
        .fs_read, .fs_list, .fs_write, .fs_remove, .fetch => args.len == 1,
        .spawn => args.len >= 1,
        .clipboard_get, .clipboard_set => args.len == 0,
    };
    if (!arity_ok) return error.Parse;
    const allowed = switch (op) {
        .fs_read, .fs_list => if (envPath(args[0])) |env|
            g.mayReadEnv(env.name)
        else
            g.has(.read_project) and projectRelative(args[0]),
        .fs_write => g.has(.write_project) and projectRelative(args[0]),
        .fs_remove => g.has(.write_project) and removable(args[0]),
        .spawn => g.maySpawn(args[0]),
        .fetch => g.has(.network) and args[0].len > 0,
        .clipboard_get, .clipboard_set => g.has(.clipboard),
    };
    if (!allowed) return error.Denied;
    const env_read = (op == .fs_read or op == .fs_list) and envPath(args[0]) != null;
    assert(env_read or g.has(op.cap()));
}

/// A `${NAME}` or `${NAME}/<rel>` read path split into the variable and the path below it.
const EnvPath = struct { name: []const u8, rel: []const u8 };

/// Splits a `${NAME}[/<project-relative>]` read path; null when `path` does not start with
/// `${`, names no valid variable (`abi.envName`) or continues with anything else.
pub fn envPath(path: []const u8) ?EnvPath {
    if (!std.mem.startsWith(u8, path, "${")) return null;
    const rest = path[2..];
    const close = std.mem.indexOfScalar(u8, rest, '}') orelse return null;
    const name = rest[0..close];
    if (!abi.envName(name)) return null;
    const below = rest[close + 1 ..];
    var rel: []const u8 = "";
    if (below.len > 0) {
        if (below[0] != '/') return null;
        rel = below[1..];
        if (!projectRelative(rel)) return null;
    }
    assert(name.len > 0);
    assert(name.len + rel.len + 3 <= path.len);
    return .{ .name = name, .rel = rel };
}

/// `fs_remove` targets: project-relative, strictly inside `.schemify/`, never a manifest or
/// lockfile name.
fn removable(path: []const u8) bool {
    const prefix = ".schemify/";
    const inside = std.mem.startsWith(u8, path, prefix) and path.len > prefix.len;
    const slash = std.mem.lastIndexOfScalar(u8, path, '/');
    const last = if (slash) |i| path[i + 1 ..] else path;
    const reserved = project_file.isName(last) or
        std.mem.eql(u8, last, "schemify.lock");
    const ok = projectRelative(path) and inside and !reserved;
    assert(!ok or std.mem.startsWith(u8, path, prefix));
    return ok;
}

/// A project-relative path: <= 4096 bytes, no `\`, `:` or NUL, every `/`-segment non-empty,
/// not `.` or `..`, not starting with `${`.
fn projectRelative(path: []const u8) bool {
    if (path.len > path_bytes_max) return false;
    if (std.mem.indexOfAny(u8, path, "\\:\x00") != null) return false;
    var segments = std.mem.splitScalar(u8, path, '/');
    while (segments.next()) |s| {
        if (s.len == 0 or std.mem.eql(u8, s, ".") or std.mem.eql(u8, s, "..")) return false;
        if (std.mem.startsWith(u8, s, "${")) return false;
    }
    assert(path.len > 0);
    assert(path[0] != '/');
    return true;
}

const testing = std.testing;

fn parseList(grants: []const []const u8) !Grants {
    return Grants.parse(testing.allocator, grants);
}

fn check(g: *const Grants, op: IoOp, args: []const []const u8) error{ Parse, Denied }!void {
    return authorize(g, op, args);
}

test "fs_remove is scoped to the tool directory" {
    var writer = try parseList(&.{"write_project"});
    defer writer.deinit(testing.allocator);
    var reader = try parseList(&.{"read_project"});
    defer reader.deinit(testing.allocator);
    const oks = [_][]const u8{
        ".schemify/pdks/sky130/abc",
        ".schemify/pdks/x/y/STATE",
        ".schemify/a",
    };
    for (oks) |ok| {
        try check(&writer, .fs_remove, &.{ok});
        try testing.expectError(error.Denied, check(&reader, .fs_remove, &.{ok}));
    }
    const bad = [_][]const u8{
        "schemify.project",              "schemify.lock",
        "schemify.lua",                  ".schemify/pdks/schemify.lua",
        ".schemify",                     ".schemify/",
        ".schemify/schemify.project",    ".schemify/pdks/schemify.lock",
        ".schemify/../schemify.project", ".schemify/pdks/../../lib",
        "lib/a.shcomp",                  "/tmp/x",
        ".schemifyx/a",                  ".schemify//a",
    };
    for (bad) |b| try testing.expectError(error.Denied, check(&writer, .fs_remove, &.{b}));
    try testing.expectError(error.Parse, check(&writer, .fs_remove, &.{}));
}

test "env reads follow their grants" {
    var g = try parseList(&.{ "read:PDK_ROOT", "write_project" });
    defer g.deinit(testing.allocator);
    for ([_][]const u8{ "${PDK_ROOT}", "${PDK_ROOT}/sky130A/libs.tech/xschem/x.sym" }) |ok| {
        try check(&g, .fs_read, &.{ok});
        try check(&g, .fs_list, &.{ok});
    }
    const bad = [_][]const u8{
        "${HOME}/.ssh/id_rsa", "${PDK_ROOT}/../etc", "${PDK_ROOT}//x", "${PDK_ROOT}x",
        "${pdk_root}/x",       "${PDK_ROOT",         "lib/a.shcomp",
    };
    for (bad) |b| try testing.expectError(error.Denied, check(&g, .fs_read, &.{b}));
    try testing.expectError(error.Denied, check(&g, .fs_write, &.{"${PDK_ROOT}/x"}));
    var project = try parseList(&.{"read_project"});
    defer project.deinit(testing.allocator);
    try testing.expectError(error.Denied, check(&project, .fs_list, &.{"${PDK_ROOT}/x"}));
    try check(&project, .fs_list, &.{"lib"});
    const a = envPath("${A}/b/c").?;
    try testing.expectEqualStrings("A", a.name);
    try testing.expectEqualStrings("b/c", a.rel);
    try testing.expectEqualStrings("", envPath("${A}").?.rel);
}

test "authorize follows grants and paths" {
    var g = try parseList(&.{ "read_project", "spawn:ngspice" });
    defer g.deinit(testing.allocator);
    try check(&g, .fs_read, &.{"lib/a.shcomp"});
    const bad = [_][]const u8{
        "/etc/passwd", "../x", "a/../b", "a//b", "./a", "c:\\x", "a\\b", "",
    };
    for (bad) |b| try testing.expectError(error.Denied, check(&g, .fs_read, &.{b}));
    try testing.expectError(error.Denied, check(&g, .fs_write, &.{"a"}));
    try check(&g, .spawn, &.{ "ngspice", "-b" });
    try testing.expectError(error.Denied, check(&g, .spawn, &.{"/usr/bin/ngspice"}));
    try testing.expectError(error.Denied, check(&g, .spawn, &.{"sh"}));
    try testing.expectError(error.Parse, check(&g, .spawn, &.{}));
    try testing.expectError(error.Denied, check(&g, .fetch, &.{"https://x"}));
    try testing.expectError(error.Denied, check(&g, .clipboard_get, &.{}));
}

test "grants parse and dedupe" {
    var g = try parseList(&.{ "spawn:a", "spawn:a", "spawn:b", "read:X" });
    defer g.deinit(testing.allocator);
    try testing.expect(g.has(.spawn));
    try testing.expect(g.has(.read));
    try testing.expect(!g.has(.network));
    try testing.expectEqual(@as(usize, 2), g.spawn.items.len);
    try testing.expect(g.maySpawn("b"));
    try testing.expect(!g.maySpawn("c"));
    try testing.expect(g.mayReadEnv("X"));
    try testing.expectError(error.Parse, parseList(&.{"root"}));
    try testing.expectError(error.Parse, parseList(&.{"spawn"}));
}
