//! `doc.find`, `elab.nets` and `doc.diff`: the drawn objects and the nets of one cell, and the
//! record-level diff of two files. Over the cell as `netlist.read` loads it (`cell.load`: the
//! staged view, elaborated) and `format.diffText` (the CLI's `diff`).
//!
//! Objects are the sheet's: instances, wires and the `label` and `port` marks, each with the
//! id `select.set` and record ops take and the instance name `netlist.stage` takes. A net
//! is a name an instance pin, a port or a label carries; a pin the elaboration left
//! unconnected is listed apart. `doc.find` without `path` searches the project's cells.
// tidy: allow-file(allocation-in-loop, missing-reserve) cold, arena-backed, one call's rows

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const json = @import("../../../entity/json/json.zig");
const format = @import("../../../entity/format/format.zig");
const draw = @import("../../netlist/draw/draw.zig");
const toolcenter = @import("../../../entity/toolcenter/toolcenter.zig");
const platform = @import("../../platform/platform.zig");
const spines = @import("../../spines/spines.zig");
const call_mod = @import("call.zig");
const reply = @import("reply.zig");
const cell_mod = @import("cell.zig");
const reads = @import("reads.zig");
const reads_project = @import("reads_project.zig");
const design = @import("design.zig");
const view = @import("view.zig");
const Harness = call_mod.Harness;
const Reply = call_mod.Reply;
const Args = toolcenter.Args;
const Out = std.ArrayList(u8);
const lines = draw.lines;

/// The kinds `doc.find` knows: the drawn objects of a sheet.
const KINDS = [_][]const u8{ "inst", "wire", "label", "port" };

const hasWords = reads.hasWords;

/// A search over the sheet: the filters and the rows counted so far.
pub const Find = struct {
    query: []const u8,
    net: ?[]const u8,
    kind: ?[]const u8,
    limit: usize,
    offset: usize = 0,
    /// The cell being searched when the search spans the project.
    cell: ?[]const u8 = null,
    n: usize = 0,
    total: usize = 0,

    fn wants(f: *const Find, kind: []const u8) bool {
        return f.kind == null or std.mem.eql(u8, f.kind.?, kind);
    }

    /// Whether the next row is to be written (counted either way).
    fn take(f: *Find) bool {
        f.total += 1;
        if (f.total <= f.offset or f.n == f.limit) return false;
        f.n += 1;
        return true;
    }
};

/// Cells a project-wide `doc.find` loads (each is elaborated).
const CELLS_MAX: usize = 64;

/// `doc.find`: objects of a cell by kind, name, attribute or net; with no `path`, of the
/// project's cells (each object then names its cell in `path`).
pub fn docFind(h: *Harness, a: Allocator, args: Args) Allocator.Error!Reply {
    assert(KINDS.len == 4);
    var f: Find = .{
        .query = args.optStr("query") orelse "",
        .net = args.optStr("net"),
        .kind = args.optStr("kind"),
        .limit = @intCast(args.int("limit", 50)),
        .offset = @intCast(args.int("offset", 0)),
    };
    if (f.kind) |k| {
        const known = for (KINDS) |x| {
            if (std.mem.eql(u8, x, k)) break true;
        } else false;
        if (!known) return .{ .err = try std.fmt.allocPrint(a, "doc.find: no objects of kind " ++
            "`{s}` here (inst, wire, label, port)", .{k}) };
    }
    var out: Out = .empty;
    if (args.optStr("path")) |rel| {
        var l = switch (try cell_mod.load(h, a, rel)) {
            .ok => |x| x,
            .err => |e| return .{ .err = e },
        };
        defer l.deinit(h.gpa);
        try out.appendSlice(a, "{\"path\":");
        try json.writeStr(rel, a, &out);
        try view.fields(a, &out, &l.opened, &l.e);
        try out.appendSlice(a, ",\"objects\":[");
        try search(a, &l.cell, &l.sheet, &f, &out);
        try out.print(a, "],\"total\":{d}", .{f.total});
    } else switch (try Walk.begin(h, f)) {
        .ok => |w| return @import("read_job.zig").start(h, a, args, .{ .find = w }),
        .err => |e| {
            defer h.gpa.free(e);
            return .{ .err = try a.dupe(u8, e) };
        },
    }
    try reads.more(a, &out, f.total, f.offset + f.n, "objects");
    try out.append(a, '}');
    return .{ .done = out.items };
}

