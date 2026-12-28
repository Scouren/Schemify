//! Bundles: a `schemify.bundle` text naming up to `MEMBERS_MAX` plugins, each pinned (a git commit,
//! or a sha256), read from a file, a URL or the root of a git repository. Members are probed all or
//! nothing; `url` and `file` members are cached under `<pack>/.files/<sha256>/` and become `file`
//! specs.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const config = @import("../../entity/config/config.zig");
const pk = @import("packages.zig");
const platform = pk.platform;
const probe = pk.probe;
const Probe = probe.Probe;
const Res = pk.Res;

pub const FILE = "schemify.bundle";
/// Most plugins one bundle names.
const MEMBERS_MAX = 64;

/// A member's source.
pub const How = enum(u2) { git, file, url, path };

pub const Member = struct { name: []const u8, how: How, at: []const u8, pin: []const u8 };

pub const Bundle = struct { name: []const u8, version: []const u8, members: []const Member };

/// Where relative members resolve: the bundle's directory or its URL's directory.
const Base = union(enum) { dir: []const u8, url: []const u8 };

fn isName(s: []const u8) bool {
    assert(s.len < 1 << 32);
    if (s.len == 0 or s.len > 64 or s[0] == '.') return false;
    for (s) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.indexOfScalar(
        u8,
        "._-",
        c,
    ) == null) return false;
    return true;
}

fn words(line: []const u8, out: *[6][]const u8) usize {
    assert(line.len > 0);
    var n: usize = 0;
    var it = std.mem.tokenizeAny(u8, line, " \t\r\x0b\x0c");
    while (it.next()) |w| : (n += 1) {
        if (n < out.len) out[n] = w;
    }
    return n;
}

/// Parses a bundle text; refusals name the line.
pub fn parse(a: Allocator, text: []const u8) Allocator.Error!Res(Bundle) {
    var lines = pk.file.rustLines(text);
    var n: usize = 0;
    var w: [6][]const u8 = undefined;
    var head: ?Bundle = null;
    var members: std.ArrayList(Member) = .empty;
    while (lines.next()) |raw| {
        n += 1;
        const cut = raw[0 .. std.mem.indexOfScalar(u8, raw, '#') orelse raw.len];
        const line = std.mem.trim(u8, cut, " \t\r\x0b\x0c");
        if (line.len == 0) continue;
        const k = words(line, &w);
        if (head == null) {
            if (k != 3 or !std.mem.eql(
                u8,
                w[0],
                "bundle",
            )) return bad(a, n, "expected `bundle <name> <version>`");
            if (!isName(w[1]) or !pk.file.isVersion(w[2])) return bad(
                a,
                n,
                "a bundle name and an x.y.z version",
            );
            head = .{ .name = w[1], .version = w[2], .members = &.{} };
            continue;
        }
        if (k != 5 or !std.mem.eql(u8, w[0], "plugin")) {
            return bad(a, n, "expected `plugin <name> <git|file|url|path> <where> <pin>`");
        }
        const how = std.meta.stringToEnum(How, w[2]) orelse return bad(
            a,
            n,
            "the source is git, file, url or path",
        );
        if (!config.pack.isHex(w[4], if (how == .git) 40 else 64)) {
            return bad(a, n, "pin a git member by its 40-hex commit, any other by its sha256");
        }
        const web = std.mem.startsWith(u8, w[3], "https://") or std.mem.startsWith(u8, w[3], "file://");
        if (how == .url and !web) return bad(a, n, "a url member is https:// or file://");
        var dup = false;
        for (members.items) |m| dup = dup or std.mem.eql(u8, m.name, w[1]);
        if (!isName(w[1]) or dup) return bad(
            a,
            n,
            try std.fmt.allocPrint(a, "`{s}`: a package name, once", .{w[1]}),
        );
        if (members.items.len == MEMBERS_MAX) return bad(a, n, "more than 64 plugins");
        try members.append(a, .{ .name = w[1], .how = how, .at = w[3], .pin = w[4] });
    }
    var b = head orelse return .{ .err = "an empty bundle" };
    b.members = members.items;
    assert(b.members.len <= MEMBERS_MAX);
    return .{ .ok = b };
}

fn bad(a: Allocator, n: usize, why: []const u8) Allocator.Error!Res(Bundle) {
    assert(n >= 1);
    return .{ .err = try std.fmt.allocPrint(a, "line {d}: {s}", .{ n, why }) };
}

