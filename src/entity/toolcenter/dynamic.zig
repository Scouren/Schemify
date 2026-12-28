//! Package tool rows: a package's `tools.records`, read by the same reader as the core file, added
//! on install and removed on removal or quarantine. Rows are SoA (`std.MultiArrayList(Tool)`); each
//! package's texts live in its own arena, so removal frees them at once.
//!
//! Invariants: ≤ `PACKAGE_TOOLS_PER` rows a package and ≤ `PACKAGE_TOOLS_MAX` in all; no row
//! takes a core tool's or a command's name (Q9); a name is unique across packages (the later
//! package wins and the add reports an override); a row runs only `plugin`, `python` or
//! `command`; its effect is at least the package's grant floor and the command's own; a row
//! that provides a capability keeps its name; every write bumps `epoch`
//! and appends a `Change`. Several packages may provide one capability: `provider` answers the
//! person's choice (`choose`), else the one that ships with the app, else the first started.
//! A malformed file is refused whole (a row, not an error); the only error is allocation failure.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const commands = @import("../commands/cmd.zig");
const row = @import("row.zig");
const records = @import("records.zig");
const table = @import("table.zig");

const Tool = row.Tool;
const Field = row.Field;

/// Changes the log keeps; a presenter further behind rereads every row.
const CHANGES_MAX = 256;

/// One write to the table.
pub const Change = struct {
    epoch: u32,
    package: u32,
    kind: enum(u8) { added, removed },
    rows: u16,
};

/// What a package's grants force as the least effect of its rows.
pub const Grants = bitpack struct(u4) {
    write_project: bool = false,
    network: bool = false,
    spawn: bool = false,
    clipboard: bool = false,

    /// `write_project` → writes; `network` or `clipboard` → leaves; `spawn` → spawn.
    pub fn floor(g: Grants) row.Effect {
        var e: row.Effect = .read;
        if (g.spawn) e = e.stricter(.spawn);
        if (g.write_project) e = e.stricter(.writes);
        if (g.network or g.clipboard) e = e.stricter(.leaves);
        assert(@backingInt(e) <= @backingInt(row.Effect.leaves));
        return e;
    }
};

/// The outcome of `add`: the rows added and how many replaced another package's row, or
/// the reason the file was refused.
const Added = union(enum) {
    ok: struct { rows: u16, overrides: u16 },
    rejected: records.Reject,
};

/// Whose rows they are: the package's name (what `choose` names), and whether the app ships it.
pub const Who = struct { name: []const u8 = "", shipped: bool = false };

const Pkg = struct { id: u32, arena: std.heap.ArenaAllocator, who: Who };

