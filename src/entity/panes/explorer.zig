//! The Explorer pane's state: which groups are expanded, the project's other folders and files read
//! from disk (`Tree`), and the rows' plugin marks (`Badges`). The pane's records are the
//! presenter's.
//!
//! Groups: 0 the project's cells, 1 its benches, `1 + l` library row `l ≥ 1`, `FOLDER0 + i`
//! the project's `i`-th other folder, `SECTION0 + s` pane section `s`, `KIT0 + i` kit folder
//! `i` of the project; `< GROUPS_MAX`, one bit each. `Badges` is sorted by
//! path, one mark per path, ≤ `BADGES_MAX`, each mark ≤ `BADGE_CHARS_MAX` characters.
//! A `Tree` lists ≤ `FOLDERS_MAX` folders and ≤ `ROWS_MAX` entries per directory, sorted,
//! no hidden entry, no design file, no library directory. Allocation failure is the only
//! error; a bad group argument is `false`.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const FileKind = @import("../format/format.zig").FileKind;

/// Marks kept at most (a plugin marking more paths is cut, in path order).
const BADGES_MAX = 1 << 16;
/// Characters of a plugin's mark shown at most, and of what the agent changes.
pub const BADGE_CHARS_MAX = 4;
pub const AGENT_CHARS_MAX = 24;
/// The annotation scope whose marks are keyed by project path.
pub const SCOPE = "explorer";
/// Library rows the index holds at most.
pub const LIBS_MAX = 256;
/// The group of the project's first other folder.
pub const FOLDER0 = 2 + LIBS_MAX;
/// The project's other folders listed at most.
pub const FOLDERS_MAX = 64;
/// The pane's sections, top to bottom, each a group `SECTION0 + s`.
pub const Section = enum(u16) {
    project,
    pdk,
    libraries,
    outline,
    nets,

    /// The section's group.
    pub fn group(s: Section) u16 {
        return SECTION0 + @as(u16, @backingInt(s));
    }
};
/// The group of the first section.
pub const SECTION0 = FOLDER0 + FOLDERS_MAX;
/// The group of the project's first kit folder.
pub const KIT0: u16 = SECTION0 + @typeInfo(Section).@"enum".field_names.len;
/// Kit folders of the project listed apart at most.
const KITS_MAX = 16;
/// Groups at most: cells, benches, libraries, other folders, sections, kit folders.
pub const GROUPS_MAX = KIT0 + KITS_MAX;
/// Rows listed per group or directory.
pub const ROWS_MAX = 512;
/// Outline and net rows listed at most.
pub const OUTLINE_MAX = 512;
/// The node id prefix of a cell row.
pub const ROW = "explorer.row.";
/// The mark of a cell row whose document holds staged edits.
pub const STAGED_MARK = "●";

/// The expanded groups. Default: every section but the libraries, the project's cells and
/// benches.
pub const Explorer = struct {
    open: std.StaticBitSet(GROUPS_MAX) = initial(),
    tree: Tree = .{},
    badges: Badges = .{},
    /// The files the agent changed that wait for the person, each with how much (`+1 -2 ~3`).
    agent: Badges = .{},
    /// Folders of the project holding a technology map (`tech.map`), relative to the cell
    /// root: kit material inside the project, at most `KITS_MAX` (`setKits`).
    kits: std.ArrayList([]u8) = .empty,

    /// Frees the badges and the kit folders (the tree is its arena's).
    pub fn deinit(e: *Explorer, gpa: Allocator) void {
        for (e.kits.items) |k| gpa.free(k);
        e.kits.deinit(gpa);
        assert(e.badges.paths.items.len == e.badges.marks.items.len);
        e.badges.deinit(gpa);
        e.agent.deinit(gpa);
        e.* = undefined;
    }

    /// Expands group `arg` (the `explorer.toggle.<g>` suffix) when collapsed, else
    /// collapses it; false for an argument that names no group.
    pub fn toggle(e: *Explorer, arg: []const u8) bool {
        const g = std.fmt.parseInt(u16, std.mem.trim(u8, arg, " \t\r\n"), 10) catch
            return false;
        if (g >= GROUPS_MAX) return false;
        const was = e.open.isSet(g);
        e.open.toggle(g);
        assert(e.open.isSet(g) != was);
        return true;
    }

    /// Whether group `g` is expanded.
    pub fn isOpen(e: *const Explorer, g: u16) bool {
        assert(g < GROUPS_MAX);
        return e.open.isSet(g);
    }

    /// Replaces the kit folders with the first `KITS_MAX` of `dirs`; whether they changed.
    pub fn setKits(e: *Explorer, gpa: Allocator, dirs: []const []const u8) Allocator.Error!bool {
        const new = dirs[0..@min(dirs.len, KITS_MAX)];
        const same = e.kits.items.len == new.len and for (e.kits.items, new) |a, b| {
            if (!std.mem.eql(u8, a, b)) break false;
        } else true;
        if (same) return false;
        for (e.kits.items) |k| gpa.free(k);
        e.kits.clearRetainingCapacity();
        try e.kits.ensureTotalCapacity(gpa, new.len);
        for (new) |d| e.kits.appendAssumeCapacity(try gpa.dupe(u8, d));
        assert(e.kits.items.len <= KITS_MAX);
        return true;
    }

    /// The kit folder `dir` (relative to the cell root) is in, if any.
    pub fn kitOf(e: *const Explorer, dir: []const u8) ?u16 {
        assert(e.kits.items.len <= KITS_MAX);
        for (e.kits.items, 0..) |k, i| if (under(dir, k)) return @intCast(i);
        return null;
    }

    fn initial() std.StaticBitSet(GROUPS_MAX) {
        var s: std.StaticBitSet(GROUPS_MAX) = .empty;
        s.set(0);
        s.set(1);
        for ([_]Section{ .project, .pdk, .outline, .nets }) |x| s.set(x.group());
        assert(s.count() == 6);
        return s;
    }
};

