//! The command palette's rows: every command the user can reach (each menu row of the window, each
//! key binding, the plugin, Lua user and layout commands) with its title and current key, ranked
//! for a query, recently used first.
//!
//! In: the composed UI tables (≈ 450 nodes, ≈ 300 key rows) and the extra `(name, title)`
//! rows the owners know. Out: ≤ `ENTRIES_MAX` entries, built when the palette opens (in
//! `Palette.arena`, dropped by the next open), ranked once per keystroke. Between opens
//! only the recent list (≤ `RECENT_MAX` names, most recent first) is kept.
//!
//! Case folding is ASCII; word starts use the Unicode alphanumeric table. Allocation failure is the
//! only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const ui = @import("../ui/ui.zig");
const keymap = @import("../keymap/keymap.zig");
const unicode = @import("../text/text.zig").unicode;

/// Most entries one palette lists.
pub const ENTRIES_MAX = 4096;
/// Most recently used names kept.
pub const RECENT_MAX = 16;

/// The palette's own commands, and the second name of Insert a part: never listed.
const OWN = [_][]const u8{
    "view.palette", "palette.search", "palette.run", "file.component_browser",
};
/// The canvas gesture words a mouse chord binds: no command to run.
const GESTURES = "canvas.";
/// Core-owned names: never listed (consent buttons answer only their own node).
const CORE_PREFIX = "core.";

/// What the commands that only a key runs are called, as a menu row would call them.
const KEY_ONLY = [_][2][]const u8{
    .{ "edit.unselect_area", "Edit: Unselect in a box" },
    .{ "edit.unselect_under_mouse", "Edit: Unselect what is under the pointer" },
    .{ "layers.draw_all_layers", "Layers: Show all of them" },
    .{ "layers.draw_current_layer_only", "Layers: Show the current one only" },
    .{ "options.cycle_netlist_format", "Options: Next netlist format" },
    .{ "symbol.show_symbols.cycle", "Draw symbols as: The next way" },
    .{ "tab.next", "View: Next tab" },
    .{ "tab.prev", "View: Previous tab" },
    .{ "tools.close_polygon", "Tools: Close the polygon" },
    .{ "tools.cycle_manhattan", "Tools: Turn the corner of the wire" },
    .{ "view.line_width_decrease", "View: Thinner lines" },
    .{ "view.line_width_increase", "View: Thicker lines" },
    .{ "view.pan_center", "View: Center on the pointer" },
    .{ "view.pan_down", "View: Pan down" },
    .{ "view.pan_left", "View: Pan left" },
    .{ "view.pan_right", "View: Pan right" },
    .{ "view.pan_up", "View: Pan up" },
    .{ "view.toggle_fill_pattern", "View: Fill shapes or draw their outline" },
    .{ "view.zoom_selection", "View: Zoom to the selection" },
};

/// One runnable command as the palette shows it.
pub const Entry = struct {
    /// The command name the palette dispatches (with its suffix argument, if any).
    name: []const u8,
    /// `<Menu>: <item>` for a menu row, else the extra title or the name.
    title: []const u8,
    /// The chord bound to it with no context (else the first context's, `W (tool.wire)`), or
    /// what its menu row says there; empty when neither is.
    key: []const u8 = "",
};

/// The entries, one per distinct command name, in first-seen order: the window's menu rows
/// (dialogs and their `core.` rows excluded), then `extra` `(name, title)` rows, then bound
/// commands no row names. A `core.` name, the palette's own, a `canvas.` gesture or a
/// renamed command's old name (listed as its current one) is never listed. Strings live in
/// `arena`. O(entries² + entries × key rows), once per open.
pub fn entries(
    arena: Allocator,
    t: *const ui.UiTables,
    s: *const ui.Strings,
    extra: []const [2][]const u8,
) Allocator.Error![]Entry {
    var out: std.ArrayList(Entry) = .empty;
    try menuRows(arena, &out, t, s);
    for (extra) |x| try push(arena, &out, x[0], if (x[1].len == 0) x[0] else x[1]);
    const k = &t.keymap;
    for (k.command.items) |c| {
        if (c == 0 or c == keymap.Keymap.UNBOUND) continue;
        const name = keymap.commands.current(s.get(@fromBackingInt(@intCast(c))));
        const title = for (KEY_ONLY) |x| {
            if (std.mem.eql(u8, x[0], name)) break x[1];
        } else name;
        try push(arena, &out, name, title);
    }
    for (out.items) |*e| {
        const key = try keyOf(arena, k, s, e.name);
        if (key.len > 0) e.key = key; // else what its menu row says there: a recent file's folder
    }
    assert(out.items.len <= ENTRIES_MAX);
    for (out.items) |e| assert(!std.mem.startsWith(u8, e.name, CORE_PREFIX));
    return out.items;
}

