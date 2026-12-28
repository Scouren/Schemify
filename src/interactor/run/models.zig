//! The model files a remote job takes with it: a job directory whose `netlist.cir` names model
//! files on this machine by absolute path in; out, those files and every file they reach through
//! their own relative includes copied under `models/<k>/` (layout kept), and the netlist rewritten
//! to name the copies. Only for a kit not kept on its host (`send_models`).
//!
//! References, one per line: `.include`/`.inc <path>`, `.lib <path> <section>` (a `.lib`
//! with one word opens a section), Spectre `include <path>` and `ahdl_include <path>`; the
//! path bare or quoted. Inside a model file only relative includes are followed; an absolute
//! one is refused (the host would not resolve it). Text in the caller's arena.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const platform = @import("../platform/platform.zig");
const run_entity = @import("../../entity/run/run.zig");
const remote = @import("remote.zig");

const L = run_entity.limits;
const Res = platform.Res;

/// The job directory's folder the model files go to.
pub const MODELS = "models";
/// Most bytes of model files one job uploads (the upload is built in memory).
pub const MODELS_BYTES_MAX: u64 = 256 << 20;
const MODEL_FILES_MAX = 2048;

/// A path a line names: its byte range in the text (quotes excluded) and whether quoted.
pub const Ref = struct { start: usize, end: usize, quoted: bool };

/// Copies the absolute model files `dir/netlist.cir` names (and what they include) into
/// `dir/models/<k>/`, rewrites the netlist to name the copies; the number of files copied
/// or the failure text. `cap` is `MODELS_BYTES_MAX` outside tests.
pub fn pack(io: Io, a: Allocator, dir: []const u8, cap: u64) !Res(usize) {
    assert(dir.len > 0);
    const cwd = Io.Dir.cwd();
    const netlist = try std.fs.path.join(a, &.{ dir, L.NETLIST });
    const text = cwd.readFileAlloc(io, netlist, a, .limited(1 << 30)) catch |e|
        return .{ .err = try platform.fail(a, netlist, e) };
    const all = try refs(a, text);
    for (all) |r| {
        const p = text[r.start..r.end];
        if (std.fs.path.isAbsolute(p)) continue;
        const st = cwd.statFile(io, try std.fs.path.join(a, &.{ dir, p }), .{}) catch null;
        if (st != null and st.?.kind == .file) continue;
        return .{ .err = try std.fmt.allocPrint(a, L.NETLIST ++ " names model file `{s}`, " ++
            "which is relative and not in the job directory: the host could not resolve it " ++
            "(no models were sent)", .{p}) };
    }
    const models = try std.fs.path.join(a, &.{ dir, MODELS });
    var tops: std.ArrayList([2][]const u8) = .empty; // (top, closure dir)
    var files: usize = 0;
    var bytes: u64 = 0;
    var out: std.ArrayList(u8) = .empty;
    var at: usize = 0;
    var any = false;
    for (all) |r| {
        if (!std.fs.path.isAbsolute(text[r.start..r.end])) continue;
        // tidy: allow(swallowed-error) a resubmitted job's old copies may not exist
        if (!any) cwd.deleteTree(io, models) catch {};
        any = true;
        const top = try normalize(a, text[r.start..r.end]);
        const k = for (tops.items, 0..) |t, i| {
            if (std.mem.eql(u8, t[0], top)) break i;
        } else blk: {
            const got = switch (try closure(io, a, top)) {
                .ok => |c| c,
                .err => |m| return .{ .err = m },
            };
            const base = closureDir(got);
            files += got.len;
            bytes += switch (try copy(io, a, got, base, models, tops.items.len)) {
                .ok => |n| n,
                .err => |m| return .{ .err = m },
            };
            if (bytes > cap or files > MODEL_FILES_MAX) return .{ .err = try std.fmt.allocPrint(
                a,
                "the model files to send exceed {d} MiB or {d} files (at {s}): keep the kit " ++
                    "on the host (tech map `host`)",
                .{ cap >> 20, MODEL_FILES_MAX, top },
            ) };
            try tops.append(a, .{ top, base });
            break :blk tops.items.len - 1;
        };
        const rel = relTo(top, tops.items[k][1]);
        const new = try std.fmt.allocPrint(a, MODELS ++ "/{d}/{s}", .{ k, rel });
        try out.appendSlice(a, text[at..r.start]);
        const ws = std.mem.indexOfAny(u8, new, &std.ascii.whitespace) != null;
        if (!r.quoted and ws) try out.print(a, "\"{s}\"", .{new}) else try out.appendSlice(a, new);
        at = r.end;
    }
    try out.appendSlice(a, text[at..]);
    if (any) cwd.writeFile(io, .{ .sub_path = netlist, .data = out.items }) catch |e|
        return .{ .err = try platform.fail(a, netlist, e) };
    assert(any == (files > 0));
    return .{ .ok = files };
}

