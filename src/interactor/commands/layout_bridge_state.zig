//! The editor's Layout workspace state and the reads its commands share: the workspace tables
//! (`layout.workspace`), the call in flight to the layout provider, the active cell's block, its
//! schematic-only parts and the devices a Ctrl+K request names. The commands are
//! `layout_bridge_cmd.zig`'s; the presenter reads `Editor.layout`. Allocation failure is the only
//! error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const config = @import("../../entity/config/config.zig");
const layout = @import("../layout/layout.zig");
const ed = @import("editor.zig");
const Editor = ed.Editor;
const workspace = layout.workspace;
const setup = layout.setup;

/// The call in flight to a layout provider (`layout.check` or `layout.view`): its ticket and
/// what its answer is for. One at a time.
pub const Call = struct {
    /// The capability asked.
    cap: []const u8,
    ticket: u32,
    /// `DRC`, `ERC`, `LVS`, `Extraction` or `Open`, as the pane says it.
    what: []const u8,
    /// The check whose evidence the answer is (null: a viewer's answer).
    check: ?layout.evidence.Check,
    /// The block asked about (`gpa`-owned).
    block: []u8,
    /// The program that runs it, and the block's cell (`gpa`-owned as `block` is; "" of a
    /// viewer's).
    tool: []u8 = &.{},
    cell: []u8 = &.{},
    /// The hash of the GDS a check started on: its answer is evidence about that one; and of the
    /// netlist an LVS compares it with.
    gds: ?[64]u8 = null,
    netlist: ?[64]u8 = null,
    /// A comparison owns its scratch directory until its ticket is released.
    job_io: ?std.Io = null,

    /// Frees its texts.
    pub fn free(c: Call, gpa: Allocator) void {
        if (c.job_io) |io| @import("layout_review.zig").clean(io, c.block);
        for ([_][]u8{ c.block, c.tool, c.cell }) |s| gpa.free(s);
    }
};

/// One editor's Layout workspace.
pub const State = struct {
    b: workspace.Bridge = .{},
    review_arena: std.heap.ArenaAllocator.State = .{},
    review: ?layout.geometry_review.Review = null,
    baseline: []u8 = &.{},
    baseline_path: []u8 = &.{},
    call: ?Call = null,
    /// The hash of the netlist the last LVS was handed (`Call.netlist`).
    compared: [64]u8 = @splat('0'),
    /// What the GDS of `call` draws over the kit's own cells (DRC; `foundry.hitsJson`).
    over: std.ArrayList(u8) = .empty,
    /// What the ideal parts and the tools were last read for: the edit generation and the
    /// user table's epoch.
    seen: [2]u32 = .{ 0, 0 },
    /// The edit generation the shown LVS was held against the schematic at (`lvsAge`).
    lvs_at: ?u32 = null,

    /// Frees the tables.
    pub fn deinit(s: *State, gpa: Allocator) void {
        if (s.call) |c| c.free(gpa);
        s.review_arena.promote(gpa).deinit();
        gpa.free(s.baseline);
        gpa.free(s.baseline_path);
        s.over.deinit(gpa);
        s.b.deinit(gpa);
        s.* = undefined;
    }

    /// Whether the frame must keep polling (a call is in flight).
    pub fn polling(s: *const State) bool {
        return s.call != null;
    }
};

/// The user's table: the loaded config's, else the simulator rig's.
pub fn table(e: *const Editor) ?*const config.Table {
    if (e.cfg) |c| return &c.table;
    return e.sim.rig.table;
}

/// Says `line` in the status and the pane.
pub fn say(e: *Editor, line: []const u8) Allocator.Error!void {
    assert(line.len > 0);
    try e.say(line);
    e.layout.b.say(line);
}

/// `say` of formatted text.
pub fn sayf(e: *Editor, comptime f: []const u8, args: anytype) Allocator.Error!void {
    const line = try std.fmt.allocPrint(e.frame.allocator(), f, args);
    try say(e, line);
}