/// Appends to `out` the indices of the entries matching `query` (each of its words in the title or
/// the name, case ignored), the best place first (`scoreOf`), then the recently used ones in
/// `recent` order, then the shorter title, then the title. An empty query matches all, the recent
/// ones first, in title order. Stable; O(n log n).
pub fn rank(
    gpa: Allocator,
    out: *std.ArrayList(u32),
    list: []const Entry,
    query: []const u8,
    recent: []const []const u8,
) Allocator.Error!void {
    assert(list.len <= ENTRIES_MAX);
    assert(recent.len <= RECENT_MAX);
    const start = out.items.len;
    const q = try std.ascii.allocLowerString(gpa, unicode.trim(query));
    defer gpa.free(q);
    const Scored = struct { age: u8, score: u32, len: u32, i: u32 };
    var scored: std.ArrayList(Scored) = .empty;
    defer scored.deinit(gpa);
    try scored.ensureTotalCapacity(gpa, list.len);
    for (list, 0..) |e, i| {
        const a = scoreOf(e.title, q);
        const b = scoreOf(e.name, q);
        if (a == null and b == null) continue;
        // The title is what one reads: a word of the name alone counts less.
        const score = @max(a orelse 0, (b orelse 0) -| INSIDE / 2);
        const age = ageOf(recent, e.name);
        const len: u32 = if (q.len == 0) 0 else @intCast(e.title.len);
        scored.appendAssumeCapacity(.{ .age = age, .score = score, .len = len, .i = @intCast(i) });
    }
    const Ctx = struct {
        l: []const Entry,
        fn less(c: @This(), x: Scored, y: Scored) bool {
            if (x.score != y.score) return x.score > y.score;
            if (x.age != y.age) return x.age < y.age;
            if (x.len != y.len) return x.len < y.len;
            return std.mem.lessThan(u8, c.l[x.i].title, c.l[y.i].title);
        }
    };
    std.mem.sort(Scored, scored.items, Ctx{ .l = list }, Ctx.less);
    try out.ensureUnusedCapacity(gpa, scored.items.len);
    for (scored.items) |x| out.appendAssumeCapacity(x.i);
    assert(out.items.len - start == scored.items.len);
}

/// Moves `name` to the front of `recent` (names `gpa`-owned), keeping ≤ `RECENT_MAX`.
pub fn remember(
    gpa: Allocator,
    recent: *std.ArrayList([]u8),
    name: []const u8,
) Allocator.Error!void {
    assert(name.len > 0);
    const copy = try gpa.dupe(u8, name);
    errdefer gpa.free(copy);
    try recent.ensureTotalCapacity(gpa, RECENT_MAX + 1);
    var i: usize = 0;
    while (i < recent.items.len) {
        if (std.mem.eql(u8, recent.items[i], name)) {
            gpa.free(recent.orderedRemove(i));
        } else i += 1;
    }
    recent.insertAssumeCapacity(0, copy);
    while (recent.items.len > RECENT_MAX) gpa.free(recent.pop().?);
    assert(recent.items.len <= RECENT_MAX);
}

/// What a word of the query found inside a word of the title counts: more than letters scattered
/// over it ever do; twice that where a word starts, three times for a whole word.
const INSIDE = 100;

/// How well `hay` holds each word of lowercase `q`; null when one is not even there in pieces.
fn scoreOf(hay: []const u8, q: []const u8) ?u32 {
    var sum: u32 = 0;
    var words = std.mem.tokenizeScalar(u8, q, ' ');
    while (words.next()) |x| {
        var best: u32 = @min(fuzzy(hay, x) orelse return null, INSIDE - 1);
        var from: usize = 0;
        while (std.ascii.findIgnoreCasePos(hay, from, x)) |at| : (from = at + 1) {
            const starts = at == 0 or !isWord(hay[at - 1]);
            const ends = at + x.len == hay.len or !isWord(hay[at + x.len]);
            best = @max(best, @as(u32, if (!starts) 1 else if (!ends) 2 else 3) * INSIDE);
        }
        sum += best;
    }
    return sum;
}

fn isWord(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c >= 0x80;
}