/// Splits a bundle location at the first whitespace (else the first `#`) into
/// `(place, rev)`; an empty rev is null.
pub fn location(from: []const u8) struct { []const u8, ?[]const u8 } {
    assert(from.len < 1 << 32);
    const f = std.mem.trim(u8, from, " \t\r\n\x0b\x0c");
    var at = f;
    var rev: ?[]const u8 = null;
    if (std.mem.indexOfAny(u8, f, " \t\r\n\x0b\x0c")) |i| {
        at = f[0..i];
        rev = std.mem.trim(u8, f[i + 1 ..], " \t\r\n\x0b\x0c");
    } else if (std.mem.indexOfScalar(u8, f, '#')) |i| {
        at = f[0..i];
        rev = f[i + 1 ..];
    }
    if (rev) |r| if (r.len == 0) {
        rev = null;
    };
    assert(at.len <= f.len);
    return .{ at, rev };
}

/// What `read` found: the bundle and one probe per member, in order.
pub const Read = struct { bundle: Bundle, probes: []const Probe };

/// Reads and probes the bundle at `from` (a `.bundle` file or URL, or a git repository
/// with an optional rev). `cwd_abs` makes file members' paths absolute.
pub fn read(
    ctx: *const pk.Context,
    a: Allocator,
    from: []const u8,
    paths: *const pk.Paths,
    cwd_abs: []const u8,
) Allocator.Error!Res(Read) {
    assert(paths.pack.len > 0);
    assert(std.fs.path.isAbsolute(cwd_abs));
    const at, const rev = location(from);
    if (at.len == 0) return .{ .err = "give the bundle's file, URL or git repository" };
    const web = std.mem.startsWith(u8, at, "https://") or std.mem.startsWith(u8, at, "file://");
    if (!std.mem.endsWith(u8, at, ".bundle")) {
        return probe.inClone(
            ctx,
            a,
            at,
            rev,
            paths,
            RepoReader{ .at = at, .paths = paths, .cwd = cwd_abs },
        );
    }
    var text: []const u8 = undefined;
    var base: Base = undefined;
    if (web) {
        text = switch (try platform.http.get(ctx, a, at, null)) {
            .ok => |b| b,
            .err => |e| return .{ .err = e },
        };
        base = .{ .url = at[0 .. std.mem.lastIndexOfScalar(u8, at, '/') orelse at.len] };
    } else {
        text = switch (try platform.fs.read(ctx.io, a, at)) {
            .ok => |b| b,
            .err => |e| return .{ .err = e },
        };
        base = .{ .dir = std.fs.path.dirname(at) orelse "" };
    }
    const b = switch (try parse(a, text)) {
        .ok => |b| b,
        .err => |e| return .{ .err = try std.fmt.allocPrint(a, "{s}: {s}", .{ at, e }) },
    };
    return probeAll(ctx, a, b, base, paths, cwd_abs);
}

const RepoReader = struct {
    pub const T = Read;
    at: []const u8,
    paths: *const pk.Paths,
    cwd: []const u8,

    pub fn read(
        r: RepoReader,
        ctx: *const pk.Context,
        a: Allocator,
        dir: []const u8,
        commit: []const u8,
    ) Allocator.Error!Res(Read) {
        assert(dir.len > 0);
        assert(commit.len > 0);
        const text = switch (try platform.fs.read(
            ctx.io,
            a,
            try std.fs.path.join(a, &.{ dir, FILE }),
        )) {
            .ok => |b| b,
            .err => return .{
                .err = try std.fmt.allocPrint(a, "{s}: no " ++ FILE ++ " at its root", .{r.at}),
            },
        };
        const b = switch (try parse(a, text)) {
            .ok => |b| b,
            .err => |e| return .{
                .err = try std.fmt.allocPrint(a, "{s}: " ++ FILE ++ ": {s}", .{ r.at, e }),
            },
        };
        return probeAll(ctx, a, b, .{ .dir = dir }, r.paths, r.cwd);
    }
};

// tidy: allow(too-many-parameters) the bundle, its base and the run's context
fn probeAll(
    ctx: *const pk.Context,
    a: Allocator,
    b: Bundle,
    base: Base,
    paths: *const pk.Paths,
    cwd_abs: []const u8,
) Allocator.Error!Res(Read) {
    assert(b.members.len <= MEMBERS_MAX);
    assert(b.name.len > 0);
    assert(paths.pack.len > 0);
    const out = try a.alloc(Probe, b.members.len);
    for (b.members, out) |m, *o| {
        var p = switch (try one(ctx, a, m, base, paths, cwd_abs)) {
            .ok => |p| p,
            .err => |e| return .{ .err = try std.fmt.allocPrint(a, "{s}: {s}", .{ m.name, e }) },
        };
        if (!std.mem.eql(u8, p.spec.name, m.name)) return .{ .err = try std.fmt.allocPrint(
            a,
            "{s}: the package is `{s}`",
            .{ m.name, p.spec.name },
        ) };
        p.spec.bundle = b.name;
        o.* = p;
    }
    assert(out.len == b.members.len);
    return .{ .ok = .{ .bundle = b, .probes = out } };
}

