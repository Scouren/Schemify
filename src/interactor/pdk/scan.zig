//! The remote commands, run: `pdk.remote.add` writes `pdks.remote`, `pdk.remote.trust` this user's
//! trust list, `pdk.remote.refresh` scans a trusted kit over ssh (the agent on the host, else
//! framed reads parsed by the local interop) into the cell cache and points the manifest at it,
//! `pdk.remote.forget` drops both.
//!
//! Scan output and frames live only in this file's locals: what reaches disk is the cells a
//! scan returns, and what reaches a message is a count, a host, or the scan's own error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const platform = @import("../platform/platform.zig");
const json = @import("../../entity/json/json.zig");
const Res = platform.Res;
const remote = @import("remote.zig");
const manifest = @import("manifest.zig");
const store = @import("store.zig");
const install = @import("install.zig");
const pdk = @import("pdk.zig");
const Remote = remote.Remote;
const Scan = remote.Scan;

/// Adds or replaces the record of `r.family` in `pdks.remote`; returns the outcome line.
pub fn add(
    c: *const pdk.Ctx,
    a: Allocator,
    rows: []const Remote,
    r: Remote,
) Allocator.Error!Res([]const u8) {
    var list: std.ArrayList(Remote) = .empty;
    try list.appendSlice(a, rows);
    for (list.items) |*x| {
        if (std.mem.eql(u8, x.family, r.family)) {
            x.* = r;
            break;
        }
    } else {
        if (list.items.len >= remote.REMOTES_MAX) return .{
            .err = "pdk.remote.add: too many records",
        };
        try list.append(a, r);
    }
    const t = try remote.writeRemotes(a, list.items);
    if (try platform.fs.writeAtomic(
        c.p.io,
        a,
        try c.path(a, remote.REMOTES),
        t,
    )) |e| return .{ .err = e };
    assert(list.items.len <= remote.REMOTES_MAX);
    return .{
        .ok = try std.fmt.allocPrint(
            a,
            "{s}: added {s} (Trust it, then Refresh)",
            .{ r.family, r.dest },
        ),
    };
}

/// Adds `r`'s exact destination to the trust list in the user state directory.
pub fn trust(
    c: *const pdk.Ctx,
    a: Allocator,
    trusted: []const []const u8,
    r: *const Remote,
) Allocator.Error!Res([]const u8) {
    const state = c.state orelse return .{
        .err = try std.fmt.allocPrint(
            a,
            "{s}: no user state directory to keep the trust in",
            .{r.family},
        ),
    };
    var t: std.ArrayList([]const u8) = .empty;
    try t.appendSlice(a, trusted);
    try t.append(a, r.dest);
    const p = try std.fs.path.join(a, &.{ state, remote.TRUSTED });
    if (try platform.fs.writeAtomic(
        c.p.io,
        a,
        p,
        try remote.writeTrusted(a, t.items),
    )) |e| return .{ .err = e };
    assert(t.items.len > trusted.len);
    return .{ .ok = try std.fmt.allocPrint(a, "{s}: trusted {s}", .{ r.family, r.dest }) };
}

/// `pdk.remote.refresh`: refused unless `r.dest` is in `trusted`; then the probe, the agent
/// scan or the fallback rounds, the cache rewritten and the manifest pointed at it.
pub fn refresh(
    c: *const pdk.Ctx,
    a: Allocator,
    trusted: []const []const u8,
    r: *const Remote,
) Allocator.Error!Res([]const u8) {
    assert(r.family.len > 0);
    assert(remote.validFamily(r.family));
    const f = r.family;
    for (trusted) |t| {
        if (std.mem.eql(u8, t, r.dest)) break;
    } else return .{ .err = try std.fmt.allocPrint(
        a,
        "{s}: refused: {s} is not trusted in this checkout (Trust, or pdk.remote.trust {s})",
        .{ f, r.dest, f },
    ) };
    // A `pdkscan 1` line: the agent. ssh's own failure (255): its last line, never scan
    // data. Anything else (no agent): the fallback.
    const probe = try c.spawn(a, try remote.probeArgv(a, r), "");
    var mode: []const u8 = "agent";
    const got: Res(Scan) = if (remote.protocol(probe.bytes)) |p| blk: {
        if (!std.mem.eql(u8, p.version, "1"))
            return .{
                .err = try std.fmt.allocPrint(
                    a,
                    "{s}: update schemify-interop on {s}",
                    .{ f, r.host() },
                ),
            };
        break :blk try agent(c, a, r);
    } else if (probe.status == 255) {
        const tl = try store.tail(a, probe.bytes);
        const last = if (tl.len > 0) tl[tl.len - 1] else "";
        return .{
            .err = try std.fmt.allocPrint(a, "{s}: ssh to {s} failed: {s}", .{ f, r.host(), last }),
        };
    } else blk: {
        mode = "fallback";
        break :blk try fallback(c, a, r);
    };
    const scan = switch (got) {
        .ok => |s| s,
        .err => |e| return .{ .err = e },
    };
    if (try writeCache(c, a, r, &scan)) |e| return .{ .err = e };
    const issues = if (scan.issues == 0) "" else try std.fmt.allocPrint(
        a,
        ", {d} issues",
        .{scan.issues},
    );
    return .{ .ok = try std.fmt.allocPrint(a, "{s}: {d} cells from {s} ({s}){s}{s}", .{
        f, scan.files.items.len, r.host(), mode, issues, try convertModels(c, a, r),
    }) };
}

