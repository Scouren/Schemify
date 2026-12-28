//! PDKs are used, never read: the file half of the tool layer's kit refusal. Roots: `${PDK_ROOT}`,
//! `<project>/.schemify/pdks/` and `<project>/.schemify/pdk-manager/remote/`. A read tool refuses a
//! path under one, and any path outside the project, after `..` and symbolic links. The kit files a
//! netlist names (through `.include`/`.lib`, 8 deep) are fingerprinted so the last pass over every
//! result (`entity.kits.scrub`) drops any line of them. The harness owns one `Kits` per project.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const entity = @import("../../../entity/harness/harness.zig");
const platform = @import("../../platform/platform.zig");
const text = entity.kits;

/// Kit files one session fingerprints.
const LEARN_FILES_MAX = 512;
/// Bytes of kit text one session fingerprints (sky130's ngspice models are ~100 MB).
const LEARN_BYTES_MAX: u64 = 512 << 20;
/// Include depth followed from a netlist into kit files.
pub const DEPTH_MAX = 8;

/// A resolved path or the refusal.
pub const Resolved = platform.Res([]const u8);

pub const Kits = struct {
    arena: std.heap.ArenaAllocator,
    project: []const u8,
    /// Canonical roots.
    roots: []const []const u8,
    /// Every spelling of every root (canonical, as given, project-relative), longest first.
    spellings: []const []const u8,
    lines: text.Lines = .empty,
    learned: std.StringHashMapUnmanaged(void) = .empty,
    bytes: u64 = 0,

    /// The kits of the project at `project` (a directory), plus `pdk_root` ("" = none).
    pub fn init(
        gpa: Allocator,
        io: Io,
        project: []const u8,
        pdk_root: []const u8,
    ) Allocator.Error!Kits {
        assert(project.len > 0);
        var k: Kits = .{ .arena = .init(gpa), .project = "", .roots = &.{}, .spellings = &.{} };
        errdefer k.arena.deinit();
        const a = k.arena.allocator();
        k.project = try canonical(io, a, project);
        var roots: std.ArrayList([]const u8) = .empty;
        var sp: std.ArrayList([]const u8) = .empty;
        const given = [_][]const u8{
            try std.fs.path.join(a, &.{ project, ".schemify/pdks" }),
            try std.fs.path.join(a, &.{ project, ".schemify/pdk-manager/remote" }),
            pdk_root,
        };
        for (given) |g| if (g.len > 0) {
            const c = try canonical(io, a, g);
            try roots.append(a, c);
            try sp.append(a, c);
            try sp.append(a, g);
            const inside = under(c, k.project) and c.len > k.project.len;
            if (inside) try sp.append(a, c[k.project.len + 1 ..]);
        };
        std.mem.sort([]const u8, sp.items, {}, longer);
        k.roots = roots.items;
        k.spellings = sp.items;
        assert(k.roots.len >= 2);
        return k;
    }

    /// No tool reads what is under `dir` (the app's own secrets, where a project's folder holds
    /// the state folder): it is refused as a kit's file is.
    pub fn hide(k: *Kits, io: Io, dir: []const u8) Allocator.Error!void {
        assert(dir.len > 0);
        const a = k.arena.allocator();
        const roots = try a.alloc([]const u8, k.roots.len + 1);
        @memcpy(roots[0..k.roots.len], k.roots);
        roots[k.roots.len] = try canonical(io, a, dir);
        k.roots = roots;
        assert(k.isKit(roots[k.roots.len - 1]));
    }

    pub fn deinit(k: *Kits) void {
        k.arena.deinit();
        k.* = undefined;
    }

    /// Whether canonical `path` lies under a kit root.
    pub fn isKit(k: *const Kits, path: []const u8) bool {
        for (k.roots) |r| if (under(path, r)) return true;
        return false;
    }

    /// The file a read tool may open for project-relative `rel`, or the refusal.
    pub fn resolveRead(
        k: *const Kits,
        io: Io,
        a: Allocator,
        rel: []const u8,
    ) Allocator.Error!Resolved {
        if (rel.len == 0 or std.fs.path.isAbsolute(rel)) {
            return .{ .err = try std.fmt.allocPrint(a, "{s}: paths are project-relative", .{rel}) };
        }
        if (k.project.len + rel.len + 1 >= std.fs.max_path_bytes) return .{ .err = TOO_LONG };
        const c = try canonical(io, a, try std.fs.path.join(a, &.{ k.project, rel }));
        if (k.isKit(c)) return .{ .err = try std.fmt.allocPrint(a, "{s}: a PDK file; the agent " ++
            "uses a kit, never reads it (pdk.devices for devices and parameter ranges, " ++
            "sim.* for results)", .{rel}) };
        // The model's history beside a chat stays on this machine (harness plan L4, O2).
        if (std.mem.endsWith(u8, c, ".hist")) return .{
            .err = try std.fmt.allocPrint(a, "{s}: a kept conversation, the person's own", .{rel}),
        };
        if (!under(c, k.project)) {
            return .{ .err = try std.fmt.allocPrint(a, "{s}: outside the project", .{rel}) };
        }
        return .{ .ok = c };
    }

    /// Whether a word of command argument `arg` names a path under a kit root (relative to
    /// the project, or absolute), after `..` and links. Fails closed on allocation failure.
    pub fn namesKit(k: *const Kits, io: Io, arg: []const u8) bool {
        var buf: [4096]u8 = undefined;
        var fba: std.heap.FixedBufferAllocator = .init(&buf);
        var words = std.mem.tokenizeAny(u8, arg, " \t\r\n\"'=,");
        var n: usize = 0;
        // Bounded: the words of one argument (a tool argument is capped far below 4096).
        while (words.next()) |w| : (n += 1) {
            if (n == 256) return true;
            fba.reset();
            const a = fba.allocator();
            const full = if (std.fs.path.isAbsolute(w))
                w
            else
                std.fs.path.join(a, &.{ k.project, w }) catch return true;
            const c = canonical(io, a, full) catch return true;
            if (k.isKit(c)) return true;
        }
        return false;
    }

    /// Fingerprints the lines of kit file `path`, once, within the session's bounds; its
    /// text in `a` for `learnIncludes`, or null.
    pub fn learnFile(k: *Kits, io: Io, a: Allocator, path: []const u8) Allocator.Error!?[]const u8 {
        const c = try canonical(io, a, path);
        if (!k.isKit(c) or k.learned.contains(c)) return null;
        if (k.learned.count() >= LEARN_FILES_MAX) return null;
        const room = LEARN_BYTES_MAX - k.bytes;
        const bytes = Io.Dir.cwd().readFileAlloc(io, c, a, .limited(@intCast(room))) catch |e|
            switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return null,
            };
        const ka = k.arena.allocator();
        k.bytes += bytes.len;
        try k.learned.put(ka, try ka.dupe(u8, c), {});
        var it = std.mem.splitScalar(u8, bytes, '\n');
        while (it.next()) |l| if (text.fingerprint(l)) |h| try k.lines.put(ka, h, {});
        assert(k.learned.count() <= LEARN_FILES_MAX);
        return bytes;
    }

    /// Fingerprints the kit files among `paths` (what a guest read, absolute or
    /// project-relative), and the files those include.
    pub fn learnReads(
        k: *Kits,
        io: Io,
        a: Allocator,
        paths: []const []const u8,
    ) Allocator.Error!void {
        // Bounded by the host's cap on a report (`Plugin.reads`).
        for (paths[0..@min(paths.len, LEARN_FILES_MAX)]) |p| {
            const abs = if (std.fs.path.isAbsolute(p))
                p
            else
                try std.fs.path.join(a, &.{ k.project, p });
            const body = try k.learnFile(io, a, abs) orelse continue;
            try k.learnIncludes(io, a, body, std.fs.path.dirname(abs) orelse "/");
        }
    }

    /// Fingerprints the kit files `body`'s include lines name (relative to `dir`), and theirs.
    pub fn learnIncludes(
        k: *Kits,
        io: Io,
        a: Allocator,
        body: []const u8,
        dir: []const u8,
    ) Allocator.Error!void {
        const Todo = struct { path: []const u8, depth: u32 };
        var todo: std.ArrayList(Todo) = .empty;
        try pushIncludes(a, &todo, body, dir, 0);
        var steps: usize = 0;
        // Bounded: at most 16 × LEARN_FILES_MAX pops (a kit naming files over and over).
        while (todo.pop()) |t| {
            steps += 1;
            if (steps > 16 * LEARN_FILES_MAX) break;
            if (t.depth >= DEPTH_MAX) continue;
            const inner = try k.learnFile(io, a, t.path) orelse continue;
            const base = std.fs.path.dirname(t.path) orelse dir;
            try pushIncludes(a, &todo, inner, base, t.depth + 1);
        }
    }

    fn pushIncludes(
        a: Allocator,
        todo: anytype,
        body: []const u8,
        dir: []const u8,
        depth: u32,
    ) !void {
        var it = std.mem.splitScalar(u8, body, '\n');
        while (it.next()) |l| if (text.includeOf(l)) |f| {
            const p = if (std.fs.path.isAbsolute(f)) f else try std.fs.path.join(a, &.{ dir, f });
            try todo.append(a, .{ .path = p, .depth = depth });
        };
    }

    /// Adds kit root `root` (the active kit's directory a script may read, python.run's
    /// `PDK_ROOT`): its paths are refused and scrubbed like the other roots.
    pub fn addRoot(k: *Kits, io: Io, root: []const u8) Allocator.Error!void {
        assert(root.len > 0);
        const ka = k.arena.allocator();
        const c = try canonical(io, ka, root);
        for (k.roots) |r| if (std.mem.eql(u8, r, c)) return;
        k.roots = try std.mem.concat(ka, []const u8, &.{ k.roots, &.{c} });
        const given = try ka.dupe(u8, root);
        const sp = try std.mem.concat(ka, []const u8, &.{ k.spellings, &.{ c, given } });
        std.mem.sort([]const u8, sp, {}, longer);
        k.spellings = sp;
    }

    /// Fingerprints the text files of kit directory `dir` a script may read:
    /// `libs.tech/ngspice` first, then `libs.tech/<tool>/*` and `libs.tech/<tool>/<sub>/*`, each
    /// with the files its include lines name.
    // ponytail: Landlock cannot say what a script opened, so this learns where a kit keeps its
    // models and decks; other kit files (libs.ref) and files past LEARN_FILES_MAX or
    // LEARN_BYTES_MAX are not fingerprinted (model cards are still dropped by the scrub).
    pub fn learnKit(k: *Kits, io: Io, a: Allocator, dir: []const u8) Allocator.Error!void {
        assert(dir.len > 0);
        const tech = try std.fs.path.join(a, &.{ dir, "libs.tech" });
        var files: std.ArrayList([]const u8) = .empty;
        try listUnder(io, a, try std.fs.path.join(a, &.{ tech, "ngspice" }), 2, &files);
        try listUnder(io, a, tech, 2, &files);
        for (files.items) |f| {
            const body = try k.learnFile(io, a, f) orelse continue;
            try k.learnIncludes(io, a, body, std.fs.path.dirname(f) orelse dir);
        }
    }

    /// `body` as the agent may see it.
    pub fn scrub(k: *const Kits, a: Allocator, body: []const u8) Allocator.Error![]const u8 {
        return (try text.scrub(a, body, k.spellings, &k.lines)).text;
    }

    /// Why `new` may not be written over `old` (a text of the project in `dir`) by somebody who was
    /// shown what `scrub` leaves of it: it lacks lines they were not shown. Null: it has them all.
    pub fn loses(
        k: *Kits,
        io: Io,
        a: Allocator,
        old: []const u8,
        new: []const u8,
        dir: []const u8,
    ) Allocator.Error!?[]const u8 {
        assert(dir.len > 0);
        try k.learnIncludes(io, a, old, dir);
        const n = try text.lost(a, old, new, &k.lines);
        if (n == 0) return null;
        const why = "doc.read withholds {d} line{s} of it (model cards, a kit's lines) that the " ++
            "new text does not have: they would be lost. Change other lines only where they " ++
            "stay, or tell the person what to change";
        return try std.fmt.allocPrint(a, why, .{ n, if (n == 1) "" else "s" });
    }

    /// `,"withheld":"…"` after the open object `out` when the scrub drops lines of `body`, a text
    /// the reply shows: how many, what they are and what to use instead; nothing when it drops
    /// none. `cards` lines of a card were left out before. It counts and says; what is dropped
    /// stays `scrub`'s.
    pub fn withheld(
        k: *const Kits,
        a: Allocator,
        out: *std.ArrayList(u8),
        body: []const u8,
        cards: u32,
    ) Allocator.Error!void {
        var got = try text.scrub(a, body, k.spellings, &k.lines);
        got.cards += cards;
        got.dropped += cards;
        if (got.dropped == 0) return;
        const kit = got.dropped - got.cards;
        try out.print(a, ",\"withheld\":\"{d} line", .{if (got.cards > 0) got.cards else kit});
        if (got.cards > 0) {
            try out.print(a, "{s} of model cards", .{if (got.cards == 1) "" else "s"});
            if (kit > 0) try out.print(a, " and {d} line", .{kit});
        }
        if (kit > 0) try out.print(a, "{s} of a kit's files", .{if (kit == 1) "" else "s"});
        try out.appendSlice(a, " left out: model text is never shown. Devices and parameter " ++
            "ranges: pdk.devices. What a device does: simulate it, then waves.op\"");
        assert(kit <= got.dropped);
    }

    /// `scrub` over every string of JSON text `doc`.
    pub fn scrubJson(k: *const Kits, a: Allocator, doc: []const u8) Allocator.Error![]const u8 {
        return text.scrubJson(a, doc, k.spellings, &k.lines);
    }
};

