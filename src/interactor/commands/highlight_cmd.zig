//! Net highlight and the Highlight menu's checks: the hierarchy-wide net keys the person highlights
//! (`k`, `Ctrl+K`, `Shift+K`), what they cover at the shown level, selecting them, the pin-name
//! mismatches, duplicate and overlapped instances, and the marks the canvas draws them with.
//!
//! A key is the net's emitted ngspice name in lower case (`x1.n1`; a port resolves to the
//! parent's net), found in the name map of the tab's top cell, elaborated again only after
//! an edit; without a map (no file access, a design that does not elaborate) it is the level
//! path. Each tab's top cell has keys of its own: another design in front brings back its own
//! (`follow`). `keys` is sorted and holds at most `HIGHLIGHT_MAX`. Allocation failure is the only
//! error.
//! ponytail: the marks recolour the net's wires, dots and names in one colour; per-net colours
//! (`increment_hilight_color`) and the connected-instance outline are not drawn.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const canvas = @import("../../entity/canvas/canvas.zig");
const commands = @import("../../entity/commands/cmd.zig");
const doc = @import("../../entity/doc/doc.zig");
const netlist = @import("../netlist/netlist.zig");
const scene = @import("../../entity/scene/scene.zig");
const selection = @import("../../entity/selection/selection.zig");
const ed = @import("editor.zig");
const apply = @import("apply.zig");
const host_port = @import("host_port.zig");
const canvas_ops = @import("canvas_ops.zig");
const net_elab = @import("net_elab.zig");
const net_members = @import("net_members.zig");
const Cmd = commands.Cmd;
const Editor = ed.Editor;
const DocHandle = doc.open.DocHandle;
const ObjKey = selection.ObjKey;

/// Hit tolerance for a pin under the pointer, screen pixels.
const PIN_PX = 8.0;
/// Most highlighted nets.
const HIGHLIGHT_MAX = 1 << 16;

/// The name map the keys come from, for one top cell at one edit generation (null: the
/// design did not elaborate).
const Hier = struct { top: DocHandle, gen: u32, map: ?netlist.NameMap };

/// The keys of a design that is not in front.
const Parked = struct { top: DocHandle, keys: std.ArrayList([]u8) };

/// The editor's highlight tables.
pub const State = struct {
    /// Highlighted net keys of the design in front (`top`), sorted, `gpa`-owned; the others'.
    keys: std.ArrayList([]u8) = .empty,
    top: ?DocHandle = null,
    parked: std.ArrayList(Parked) = .empty,
    hier: ?Hier = null,
    /// The primitive rows the canvas recolours.
    marks: canvas.Marks = .{},
    /// The highlighted nets' wires, which the canvas draws a broad line under (`gpa`-owned).
    wires: std.ArrayList([4]i32) = .empty,
    /// Bumped on every change of `keys`.
    epoch: u64 = 1,
    /// What `marks` were built from: `epoch`, the scene's generation, the edit generation, the
    /// plugins' mark epoch, the colour.
    built: [5]u64 = @splat(0),
    /// The selection `auto_highlight` last followed.
    seen: std.ArrayList(ObjKey) = .empty,

    /// Frees every table.
    pub fn deinit(s: *State, gpa: Allocator) void {
        for (s.keys.items) |k| gpa.free(k);
        s.keys.deinit(gpa);
        for (s.parked.items) |*p| freeKeys(&p.keys, gpa);
        s.parked.deinit(gpa);
        if (s.hier) |*h| if (h.map) |*m| m.deinit(gpa);
        s.marks.deinit(gpa);
        s.wires.deinit(gpa);
        s.seen.deinit(gpa);
        s.* = undefined;
    }

    /// The sorted keys.
    pub fn list(s: *const State) []const []u8 {
        return s.keys.items;
    }

    fn at(s: *const State, key: []const u8) struct { i: usize, found: bool } {
        const i = std.sort.lowerBound([]u8, s.keys.items, key, orderKey);
        return .{ .i = i, .found = i < s.keys.items.len and std.mem.eql(u8, s.keys.items[i], key) };
    }

    fn has(s: *const State, key: []const u8) bool {
        return s.at(key).found;
    }

    /// Adds `key` (nothing at the maximum or when present).
    pub fn add(s: *State, gpa: Allocator, key: []const u8) Allocator.Error!void {
        const p = s.at(key);
        if (p.found or s.keys.items.len >= HIGHLIGHT_MAX) return;
        try s.keys.insert(gpa, p.i, try gpa.dupe(u8, key));
        s.epoch +%= 1;
    }

    fn remove(s: *State, gpa: Allocator, key: []const u8) void {
        const p = s.at(key);
        if (!p.found) return;
        gpa.free(s.keys.orderedRemove(p.i));
        s.epoch +%= 1;
    }

    pub fn clear(s: *State, gpa: Allocator) void {
        for (s.keys.items) |k| gpa.free(k);
        s.keys.clearRetainingCapacity();
        s.epoch +%= 1;
    }
};