/// The package rows of this install.
pub const Dynamic = struct {
    rows: std.MultiArrayList(Tool) = .empty,
    pkgs: std.ArrayList(Pkg) = .empty,
    changes: std.ArrayList(Change) = .empty,
    /// Bumped on every write.
    epoch: u32 = 0,
    /// Per capability (`row.CAPABILITIES`), the hash of the package the person chose; 0: none.
    /// ponytail: a hash, not a name, so the store's worker reads a choice whole while the frame
    /// makes one; two package names of one 64-bit hash would share a choice.
    choices: [row.CAPABILITIES.len]u64 = @splat(0),
    /// The text of the last refusal that names two tools (`taken`).
    why_buf: [160]u8 = undefined,

    pub const empty: Dynamic = .{};

    pub fn deinit(d: *Dynamic, gpa: Allocator) void {
        assert(d.rows.len <= row.PACKAGE_TOOLS_MAX);
        for (d.pkgs.items) |*p| p.arena.deinit();
        d.pkgs.deinit(gpa);
        d.rows.deinit(gpa);
        d.changes.deinit(gpa);
        d.* = undefined;
    }

    /// Reads package `id`'s `tools.records` text and adds its rows, replacing the rows it
    /// had (an update). `floor` is `Grants.floor` of what the package was granted.
    pub fn add(d: *Dynamic, gpa: Allocator, id: u32, src: []const u8, floor: row.Effect) !Added {
        return d.addOf(gpa, id, .{}, src, floor);
    }

    /// `add` of the package `who`.
    pub fn addOf(
        d: *Dynamic,
        gpa: Allocator,
        id: u32,
        who: Who,
        src: []const u8,
        floor: row.Effect,
    ) !Added {
        assert(d.rows.len <= row.PACKAGE_TOOLS_MAX);
        var arena: std.heap.ArenaAllocator = .init(gpa);
        errdefer arena.deinit();
        const name = try arena.allocator().dupe(u8, who.name);
        var got: std.ArrayList(Tool) = .empty;
        defer got.deinit(gpa);
        if (try readAll(arena.allocator(), gpa, id, src, floor, &got)) |bad| {
            arena.deinit();
            return .{ .rejected = bad };
        }
        if (d.taken(id, who, got.items)) |why| {
            arena.deinit();
            return .{ .rejected = .{ .why = why } };
        }
        try d.removePkg(gpa, id);
        if (d.rows.len + got.items.len > row.PACKAGE_TOOLS_MAX) {
            arena.deinit();
            return .{ .rejected = .{ .why = "more than 1024 package tools installed" } };
        }
        var overrides: u16 = 0;
        for (got.items) |t| {
            const old = d.index(t.name) orelse continue;
            d.rows.swapRemove(old);
            overrides += 1;
        }
        try d.rows.ensureUnusedCapacity(gpa, got.items.len);
        try d.pkgs.ensureUnusedCapacity(gpa, 1);
        // Reserved, so `log` below cannot fail once the arena belongs to `pkgs`.
        try d.changes.ensureUnusedCapacity(gpa, 1);
        for (got.items) |t| d.rows.appendAssumeCapacity(t);
        d.pkgs.appendAssumeCapacity(.{
            .id = id,
            .arena = arena,
            .who = .{ .name = name, .shipped = who.shipped },
        });
        const n: u16 = @intCast(got.items.len);
        try d.log(gpa, .{ .epoch = d.epoch + 1, .package = id, .kind = .added, .rows = n });
        assert(d.rows.len <= row.PACKAGE_TOOLS_MAX);
        return .{ .ok = .{ .rows = n, .overrides = overrides } };
    }

    /// Removes package `id`'s rows (removal, quarantine); nothing when it has none.
    pub fn remove(d: *Dynamic, gpa: Allocator, id: u32) Allocator.Error!void {
        const before = d.rows.len;
        try d.removePkg(gpa, id);
        assert(d.rows.len <= before);
    }

    /// The row of another package that provides a capability under a name `rows` takes: the
    /// refusal, in `why_buf`; else null. What the app ships takes its names back.
    fn taken(d: *Dynamic, id: u32, who: Who, rows: []const Tool) ?[]const u8 {
        for (rows) |t| {
            if (d.find(t.name)) |o| if (o.provides.len > 0 and o.source.package != id) {
                if (who.shipped and !d.whoOf(o.source.package).shipped) continue;
                return std.fmt.bufPrint(&d.why_buf, "{s} is the name of the tool that provides " ++
                    "{s}: give this tool another name", .{ t.name, o.provides }) catch "name taken";
            };
        }
        return null;
    }

    /// The package row that provides capability `cap`, if any: the chosen package's, else a
    /// shipped one's, else that of the lowest package id (the first started). Null for a name
    /// that is no capability (`add` refuses rows that provide one, so none can match).
    pub fn provider(d: *const Dynamic, cap: []const u8) ?Tool {
        const at = capIndex(cap) orelse return null;
        const want = @atomicLoad(u64, &d.choices[at], .monotonic);
        var best: ?struct { rank: u2, id: u32, row: usize } = null;
        for (d.rows.items(.provides), d.rows.items(.source), 0..) |p, s, i| {
            if (!std.mem.eql(u8, p, cap)) continue;
            const who = d.whoOf(s.package);
            const rank: u2 = if (want != 0 and nameKey(who.name) == want)
                0
            else if (who.shipped) 1 else 2;
            if (best) |b| if (b.rank < rank or (b.rank == rank and b.id < s.package)) continue;
            best = .{ .rank = rank, .id = s.package, .row = i };
        }
        return d.rows.get((best orelse return null).row);
    }

    /// The packages that provide `cap`, by package id, in `a`.
    pub fn providers(d: *const Dynamic, a: Allocator, cap: []const u8) Allocator.Error![]const u32 {
        var out: std.ArrayList(u32) = .empty;
        for (d.rows.items(.provides), d.rows.items(.source)) |p, s| {
            if (cap.len > 0 and std.mem.eql(u8, p, cap)) try out.append(a, s.package);
        }
        std.mem.sort(u32, out.items, {}, std.sort.asc(u32));
        return out.items;
    }

    /// Makes package `name` the provider of `cap` while it provides it ("" the default again).
    /// Whether `cap` is a capability.
    pub fn choose(d: *Dynamic, cap: []const u8, name: []const u8) bool {
        const at = capIndex(cap) orelse return false;
        @atomicStore(u64, &d.choices[at], if (name.len == 0) 0 else nameKey(name), .monotonic);
        return true;
    }

    /// Package `id`'s name and whether the app ships it.
    pub fn whoOf(d: *const Dynamic, id: u32) Who {
        for (d.pkgs.items) |p| if (p.id == id) return p.who;
        return .{};
    }

    /// The package row named `name`.
    pub fn find(d: *const Dynamic, name: []const u8) ?Tool {
        const i = d.index(name) orelse return null;
        assert(i < d.rows.len);
        return d.rows.get(i);
    }

    /// The changes after `since`, oldest first; null when the log no longer reaches back
    /// that far (reread every row).
    pub fn changesSince(d: *const Dynamic, since: u32) ?[]const Change {
        assert(since <= d.epoch);
        const c = d.changes.items;
        if (c.len > 0 and since + 1 < c[0].epoch) return null;
        var i = c.len;
        while (i > 0 and c[i - 1].epoch > since) i -= 1;
        assert(i <= c.len);
        return c[i..];
    }

    fn index(d: *const Dynamic, name: []const u8) ?usize {
        for (d.rows.items(.name), 0..) |n, i| {
            if (std.mem.eql(u8, n, name)) return i;
        }
        return null;
    }

    fn removePkg(d: *Dynamic, gpa: Allocator, id: u32) Allocator.Error!void {
        assert(d.pkgs.items.len <= d.rows.len + d.pkgs.items.len);
        const at = for (d.pkgs.items, 0..) |p, i| {
            if (p.id == id) break i;
        } else return;
        var n: u16 = 0;
        var i: usize = d.rows.len;
        while (i > 0) {
            i -= 1;
            const s = d.rows.items(.source)[i];
            if (s == .package and s.package == id) {
                d.rows.swapRemove(i);
                n += 1;
            }
        }
        var p = d.pkgs.swapRemove(at);
        p.arena.deinit();
        try d.log(gpa, .{ .epoch = d.epoch + 1, .package = id, .kind = .removed, .rows = n });
        assert(n <= row.PACKAGE_TOOLS_PER);
    }

    fn log(d: *Dynamic, gpa: Allocator, c: Change) Allocator.Error!void {
        assert(c.epoch == d.epoch + 1);
        if (d.changes.items.len == CHANGES_MAX) {
            const half = CHANGES_MAX / 2;
            std.mem.copyForwards(Change, d.changes.items[0..half], d.changes.items[half..]);
            d.changes.shrinkRetainingCapacity(half);
        }
        try d.changes.append(gpa, c);
        d.epoch = c.epoch;
        assert(d.changes.items.len <= CHANGES_MAX);
    }
};