/// The files under `dir`, `depth` directory levels down, appended to `out` (at most
/// `2 * LEARN_FILES_MAX` in all); nothing for a directory that does not open.
fn listUnder(
    io: Io,
    a: Allocator,
    dir: []const u8,
    depth: u32,
    out: *std.ArrayList([]const u8),
) Allocator.Error!void {
    var d = Io.Dir.cwd().openDir(io, dir, .{ .iterate = true }) catch return;
    defer d.close(io);
    var it = d.iterate();
    // Bounded by the directory's entries and the cap on `out`.
    for (0..1 << 16) |_| {
        if (out.items.len >= 2 * LEARN_FILES_MAX) return;
        const e = (it.next(io) catch return) orelse return;
        const p = try std.fs.path.join(a, &.{ dir, e.name });
        switch (e.kind) {
            .file, .sym_link => try out.append(a, p),
            .directory => if (depth > 0) try listUnder(io, a, p, depth - 1, out),
            else => {},
        }
    }
}

fn longer(_: void, x: []const u8, y: []const u8) bool {
    return x.len > y.len;
}

/// The refusal of a path no file can have.
pub const TOO_LONG = "the path is too long: name a file of the project (file.list, doc.list)";

fn under(path: []const u8, root: []const u8) bool {
    return std.mem.startsWith(u8, path, root) and (path.len == root.len or path[root.len] == '/');
}