fn freeKeys(keys: *std.ArrayList([]u8), gpa: Allocator) void {
    for (keys.items) |k| gpa.free(k);
    keys.deinit(gpa);
}

/// The keys become those of the design in front: a highlight belongs to the one it was made in.
pub fn follow(e: *Editor) Allocator.Error!void {
    const s = &e.hl;
    const levels = net_elab.stack(e);
    if (levels.len == 0) return;
    const top = levels[0].doc;
    const before = s.top orelse {
        s.top = top;
        return;
    };
    if (before.eql(top)) return;
    try s.parked.ensureUnusedCapacity(e.gpa, 1);
    if (s.keys.items.len > 0) {
        s.parked.appendAssumeCapacity(.{ .top = before, .keys = s.keys });
        s.keys = .empty;
    }
    s.top = top;
    var i: usize = 0;
    while (i < s.parked.items.len) {
        const p = &s.parked.items[i];
        const mine = p.top.eql(top);
        if (!mine and e.project.doc(p.top) != null) {
            i += 1;
            continue;
        }
        if (mine) {
            s.keys.deinit(e.gpa);
            s.keys = p.keys;
        } else freeKeys(&p.keys, e.gpa); // its design was closed
        _ = s.parked.swapRemove(i);
    }
    s.epoch +%= 1;
}

fn orderKey(key: []const u8, item: []u8) std.math.Order {
    return std.mem.order(u8, key, item);
}

/// The highlight commands (`net` family arms of `arms.run`).
pub fn run(e: *Editor, reqs: *apply.Reqs, cmd: Cmd) Allocator.Error!bool {
    const h, _ = e.active().?;
    try follow(e);
    switch (cmd) {
        .highlight, .unhighlight_selected => try highlight(e, h, cmd == .highlight),
        .unhighlight => {
            e.hl.clear(e.gpa);
            try e.say("highlights cleared");
        },
        .select_highlighted => {
            const a = e.frame.allocator();
            const m = try highlighted(e, a);
            try e.setSelection(m.keys);
        },
        .pin_mismatch => try pinMismatch(e, h),
        .dup_names => {
            const dups = try duplicates(e.frame.allocator(), e.project.doc(h).?);
            try e.sayf("{d} instance(s) with a duplicate name", .{dups.keys.len});
            try e.setSelection(dups.keys);
        },
        .rename_dups => {
            const dups = try duplicates(e.frame.allocator(), e.project.doc(h).?);
            if (dups.ops.len == 0) try e.say("no duplicate instance names");
            try apply.commit(e, reqs, h, "rename duplicates", dups.ops);
        },
        .select_overlapped => {
            const keys = try overlapped(e.frame.allocator(), e.project.doc(h).?);
            try e.sayf("{d} overlapped instance(s)", .{keys.len});
            try e.setSelection(keys);
        },
        else => unreachable,
    }
    assert(e.hl.keys.items.len <= HIGHLIGHT_MAX);
    return true;
}

