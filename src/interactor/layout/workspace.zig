//! The person's Layout workspace as tables: the block shown with the verdicts the kit's tools last
//! wrote, the probed net and the checks tab. Pure state and its parsers: the editor's command file
//! (`commands/layout_bridge_cmd.zig`) drives it, the presenter reads it. The verdicts are
//! `report`'s and the rows `summary`'s, the same readers the agent's recomputes use.
//!
//! Text fields are fixed buffers (`Buf`): a typed value past its size is cut at a UTF-8
//! boundary (ponytail: nobody types a 300-byte width; grow a buffer's size if one does).
//! Allocation failure is the only error; the shown verdicts live in the workspace's arena
//! and are replaced whole by `read`.
// tidy: allow-file(allocation-in-loop, missing-reserve) cold, per pane open, in an arena

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const files = @import("files.zig");
const report = @import("report.zig");
const runs = @import("runs.zig");
const summary = @import("summary.zig");
const shapes_mod = @import("shapes.zig");
const camera = @import("../../entity/camera/camera.zig");
const ZOOM_STEP = @import("../../entity/tool/tool.zig").ZOOM_STEP;

/// The checks display's tabs, in order (`Role::CHECKS`).
pub const CHECKS = [4][]const u8{ "drc", "erc", "lvs", "pex" };

/// A fixed text field of at most `n` bytes.
pub fn Buf(comptime n: usize) type {
    return struct {
        bytes: [n]u8 = @splat(0),
        len: u16 = 0,

        const Self = @This();

        /// A buffer holding `s` (cut to fit).
        pub fn of(s: []const u8) Self {
            var b: Self = .{};
            b.set(s);
            return b;
        }

        /// Replaces the text with `s`, cut at a UTF-8 boundary when it is too long.
        pub fn set(b: *Self, s: []const u8) void {
            var k = @min(s.len, n);
            while (k > 0 and k < s.len and s[k] & 0xc0 == 0x80) k -= 1;
            @memcpy(b.bytes[0..k], s[0..k]);
            b.len = @intCast(k);
            assert(b.len <= n);
        }

        /// The text.
        pub fn get(b: *const Self) []const u8 {
            return b.bytes[0..b.len];
        }
    };
}

/// A check's verdict as last read.
pub fn Verdict(comptime T: type) type {
    return struct { why: report.Why, got: ?T };
}

/// The block shown and what its files last said (all in `Bridge.arena`).
pub const Shown = struct {
    /// The cell, project-relative; empty: read again at the next frame.
    cell: []const u8 = "",
    /// The layout block the decks ran for (`.schemify/tools/<deck>/<block>/`).
    block: []const u8 = "",
    /// The cell's file stem, the block's file names.
    stem: []const u8 = "",
    drc: ?Verdict(report.Drc) = null,
    erc: ?Verdict(report.Drc) = null,
    lvs: ?Verdict(report.Lvs) = null,
    pex: ?Verdict(report.Coupling) = null,
    /// The cell's schematic-only parts: (instance name, cell), at most `LIST_MAX`.
    ideal: []const [2][]const u8 = &.{},
    /// LVS: the nets Netgen pairs with nothing.
    mismatched: []const []const u8 = &.{},
    /// LVS: the comparison rows (mismatched nets first, then devices and nets).
    rows: []const summary.LvsRow = &.{},
    /// The extraction read (project-relative) and its capacitance per net.
    pex_file: []const u8 = "",
    caps: []const summary.NetCap = &.{},
    /// The exported GDS (project-relative), empty when there is none.
    gds: []const u8 = "",
};

/// One check's program as the pane shows it: name, store link, found word.
pub const Tool = struct {
    name: []const u8,
    /// `view.store.layout:<word>` (a custom tool's word is `tool:<word>`).
    link: []const u8,
    /// `found`, `not found` or `on <host>`; empty: not looked up.
    found: []const u8 = "",
};

