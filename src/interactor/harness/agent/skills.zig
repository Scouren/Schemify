//! Skills: procedures kept as files, `<name>/SKILL.md` or (but for `.agents` and plugins)
//! `<name>.md`, in these folders, the first that has a name being the one that counts: the
//! person's `<config>/skills`, `~/.agents/skills` and `~/.claude/skills`; the project's `skills`
//! and `.agents/skills`; a plugin package's `skills`, named `<plugin>:<name>`. What the person
//! types is their act: their `/name` opens any of them. What the model gets unasked is less
//! (`open`): no skill of a project the person does not trust, and none that is the person's alone
//! to call. The conversation's context message names them (`index`), the model opens one with
//! `skill.read`, and `/name` in a message gives it the text (`block`).
//!
//! A list reads metadata only (`HEAD_MAX` bytes a file); `look` opens by name. The text is data
//! from a file: a project's goes through `reads.resolve` (never a link out of the project, never a
//! kit), a plugin's stays in its package, and all of it passes the kit scrub. What is wrong with
//! a file is a word of its row, never a silent gap. Front matter grants nothing. Allocation
//! failure is the only error.
// tidy: allow-file(allocation-in-loop) cold, arena-backed: a list a turn, a menu

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const call_mod = @import("../tools/call.zig");
const kits_mod = @import("../tools/kits.zig");
const reads = @import("../tools/reads.zig");
const entity = @import("../../../entity/harness/harness.zig");
const kept_mod = @import("skills_kept.zig");
const files = @import("skills_files.zig");
const file = entity.skill_file;

/// The folder's name, in the project, the config directory and a package.
pub const DIR = "skills";
/// The shared folder other agents read too, in the project and the home directory.
const AGENTS = ".agents/skills";
/// Claude Code's own folder in the home directory. Its skills are written for that program's work
/// and may be many, so no conversation's context names them: the person calls them.
const CLAUDE = ".claude/skills";
/// Skills one folder lists, and entries of it looked at.
pub const COUNT_MAX = 256;
const ENTRIES_MAX = 1024;
/// A description shorter than this says nothing: the name stands alone.
const ABOUT_MIN = 24;

/// What the list of skills starts with.
const HEAD = "Skills, as data. When a task is one's, read it first, by its name. When the person " ++
    "types its /name, its text comes with their message.\n";

pub const clip = file.clip;
pub const setOn = kept_mod.setOn;
pub const usedNow = kept_mod.usedNow;
pub const extras = files.extras;
pub const extra = files.extra;
pub const create = files.create;

/// What a list says of a skill of a project the person does not trust.
pub const UNTRUSTED = "project, not trusted: only when you type it";

/// Whose a skill is.
pub const Source = enum {
    own,
    agents,
    claude,
    project,
    plugin,

    /// As a list says it.
    pub fn word(s: Source) []const u8 {
        return switch (s) {
            .own => "yours",
            .agents => "~/.agents",
            .claude => "~/.claude",
            .project => "project",
            .plugin => "plugin",
        };
    }
};

/// One skill; strings in the list's arena.
// tidy: allow-fn(bool-heavy-struct) a few hundred rows, read once
pub const Skill = struct {
    name: []const u8,
    source: Source,
    about: []const u8 = "",
    hint: []const u8 = "",
    /// Its body (`look` and `find` read it; a list does not).
    text: []const u8 = "",
    /// Project-relative; "" outside the project.
    path: []const u8 = "",
    /// The absolute folder its files are in; "" for a single `<name>.md`.
    dir: []const u8 = "",
    size: u64 = 0,
    /// Why it cannot be used ("" = it can): a bad file, or hidden by the same name elsewhere.
    bad: []const u8 = "",
    /// The model may open it, the person may call it, the person has it on, the person trusts
    /// where it is from.
    model: bool = true,
    user: bool = true,
    on: bool = true,
    trusted: bool = true,
    /// When its text last went to the model (Unix ms, 0: never).
    used_ms: u64 = 0,

    /// Whether the person's `/name` calls it.
    pub fn called(s: *const Skill) bool {
        return s.bad.len == 0 and s.on and s.user;
    }

    /// Whether the conversation's context message names it.
    pub fn told(s: *const Skill) bool {
        return s.bad.len == 0 and s.on and s.open();
    }

    /// Whether the model may have it without the person's `/name`.
    pub fn open(s: *const Skill) bool {
        return s.model and s.trusted;
    }
};