/// `doc.find` over the project: a few cells at a time, so that the frame it runs on goes on
/// (`read_job.zig`). It holds the project as it was when it began: the staged view is copied then.
pub const Walk = struct {
    arena: std.heap.ArenaAllocator,
    f: Find,
    o: spines.open.Opened,
    files: []const reads_project.CellFile,
    at: usize = 0,
    unreadable: usize = 0,
    out: Out = .empty,

    /// The walk of filters `f`, owned by `h.gpa` (`end` frees it), or why there is none.
    pub fn begin(h: *Harness, f: Find) Allocator.Error!platform.Res(*Walk) {
        assert(f.n == 0);
        const w = try h.gpa.create(Walk);
        w.* = .{ .arena = .init(h.gpa), .f = f, .o = undefined, .files = &.{} };
        errdefer h.gpa.destroy(w);
        errdefer w.arena.deinit();
        const a = w.arena.allocator();
        w.f.query = try a.dupe(u8, f.query);
        if (f.net) |x| w.f.net = try a.dupe(u8, x);
        if (f.kind) |x| w.f.kind = try a.dupe(u8, x);
        w.o = switch (try design.openProject(h, a, "doc.find")) {
            .ok => |x| x,
            .err => |e| {
                const why = try h.gpa.dupe(u8, e);
                w.arena.deinit();
                h.gpa.destroy(w);
                return .{ .err = why };
            },
        };
        errdefer w.o.deinit();
        w.files = try reads_project.drawnCells(h, a, &w.o.project, w.o.lib_dir);
        try w.out.appendSlice(a, "{\"objects\":[");
        return .{ .ok = w };
    }

    /// Frees the walk.
    pub fn end(w: *Walk, gpa: Allocator) void {
        w.o.deinit();
        w.arena.deinit();
        gpa.destroy(w);
    }

    /// Searches cells until `most` bytes of them were read; whether it is done (`out` is the
    /// reply then).
    pub fn slice(w: *Walk, h: *Harness, most: usize) Allocator.Error!bool {
        const a = w.arena.allocator();
        const n = @min(w.files.len, CELLS_MAX);
        var read: usize = 0;
        var unreadable = w.unreadable;
        defer w.unreadable = unreadable;
        while (w.at < n) : (w.at += 1) {
            if (read >= most) return false;
            const x = w.files[w.at];
            w.f.cell = x.rel;
            // ponytail: a cell that does not load (an error in it) is counted, not shown.
            if (!try searchRow(h, a, &w.o, x, &w.f, &w.out)) unreadable += 1;
            read += if (w.o.project.openHandle(x.row)) |d| w.o.project.openRef(d).?.disk.len else 1;
        }
        try w.out.append(a, ']');
        try reply.field(a, &w.out, "view", if (w.o.extra.len > 0) "staged" else "saved");
        const f = &w.f;
        try w.out.print(a, ",\"cells\":{d},\"unreadable\":{d},\"total\":{d}", .{
            n, unreadable, f.total,
        });
        if (w.files.len > n) try w.out.print(a, ",\"skipped\":\"{d} more cells: name one with " ++
            "`path`\"", .{w.files.len - n});
        try reads.more(a, &w.out, f.total, f.offset + f.n, "objects");
        try w.out.append(a, '}');
        assert(w.at == n);
        return true;
    }
};