/// The Layout workspace: one per editor.
pub const Bridge = struct {
    shown: Shown = .{},
    /// The deck running (`DRC`, `ERC`, `LVS`, `Extraction`), at most one.
    running: ?[]const u8 = null,
    /// The deck that ran last.
    last: ?[]const u8 = null,
    /// The last command's line.
    message: Buf(512) = .{},
    /// The net cross-probed between the schematic and the layout.
    net: Buf(128) = .{},
    /// Why the last run of each check (`CHECKS`) of the cell gave no result; empty: it did.
    failed: [4]Buf(1400) = @splat(.{}),
    /// The schematic is another than the one the shown LVS compared.
    lvs_old: bool = false,
    /// The rule of the open list whose places are marked in the picture.
    rule: ?u16 = null,
    /// Where the picture is looked at (`entity/camera`, database units, y down), and the room it
    /// has in the window, px, which the app says each frame.
    cam: camera.Camera = .default,
    room: camera.Rect = .{ .x0 = 0, .y0 = 0, .x1 = 0, .y1 = 0 },
    /// The camera follows the whole picture, or once what is marked, until a person moves it.
    follow: enum(u8) { all, marks, person } = .all,
    /// Where a drag of the picture was last, px.
    drag: [2]f32 = .{ 0, 0 },
    /// When the files behind `shown` were last looked at, and what they were then.
    looked_ms: u64 = 0,
    stamps: [5]?i96 = @splat(null),
    /// The check whose list is open, or was: an index of `CHECKS`.
    tab: u8 = 0,
    /// The checks' list is open under the picture.
    open: bool = false,
    /// Who runs each check, looked up when the pane opens or the programs change.
    tools: [4]?Tool = @splat(null),
    /// The block's GDS preview: its shapes and the key (`gds`, mtime) it was read for.
    preview: Preview = .{},
    /// Bumped by every write the presenter shows.
    epoch: u32 = 0,
    /// Owns `shown`, `tools` and `preview`.
    arena: std.heap.ArenaAllocator.State = .{},

    /// Frees the tables.
    pub fn deinit(b: *Bridge, gpa: Allocator) void {
        b.arena.promote(gpa).deinit();
        b.* = undefined;
    }

    /// The tab's check word.
    pub fn check(b: *const Bridge) []const u8 {
        return CHECKS[@min(b.tab, 3)];
    }

    /// Whether the editor must keep polling (a deck runs).
    pub fn polling(b: *const Bridge) bool {
        return b.running != null;
    }

    /// Reads the verdicts of block `block` of project cell `cell` (stem `stem`) from the
    /// project at `root`, replacing the shown ones (the ideal parts and the preview stay).
    pub fn read(
        b: *Bridge,
        gpa: Allocator,
        io: Io,
        root: []const u8,
        at: [3][]const u8,
    ) Allocator.Error!void {
        const cell, const block, const stem = at;
        assert(cell.len > 0);
        assert(block.len > 0);
        assert(stem.len > 0);
        var next: std.heap.ArenaAllocator = .init(gpa);
        errdefer next.deinit();
        const a = next.allocator();
        const f: files.Files = .{ .io = io, .root = root };
        var s: Shown = .{
            .cell = try a.dupe(u8, cell),
            .block = try a.dupe(u8, block),
            .stem = try a.dupe(u8, stem),
        };
        try readLvs(a, f, &s);
        const pex = try report.coupling(a, f, block, stem);
        s.pex = .{ .why = pex.why, .got = pex.got };
        if (pex.got) |c| {
            s.pex_file = c.extraction;
            const body = try f.text(a, c.extraction);
            s.caps = try report.netCapsOf(a, c.extraction, body);
        }
        const drc = try report.drc(a, f, block, stem);
        s.drc = .{ .why = drc.why, .got = drc.got };
        const erc = try report.erc(a, f, block, stem);
        s.erc = .{ .why = erc.why, .got = erc.got };
        const gds = try runs.gdsRel(a, block, stem);
        s.gds = if (try f.mtime(a, gds) != null) gds else "";
        // The tools and the preview live in the old arena: copy what stays, then swap.
        s.ideal = try dupeIdeal(a, b.shown.ideal);
        const tools = try dupeTools(a, b.tools);
        const preview = b.preview.keepIn(a);
        b.arena.promote(gpa).deinit();
        b.arena = next.state;
        b.shown = s;
        b.tools = tools;
        b.preview = preview;
        b.rule = null; // of the verdict before
        b.lvs_old = false;
        b.epoch +%= 1;
        assert(b.shown.block.len > 0);
    }

    /// Replaces the schematic-only parts (copied; at most `summary.LIST_MAX`).
    pub fn setIdeal(
        b: *Bridge,
        gpa: Allocator,
        parts: []const [2][]const u8,
    ) Allocator.Error!void {
        assert(parts.len <= summary.LIST_MAX);
        var a = b.arena.promote(gpa);
        defer b.arena = a.state;
        const same = parts.len == b.shown.ideal.len and for (parts, b.shown.ideal) |x, y| {
            if (!std.mem.eql(u8, x[0], y[0]) or !std.mem.eql(u8, x[1], y[1])) break false;
        } else true;
        if (same) return;
        b.shown.ideal = try dupeIdeal(a.allocator(), parts);
        b.epoch +%= 1;
    }

    /// Replaces the programs the four checks run on (copied).
    pub fn setTools(
        b: *Bridge,
        gpa: Allocator,
        tools: [4]?Tool,
    ) Allocator.Error!void {
        var a = b.arena.promote(gpa);
        defer b.arena = a.state;
        if (toolsEql(tools, b.tools)) return;
        b.tools = try dupeTools(a.allocator(), tools);
        b.epoch +%= 1;
    }

    /// Reads the block's GDS into the preview when it (or its mtime) changed since the last
    /// read; a file read and a flatten, never per frame. Returns whether a preview is shown.
    pub fn refreshPreview(
        b: *Bridge,
        gpa: Allocator,
        io: Io,
        root: []const u8,
    ) Allocator.Error!bool {
        assert(root.len > 0);
        const gds = b.shown.gds;
        if (gds.len == 0) {
            b.preview = .{};
            return false;
        }
        var scratch: std.heap.ArenaAllocator = .init(gpa);
        defer scratch.deinit();
        const f: files.Files = .{ .io = io, .root = root };
        const mtime = try f.mtime(scratch.allocator(), gds);
        const p = &b.preview;
        if (p.flat != null and p.mtime == mtime and std.mem.eql(u8, p.gds, gds)) return true;
        const bytes = switch (try f.read(scratch.allocator(), gds)) {
            .ok => |x| x,
            .err => {
                b.preview = .{};
                return false;
            },
        };
        var flat: shapes_mod.Flat = .{};
        if (try shapes_mod.shapes(scratch.allocator(), bytes, &flat) != null) {
            b.preview = .{};
            return false;
        }
        var a = b.arena.promote(gpa);
        defer b.arena = a.state;
        const kept: Preview = .{ .flat = flat, .gds = gds, .mtime = mtime };
        b.preview = try kept.copyTo(a.allocator());
        b.epoch +%= 1;
        return true;
    }

    /// The view turns to another cell, or none: what was of the one before goes.
    pub fn leave(b: *Bridge) void {
        b.failed = @splat(.{});
        b.follow = .all;
        b.rule = null;
        b.message.set("");
    }

    /// No block is shown (no cell open): the verdicts, the rows and the preview go.
    pub fn clearShown(b: *Bridge) void {
        b.leave();
        b.shown = .{};
        b.preview = .{};
        b.epoch +%= 1;
    }

    /// Forgets what was read: the next frame reads again (the pane closed, or a deck ended).
    pub fn forget(b: *Bridge) void {
        b.shown.cell = "";
        b.epoch +%= 1;
    }

    /// The places of the marked rule, database units, y down; in `a`.
    pub fn marks(b: *const Bridge, a: Allocator) Allocator.Error![]const [4]i32 {
        const r = b.ruleAt(b.rule orelse return &.{}) orelse return &.{};
        const dbu = if (b.preview.flat) |f| f.dbu else return &.{};
        assert(dbu > 0);
        const out = try a.alloc([4]i32, r.at.len);
        for (out, r.at) |*o, nm| {
            var v: [4]i32 = undefined;
            for (&v, nm) |*x, n| {
                const u = @as(f64, @floatFromInt(n)) / (dbu * 1000);
                x.* = @intFromFloat(@round(std.math.clamp(u, -2e9, 2e9)));
            }
            o.* = .{ v[0], -v[3], v[2], -v[1] };
        }
        return out;
    }

    /// Rule `i` of the open list; null when it has none (LVS, an extraction, a new verdict).
    fn ruleAt(b: *const Bridge, i: u16) ?report.evidence.Rule {
        const v = (if (b.tab == 0) b.shown.drc else if (b.tab == 1) b.shown.erc else null) orelse
            return null;
        const got = v.got orelse return null;
        return if (i < got.rules.len) got.rules[i] else null;
    }

    /// Marks rule `i` of the open list in the picture and goes there; false when nothing says where
    /// it is broken.
    pub fn pickRule(b: *Bridge, i: u16) bool {
        const r = b.ruleAt(i) orelse return false;
        b.epoch +%= 1;
        b.rule = if (r.at.len > 0) i else null;
        if (r.at.len > 0) b.follow = .marks;
        return r.at.len > 0;
    }

    /// Zooms the picture by `notches` of the wheel around the window point `at` (null: its middle).
    pub fn zoom(b: *Bridge, at: ?[2]f32, notches: f64) void {
        const factor = std.math.pow(f64, ZOOM_STEP, notches);
        const m = b.room.center();
        const x, const y = if (at) |p| .{ @as(f64, p[0]), @as(f64, p[1]) } else .{ m[0], m[1] };
        b.cam.zoomAt(b.room, x, y, factor);
        b.follow = .person;
    }

    /// Moves the picture by (`dx`, `dy`) px.
    pub fn pan(b: *Bridge, dx: f64, dy: f64) void {
        b.cam.pan(dx, dy);
        b.follow = .person;
    }

    /// The pane's line and the status line's: stores `line` (cut to fit).
    pub fn say(b: *Bridge, line: []const u8) void {
        assert(line.len > 0);
        b.message.set(line);
        b.epoch +%= 1;
    }

    /// A control of the view from node `node`: a check (`layout.tab.<check>`), whose list opens, or
    /// the line's fold. Returns whether it named one.
    pub fn field(b: *Bridge, node: []const u8) bool {
        assert(b.tab < CHECKS.len);
        assert(node.len < 1 << 16);
        if (std.mem.eql(u8, node, "layout.fold")) {
            b.open = !b.open;
            b.epoch +%= 1;
            return true;
        }
        if (!std.mem.startsWith(u8, node, "layout.tab.")) return false;
        const w = node["layout.tab.".len..];
        const at = for (CHECKS, 0..) |c, i| {
            if (std.mem.eql(u8, c, w)) break i;
        } else return false;
        if (b.tab != at) b.rule = null;
        b.tab = @intCast(at);
        b.open = true;
        b.epoch +%= 1;
        return true;
    }
};