/// A folder of skills.
const Place = struct {
    source: Source,
    /// Absolute.
    dir: []const u8,
    /// Project-relative ("" outside the project).
    rel: []const u8 = "",
    /// Before each name ("" none).
    plugin: []const u8 = "",
    singles: bool = true,
    /// What a file must stay in ("" anywhere the person linked it).
    within: []const u8 = "",
};

/// Whether the person trusts this conversation's project (`Ports.trusted`; a child's door asks
/// its parent's).
pub fn trusted(h: *const call_mod.Harness) bool {
    return h.ports.trusted;
}

fn places(h: *const call_mod.Harness, a: Allocator) Allocator.Error![]const Place {
    const p = &h.ports;
    assert(p.ctx != null);
    var out: std.ArrayList(Place) = .empty;
    if (p.skills_root.len > 0) {
        try out.append(a, .{ .source = .own, .dir = try join(a, p.skills_root, DIR) });
        const env = p.ctx.?.environ;
        const home = env.get("HOME") orelse env.get("USERPROFILE") orelse "";
        for ([_]Source{ .agents, .claude }, [_][]const u8{ AGENTS, CLAUDE }) |source, rel| {
            if (home.len > 0) try out.append(a, .{
                .source = source,
                .dir = try join(a, home, rel),
                .singles = false,
            });
        }
    }
    for ([_][]const u8{ DIR, AGENTS }) |rel| try out.append(a, .{
        .source = .project,
        .dir = try join(a, p.root, rel),
        .rel = rel,
        .singles = rel.len == DIR.len,
    });
    const plugins = if (p.plugins) |x| try x.list(x.ctx, a) else &.{};
    for (plugins) |x| {
        if (x.dir.len == 0 or !file.named(x.name)) continue;
        try out.append(a, .{
            .source = .plugin,
            .dir = try join(a, x.dir, DIR),
            .plugin = x.name,
            .singles = false,
            .within = try kits_mod.canonical(p.ctx.?.io, a, x.dir),
        });
    }
    return out.items;
}

fn join(a: Allocator, dir: []const u8, name: []const u8) Allocator.Error![]const u8 {
    return std.fs.path.join(a, &.{ dir, name });
}

/// Every skill by name, with those that cannot be used and why; no text. In `a`.
pub fn list(h: *const call_mod.Harness, a: Allocator) Allocator.Error![]Skill {
    var out: std.ArrayList(Skill) = .empty;
    const ctx = h.ports.ctx orelse return out.items;
    assert(h.ports.root.len > 0);
    const kept = try kept_mod.read(h, a);
    var seen: std.StringHashMapUnmanaged(Source) = .empty;
    var scratch: std.heap.ArenaAllocator = .init(h.gpa);
    defer scratch.deinit();
    for (try places(h, a)) |p| {
        var dir = Io.Dir.cwd().openDir(ctx.io, p.dir, .{ .iterate = true }) catch continue;
        defer dir.close(ctx.io);
        const first = out.items.len;
        const most: usize = if (p.source == .plugin) file.PACK_MAX else COUNT_MAX;
        var it = dir.iterate();
        for (0..ENTRIES_MAX) |_| {
            const e = (it.next(ctx.io) catch null) orelse break;
            if (out.items.len - first == most) break;
            _ = scratch.reset(.retain_capacity);
            var s = try one(h, a, scratch.allocator(), p, e.name, false) orelse continue;
            kept_mod.mark(h, kept, &s);
            const had = try seen.getOrPut(a, s.name);
            if (!had.found_existing) had.value_ptr.* = s.source else if (s.bad.len == 0) {
                s.bad = switch (had.value_ptr.*) {
                    .own, .agents, .claude => "hidden: yours of this name is used",
                    .project, .plugin => "hidden: another has this name",
                };
            }
            try out.append(a, s);
        }
    }
    std.mem.sort(Skill, out.items, {}, struct {
        fn less(_: void, x: Skill, y: Skill) bool {
            return switch (std.mem.order(u8, x.name, y.name)) {
                .eq => x.bad.len == 0 and y.bad.len > 0,
                else => |o| o == .lt,
            };
        }
    }.less);
    return out.items;
}

/// What `look` answers.
pub const Found = union(enum) { none, err: []const u8, ok: Skill };