/// Appends the objects of a cell that match `f`.
fn search(
    a: Allocator,
    cell: *const lines.Cell,
    sheet: *const draw.sheet.Sheet,
    f: *Find,
    out: *Out,
) Allocator.Error!void {
    try insts(a, cell, sheet, f, out);
    try wires(a, sheet, f, out);
    try marks(a, sheet, f, out);
}

/// `search` of cell `x` of opened project `o`; false when the cell does not load.
fn searchRow(
    h: *Harness,
    a: Allocator,
    o: *spines.open.Opened,
    x: reads_project.CellFile,
    f: *Find,
    out: *Out,
) Allocator.Error!bool {
    if (o.project.openHandle(x.row) == null) {
        if (try o.openRow(x.row) != null) return false;
    }
    o.top = o.project.openHandle(x.row).?;
    var top = switch (try cell_mod.readTop(h, a, o, x.rel)) {
        .ok => |t| t,
        .err => return false,
    };
    defer top.e.deinit(h.gpa);
    try search(a, &top.cell, &top.sheet, f, out);
    return true;
}

/// `"path":` of the cell an object is in, when the search spans cells.
fn where(a: Allocator, out: *Out, f: *const Find) Allocator.Error!void {
    const cell = f.cell orelse return;
    try out.appendSlice(a, "\"path\":");
    try json.writeStr(cell, a, out);
    try out.append(a, ',');
}

fn comma(a: Allocator, out: *Out, f: *const Find) Allocator.Error!void {
    if (f.n > 1) try out.append(a, ',');
}

fn insts(
    a: Allocator,
    cell: *const lines.Cell,
    sheet: *const draw.sheet.Sheet,
    f: *Find,
    out: *Out,
) Allocator.Error!void {
    assert(f.n <= f.limit);
    if (!f.wants("inst")) return;
    for (sheet.insts) |i| {
        const line: ?*const lines.Line = if (cell.find(i.name)) |k| &cell.lines[k] else null;
        if (f.query.len > 0) {
            var hit = hasWords(i.name, f.query) or hasWords(i.cellref, f.query);
            for (i.params) |p| for (p.values) |v| {
                hit = hit or hasWords(v, f.query);
            };
            if (!hit) continue;
        }
        if (f.net) |want| {
            const on = if (line) |x| for (x.pins) |p| {
                if (std.mem.eql(u8, p[1], want)) break true;
            } else false else false;
            if (!on) continue;
        }
        if (!f.take()) continue;
        try comma(a, out, f);
        try out.append(a, '{');
        try where(a, out, f);
        try out.appendSlice(a, "\"id\":");
        try json.writeStr(i.id, a, out);
        try reply.field(a, out, "kind", "inst");
        try reply.field(a, out, "name", i.name);
        try reply.field(a, out, "cell", i.cellref);
        try out.appendSlice(a, ",\"pins\":[");
        if (line) |x| for (x.pins, 0..) |p, k| {
            if (k > 0) try out.append(a, ',');
            try json.writeStr(try std.fmt.allocPrint(a, "{s}={s}", .{ p[0], p[1] }), a, out);
        };
        try out.appendSlice(a, "]}");
    }
}

fn wires(a: Allocator, sheet: *const draw.sheet.Sheet, f: *Find, out: *Out) Allocator.Error!void {
    if (!f.wants("wire") or f.query.len > 0 or f.net != null) return;
    for (sheet.wires) |w| {
        if (!f.take()) continue;
        try comma(a, out, f);
        try out.append(a, '{');
        try where(a, out, f);
        try out.appendSlice(a, "\"id\":");
        try json.writeStr(w.id, a, out);
        try out.print(a, ",\"kind\":\"wire\",\"from\":[{d},{d}],\"to\":[{d},{d}]}}", .{
            w.a[0], w.a[1], w.b[0], w.b[1],
        });
    }
}