/// `k` / `Ctrl+K`: highlights (or unhighlights) the nets of the selected wires, labels and
/// ports and of the instance pin under the pointer, or of the object under the pointer
/// when nothing is selected.
fn highlight(e: *Editor, h: DocHandle, add: bool) Allocator.Error!void {
    const a = e.frame.allocator();
    if (e.elab.current(e) == null) return e.say("highlight: the cell is not elaborated");
    const names = try pointed(e, a, h);
    if (names.len == 0) return e.say("highlight: no net under the pointer or in the selection");
    var shown: std.Io.Writer.Allocating = .init(a);
    for (names) |name| {
        const key = try netKey(e, a, name);
        if (add) try e.hl.add(e.gpa, key) else e.hl.remove(e.gpa, key);
        shown.writer.print("{s}{s}", .{ if (shown.written().len > 0) " " else "", key }) catch
            return error.OutOfMemory;
    }
    try e.sayf("{s}: {s}", .{ if (add) "highlighted" else "unhighlighted", shown.written() });
    assert(e.hl.keys.items.len <= HIGHLIGHT_MAX);
}

/// The nets of the shown level that are selected, or under the pointer when nothing is, by name:
/// every bit of a bus.
pub fn pointed(e: *Editor, a: Allocator, h: DocHandle) Allocator.Error![]const []const u8 {
    const near = e.pointerWorld();
    const tol: i64 = @intFromFloat(PIN_PX / e.camera().scale);
    var keys: std.ArrayList(ObjKey) = .empty;
    try keys.appendSlice(a, e.selected());
    if (keys.items.len == 0) if (try canvas_ops.hitAt(e)) |o| {
        try keys.append(a, e.scene.objs.keys()[o]);
    };
    const cell = e.elab.current(e) orelse return &.{};
    const d = e.project.doc(h).?;
    var comps: std.ArrayList(u32) = .empty;
    for (keys.items) |k| {
        const c = try net_members.componentOf(e.gpa, d, cell, k, near, tol) orelse continue;
        try comps.append(a, c);
    }
    std.mem.sortUnstable(u32, comps.items, {}, std.sort.asc(u32));
    var out: std.ArrayList([]const u8) = .empty;
    var last: u32 = std.math.maxInt(u32);
    for (comps.items) |c| {
        if (c == last) continue;
        last = c;
        for (0..cell.nets.bitsOf(c).len) |b| {
            const name = net_members.bitName(cell, c, b);
            const again = out.items.len > 0 and std.mem.eql(u8, name, out.items[out.items.len - 1]);
            if (!again) try out.append(a, name);
        }
    }
    return out.items;
}

/// The hierarchy-wide key of the net named `name` at the shown level, in `a`: its emitted
/// hierarchical name in lower case, else the level path.
pub fn netKey(e: *Editor, a: Allocator, name: []const u8) Allocator.Error![]const u8 {
    const path = try std.fmt.allocPrint(a, "{s}/{s}", .{ try net_elab.levelPrefix(a, e), name });
    const levels = net_elab.stack(e);
    if (levels.len == 0) return path;
    return try emitted(e, a, levels[0].doc, path) orelse path;
}

/// What the simulator calls the net at `path` (`/x1/n1`) under `top`, in lower case, in `a`; null
/// when the design does not elaborate or has no such net.
pub fn emitted(
    e: *Editor,
    a: Allocator,
    top: DocHandle,
    path: []const u8,
) Allocator.Error!?[]const u8 {
    const m = try hierMap(e, top) orelse return null;
    var out: netlist.dialect.List = .empty;
    defer out.deinit(e.gpa);
    if (!try m.netName(e.gpa, path, &out)) return null;
    return try std.ascii.allocLowerString(a, out.items);
}