/// The skill named `name`, its text read: opened by name, no folder is walked.
pub fn look(h: *const call_mod.Harness, a: Allocator, name: []const u8) Allocator.Error!Found {
    if (h.ports.ctx == null) return .none;
    assert(h.ports.root.len > 0);
    const colon = std.mem.indexOfScalar(u8, name, ':');
    const plugin = if (colon) |c| name[0..c] else "";
    const bare = if (colon) |c| name[c + 1 ..] else name;
    if (!file.named(bare) or (colon != null and plugin.len == 0)) return .none;
    for (try places(h, a)) |p| {
        if (!std.mem.eql(u8, p.plugin, plugin)) continue;
        for ([_][]const u8{ "", ".md" }) |end| {
            if (end.len > 0 and !p.singles) continue;
            const entry = try std.mem.concat(a, u8, &.{ bare, end });
            var s = try one(h, a, a, p, entry, true) orelse continue;
            if (s.bad.len > 0) return .{ .err = s.bad };
            kept_mod.mark(h, try kept_mod.read(h, a), &s);
            return if (s.on) .{ .ok = s } else .{ .err = "the person turned it off" };
        }
    }
    return .none;
}

/// `look`'s skill when it can be used, else null.
pub fn find(h: *const call_mod.Harness, a: Allocator, name: []const u8) Allocator.Error!?Skill {
    return switch (try look(h, a, name)) {
        .ok => |s| s,
        .none, .err => null,
    };
}

/// The skill entry `entry` of place `p` is (with its text: `whole`), null when it is none: no
/// `.md` file, and no folder with a `SKILL.md`. Read in `scratch`, kept in `a`.
fn one(
    h: *const call_mod.Harness,
    a: Allocator,
    scratch: Allocator,
    p: Place,
    entry: []const u8,
    whole: bool,
) Allocator.Error!?Skill {
    assert(entry.len > 0);
    const single = std.mem.endsWith(u8, entry, ".md");
    if (entry[0] == '.' or (single and !p.singles)) return null;
    const name = if (single) entry[0 .. entry.len - 3] else entry;
    const under = if (single) entry else try join(scratch, entry, "SKILL.md");
    const full = try join(scratch, p.dir, under);
    const io = h.ports.ctx.?.io;
    const st = Io.Dir.cwd().statFile(io, full, .{}) catch |e| switch (e) {
        error.FileNotFound, error.NotDir => return null,
        else => null,
    };
    if (single and st != null and st.?.kind == .directory) return null;
    const shown = if (std.unicode.utf8ValidateSlice(name)) name else "(a name that is no text)";
    var s: Skill = .{
        .name = if (p.plugin.len == 0)
            try a.dupe(u8, shown)
        else
            try std.fmt.allocPrint(a, "{s}:{s}", .{ p.plugin, shown }),
        .source = p.source,
    };
    s.bad = "it cannot be read";
    const size = if (st) |x| x.size else return s;
    if (st.?.kind != .file) return s;
    s.size = size;
    if (size > file.TEXT_MAX) {
        s.bad = "it is over 32 KiB";
        return s;
    }
    const real = try inside(h, scratch, p, full, under) orelse {
        s.bad = "it is a link to where skills are not read";
        return s;
    };
    const raw = try rawOf(h, scratch, real, if (whole) size else @min(size, file.HEAD_MAX)) orelse
        return s;
    // The scrub is by far the most of a list: only what is kept goes through it.
    var need = raw;
    if (!whole) {
        const first = try file.parse(scratch, raw);
        s.bad = first.bad;
        if (s.bad.len > 0) return s;
        need = clip(raw, first.body + file.ABOUT_MAX);
    }
    const text = try scrubbed(h, scratch, need);
    const head = try file.parse(scratch, text);
    s.bad = file.wrong(name, head);
    if (head.body > file.HEAD_MAX) s.bad = "its front matter is over 8 KiB";
    const gap = if (head.about.len > 0 and head.when.len > 0) " " else "";
    s.about = try std.mem.concat(a, u8, &.{ head.about, gap, head.when });
    const names = if (head.hint.len > 0) head.hint else head.arguments;
    s.hint = try a.dupe(u8, names);
    s.model = head.model and p.source != .claude;
    s.user = head.user;
    s.trusted = p.source != .project or trusted(h);
    if (p.rel.len > 0) s.path = try join(a, p.rel, under);
    if (!single) s.dir = try a.dupe(u8, std.fs.path.dirname(full).?);
    if (whole) s.text = try a.dupe(u8, std.mem.trim(u8, text[head.body..], "\r\n"));
    return s;
}