fn marks(a: Allocator, sheet: *const draw.sheet.Sheet, f: *Find, out: *Out) Allocator.Error!void {
    for (sheet.marks) |m| {
        const kind = if (m.port) "port" else "label";
        if (!f.wants(kind)) continue;
        if (f.query.len > 0 and !hasWords(m.text, f.query)) continue;
        if (f.net) |want| if (!std.mem.eql(u8, m.text, want)) continue;
        if (!f.take()) continue;
        try comma(a, out, f);
        try out.append(a, '{');
        try where(a, out, f);
        try out.appendSlice(a, "\"id\":");
        try json.writeStr(m.id, a, out);
        try reply.field(a, out, "kind", kind);
        try reply.field(a, out, "text", m.text);
        try out.append(a, '}');
    }
}

/// One thing on a net: a port, an instance pin (`M1.d`), a label, or a pin nothing drives.
const Conn = struct { net: []const u8, what: enum { port, pin, label }, text: []const u8 };

fn byNet(_: void, x: Conn, y: Conn) bool {
    return std.mem.order(u8, x.net, y.net) == .lt;
}

/// `elab.nets`: the nets of a cell with their ports, instance pins and labels.
pub fn elabNets(h: *Harness, a: Allocator, args: Args) Allocator.Error!Reply {
    const rel = args.str("cell");
    assert(rel.len > 0); // a required field
    var l = switch (try cell_mod.load(h, a, rel)) {
        .ok => |x| x,
        .err => |e| return .{ .err = e },
    };
    defer l.deinit(h.gpa);
    var conns: std.ArrayList(Conn) = .empty;
    var open: std.ArrayList([]const u8) = .empty;
    for (l.cell.ports) |p| try conns.append(a, .{ .net = p[0], .what = .port, .text = p[0] });
    for (l.cell.lines) |x| for (x.pins) |p| {
        const at = try std.fmt.allocPrint(a, "{s}.{s}", .{ x.name, p[0] });
        if (std.mem.eql(u8, p[1], "?")) {
            try open.append(a, at);
        } else try conns.append(a, .{ .net = p[1], .what = .pin, .text = at });
    };
    for (l.sheet.marks) |m| if (!m.port) {
        try conns.append(a, .{ .net = m.text, .what = .label, .text = m.id });
    };
    std.mem.sort(Conn, conns.items, {}, byNet); // stable by block sort: a net keeps its order
    const want = args.optStr("net");
    const limit: usize = @intCast(args.int("limit", 50));
    const offset: usize = @intCast(args.int("offset", 0));
    var out: Out = .empty;
    try out.appendSlice(a, "{\"cell\":");
    try json.writeStr(rel, a, &out);
    try view.fields(a, &out, &l.opened, &l.e);
    try out.appendSlice(a, ",\"nets\":[");
    var n: usize = 0;
    var total: usize = 0;
    var i: usize = 0;
    while (i < conns.items.len) {
        var j = i;
        while (j < conns.items.len and std.mem.eql(u8, conns.items[j].net, conns.items[i].net)) {
            j += 1;
        }
        defer i = j;
        const name = conns.items[i].net;
        if (want) |w| if (!std.mem.eql(u8, w, name)) continue;
        total += 1;
        if (total <= offset or n == limit) continue;
        if (n > 0) try out.append(a, ',');
        n += 1;
        try netRow(a, &out, name, conns.items[i..j]);
    }
    try out.print(a, "],\"total\":{d}", .{total});
    // The whole cell's open pins: not when one net is asked for, and once a listing.
    if (want == null and offset == 0) {
        try out.appendSlice(a, ",\"unconnected\":");
        try reply.writeStrs(a, &out, open.items[0..@min(open.items.len, limit)]);
        if (open.items.len > limit) try out.print(a, ",\"unconnected_total\":{d}", .{open.items.len});
    }
    if (want != null and total == 0) return .{ .err = try std.fmt.allocPrint(a, "elab.nets: no " ++
        "net `{s}` in {s} (without `net` it lists them)", .{ want.?, rel }) };
    try reads.more(a, &out, total, offset + n, "nets");
    try out.append(a, '}');
    return .{ .done = out.items };
}