/// Starts a call of `cap` with `args` (one at a time) for `what`; null, or why not (the
/// provider's refusal, or no provider).
pub fn callStart(
    e: *Editor,
    a: Allocator,
    cap: []const u8,
    args: []const u8,
    call: Call,
) Allocator.Error!?[]const u8 {
    assert(args.len > 0);
    const s = &e.layout;
    if (s.call != null) return try std.fmt.allocPrint(a, "{s}: a deck is running", .{call.what});
    const h = e.host orelse return try noProvider(a, cap);
    const start_fn = h.cap_start orelse return try noProvider(a, cap);
    const ticket = switch (try start_fn(h.ctx, a, cap, args)) {
        .ok => |t| t,
        .err => |why| return why,
    };
    var started = call;
    started.ticket = ticket;
    started.block = try e.gpa.dupe(u8, call.block);
    errdefer e.gpa.free(started.block);
    started.tool = try e.gpa.dupe(u8, call.tool);
    errdefer e.gpa.free(started.tool);
    started.cell = try e.gpa.dupe(u8, call.cell);
    s.call = started;
    return null;
}

/// `s` as a JSON string.
pub fn q(a: Allocator, s: []const u8) Allocator.Error![]const u8 {
    return std.json.Stringify.valueAlloc(a, s, .{});
}

/// What a resolution reads of this machine; null when the editor has no platform context.
pub fn where(e: *const Editor, a: Allocator) Allocator.Error!?setup.Where {
    const ctx = e.sim.ctx orelse return null;
    const root, const sets = .{ e.session.root, e.project.manifest.sets };
    const kit = switch (try setup.kit(a, root, sets, e.sim.rig.env)) {
        .ok => |k| k,
        .err => setup.Kit{ .dir = "", .name = "" },
    };
    return .{
        .io = ctx.io,
        .table = table(e),
        .path = ctx.environ.get("PATH"),
        .kit = kit,
    };
}

/// The active cell, project-relative, and its block: the gate state's block for it
/// (`.schemify/tools/flow/gates.records`, so the person sees the agent's runs), else its stem.
pub fn activeBlock(e: *const Editor, a: Allocator) Allocator.Error!?struct {
    cell: []const u8,
    block: []const u8,
} {
    const h, _ = e.active() orelse return null;
    const path = e.session.docs.pathOf(h) orelse return null;
    const root = std.mem.trimEnd(u8, e.session.root, "/");
    if (!std.mem.startsWith(u8, path, root) or path.len <= root.len + 1) return null;
    if (path[root.len] != '/') return null;
    const cell = path[root.len + 1 ..];
    var block: []const u8 = std.fs.path.stem(cell);
    if (e.sim.ctx) |ctx| {
        const rel = try std.fs.path.join(a, &.{ root, ".schemify/tools/flow/gates.records" });
        if (std.Io.Dir.cwd().readFileAlloc(ctx.io, rel, a, .limited(1 << 20))) |text| {
            // ponytail: a line scan for `block <name> <cell>`; the harness owns the format.
            var lines = std.mem.splitScalar(u8, text, '\n');
            while (lines.next()) |l| {
                const name = blockLine(l, cell) orelse continue;
                block = name;
                break;
            }
        } else |_| {}
    }
    if (block.len == 0) return null;
    return .{ .cell = cell, .block = block };
}

/// The block of a `block <name> <cell>` line of the gate state for `cell`.
fn blockLine(line: []const u8, cell: []const u8) ?[]const u8 {
    var w = std.mem.tokenizeAny(u8, line, " \t\r");
    const kind = w.next() orelse return null;
    const name = w.next() orelse return null;
    const c = w.next() orelse return null;
    if (w.next() != null or !std.mem.eql(u8, kind, "block")) return null;
    return if (std.mem.eql(u8, c, cell)) name else null;
}

/// The active cell's schematic-only parts (`elab.cells.schematicOnly`): (instance name, cell),
/// in instance order, at most `summary.LIST_MAX`. A bench names none: only a cell is checked.
pub fn idealParts(e: *const Editor, a: Allocator) Allocator.Error![]const [2][]const u8 {
    const h, _ = e.active() orelse return &.{};
    const d = e.project.doc(h) orelse return &.{};
    if (d.kind == .shbench) return &.{};
    var out: std.ArrayList([2][]const u8) = .empty;
    const names, const cells = .{ d.instances.items(.name), d.instances.items(.cell) };
    for (names, cells) |n, c| {
        if (out.items.len == layout.summary.LIST_MAX) break;
        const cell = d.strings.get(c);
        if (@import("../../entity/elab/elab.zig").cells.schematicOnly(cell)) {
            try out.append(a, .{ d.strings.get(n), cell });
        }
    }
    assert(out.items.len <= layout.summary.LIST_MAX);
    return out.items;
}

fn noProvider(a: Allocator, cap: []const u8) Allocator.Error![]const u8 {
    return std.fmt.allocPrint(a, "no package provides {s}: install one from the store " ++
        "(Plugins tab) and reopen the project", .{cap});
}