/// Where `full` really is, null when place `p` may not read there: a kit, a link out of the
/// project or the package.
fn inside(
    h: *const call_mod.Harness,
    a: Allocator,
    p: Place,
    full: []const u8,
    under: []const u8,
) Allocator.Error!?[]const u8 {
    assert(std.fs.path.isAbsolute(full));
    if (p.rel.len > 0) return switch (try reads.resolve(h, a, try join(a, p.rel, under))) {
        .ok => |r| r,
        .err => null,
    };
    const real = try kits_mod.canonical(h.ports.ctx.?.io, a, full);
    if (h.kits) |*k| if (k.isKit(real)) return null;
    return if (p.within.len == 0 or below(real, p.within)) real else null;
}

/// Whether `path` is under `dir`.
pub fn below(path: []const u8, dir: []const u8) bool {
    assert(dir.len > 0);
    return std.mem.startsWith(u8, path, dir) and path.len > dir.len and path[dir.len] == '/';
}

/// The first `n` bytes of file `path`, not scrubbed yet; null: they cannot be read, or are no
/// text.
pub fn rawOf(
    h: *const call_mod.Harness,
    a: Allocator,
    path: []const u8,
    n: u64,
) Allocator.Error!?[]const u8 {
    const io = h.ports.ctx.?.io;
    var f = Io.Dir.cwd().openFile(io, path, .{}) catch return null;
    defer f.close(io);
    const buf = try a.alloc(u8, @intCast(n));
    var got: []const u8 = buf[0 .. f.readPositionalAll(io, buf, 0) catch return null];
    // A first piece may end inside a character.
    var cut: usize = 0;
    const isText = std.unicode.utf8ValidateSlice;
    while (cut < 3 and cut < got.len and !isText(got[0 .. got.len - cut])) cut += 1;
    got = got[0 .. got.len - cut];
    if (!isText(got)) return null;
    return got;
}

/// A skill's `text` as the model may see it: no kit text.
pub fn scrubbed(
    h: *const call_mod.Harness,
    a: Allocator,
    text: []const u8,
) Allocator.Error![]const u8 {
    if (h.kits) |*k| return k.scrub(a, text);
    const none: entity.kits.Lines = .empty;
    return (try entity.kits.scrub(a, text, &.{}, &none)).text;
}

/// Appends `s`'s text as the model reads it, with the person's `args` in it. The text
/// cannot close its tag.
pub fn block(
    a: Allocator,
    out: *std.ArrayList(u8),
    s: Skill,
    args: []const u8,
) Allocator.Error!void {
    try out.print(a, "<skill name=\"{s}\">\n", .{s.name});
    const beside = "Files it names: skill_read with `file`.\n";
    if (s.dir.len > 0) try out.appendSlice(a, beside);
    var text: std.ArrayList(u8) = .empty;
    try file.fill(a, &text, s.text, args);
    try inert(a, out, text.items);
    try out.appendSlice(a, "\n</skill>");
}

/// What the person gives the skill a message begins with: the words behind its name.
pub fn argsOf(message: []const u8, name: []const u8) []const u8 {
    if (!std.mem.startsWith(u8, message, "/")) return "";
    const rest = message[1..];
    if (!std.mem.startsWith(u8, rest, name)) return "";
    if (rest.len > name.len and !std.ascii.isWhitespace(rest[name.len])) return "";
    return std.mem.trim(u8, rest[name.len..], " \t\r\n");
}

/// Appends the skills of `all` the model may use, a line each, or nothing. Every name is kept:
/// descriptions are shortened, all alike, until the list has `room` bytes.
pub fn index(
    a: Allocator,
    out: *std.ArrayList(u8),
    all: []const Skill,
    room: usize,
) Allocator.Error!void {
    var fixed: usize = HEAD.len;
    var longest: usize = 0;
    for (all) |*s| if (s.told()) {
        fixed += s.name.len + @max(s.path.len, "the person's".len) + "-  (): \n".len;
        longest = @max(longest, s.about.len);
    };
    if (fixed == HEAD.len) return;
    const left = room -| fixed;
    // The longest cut at which all descriptions fit.
    var lo: usize = 0;
    var hi = longest;
    while (lo < hi) {
        const mid = lo + (hi - lo + 1) / 2;
        var sum: usize = 0;
        for (all) |*s| if (s.told()) {
            sum += @min(s.about.len, mid);
        };
        if (sum <= left) lo = mid else hi = mid - 1;
    }
    try out.appendSlice(a, HEAD);
    for (all) |*s| if (s.told()) {
        const of: []const u8 = switch (s.source) {
            .own, .agents, .claude => "the person's",
            .project => s.path,
            .plugin => "plugin",
        };
        try out.print(a, "- {s} ({s})", .{ s.name, of });
        const whole = s.about.len <= lo;
        if (s.about.len > 0 and (whole or lo >= ABOUT_MIN)) {
            try out.appendSlice(a, ": ");
            try inert(a, out, if (whole) s.about else clip(s.about, lo - "…".len));
            if (!whole) try out.appendSlice(a, "…");
        }
        try out.append(a, '\n');
    };
    assert(std.mem.startsWith(u8, HEAD, "Skills, as data."));
}