/// The name map of cell `top` (ngspice), elaborated again after an edit; null when it does not
/// elaborate or the window has no file access.
fn hierMap(e: *Editor, top: DocHandle) Allocator.Error!?*const netlist.NameMap {
    assert(e.hl.keys.items.len <= HIGHLIGHT_MAX);
    const s = &e.hl;
    if (s.hier) |*h| {
        if (h.top.eql(top) and h.gen == e.generation) return if (h.map) |*m| m else null;
        if (h.map) |*m| m.deinit(e.gpa);
        s.hier = null;
    }
    var map: ?netlist.NameMap = null;
    var arena: std.heap.ArenaAllocator = .init(e.gpa);
    defer arena.deinit();
    if (e.sim.ctx) |ctx| switch (try net_elab.elaborate(e, arena.allocator(), top, .ngspice)) {
        .err => {},
        .ok => |x| {
            var el = x;
            defer el.deinit(ctx.gpa);
            var m: netlist.NameMap = .{};
            errdefer m.deinit(e.gpa);
            var text: netlist.dialect.List = .empty;
            defer text.deinit(e.gpa);
            try netlist.emit(e.gpa, &arena, &el, .ngspice, &text, &m);
            try m.buildIndex(e.gpa);
            map = m;
        },
    };
    s.hier = .{ .top = top, .gen = e.generation, .map = map };
    return if (s.hier.?.map) |*m| m else null;
}

/// The components of the shown level with a highlighted bit (a bus by any of its bits),
/// sorted, in `a`.
fn highlightedComps(e: *Editor, a: Allocator) Allocator.Error![]const u32 {
    const cell = e.elab.current(e) orelse return &.{};
    var out: std.ArrayList(u32) = .empty;
    if (e.hl.keys.items.len == 0) return out.items;
    for (0..cell.nets.net_width.items.len) |c| {
        for (0..cell.nets.bitsOf(c).len) |b| {
            const key = try netKey(e, a, net_members.bitName(cell, @intCast(c), b));
            if (!e.hl.has(key)) continue;
            try out.append(a, @intCast(c));
            break;
        }
    }
    return out.items;
}

/// Everything the highlight covers at the shown level.
fn highlighted(e: *Editor, a: Allocator) Allocator.Error!net_members.Members {
    const h, _ = e.active() orelse return .{};
    const cell = e.elab.current(e) orelse return .{};
    const d = e.project.doc(h) orelse return .{};
    return net_members.members(a, d, cell, try highlightedComps(e, a));
}

/// Local names of the highlighted nets at the shown level (a component by its first bit),
/// sorted and distinct, in `a`.
pub fn localNames(e: *Editor, a: Allocator) Allocator.Error![]const []const u8 {
    const cell = e.elab.current(e) orelse return &.{};
    var out: std.ArrayList([]const u8) = .empty;
    for (0..cell.nets.net_width.items.len) |c| {
        const name = net_members.netName(cell, @intCast(c));
        if (name.len > 0 and e.hl.has(try netKey(e, a, name))) try out.append(a, name);
    }
    std.mem.sortUnstable([]const u8, out.items, {}, lessName);
    var n: usize = 0;
    for (out.items) |s| {
        if (n > 0 and std.mem.eql(u8, out.items[n - 1], s)) continue;
        out.items[n] = s;
        n += 1;
    }
    return out.items[0..n];
}

fn lessName(_: void, x: []const u8, y: []const u8) bool {
    return std.mem.order(u8, x, y) == .lt;
}

/// Highlights the nets of the selected instances' pins whose net is named differently from
/// the pin.
fn pinMismatch(e: *Editor, h: DocHandle) Allocator.Error!void {
    assert(e.project.doc(h) != null);
    const a = e.frame.allocator();
    const cell = e.elab.current(e) orelse return e.say("the cell is not elaborated");
    const d = e.project.doc(h).?;
    var nets: std.ArrayList([]const u8) = .empty;
    for (e.selected()) |k| {
        if (k.table() != .instances) continue;
        const loc = d.findId(@fromBackingInt(k.key())) orelse continue;
        var pins: std.ArrayList(net_members.PinAt) = .empty;
        try net_members.pinsOf(a, d, cell, loc.row, &pins);
        for (pins.items) |p| {
            const net = net_members.netName(cell, p.comp);
            if (!std.mem.eql(u8, net, p.name)) try nets.append(a, net);
        }
    }
    std.mem.sortUnstable([]const u8, nets.items, {}, lessName);
    var n: usize = 0;
    for (nets.items, 0..) |net, i| {
        if (i > 0 and std.mem.eql(u8, net, nets.items[i - 1])) continue;
        n += 1;
        try e.hl.add(e.gpa, try netKey(e, a, net));
    }
    try e.sayf("{d} net/pin mismatch(es)", .{n});
}