/// Greedy subsequence match of lowercase `needle` in `hay`: null when some character is
/// missing; else 1 per matched character, +4 at a word start (the previous character is
/// not alphanumeric), +2 right after the last match.
fn fuzzy(hay: []const u8, needle: []const u8) ?u32 {
    if (needle.len == 0) return 0;
    var want: usize = 0;
    var score: u32 = 0;
    var prev_hit = false;
    var prev: u21 = ' ';
    var i: usize = 0;
    while (i < hay.len and want < needle.len) {
        const cp0, const n = unicode.decode(hay, i);
        i += n;
        const c: u21 = if (cp0 < 128) std.ascii.toLower(@intCast(cp0)) else cp0;
        const w, const wn = unicode.decode(needle, want);
        const hit = c == w;
        if (hit) {
            score += 1;
            if (!unicode.isAlphanumeric(prev)) score += 4;
            if (prev_hit) score += 2;
            want += wn;
        }
        prev_hit = hit;
        prev = c;
    }
    if (want < needle.len) return null;
    assert(score >= 1);
    return score;
}

/// The open palette's view state, and the recent list kept between opens.
pub const Palette = struct {
    /// The entries' strings, reset by every `open`.
    arena: std.heap.ArenaAllocator.State = .{},
    list: []Entry = &.{},
    /// Indices into `list`, best first.
    ranked: std.ArrayList(u32) = .empty,
    query: std.ArrayList(u8) = .empty,
    /// Most recent first, `gpa`-owned.
    recent: std.ArrayList([]u8) = .empty,

    /// Frees everything.
    pub fn deinit(p: *Palette, gpa: Allocator) void {
        assert(p.recent.items.len <= RECENT_MAX);
        p.arena.promote(gpa).deinit();
        p.ranked.deinit(gpa);
        p.query.deinit(gpa);
        for (p.recent.items) |r| gpa.free(r);
        p.recent.deinit(gpa);
        p.* = undefined;
    }

    /// Lists every runnable command (see `entries`), ranked for an empty query.
    pub fn open(
        p: *Palette,
        gpa: Allocator,
        t: *const ui.UiTables,
        s: *const ui.Strings,
        extra: []const [2][]const u8,
    ) Allocator.Error!void {
        var arena = p.arena.promote(gpa);
        _ = arena.reset(.retain_capacity);
        p.list = &.{};
        p.query.clearRetainingCapacity();
        p.list = try entries(arena.allocator(), t, s, extra);
        p.arena = arena.state;
        try p.search(gpa, "");
        assert(p.ranked.items.len == p.list.len);
    }

    /// Reranks for `text`, which becomes the query.
    pub fn search(p: *Palette, gpa: Allocator, text: []const u8) Allocator.Error!void {
        p.query.clearRetainingCapacity();
        try p.query.appendSlice(gpa, text);
        p.ranked.clearRetainingCapacity();
        try rank(gpa, &p.ranked, p.list, text, recentView(p));
        assert(p.ranked.items.len <= p.list.len);
    }

    /// The name of ranked row `row`, null past the end.
    pub fn pick(p: *const Palette, row: usize) ?[]const u8 {
        assert(p.ranked.items.len <= p.list.len);
        if (row >= p.ranked.items.len) return null;
        return p.list[p.ranked.items[row]].name;
    }

    fn recentView(p: *const Palette) []const []const u8 {
        assert(p.recent.items.len <= RECENT_MAX);
        return @ptrCast(p.recent.items);
    }
};

fn push(
    arena: Allocator,
    out: *std.ArrayList(Entry),
    name: []const u8,
    title: []const u8,
) Allocator.Error!void {
    if (name.len == 0 or std.mem.startsWith(u8, name, CORE_PREFIX)) return;
    if (std.mem.startsWith(u8, name, GESTURES)) return;
    for (OWN) |o| if (std.mem.eql(u8, o, name)) return;
    for (out.items) |e| if (std.mem.eql(u8, e.name, name)) return;
    if (out.items.len >= ENTRIES_MAX) return;
    try out.append(arena, .{ .name = name, .title = title });
    assert(out.items.len <= ENTRIES_MAX);
}

/// The window's menu rows: an `item` with a command and a label, titled by its menu.
fn menuRows(
    arena: Allocator,
    out: *std.ArrayList(Entry),
    t: *const ui.UiTables,
    s: *const ui.Strings,
) Allocator.Error!void {
    const n = &t.nodes;
    const kind = n.items(.kind);
    const parent = n.items(.parent);
    const ends = n.items(.end);
    const command = n.prop(.command);
    const label = n.prop(.label);
    const w = for (0..n.len()) |i| {
        if (kind[i] == .window and parent[i] == ui.NO_NODE) break i;
    } else return;
    assert(ends[w] <= n.len());
    for (w + 1..ends[w]) |i| {
        if (kind[i] != .item or command[i] == .none or label[i] == .none) continue;
        const p = parent[i];
        const menu = p != ui.NO_NODE and kind[p] == .menu and label[p] != .none;
        const title = if (menu)
            try std.fmt.allocPrint(arena, "{s}: {s}", .{ s.get(label[p]), s.get(label[i]) })
        else
            s.get(label[i]);
        const before = out.items.len;
        try push(arena, out, s.get(command[i]), title);
        if (out.items.len > before) out.items[before].key = s.get(n.items(.accel)[i]);
    }
}