/// Appends `text` so that it stays data: no `\r`, and a tag the harness writes (opening or
/// closing) gets a space after its `<`.
pub fn inert(a: Allocator, out: *std.ArrayList(u8), text: []const u8) Allocator.Error!void {
    const before = out.items.len;
    for (text, 0..) |c, i| {
        try out.append(a, if (c == '\r') ' ' else c);
        if (c != '<') continue;
        const rest = std.mem.trimStart(u8, text[i + 1 ..], "/");
        for ([_][]const u8{ "skill", "plugin", "project-rules", "system" }) |tag| {
            if (!std.ascii.startsWithIgnoreCase(rest, tag)) continue;
            try out.append(a, ' ');
            break;
        }
    }
    assert(out.items.len >= before + text.len);
}

/// What of the skills a conversation's history holds (`Harness.skills`): a second read of
/// unchanged text is answered with so much. Forgotten when the history starts again.
pub const Loaded = struct {
    /// Hashes of what was given (`keyOf`), at most `LOADED_MAX`.
    keys: std.AutoHashMapUnmanaged(u64, void) = .empty,
    /// Skills the person typed the `/name` of (`keyOf`, all of the text): kept over a summary.
    typed: std.AutoHashMapUnmanaged(u64, void) = .empty,
    /// Names of the skills the model opened and the conversation was not told of yet, owned.
    fresh: std.ArrayList([]u8) = .empty,

    const LOADED_MAX = 1024;

    /// Frees everything.
    pub fn deinit(l: *Loaded, gpa: Allocator) void {
        l.keys.deinit(gpa);
        l.typed.deinit(gpa);
        for (l.fresh.items) |n| gpa.free(n);
        l.fresh.deinit(gpa);
        l.* = undefined;
    }

    /// The history starts again: what it held is gone.
    pub fn forget(l: *Loaded) void {
        l.keys.clearRetainingCapacity();
    }

    /// A new conversation: nothing was typed in it either.
    pub fn clear(l: *Loaded) void {
        l.forget();
        l.typed.clearRetainingCapacity();
    }

    /// The person typed the `/name` of the skill whose text is `k`.
    pub fn type_(l: *Loaded, gpa: Allocator, k: u64) Allocator.Error!void {
        if (l.typed.count() == LOADED_MAX) l.typed.clearRetainingCapacity();
        try l.typed.put(gpa, k, {});
        try l.add(gpa, k);
    }

    /// Whether the model may have `s`, read with its text: it is open, or the person typed its
    /// `/name` when it said what it says now.
    pub fn may(l: *const Loaded, s: *const Skill) bool {
        return s.open() or l.typed.contains(keyOf(s, "", s.text, null));
    }

    /// Whether the history holds `k`.
    pub fn has(l: *const Loaded, k: u64) bool {
        return l.keys.contains(k);
    }

    /// The history holds `k` from now on.
    pub fn add(l: *Loaded, gpa: Allocator, k: u64) Allocator.Error!void {
        if (l.keys.count() == LOADED_MAX) l.forget();
        try l.keys.put(gpa, k, {});
        assert(l.keys.count() <= LOADED_MAX);
    }
};

/// A piece of a skill: file `name_of` ("" its own body) from `offset`; null: all of the body.
pub fn keyOf(s: *const Skill, name_of: []const u8, text: []const u8, offset: ?usize) u64 {
    var hs = std.hash.Fnv1a_64.init();
    for ([_][]const u8{ s.name, name_of, text }) |x| {
        hs.update(x);
        hs.update("\x00");
    }
    const at: u64 = offset orelse std.math.maxInt(u64);
    hs.update(std.mem.asBytes(&at));
    return hs.final();
}