/// The duplicate-name check's answer: every holder of a shared name, and the renames.
const Duplicates = struct { keys: []ObjKey, ops: []doc.Op };

/// Instances whose name is used more than once (every holder), and the ops renaming all
/// but the first holder of each name to the next free `<prefix><n>`.
fn duplicates(a: Allocator, d: *const doc.Document) Allocator.Error!Duplicates {
    const n = d.instances.len;
    const names = d.instances.items(.name);
    const order = try a.alloc(u32, n);
    for (order, 0..) |*o, i| o.* = @intCast(i);
    const By = struct {
        d: *const doc.Document,
        names: []const doc.Sym,
        fn less(c: @This(), x: u32, y: u32) bool {
            const o = std.mem.order(u8, c.d.strings.get(c.names[x]), c.d.strings.get(c.names[y]));
            return o == .lt or (o == .eq and x < y);
        }
    };
    std.mem.sortUnstable(u32, order, By{ .d = d, .names = names }, By.less);
    var keys: std.ArrayList(ObjKey) = .empty;
    var ops: std.ArrayList(doc.Op) = .empty;
    var taken: std.StringHashMapUnmanaged(void) = .empty;
    const ids = d.instances.items(.id);
    var i: usize = 0;
    while (i < n) {
        const name = d.strings.get(names[order[i]]);
        var j = i + 1;
        while (j < n and std.mem.eql(u8, d.strings.get(names[order[j]]), name)) j += 1;
        if (j - i > 1) for (order[i..j], 0..) |row, k| {
            try keys.append(a, ObjKey.init(.instances, @backingInt(ids[row])));
            if (k == 0) continue;
            const new = try scene.edit.uniqueName(a, d, scene.edit.namePrefix(name), &taken);
            try ops.append(a, .{ .set_attr = .{
                .target = .{ .kind = .inst, .key = try ids[row].dupe(a, &d.strings) },
                .key = "name",
                .values = try a.dupe([]const u8, &.{new}),
            } });
        };
        i = j;
    }
    std.mem.sortUnstable(ObjKey, keys.items, {}, ObjKey.lessThan);
    assert(ops.items.len <= keys.items.len);
    return .{ .keys = keys.items, .ops = ops.items };
}

/// Instances placed exactly like an earlier instance of the same cell (all but the first of
/// each group), sorted.
fn overlapped(a: Allocator, d: *const doc.Document) Allocator.Error![]ObjKey {
    const Place = struct { cell: doc.Sym, x: i32, y: i32, o: u8 };
    var seen: std.AutoHashMapUnmanaged(Place, void) = .empty;
    var out: std.ArrayList(ObjKey) = .empty;
    const rows = d.instances.slice();
    for (0..rows.len) |i| {
        const p: Place = .{
            .cell = rows.items(.cell)[i],
            .x = rows.items(.x)[i],
            .y = rows.items(.y)[i],
            .o = @backingInt(rows.items(.orient)[i]),
        };
        if ((try seen.getOrPut(a, p)).found_existing) {
            try out.append(a, ObjKey.init(.instances, @backingInt(rows.items(.id)[i])));
        }
    }
    std.mem.sortUnstable(ObjKey, out.items, {}, ObjKey.lessThan);
    assert(out.items.len < @max(rows.len, 1));
    return out.items;
}