/// Copies `all` into `models/<k>/`, each at its path below `base`; the bytes copied.
fn copy(
    io: Io,
    a: Allocator,
    all: []const []const u8,
    base: []const u8,
    models: []const u8,
    k: usize,
) !Res(u64) {
    assert(all.len > 0);
    assert(models.len > 0);
    const cwd = Io.Dir.cwd();
    var bytes: u64 = 0;
    for (all) |f| {
        const rel = relTo(f, base);
        const name = try std.fmt.allocPrint(a, MODELS ++ "/{d}/{s}", .{ k, rel });
        if (remote.splitName(name) == null) return .{ .err = try std.fmt.allocPrint(
            a,
            "{s}: the model file's upload name does not fit a tar name (a part over {d} bytes, " ++
                "or a directory part over 155) ({s})",
            .{ name, remote.NAME_MAX, f },
        ) };
        const dst = try std.fmt.allocPrint(a, "{s}/{d}/{s}", .{ models, k, rel });
        const parent = std.fs.path.dirname(dst).?;
        cwd.createDirPath(io, parent) catch |e| return .{ .err = try platform.fail(a, parent, e) };
        // A hard link costs nothing on one file system; a copy anywhere else.
        cwd.hardLink(f, cwd, dst, io, .{}) catch cwd.copyFile(f, cwd, dst, io, .{}) catch |e|
            return .{ .err = try platform.fail(
                a,
                try std.fmt.allocPrint(a, "cannot copy {s}", .{f}),
                e,
            ) };
        const st = cwd.statFile(io, dst, .{}) catch null;
        bytes += if (st) |s| s.size else 0;
    }
    assert(bytes <= std.math.maxInt(u64) / 2);
    return .{ .ok = bytes };
}

/// `top` and every file it reaches through relative includes, `top` first, each once.
fn closure(io: Io, a: Allocator, top: []const u8) !Res([]const []const u8) {
    assert(std.fs.path.isAbsolute(top));
    var all: std.ArrayList([]const u8) = .empty;
    var from: std.ArrayList(?usize) = .empty;
    try all.append(a, top);
    try from.append(a, null);
    var i: usize = 0;
    // Bounded: each pass reads one file of `all`, which holds each file once, ≤ 2049.
    while (i < all.items.len) : (i += 1) {
        const f = all.items[i];
        const text = Io.Dir.cwd().readFileAlloc(io, f, a, .limited(1 << 30)) catch |e| {
            const by = if (from.items[i]) |p|
                try std.fmt.allocPrint(a, " (included by {s})", .{all.items[p]})
            else
                "";
            return .{ .err = try std.fmt.allocPrint(
                a,
                "model file {s}{s}: {s}",
                .{ f, by, platform.osText(e) },
            ) };
        };
        const dir = std.fs.path.dirname(f).?;
        for (try refs(a, text)) |r| {
            const p = text[r.start..r.end];
            if (std.fs.path.isAbsolute(p)) return .{ .err = try std.fmt.allocPrint(
                a,
                "{s} includes {s}, an absolute path the host would not resolve",
                .{ f, p },
            ) };
            const n = try normalize(a, try std.fs.path.join(a, &.{ dir, p }));
            for (all.items) |x| {
                if (std.mem.eql(u8, x, n)) break;
            } else {
                try all.append(a, n);
                try from.append(a, i);
            }
            if (all.items.len > MODEL_FILES_MAX) return .{ .err = try std.fmt.allocPrint(
                a,
                "{s}: more than {d} model files",
                .{ top, MODEL_FILES_MAX },
            ) };
        }
    }
    assert(all.items.len == from.items.len);
    return .{ .ok = all.items };
}

/// The deepest directory holding every file of `all` (absolute paths).
fn closureDir(all: []const []const u8) []const u8 {
    assert(all.len > 0);
    var base = std.fs.path.dirname(all[0]).?;
    for (all[1..]) |f| {
        // Bounded by the path depth: each pass drops one component.
        while (!under(f, base)) base = std.fs.path.dirname(base) orelse "/";
    }
    for (all) |f| assert(under(f, base));
    return base;
}

/// `f` below `base` (`under(f, base)`).
fn relTo(f: []const u8, base: []const u8) []const u8 {
    assert(under(f, base));
    return f[if (std.mem.eql(u8, base, "/")) 1 else base.len + 1..];
}