/// One folder of the project root and its files.
pub const Dir = struct { name: []const u8, files: []const []const u8 };

/// The project's other folders and root files (strings in the caller's arena).
pub const Tree = struct {
    /// The project directory's name, the tree's root row.
    name: []const u8 = "",
    dirs: []const Dir = &.{},
    files: []const []const u8 = &.{},
    /// The cell directory relative to the root, with a trailing `/` (`""`: the root).
    cells_in: []const u8 = "",

    /// Project file `k` in row order (each folder's files, then the root's) written to
    /// `out` relative to the root; false past the end.
    pub fn file(t: *const Tree, k: usize, out: *std.Io.Writer) !bool {
        assert(t.dirs.len <= FOLDERS_MAX);
        var i = k;
        for (t.dirs) |d| {
            if (i < d.files.len) {
                try out.print("{s}/{s}", .{ d.name, d.files[i] });
                return true;
            }
            i -= d.files.len;
        }
        if (i >= t.files.len) return false;
        try out.writeAll(t.files[i]);
        return true;
    }
};

/// One directory entry of the project root (`name`) or of a folder in it (`dir/name`).
pub const Entry = struct { rel: []const u8, is_dir: bool, lib: bool = false };

/// The root's other folders (with their files) and files from a listing of the root and
/// its folders: no hidden entry, no design file, no library directory. Sorted, capped.
pub fn rootEntries(arena: Allocator, entries: []const Entry) Allocator.Error!Tree {
    assert(entries.len < 1 << 24);
    var top: std.ArrayList(Entry) = .empty;
    for (entries) |e| {
        if (std.mem.indexOfScalar(u8, e.rel, '/') == null and keep(e, e.rel)) {
            try top.append(arena, e);
        }
    }
    std.mem.sort(Entry, top.items, {}, entryLess);
    var dirs: std.ArrayList(Dir) = .empty;
    var files: std.ArrayList([]const u8) = .empty;
    for (top.items[0..@min(top.items.len, ROWS_MAX)]) |e| {
        if (!e.is_dir) {
            try files.append(arena, e.rel);
        } else if (dirs.items.len < FOLDERS_MAX) {
            try dirs.append(arena, .{ .name = e.rel, .files = try inner(arena, entries, e.rel) });
        }
    }
    assert(dirs.items.len <= FOLDERS_MAX);
    assert(files.items.len <= ROWS_MAX);
    return .{ .dirs = dirs.items, .files = files.items };
}