/// The kit's models for the project's simulator, converted on its host by the plugin that
/// provides `pdk.remote_models` (it rewrites the manifest's `set PDK_MODELS`): the line to append
/// to the refresh's message. A project that pins no simulator, and a refresh with no such plugin,
/// say nothing; any other failure is said, and the refresh stands.
fn convertModels(c: *const pdk.Ctx, a: Allocator, r: *const Remote) Allocator.Error![]const u8 {
    if (c.jobs == null) return "";
    var args: std.ArrayList(u8) = .empty;
    try args.appendSlice(a, "{\"host\":");
    try json.writeStr(r.host(), a, &args);
    try args.appendSlice(a, ",\"family\":");
    try json.writeStr(r.family, a, &args);
    try args.append(a, '}');
    return switch (try c.job(a, "pdk.remote_models", args.items, .{})) {
        .ok => |d| try std.fmt.allocPrint(a, "; {s}", .{std.mem.trim(u8, d.output, " \t\r\n")}),
        .err => |why| if (std.mem.indexOf(u8, why, "pins no simulator") != null)
            ""
        else
            try std.fmt.allocPrint(a, "; models not converted: {s}", .{why}),
    };
}

/// The outcome of `forget`: its line and whether the manifest was written.
const Forgot = struct { message: []const u8, reload: bool };

/// `pdk.remote.forget <family>`: deletes the cache and the family's manifest rows.
pub fn forget(c: *const pdk.Ctx, a: Allocator, family: []const u8) Allocator.Error!Res(Forgot) {
    assert(remote.validFamily(family));
    const cache = try c.path(a, try remote.cacheDir(a, family));
    if (try install.removeAll(c, a, cache)) |e|
        return .{
            .err = try std.fmt.allocPrint(a, "{s}: cannot remove the cache ({s})", .{ family, e }),
        };
    const m = try readManifest(c, a);
    const next = switch (try manifest.forgetManifest(a, m, family)) {
        .ok => |t| t,
        .err => |e| return .{ .err = try std.fmt.allocPrint(a, "{s}: {s}", .{ family, e }) },
    };
    const t = next orelse return .{ .ok = .{
        .message = try std.fmt.allocPrint(a, "{s}: forgotten", .{family}),
        .reload = false,
    } };
    if (try platform.fs.writeAtomic(
        c.p.io,
        a,
        try c.path(a, "schemify.project"),
        t,
    )) |e| return .{ .err = e };
    return .{ .ok = .{
        .message = try std.fmt.allocPrint(
            a,
            "{s}: forgotten (cache and manifest rows removed)",
            .{family},
        ),
        .reload = true,
    } };
}

/// The manifest's bytes, or an empty manifest when there is none.
pub fn readManifest(c: *const pdk.Ctx, a: Allocator) Allocator.Error![]const u8 {
    return switch (try platform.fs.read(c.p.io, a, try c.path(a, "schemify.project"))) {
        .ok => |b| b,
        .err => "schemify 1 project\n",
    };
}