fn under(f: []const u8, base: []const u8) bool {
    if (std.mem.eql(u8, base, "/")) return true;
    return std.mem.startsWith(u8, f, base) and f.len > base.len and f[base.len] == '/';
}

/// Absolute `p` with `.` and `..` resolved lexically.
fn normalize(a: Allocator, p: []const u8) Allocator.Error![]const u8 {
    assert(p.len > 0);
    assert(p[0] == '/');
    var parts: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, p, '/');
    while (it.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".")) continue;
        if (std.mem.eql(u8, seg, "..")) _ = parts.pop() else try parts.append(a, seg);
    }
    const out = try std.fmt.allocPrint(a, "/{s}", .{try std.mem.join(a, "/", parts.items)});
    assert(out.len <= p.len + 1);
    return out;
}

/// The paths the lines of `text` name, in order.
pub fn refs(a: Allocator, text: []const u8) Allocator.Error![]const Ref {
    var out: std.ArrayList(Ref) = .empty;
    var start: usize = 0;
    // Bounded by the text: each pass consumes one line.
    while (start < text.len) {
        const nl = std.mem.indexOfScalarPos(u8, text, start, '\n');
        const at = start;
        start = if (nl) |n| n + 1 else text.len;
        const body = std.mem.trimEnd(u8, text[at..(nl orelse text.len)], "\r");
        if (try ref(a, body)) |r| try out.append(a, .{
            .start = at + r.start,
            .end = at + r.end,
            .quoted = r.quoted,
        });
    }
    for (1..@max(1, out.items.len)) |i| assert(out.items[i - 1].end <= out.items[i].start);
    return out.items;
}

/// The path one line names, relative to the line.
fn ref(a: Allocator, body: []const u8) Allocator.Error!?Ref {
    const ws = &std.ascii.whitespace;
    const lead = body.len - std.mem.trimStart(u8, body, ws).len;
    const word_end = std.mem.indexOfAnyPos(u8, body, lead, ws) orelse body.len;
    const word = try std.ascii.allocLowerString(a, body[lead..word_end]);
    const lib = std.mem.eql(u8, word, ".lib");
    const kinds = [_][]const u8{ ".include", ".inc", "include", "ahdl_include" };
    if (!lib) for (kinds) |k| {
        if (std.mem.eql(u8, word, k)) break;
    } else return null;
    const p0 = body.len - std.mem.trimStart(u8, body[word_end..], ws).len;
    if (p0 >= body.len) return null;
    var r: Ref = undefined;
    var after: usize = undefined;
    if (body[p0] == '"' or body[p0] == '\'') {
        const e = std.mem.indexOfScalarPos(u8, body, p0 + 1, body[p0]) orelse return null;
        r = .{ .start = p0 + 1, .end = e, .quoted = true };
        after = e + 1;
    } else {
        const e = std.mem.indexOfAnyPos(u8, body, p0, ws) orelse body.len;
        r = .{ .start = p0, .end = e, .quoted = false };
        after = e;
    }
    // `.lib <name>` alone opens a section of a library file.
    if (lib and std.mem.trim(u8, body[after..], ws).len == 0) return null;
    if (r.start == r.end) return null;
    assert(r.end <= body.len);
    return r;
}

test "every include form is found" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const deck = "* t\n.include /k/a.inc\n.INC \"/k b/c.inc\"\n.lib '/k/x.lib' tt\n" ++
        ".lib /k/y.lib ff\n.lib tt\n.endl tt\n* .include /no\n" ++
        "include \"/k/t.scs\" section=tt\n  ahdl_include \"/va/x.va\"\n" ++
        ".include models/0/rel.inc\n.include \"unclosed\n";
    const want = [_]struct { []const u8, bool }{
        .{ "/k/a.inc", false },         .{ "/k b/c.inc", true }, .{ "/k/x.lib", true },
        .{ "/k/y.lib", false },         .{ "/k/t.scs", true },   .{ "/va/x.va", true },
        .{ "models/0/rel.inc", false },
    };
    const got = try refs(a, deck);
    try std.testing.expectEqual(want.len, got.len);
    for (want, got) |w, g| {
        try std.testing.expectEqualStrings(w[0], deck[g.start..g.end]);
        try std.testing.expectEqual(w[1], g.quoted);
    }
    try std.testing.expectEqual(@as(usize, 0), (try refs(a, "R1 a b 1k\n.end")).len);
}

test "normalize and the common directory" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("/k/b", try normalize(a, "/k/./a/../b"));
    const all = [_][]const u8{ "/k/m/a.lib", "/k/m/x/b.inc", "/k/c.inc" };
    try std.testing.expectEqualStrings("/k", closureDir(&all));
}