/// The marks of the Explorer's rows by project path.
const Badges = struct {
    paths: std.ArrayList([]u8) = .empty,
    marks: std.ArrayList([]u8) = .empty,

    /// Frees every row.
    pub fn deinit(b: *Badges, gpa: Allocator) void {
        b.clear(gpa);
        b.paths.deinit(gpa);
        b.marks.deinit(gpa);
    }

    /// Replaces the rows with `rows` (`path`, `mark`), in composition order: sorted by
    /// path, the first of equal paths kept, cut at `BADGES_MAX`; a mark is cut at
    /// `max` characters and an empty path or blank mark is skipped.
    pub fn set(
        b: *Badges,
        gpa: Allocator,
        rows: []const [2][]const u8,
        max: usize,
    ) Allocator.Error!void {
        b.clear(gpa);
        const order = try gpa.alloc(u32, rows.len);
        defer gpa.free(order);
        for (order, 0..) |*o, i| o.* = @intCast(i);
        std.mem.sort(u32, order, rows, pathLess);
        for (order) |i| {
            const path, const text = rows[i];
            const cut = text[0..charsEnd(text, max)];
            if (path.len == 0 or std.mem.trim(u8, cut, " \t\r\n").len == 0) continue;
            const n = b.paths.items.len;
            if (n > 0 and std.mem.eql(u8, b.paths.items[n - 1], path)) continue;
            if (n == BADGES_MAX) break;
            try b.paths.ensureUnusedCapacity(gpa, 1);
            try b.marks.ensureUnusedCapacity(gpa, 1);
            const p = try gpa.dupe(u8, path);
            errdefer gpa.free(p);
            b.marks.appendAssumeCapacity(try gpa.dupe(u8, cut));
            b.paths.appendAssumeCapacity(p);
        }
        assert(b.paths.items.len == b.marks.items.len);
    }

    /// The mark of `rel` (a path relative to the project root): a binary search.
    pub fn mark(b: *const Badges, rel: []const u8) ?[]const u8 {
        assert(b.paths.items.len == b.marks.items.len);
        const at = std.sort.binarySearch([]u8, b.paths.items, rel, orderStr) orelse return null;
        assert(b.marks.items[at].len > 0);
        return b.marks.items[at];
    }

    fn clear(b: *Badges, gpa: Allocator) void {
        for (b.paths.items, b.marks.items) |p, m| {
            gpa.free(p);
            gpa.free(m);
        }
        b.paths.clearRetainingCapacity();
        b.marks.clearRetainingCapacity();
        assert(b.paths.items.len == 0);
    }
};

/// Whether `path` is `dir` or lies in it.
pub fn under(path: []const u8, dir: []const u8) bool {
    assert(dir.len > 0);
    if (!std.mem.startsWith(u8, path, dir)) return false;
    return path.len == dir.len or path[dir.len] == '/';
}

/// The group of a cell of library row `lib` and kind `kind`.
pub fn group(lib: u8, kind: FileKind) u16 {
    const g: u16 = if (lib == 0) @intFromBool(kind == .shbench) else 1 + @as(u16, lib);
    assert(g < FOLDER0);
    return g;
}

/// The index row a clicked node names (`explorer.row.<r>`); null for another node or a
/// row past `cells` (a click on a list composed before a reindex).
pub fn rowOf(node: []const u8, cells: usize) ?u32 {
    if (!std.mem.startsWith(u8, node, ROW)) return null;
    const digits = node[ROW.len..];
    const r = std.fmt.parseInt(u32, digits, 10) catch return null;
    assert(digits.len > 0);
    return if (r < cells) r else null;
}

fn keep(e: Entry, name: []const u8) bool {
    assert(name.len <= e.rel.len);
    if (name.len == 0 or name[0] == '.') return false;
    for ([_][]const u8{ ".shcomp", ".shprim", ".shbench" }) |x| {
        if (std.mem.endsWith(u8, name, x)) return false;
    }
    return !(e.is_dir and e.lib);
}

fn inner(arena: Allocator, entries: []const Entry, dir: []const u8) ![]const []const u8 {
    var names: std.ArrayList(Entry) = .empty;
    for (entries) |e| {
        if (e.rel.len <= dir.len + 1 or !std.mem.startsWith(u8, e.rel, dir)) continue;
        if (e.rel[dir.len] != '/') continue;
        const name = e.rel[dir.len + 1 ..];
        if (std.mem.indexOfScalar(u8, name, '/') != null or !keep(e, name)) continue;
        try names.append(arena, .{ .rel = name, .is_dir = e.is_dir });
    }
    std.mem.sort(Entry, names.items, {}, entryLess);
    assert(dir.len > 0);
    var out: std.ArrayList([]const u8) = .empty;
    for (names.items[0..@min(names.items.len, ROWS_MAX)]) |e| {
        if (!e.is_dir) try out.append(arena, e.rel);
    }
    assert(out.items.len <= ROWS_MAX);
    return out.items;
}

fn entryLess(_: void, a: Entry, b: Entry) bool {
    return switch (std.mem.order(u8, a.rel, b.rel)) {
        .lt => true,
        .gt => false,
        .eq => !a.is_dir and b.is_dir,
    };
}

fn pathLess(rows: []const [2][]const u8, a: u32, b: u32) bool {
    return switch (std.mem.order(u8, rows[a][0], rows[b][0])) {
        .lt => true,
        .gt => false,
        .eq => a < b,
    };
}

fn orderStr(key: []const u8, item: []u8) std.math.Order {
    return std.mem.order(u8, key, item);
}

/// The byte end of the first `n` UTF-8 characters of `s`.
fn charsEnd(s: []const u8, n: usize) usize {
    var i: usize = 0;
    var count: usize = 0;
    while (i < s.len and count < n) : (count += 1) {
        i += std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
    }
    return @min(i, s.len);
}