/// `cap`'s place in `Dynamic.choices`; null for no capability.
fn capIndex(cap: []const u8) ?usize {
    for (row.CAPABILITIES, 0..) |c, i| if (std.mem.eql(u8, c, cap)) return i;
    return null;
}

/// A package name as a choice keeps it, never 0.
fn nameKey(name: []const u8) u64 {
    return std.hash.Wyhash.hash(1, name) | 1;
}

/// Reads every row of a package file into `out` (texts in `a`); the reject when one is bad.
fn readAll(
    a: Allocator,
    gpa: Allocator,
    id: u32,
    src: []const u8,
    floor: row.Effect,
    out: *std.ArrayList(Tool),
) Allocator.Error!?records.Reject {
    const own = try a.dupe(u8, src);
    var r = records.Reader.init(own) catch
        return .{ .line = 1, .why = "line 1 must be `" ++ records.HEADER ++ "`" };
    var f: [row.FIELDS_MAX]Field = undefined;
    // Bounded by the file: each pass reads one record, and a 65th tool stops the read.
    while (true) {
        const item = r.next(&f) catch return r.reject;
        const d = switch (item orelse break) {
            .tool => |d| d,
            .verb => return .{ .line = r.line, .why = "a package declares no verbs" },
        };
        if (out.items.len == row.PACKAGE_TOOLS_PER) {
            return .{ .line = r.line, .why = "more than 64 tools in a package" };
        }
        for (out.items) |t| {
            if (!std.mem.eql(u8, t.name, d.name)) continue;
            return .{ .line = r.line, .why = "two tools of one name" };
        }
        for (out.items) |t| {
            if (d.provides.len == 0 or !std.mem.eql(u8, t.provides, d.provides)) continue;
            return .{ .line = r.line, .why = "two tools of one package provide one capability" };
        }
        switch (try rowOf(a, id, d, floor)) {
            .ok => |t| try out.append(gpa, t),
            .bad => |why| return .{ .line = r.line, .why = why },
        }
    }
    assert(out.items.len <= row.PACKAGE_TOOLS_PER);
    return null;
}