/// The key text of `name`: the context-free chord, else the first contextual one.
fn keyOf(
    arena: Allocator,
    k: *const keymap.Keymap,
    s: *const ui.Strings,
    name: []const u8,
) Allocator.Error![]const u8 {
    assert(k.chord.items.len == k.command.items.len);
    var best: ?usize = null;
    for (k.command.items, 0..) |c, r| {
        if (c == 0 or c == keymap.Keymap.UNBOUND) continue;
        const bound = keymap.commands.current(s.get(@fromBackingInt(@intCast(c))));
        if (!std.mem.eql(u8, bound, name)) continue;
        if (best == null) best = r;
        if (k.when.items[r] == .always) {
            best = r;
            break;
        }
    }
    const r = best orelse return "";
    const w = k.when.items[r];
    if (w == .always) return std.fmt.allocPrint(arena, "{f}", .{k.chord.items[r]});
    return std.fmt.allocPrint(arena, "{f} ({s})", .{ k.chord.items[r], @tagName(w) });
}

fn ageOf(recent: []const []const u8, name: []const u8) u8 {
    assert(recent.len <= RECENT_MAX);
    for (recent, 0..) |r, i| if (std.mem.eql(u8, r, name)) return @intCast(i);
    return RECENT_MAX;
}

test "rank puts recent first then word starts" {
    const gpa = std.testing.allocator;
    const e = [_]Entry{
        .{ .name = "file.save", .title = "File: Save" },
        .{ .name = "file.save_as", .title = "File: Save As…" },
        .{ .name = "view.settings", .title = "View: Settings…" },
        .{ .name = "tools.insert_wire", .title = "Tools: Insert wire" },
    };
    const cases = [_]struct { q: []const u8, recent: []const []const u8, want: []const u32 }{
        .{ .q = "", .recent = &.{}, .want = &.{ 0, 1, 3, 2 } },
        .{ .q = "save", .recent = &.{}, .want = &.{ 0, 1 } },
        .{ .q = "fsa", .recent = &.{}, .want = &.{ 0, 1 } },
        .{ .q = "save", .recent = &.{"file.save_as"}, .want = &.{ 1, 0 } },
        .{ .q = "wire", .recent = &.{}, .want = &.{3} },
        .{ .q = "wire ins", .recent = &.{}, .want = &.{3} },
        // The word, though another command with its letters ran last.
        .{ .q = "set", .recent = &.{"tools.insert_wire"}, .want = &.{ 2, 3 } },
        .{ .q = "zzz", .recent = &.{}, .want = &.{} },
    };
    var out: std.ArrayList(u32) = .empty;
    defer out.deinit(gpa);
    for (cases) |c| {
        out.clearRetainingCapacity();
        try rank(gpa, &out, &e, c.q, c.recent);
        try std.testing.expectEqualSlices(u32, c.want, out.items);
    }
    out.clearRetainingCapacity();
    try rank(gpa, &out, &e, "SET", &.{});
    try std.testing.expectEqual(@as(u32, 2), out.items[0]);
    try std.testing.expectEqual(@as(?u32, 10), fuzzy("Tools: Insert wire", "iw"));
    try std.testing.expectEqual(@as(?u32, 10), fuzzy("view.settings", "vs"));
    try std.testing.expectEqual(@as(?u32, 1 + 4 + 1 + 2 + 1 + 2), fuzzy("abc", "abc"));
    try std.testing.expectEqual(@as(?u32, null), fuzzy("abc", "abd"));
}

test "remember moves to front and caps" {
    const gpa = std.testing.allocator;
    var r: std.ArrayList([]u8) = .empty;
    defer {
        for (r.items) |x| gpa.free(x);
        r.deinit(gpa);
    }
    var buf: [8]u8 = undefined;
    for (0..20) |i| try remember(gpa, &r, try std.fmt.bufPrint(&buf, "c.{d}", .{i}));
    try remember(gpa, &r, "c.10");
    try std.testing.expectEqual(@as(usize, RECENT_MAX), r.items.len);
    try std.testing.expectEqualStrings("c.10", r.items[0]);
    try std.testing.expectEqualStrings("c.19", r.items[1]);
    var n: usize = 0;
    for (r.items) |x| n += @intFromBool(std.mem.eql(u8, x, "c.10"));
    try std.testing.expectEqual(@as(usize, 1), n);
}