/// LVS's report text read twice: the verdict, then the rows and the mismatched nets.
fn readLvs(a: Allocator, f: files.Files, s: *Shown) Allocator.Error!void {
    assert(s.block.len > 0);
    const v = try report.lvs(a, f, s.block, s.stem);
    s.lvs = .{ .why = v.why, .got = v.got };
    // Netgen's comparison, else a sign-off checker's LVS report.
    for ([_][]const u8{ "lvs.out", "lvs.report" }) |ext| {
        const rel = try std.fmt.allocPrint(
            a,
            ".schemify/tools/lvs/{s}/reports/{s}.{s}",
            .{ s.block, s.stem, ext },
        );
        const bytes = switch (try f.read(a, rel)) {
            .ok => |x| x,
            .err => continue,
        };
        const text = if (std.unicode.utf8ValidateSlice(bytes)) bytes else try f.text(a, rel);
        s.mismatched = try report.mismatched(a, text);
        s.rows = try report.lvsCounts(a, text);
        return;
    }
}

fn dupeIdeal(a: Allocator, parts: []const [2][]const u8) Allocator.Error![]const [2][]const u8 {
    const out = try a.alloc([2][]const u8, parts.len);
    for (out, parts) |*o, p| o.* = .{ try a.dupe(u8, p[0]), try a.dupe(u8, p[1]) };
    return out;
}