/// Agent mode: one ssh run of `pdk-scan` on the host.
fn agent(c: *const pdk.Ctx, a: Allocator, r: *const Remote) Allocator.Error!Res(Scan) {
    const out = try c.spawn(a, try remote.agentArgv(a, r), "");
    const got = try scanned(a, r, out.status, out.bytes);
    if (got == .ok and got.ok.needs.items.len > 0)
        return .{
            .err = try std.fmt.allocPrint(
                a,
                "{s}: pdk-scan: the agent asked for files",
                .{r.family},
            ),
        };
    return got;
}

/// Fallback: the local interop's remote script, then rounds of framed reads of what the
/// local `--stdin` scan still needs, at most `ROUNDS_MAX`.
fn fallback(c: *const pdk.Ctx, a: Allocator, r: *const Remote) Allocator.Error!Res(Scan) {
    assert(remote.valid(r));
    const f = r.family;
    defer cleanScratch(c, a, f);
    const script = switch (try scanJob(c, a, r, .remote_script, "")) {
        .ok => |x| x,
        .err => |why| return .{ .err = try std.fmt.allocPrint(a, "{s}: {s}", .{ f, why }) },
    };
    if (script.status != 0 or script.bytes.len == 0) return .{ .err = try std.fmt.allocPrint(
        a,
        "{s}: pdk-scan --remote-script: exit {d}",
        .{ f, script.status },
    ) };
    var frames: std.ArrayList(u8) = .empty;
    var files: usize = 0;
    var paths: []const []const u8 = try a.dupe([]const u8, &.{try r.entry(a)});
    for (0..remote.ROUNDS_MAX) |_| {
        const out = try c.spawn(a, try remote.framesArgv(a, r, paths), script.bytes);
        if (out.status != 0) return .{ .err = try std.fmt.allocPrint(
            a,
            "{s}: reading the kit on {s}: ssh exit {d}",
            .{ f, r.host(), out.status },
        ) };
        const fr = switch (remote.frameBody(out.bytes)) {
            .ok => |x| x,
            .err => |e| return .{ .err = try std.fmt.allocPrint(a, "{s}: {s}", .{ f, e }) },
        };
        files += fr.files;
        try frames.appendSlice(a, fr.body);
        if (files > remote.FILES_MAX or frames.items.len > remote.FRAMES_MAX)
            return .{
                .err = try std.fmt.allocPrint(
                    a,
                    "{s}: more than 4096 files or 64 MiB of frames",
                    .{f},
                ),
            };
        const stdin = try std.mem.concat(a, u8, &.{ "sfyframe 1\n", frames.items, "end\n" });
        const scan_out = switch (try scanJob(c, a, r, .scan, stdin)) {
            .ok => |x| x,
            .err => |why| return .{ .err = try std.fmt.allocPrint(a, "{s}: {s}", .{ f, why }) },
        };
        const got = try scanned(a, r, scan_out.status, scan_out.bytes);
        if (got == .err or got.ok.needs.items.len == 0) return got;
        paths = switch (remote.fetchPaths(r.root(), got.ok.needs.items)) {
            .ok => |p| p,
            .err => |e| return .{ .err = try std.fmt.allocPrint(a, "{s}: {s}", .{ f, e }) },
        };
    }
    return .{ .err = try std.fmt.allocPrint(a, "{s}: more than 16 include rounds", .{f}) };
}

/// Where one scan keeps the files it hands the plugin (project-relative).
fn scratchDir(a: Allocator, family: []const u8) Allocator.Error![]const u8 {
    assert(remote.validFamily(family));
    return std.fmt.allocPrint(a, ".schemify/pdk-manager/scan/{s}", .{family});
}

/// Removes the scan's scratch files; a failure leaves them for the next scan to overwrite.
fn cleanScratch(c: *const pdk.Ctx, a: Allocator, family: []const u8) void {
    const rel = scratchDir(a, family) catch return;
    const dir = c.path(a, rel) catch return;
    // tidy: allow(swallowed-error) leftovers are rewritten by the next scan
    _ = install.removeAll(c, a, dir) catch {};
}

/// A finished local scan step: the status of `pdk-scan` and what it wrote.
const ScanRan = struct { status: i32, bytes: []const u8 };