test "toggle flips one group and refuses others" {
    var e: Explorer = .{};
    try std.testing.expect(e.isOpen(0) and e.isOpen(1) and !e.isOpen(2));
    try std.testing.expect(e.toggle("2"));
    try std.testing.expect(e.isOpen(2));
    try std.testing.expect(e.toggle("0"));
    try std.testing.expect(!e.isOpen(0));
    try std.testing.expect(e.toggle("0"));
    try std.testing.expect(e.isOpen(0));
    try std.testing.expect(e.toggle("258"));
    for ([_][]const u8{ "", "x", "-1", "343", "1.2" }) |bad| try std.testing.expect(!e.toggle(bad));
    try std.testing.expectEqual(@as(usize, 8), e.open.count());
    try std.testing.expect(e.isOpen(258));
}

test "kit folders hold their own subtree only" {
    const gpa = std.testing.allocator;
    var e: Explorer = .{};
    defer e.deinit(gpa);
    try std.testing.expect(try e.setKits(gpa, &.{"kit"}));
    try std.testing.expect(!try e.setKits(gpa, &.{"kit"}));
    try std.testing.expectEqual(@as(?u16, 0), e.kitOf("kit/lib/asap7"));
    try std.testing.expectEqual(@as(?u16, 0), e.kitOf("kit"));
    for ([_][]const u8{ "", "kits", "a/kit" }) |d| try std.testing.expect(e.kitOf(d) == null);
    try std.testing.expect(!e.isOpen(Section.libraries.group()) and e.isOpen(Section.pdk.group()));
}

test "groups split the project and one per library" {
    try std.testing.expectEqual(@as(u16, 0), group(0, .shcomp));
    try std.testing.expectEqual(@as(u16, 0), group(0, .shprim));
    try std.testing.expectEqual(@as(u16, 1), group(0, .shbench));
    try std.testing.expectEqual(@as(u16, 2), group(1, .shbench));
    try std.testing.expectEqual(@as(u16, 256), group(255, .shcomp));
    try std.testing.expectEqual(@as(?u32, 3), rowOf("explorer.row.3", 4));
    try std.testing.expectEqual(@as(?u32, null), rowOf("explorer.row.4", 4));
}

test "root entries skip design files, hidden entries and libraries" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const t = try rootEntries(arena.allocator(), &.{
        .{ .rel = "lua", .is_dir = true },
        .{ .rel = "dev", .is_dir = true, .lib = true },
        .{ .rel = ".schemify", .is_dir = true },
        .{ .rel = "ota.shcomp", .is_dir = false },
        .{ .rel = "schemify.project", .is_dir = false },
        .{ .rel = "AGENTS.md", .is_dir = false },
        .{ .rel = "lua/b.shcomp", .is_dir = false },
        .{ .rel = "lua/a.lua", .is_dir = false },
        .{ .rel = ".x", .is_dir = false },
    });
    try std.testing.expectEqual(@as(usize, 1), t.dirs.len);
    try std.testing.expectEqualStrings("lua", t.dirs[0].name);
    try std.testing.expectEqual(@as(usize, 1), t.dirs[0].files.len);
    try std.testing.expectEqualStrings("a.lua", t.dirs[0].files[0]);
    try std.testing.expectEqual(@as(usize, 2), t.files.len);
    try std.testing.expectEqualStrings("AGENTS.md", t.files[0]);
    var buf: [64]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try std.testing.expect(try t.file(0, &w));
    try std.testing.expectEqualStrings("lua/a.lua", w.buffered());
    w = .fixed(&buf);
    try std.testing.expect(try t.file(2, &w) and !try t.file(3, &w));
}

test "explorer marks: sorted, one per path, cut, looked up as a scan does" {
    const gpa = std.testing.allocator;
    var b: Badges = .{};
    defer b.deinit(gpa);
    try b.set(gpa, &.{
        .{ "z.lua", "M" },
        .{ "a b.shcomp", "U" },
        .{ "long.txt", "ABCDEFG" },
        .{ "blank.txt", "  " },
    }, BADGE_CHARS_MAX);
    const want = [_][2][]const u8{
        .{ "a b.shcomp", "U" }, .{ "long.txt", "ABCD" }, .{ "z.lua", "M" },
    };
    const rels = [_][]const u8{
        "a b.shcomp", "long.txt", "z.lua", "bad.txt", "", "zz", "blank.txt",
    };
    for (rels) |rel| {
        var linear: ?[]const u8 = null;
        for (want) |w| if (std.mem.eql(u8, w[0], rel)) {
            linear = w[1];
        };
        if (linear) |l| try std.testing.expectEqualStrings(l, b.mark(rel).?) else {
            try std.testing.expect(b.mark(rel) == null);
        }
    }
}