/// Frame step 21 for the highlight: follows the selection when `auto_highlight` is on, and
/// rebuilds the marks when the highlight, the scene or the document moved.
pub fn refreshMarks(e: *Editor) Allocator.Error!void {
    const s = &e.hl;
    assert(s.keys.items.len <= HIGHLIGHT_MAX);
    try follow(e);
    try autoHighlight(e);
    const color = e.canvas_palette.color[canvas.layer.HILITE];
    const now = [5]u64{ s.epoch, e.scene.generation, e.generation, pluginEpoch(e), color };
    if (e.scene.built == null or std.mem.eql(u64, &now, &s.built)) return;
    s.built = now;
    const a = e.frame.allocator();
    var objs: std.ArrayList(u32) = .empty;
    for ((try highlighted(e, a)).keys) |k| if (e.scene.find(k)) |o| try objs.append(a, o);
    var sel: scene.Selected = .{};
    defer sel.deinit(e.gpa);
    try sel.set(e.gpa, e.scene.objs.len(), objs.items);
    var rows: std.ArrayList(scene.select.PrimRow) = .empty;
    defer rows.deinit(e.gpa);
    try scene.selectedPrims(&e.scene, e.gpa, &sel, &rows);
    try scene.marks(e.gpa, rows.items, color, &s.marks);
    s.wires.clearRetainingCapacity();
    for (objs.items) |o| {
        if (e.scene.objs.keys()[o].table() != .wires) continue;
        const g = e.scene.objs.geoms()[o];
        try s.wires.append(e.gpa, g);
        // The net's junction dots are nobody's: they are found where its wires end.
        for ([_][2]i32{ g[0..2].*, g[2..4].* }) |p| {
            const row = e.scene.wiring.dots.get(p) orelse continue;
            try s.marks.push(e.gpa, .arc, row, color);
        }
    }
    try tintPlugins(e, a, objs.items);
    e.flags.ui_stale = true;
}

fn pluginEpoch(e: *const Editor) u64 {
    const h = e.host orelse return 0;
    const f = h.marks_epoch orelse return 0;
    return f(h.ctx);
}

/// Adds the plugins' marks to the highlight's marks: every primitive of a marked object takes
/// its colour, except those of a highlighted object (`skip`, the highlight keeps its own).
fn tintPlugins(e: *Editor, a: Allocator, skip: []const u32) Allocator.Error!void {
    const h = e.host orelse return;
    const get = h.marks orelse return;
    var found: std.ArrayList(host_port.Mark) = .empty;
    try get(h.ctx, e, a, &found);
    if (found.items.len == 0) return;
    std.mem.sort(host_port.Mark, found.items, {}, markLess);
    var from: usize = 0;
    // One pass per colour: the marks are sorted by it.
    while (from < found.items.len) {
        const color = found.items[from].color;
        var objs: std.ArrayList(u32) = .empty;
        while (from < found.items.len and found.items[from].color == color) : (from += 1) {
            const o = found.items[from].obj;
            if (std.mem.indexOfScalar(u32, skip, o) == null) try objs.append(a, o);
        }
        var sel: scene.Selected = .{};
        defer sel.deinit(e.gpa);
        try sel.set(e.gpa, e.scene.objs.len(), objs.items);
        var rows: std.ArrayList(scene.select.PrimRow) = .empty;
        defer rows.deinit(e.gpa);
        try scene.selectedPrims(&e.scene, e.gpa, &sel, &rows);
        for (rows.items) |r| {
            try e.hl.marks.push(e.gpa, @fromBackingInt(r.kind), r.row, color);
        }
    }
}

fn markLess(_: void, x: host_port.Mark, y: host_port.Mark) bool {
    return x.color < y.color;
}

/// Highlight → auto-highlight: the selection's nets replace the highlight on every
/// selection change; an empty selection clears it.
fn autoHighlight(e: *Editor) Allocator.Error!void {
    const s = &e.hl;
    if (!e.opts.auto_highlight) return;
    if (std.mem.eql(ObjKey, s.seen.items, e.selected())) return;
    s.seen.clearRetainingCapacity();
    try s.seen.appendSlice(e.gpa, e.selected());
    const h, _ = e.active() orelse return;
    s.clear(e.gpa);
    if (e.selected().len > 0) try highlight(e, h, true);
}