/// The local half of a remote scan, asked of the plugin that provides `pdk.scan`: the remote
/// script (`.remote_script`), or the scan of `stdin` (the frames, `.scan`). The frames and the
/// output travel through files under `scratchDir` (64 MiB does not fit a protocol line).
fn scanJob(
    c: *const pdk.Ctx,
    a: Allocator,
    r: *const Remote,
    action: enum { remote_script, scan },
    stdin: []const u8,
) Allocator.Error!Res(ScanRan) {
    assert(remote.valid(r));
    assert(action == .scan or stdin.len == 0);
    const dir = try scratchDir(a, r.family);
    const in_rel = try std.fmt.allocPrint(a, "{s}/frames.in", .{dir});
    const out_rel = try std.fmt.allocPrint(a, "{s}/{s}.out", .{ dir, @tagName(action) });
    var args: std.ArrayList(u8) = .empty;
    try args.print(a, "{{\"action\":\"{t}\",\"out_file\":", .{action});
    try json.writeStr(out_rel, a, &args);
    if (action == .scan) {
        if (try platform.fs.writeAtomic(c.p.io, a, try c.path(a, in_rel), stdin)) |e|
            return .{ .err = try std.fmt.allocPrint(a, "cannot write the scan input ({s})", .{e}) };
        try args.appendSlice(a, ",\"stdin_file\":");
        try json.writeStr(in_rel, a, &args);
        try args.appendSlice(a, ",\"dialect\":");
        try json.writeStr(r.dialect, a, &args);
        try args.appendSlice(a, ",\"entry\":");
        try json.writeStr(try r.entry(a), a, &args);
        if (r.section) |s| {
            try args.appendSlice(a, ",\"section\":");
            try json.writeStr(s, a, &args);
        }
        try args.appendSlice(a, ",\"lib\":");
        try json.writeStr(r.family, a, &args);
    }
    try args.append(a, '}');
    const done = switch (try c.job(a, "pdk.scan", args.items, .{})) {
        .ok => |d| d,
        .err => |why| return .{ .err = why },
    };
    const bytes = switch (try platform.fs.read(c.p.io, a, try c.path(a, out_rel))) {
        .ok => |b| b,
        .err => "",
    };
    return .{ .ok = .{ .status = done.status, .bytes = bytes } };
}

/// A scan's output read, or its error; a scan with no cells and nothing needed is refused.
fn scanned(a: Allocator, r: *const Remote, status: i32, out: []const u8) Allocator.Error!Res(Scan) {
    const f = r.family;
    return switch (try remote.parseScan(a, out)) {
        .ok => |s| if (s.files.items.len == 0 and s.needs.items.len == 0)
            .{ .err = try std.fmt.allocPrint(a, "{s}: the scan found no cells", .{f}) }
        else
            .{ .ok = s },
        .err => |e| if (status != 0)
            .{ .err = try std.fmt.allocPrint(a, "{s}: {s} (exit {d})", .{ f, e, status }) }
        else
            .{ .err = try std.fmt.allocPrint(a, "{s}: {s}", .{ f, e }) },
    };
}

/// Rewrites the cache with the scanned cells, then points the manifest at it.
fn writeCache(
    c: *const pdk.Ctx,
    a: Allocator,
    r: *const Remote,
    scan: *const Scan,
) Allocator.Error!?[]const u8 {
    assert(scan.files.items.len > 0);
    assert(scan.files.items.len <= remote.FILES_MAX);
    const f = r.family;
    const dir = try c.path(a, try remote.cacheDir(a, f));
    if (try install.removeAll(c, a, dir)) |e|
        return try std.fmt.allocPrint(a, "{s}: cannot clear the cache ({s})", .{ f, e });
    for (scan.files.items) |file| {
        const p = try std.fs.path.join(a, &.{ dir, file.name });
        if (try platform.fs.writeAtomic(c.p.io, a, p, file.bytes) != null)
            return try std.fmt.allocPrint(a, "{s}: cannot write the cache", .{f});
    }
    const text = switch (try manifest.remoteManifest(
        a,
        try readManifest(c, a),
        f,
        try r.entry(a),
    )) {
        .ok => |t| t,
        .err => |e| return try std.fmt.allocPrint(a, "{s}: {s}", .{ f, e }),
    };
    if (try platform.fs.writeAtomic(c.p.io, a, try c.path(a, "schemify.project"), text) != null)
        return try std.fmt.allocPrint(a, "{s}: cannot write schemify.project", .{f});
    return null;
}