fn dupeTools(a: Allocator, tools: [4]?Tool) Allocator.Error![4]?Tool {
    var out: [4]?Tool = @splat(null);
    for (&out, tools) |*o, t| if (t) |x| {
        o.* = .{
            .name = try a.dupe(u8, x.name),
            .link = try a.dupe(u8, x.link),
            .found = try a.dupe(u8, x.found),
        };
    };
    return out;
}

fn toolsEql(x: [4]?Tool, y: [4]?Tool) bool {
    for (x, y) |p, q| {
        if ((p == null) != (q == null)) return false;
        const a = p orelse continue;
        const b = q.?;
        if (!std.mem.eql(u8, a.name, b.name) or !std.mem.eql(u8, a.link, b.link)) return false;
        if (!std.mem.eql(u8, a.found, b.found)) return false;
    }
    return true;
}

/// The preview of the block's GDS: the flattened shapes (project-relative `gds` and its mtime
/// are the key; an unchanged key means no work).
pub const Preview = struct {
    flat: ?shapes_mod.Flat = null,
    gds: []const u8 = "",
    mtime: ?i96 = null,

    /// This preview with its texts and rows copied into `a` (the arena that replaces the old).
    pub fn keepIn(p: Preview, a: Allocator) Preview {
        // ponytail: copies by reference into the old arena would dangle; a failed copy drops
        // the preview, which the next frame reads again.
        return copyTo(p, a) catch .{};
    }

    /// This preview with its texts and rows copied into `a`.
    pub fn copyTo(p: Preview, a: Allocator) Allocator.Error!Preview {
        var out: Preview = .{ .gds = try a.dupe(u8, p.gds), .mtime = p.mtime };
        const f = p.flat orelse return out;
        var n: shapes_mod.Flat = .{ .cut = f.cut, .dbu = f.dbu };
        try n.shapes.appendSlice(a, f.shapes.items);
        try n.points.appendSlice(a, f.points.items);
        for (f.labels.items) |l| try n.labels.append(a, .{
            .text = try a.dupe(u8, l.text),
            .layer = l.layer,
            .x = l.x,
            .y = l.y,
        });
        out.flat = n;
        return out;
    }
};

test "a check opens its list, the fold closes it" {
    var b: Bridge = .{};
    try std.testing.expect(!b.field("layout.other"));
    try std.testing.expect(!b.field("layout.tab.nope"));
    try std.testing.expect(b.field("layout.tab.lvs"));
    try std.testing.expectEqualStrings("lvs", b.check());
    try std.testing.expect(b.open);
    try std.testing.expect(b.field("layout.fold"));
    try std.testing.expect(!b.open);
}