/// `path` with `..` and links resolved; for a missing path, its nearest existing ancestor
/// resolved and the rest appended lexically.
pub fn canonical(io: Io, a: Allocator, path: []const u8) Allocator.Error![]const u8 {
    const abs = try std.fs.path.resolve(a, &.{path});
    var at: []const u8 = abs;
    var n: usize = 0;
    // Bounded: each pass drops one trailing component (256 at most).
    while (n < 256) : (n += 1) {
        if (Io.Dir.cwd().realPathFileAlloc(io, at, a)) |c| {
            if (at.len == abs.len) return c;
            return std.fs.path.join(a, &.{ c, abs[at.len + 1 ..] });
        } else |e| if (e == error.OutOfMemory) return error.OutOfMemory;
        at = std.fs.path.dirname(at) orelse break;
    }
    return abs;
}

test "a kit path or one leaving the project is refused, whatever the spelling" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.createDirPath(io, ".schemify/pdks/sky/models");
    try tmp.dir.writeFile(io, .{ .sub_path = ".schemify/pdks/sky/models/all.spice", .data = ".include inner.spice\nvth0 = 0.4523 tox = 4.1e-9\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".schemify/pdks/sky/models/inner.spice", .data = "u0 = 0.0312345678 ua = 1e-9\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "a.spice", .data = "x\n" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    var k = try Kits.init(std.testing.allocator, io, root, "");
    defer k.deinit();
    const kit = ".schemify/pdks/sky/models/all.spice";
    const refused = (try k.resolveRead(io, a, kit)).err;
    try std.testing.expect(std.mem.startsWith(u8, refused, kit ++ ": a PDK file;"));
    try std.testing.expect((try k.resolveRead(io, a, "x/../.schemify/pdks/sky")).err.len > 0);
    const out = (try k.resolveRead(io, a, "../a")).err;
    try std.testing.expectEqualStrings("../a: outside the project", out);
    try std.testing.expect((try k.resolveRead(io, a, "a.spice")) == .ok);
    const pdks = try std.fs.path.join(a, &.{ root, ".schemify/pdks" });
    try k.learnIncludes(io, a, ".lib \"sky/models/all.spice\" tt\n", pdks);
    try std.testing.expectEqual(@as(u32, 2), k.learned.count());
    const shown = try k.scrub(a, "ok\n  U0 = 0.0312345678  UA = 1e-9\nsee .schemify/pdks/sky\n");
    try std.testing.expectEqualStrings("ok\nsee <kit>/sky\n", shown);
}