/// Whether `p` names a file inside its package: relative, no `..`.
fn scriptPath(p: []const u8) bool {
    if (p.len == 0 or p[0] == '/') return false;
    var it = std.mem.splitScalar(u8, p, '/');
    while (it.next()) |part| if (part.len == 0 or std.mem.eql(u8, part, "..")) return false;
    return true;
}

/// One package row, or why it is refused.
fn rowOf(a: Allocator, id: u32, d: records.Decl, floor: row.Effect) Allocator.Error!union(enum) {
    ok: Tool,
    bad: []const u8,
} {
    if (table.find(d.name) != null or commands.lookup(d.name) != null) {
        return .{ .bad = "a core tool or command has this name" };
    }
    const runs = d.runs.?;
    if (runs != .plugin and runs != .python and runs != .command) {
        return .{ .bad = "a package tool runs plugin, python or command" };
    }
    if (runs == .python and !scriptPath(d.target)) {
        return .{ .bad = "runs python: needs a script path inside the package" };
    }
    var target: u16 = row.NO_TARGET;
    var effect = d.effect.?.stricter(floor);
    if (runs == .command) {
        const name = std.mem.sliceTo(d.target, ' ');
        const c = commands.lookup(name) orelse return .{ .bad = "runs command: no such command" };
        target = @backingInt(c);
        effect = effect.stricter(.of(c.effect()));
    }
    if (d.provides.len > 0) {
        if (!row.isCapability(d.provides)) return .{ .bad = "provides: not a capability of the core" };
        if (runs != .plugin) return .{ .bad = "a provider runs plugin" };
    }
    const doc = try a.alloc(u8, records.unfoldLen(d.doc, " "));
    _ = records.unfold(d.doc, " ", doc);
    if (doc.len > row.DOC_MAX) return .{ .bad = "doc over 2048 bytes" };
    const example = try a.alloc(u8, records.unfoldLen(d.example, ""));
    _ = records.unfold(d.example, "", example);
    return .{
        .ok = .{
            .name = d.name,
            .doc = doc,
            .example = example,
            .fields = try a.dupe(Field, d.fields),
            .source = .{ .package = id },
            .target = target,
            .script = if (runs == .python) d.target else "",
            .group = d.group orelse .package,
            .effect = effect,
            .runs = runs,
            .admit = d.admit,
            .long = d.long,
            .provides = d.provides,
            .verbs = d.verbs orelse row.PLAIN_VERBS, // slices of the file's text, as the name is
            .ui = d.ui,
        },
    };
}