fn netRow(a: Allocator, out: *Out, name: []const u8, group: []const Conn) Allocator.Error!void {
    assert(group.len > 0);
    var ports: std.ArrayList([]const u8) = .empty;
    var pins: std.ArrayList([]const u8) = .empty;
    var labels: usize = 0;
    for (group) |c| switch (c.what) {
        .port => try ports.append(a, c.text),
        .pin => try pins.append(a, c.text),
        .label => labels += 1,
    };
    const joined = ports.items.len + pins.items.len;
    try out.appendSlice(a, "{\"net\":");
    try json.writeStr(name, a, out);
    try out.appendSlice(a, ",\"ports\":");
    try reply.writeStrs(a, out, ports.items);
    try out.appendSlice(a, ",\"instances\":");
    try reply.writeStrs(a, out, pins.items);
    try out.print(a, ",\"labels\":{d}", .{labels});
    try reply.flag(a, out, "single", joined == 1);
    try reply.flag(a, out, "floating", joined == 0);
    try out.append(a, '}');
}

/// The bytes of project file `rel`, or the refusal.
const Bytes = platform.Res([]const u8);

fn bytesOf(h: *Harness, a: Allocator, rel: []const u8) Allocator.Error!Bytes {
    const path = switch (try reads.resolve(h, a, rel)) {
        .ok => |p| p,
        .err => |e| return .{ .err = e },
    };
    return switch (try platform.fs.read(h.ports.ctx.?.io, a, path)) {
        .ok => |b| .{ .ok = b },
        .err => |e| .{ .err = e },
    };
}

fn parse(
    a: Allocator,
    rel: []const u8,
    bytes: []const u8,
) Allocator.Error!platform.Res(format.Document) {
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    const d = format.parse(a, bytes, &diags) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Invalid => {
            assert(diags.items.len > 0);
            return .{ .err = try std.fmt.allocPrint(a, "{s}:{f}", .{ rel, diags.items[0] }) };
        },
    };
    return .{ .ok = d };
}

/// `doc.diff`: the record-level diff of `a` against `b`, or against the open document.
pub fn docDiff(h: *Harness, a: Allocator, args: Args) Allocator.Error!Reply {
    assert(args.str("a").len > 0); // a required field
    if (h.ports.ctx == null) return reply.notYet(a, "doc.diff");
    const ra = args.str("a");
    const old = switch (try bytesOf(h, a, ra)) {
        .ok => |b| b,
        .err => |e| return .{ .err = e },
    };
    const rb = args.optStr("b");
    const new = if (rb) |name| switch (try bytesOf(h, a, name)) {
        .ok => |b| b,
        .err => |e| return .{ .err = e },
    } else blk: {
        const port = h.ports.stage orelse
            return .{ .err = "doc.diff: no editor in this run: name `b`" };
        break :blk try port.text(port.ctx, a, ra) orelse return .{ .err = try std.fmt.allocPrint(
            a,
            "doc.diff: {s} is not open in the editor: name `b`",
            .{ra},
        ) };
    };
    const da = switch (try parse(a, ra, old)) {
        .ok => |d| d,
        .err => |e| return .{ .err = e },
    };
    const db = switch (try parse(a, rb orelse ra, new)) {
        .ok => |d| d,
        .err => |e| return .{ .err = e },
    };
    var text: Out = .empty;
    try format.diffText(a, &da, &db, &text);
    var out: Out = .empty;
    try out.appendSlice(a, "{\"a\":");
    try json.writeStr(ra, a, &out);
    try reply.field(a, &out, "b", rb orelse "the open document");
    try reply.flag(a, &out, "same", text.items.len == 0);
    try out.appendSlice(a, ",\"changes\":");
    var rows: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeScalar(u8, text.items, '\n');
    while (it.next()) |row| try rows.append(a, row);
    try reply.writeStrs(a, &out, rows.items);
    try out.append(a, '}');
    return .{ .done = out.items };
}