// tidy: allow(too-many-parameters) one member, its base and the run's context
fn one(
    ctx: *const pk.Context,
    a: Allocator,
    m: Member,
    base: Base,
    paths: *const pk.Paths,
    cwd_abs: []const u8,
) Allocator.Error!Res(Probe) {
    assert(m.name.len > 0);
    assert(m.pin.len == 40 or m.pin.len == 64);
    switch (m.how) {
        .git => {
            const p = switch (try probe.probeGit(ctx, a, m.at, m.pin, paths)) {
                .ok => |p| p,
                .err => |e| return .{ .err = e },
            };
            const s = p.spec.source;
            const ok = s == .git and s.git.rev != null and std.mem.eql(u8, s.git.rev.?, m.pin);
            return if (ok) .{ .ok = p } else .{ .err = "the repository has no such commit" };
        },
        .url => return fetched(ctx, a, m.at, m.pin, paths, cwd_abs),
        .file, .path => {},
    }
    if (m.how == .file and base == .url and !std.fs.path.isAbsolute(m.at)) {
        const url = try std.fmt.allocPrint(a, "{s}/{s}", .{ base.url, m.at });
        return fetched(ctx, a, url, m.pin, paths, cwd_abs);
    }
    const where = switch (base) {
        .dir => |d| if (std.fs.path.isAbsolute(m.at)) m.at else try std.fs.path.join(
            a,
            &.{ d, m.at },
        ),
        .url => m.at,
    };
    if (m.how == .file) {
        const bytes = switch (try platform.fs.read(ctx.io, a, where)) {
            .ok => |x| x,
            .err => |e| return .{ .err = e },
        };
        return cached(ctx, a, m.at, bytes, m.pin, paths, cwd_abs);
    }
    const man = switch (try pk.manifest(ctx, a, where)) {
        .ok => |x| x,
        .err => |e| return .{ .err = e },
    };
    if (man.module.len == 0) {
        return .{ .err = try std.fmt.allocPrint(a, "{s}: no module to pin: use a git member", .{where}) };
    }
    const bytes = switch (try platform.fs.read(ctx.io, a, man.module)) {
        .ok => |x| x,
        .err => |e| return .{ .err = e },
    };
    if (!std.mem.eql(u8, &pk.sha256Hex(bytes), m.pin)) {
        return .{
            .err = try std.fmt.allocPrint(a, "{s}: its module does not match the pin", .{where}),
        };
    }
    return probe.probeDir(ctx, a, where);
}

// tidy: allow(too-many-parameters) a fetched member and the run's context
fn fetched(
    ctx: *const pk.Context,
    a: Allocator,
    url: []const u8,
    pin: []const u8,
    paths: *const pk.Paths,
    cwd_abs: []const u8,
) Allocator.Error!Res(Probe) {
    assert(pin.len == 64);
    assert(paths.pack.len > 0);
    assert(url.len > 0);
    const bytes = switch (try platform.http.get(ctx, a, url, null)) {
        .ok => |b| b,
        .err => |e| return .{ .err = e },
    };
    return cached(ctx, a, url, bytes, pin, paths, cwd_abs);
}

/// Checks `bytes` against `pin`, keeps them at `<pack>/.files/<pin>/<file name>`, and
/// probes that file.
// tidy: allow(too-many-parameters) one member's bytes, its pin and the run's context
fn cached(
    ctx: *const pk.Context,
    a: Allocator,
    at: []const u8,
    bytes: []const u8,
    pin: []const u8,
    paths: *const pk.Paths,
    cwd_abs: []const u8,
) Allocator.Error!Res(Probe) {
    assert(pin.len == 64);
    assert(paths.pack.len > 0);
    if (!std.mem.eql(u8, &pk.sha256Hex(bytes), pin)) return .{ .err = try std.fmt.allocPrint(
        a,
        "{s}: its sha256 does not match the pin; nothing installed",
        .{at},
    ) };
    const cut = std.mem.lastIndexOfAny(u8, at, "/\\");
    const name = if (cut) |i| at[i + 1 ..] else at;
    if (name.len == 0 or name[0] == '.') return .{
        .err = try std.fmt.allocPrint(a, "{s}: not a package file name", .{at}),
    };
    const dir = try std.fs.path.join(a, &.{ paths.pack, ".files", pin });
    std.Io.Dir.cwd().createDirPath(ctx.io, dir) catch |e| return .{ .err = platform.osText(e) };
    const f = try std.fs.path.join(a, &.{ dir, name });
    std.Io.Dir.cwd().writeFile(ctx.io, .{ .sub_path = f, .data = bytes }) catch |e|
        return .{ .err = try platform.fail(a, f, e) };
    assert(std.mem.startsWith(u8, f, paths.pack));
    return probe.probeFile(ctx, a, f, cwd_abs);
}
