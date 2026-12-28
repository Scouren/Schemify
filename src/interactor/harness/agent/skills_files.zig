//! The files of a skill besides its text: the list of them, one of
//! them, and a new skill's template. Every path is the skill folder's own: no `..`, no link out, no
//! kit. Allocation failure is the only error.
// tidy: allow-file(allocation-in-loop) cold, arena-backed: one skill's few files

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const platform = @import("../../platform/platform.zig");
const call_mod = @import("../tools/call.zig");
const kits_mod = @import("../tools/kits.zig");
const file = @import("../../../entity/harness/harness.zig").skill_file;
const skills = @import("skills.zig");
const Skill = skills.Skill;

fn join(a: Allocator, dir: []const u8, name: []const u8) Allocator.Error![]const u8 {
    return std.fs.path.join(a, &.{ dir, name });
}

/// One of a skill's other files.
pub const Extra = struct { path: []const u8, size: u64 };
/// Files a skill lists, entries of its folder looked at, folders deep.
const EXTRAS_MAX = 64;
const WALK_MAX = 512;
const DEPTH_MAX = 3;

/// The files beside `s`'s `SKILL.md`, in `a`; hidden ones and links are left out.
pub fn extras(h: *const call_mod.Harness, a: Allocator, s: *const Skill) Allocator.Error![]Extra {
    var out: std.ArrayList(Extra) = .empty;
    if (s.dir.len == 0) return out.items;
    const io = h.ports.ctx.?.io;
    const Dir = struct { rel: []const u8, depth: u8 };
    var dirs: std.ArrayList(Dir) = .empty;
    try dirs.append(a, .{ .rel = "", .depth = 0 });
    var looked: usize = 0;
    var next: usize = 0;
    while (next < dirs.items.len) : (next += 1) {
        const d = dirs.items[next];
        var dir = Io.Dir.cwd().openDir(io, try join(a, s.dir, d.rel), .{
            .iterate = true,
            .follow_symlinks = next == 0,
        }) catch continue;
        defer dir.close(io);
        var it = dir.iterate();
        while (it.next(io) catch null) |e| {
            looked += 1;
            if (looked > WALK_MAX or out.items.len == EXTRAS_MAX) return out.items;
            if (e.name[0] == '.' or !plain(e.name)) continue;
            if (next == 0 and std.mem.eql(u8, e.name, "SKILL.md")) continue;
            const rel = if (d.rel.len == 0) try a.dupe(u8, e.name) else try join(a, d.rel, e.name);
            switch (e.kind) {
                .directory => if (d.depth < DEPTH_MAX) {
                    try dirs.append(a, .{ .rel = rel, .depth = d.depth + 1 });
                },
                .file => {
                    const st = dir.statFile(io, e.name, .{}) catch continue;
                    try out.append(a, .{ .path = rel, .size = st.size });
                },
                else => {},
            }
        }
    }
    assert(out.items.len <= EXTRAS_MAX);
    return out.items;
}

fn plain(name: []const u8) bool {
    for (name) |c| if (c < ' ' or c == 127 or c == '\\') return false;
    return std.unicode.utf8ValidateSlice(name);
}

/// Bytes of a skill's other file.
const EXTRA_BYTES_MAX = 256 << 10;

/// The text of file `rel` of skill `s`'s folder, or why it is not read: a path out of the
/// folder, a link out of it, a kit's, no text, too long.
pub fn extra(
    h: *call_mod.Harness,
    a: Allocator,
    s: *const Skill,
    rel: []const u8,
) Allocator.Error!platform.Res([]const u8) {
    assert(h.ports.ctx != null);
    if (s.dir.len == 0) return .{ .err = "the skill is one file: it has no others" };
    var parts = std.mem.splitScalar(u8, rel, '/');
    var ok = !std.fs.path.isAbsolute(rel) and plain(rel) and rel.len < 1024;
    while (parts.next()) |x| ok = ok and x.len > 0 and x[0] != '.';
    if (!ok) return .{ .err = "`file` is a path in the skill's folder, as skill.read lists it" };
    const io = h.ports.ctx.?.io;
    const base = try kits_mod.canonical(io, a, s.dir);
    const real = try kits_mod.canonical(io, a, try join(a, base, rel));
    const kit = if (h.kits) |*k| k.isKit(real) else false;
    if (kit or !skills.below(real, base)) {
        return .{ .err = "that file is a link out of the skill's folder" };
    }
    const none: platform.Res([]const u8) = .{ .err = "no such file in its folder" };
    const st = Io.Dir.cwd().statFile(io, real, .{}) catch return none;
    if (st.kind != .file) return none;
    if (st.size > EXTRA_BYTES_MAX) return .{ .err = "that file is over 256 KiB" };
    const raw = try skills.rawOf(h, a, real, st.size) orelse
        return .{ .err = "that file is not text" };
    if (h.kits) |*k| try k.learnIncludes(io, a, raw, std.fs.path.dirname(real).?);
    return .{ .ok = try skills.scrubbed(h, a, raw) };
}

/// What a new skill says.
const TEMPLATE =
    \\---
    \\name: {s}
    \\description: What it does, and when to use it.
    \\argument-hint: <cell>
    \\---
    \\
    \\# {s}
    \\
    \\1. What to do first with $ARGUMENTS, and the tool that does it.
    \\2. How to check that it worked.
    \\
;

/// Writes the template of a new skill of the person's (the project's when they have no config
/// folder); its path, or why there is none. Only a click of theirs runs this: the agent stages
/// a skill as any file (`file.stage`).
pub fn create(
    h: *const call_mod.Harness,
    a: Allocator,
    name: []const u8,
) Allocator.Error!platform.Res([]const u8) {
    if (!file.named(name) or std.mem.endsWith(u8, name, ".md")) {
        return .{ .err = "a skill's name is letters, digits, - _ . (at most 64)" };
    }
    const p = &h.ports;
    assert(p.root.len > 0);
    const ctx = p.ctx orelse return .{ .err = "no files in this run" };
    const base = if (p.skills_root.len > 0) p.skills_root else p.root;
    const dir = try std.fs.path.join(a, &.{ base, skills.DIR });
    const path = try std.fs.path.join(a, &.{ dir, name, "SKILL.md" });
    const single = try std.fmt.allocPrint(a, "{s}/{s}.md", .{ dir, name });
    for ([_][]const u8{ path, single }) |x| {
        if (platform.fs.exists(ctx.io, x)) return .{ .err = "that skill is there already" };
    }
    const text = try std.fmt.allocPrint(a, TEMPLATE, .{ name, name });
    if (try platform.fs.writeAtomic(ctx.io, a, path, text)) |why| return .{ .err = why };
    return .{ .ok = path };
}
