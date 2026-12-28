//! Sizes of a cell as knobs (`vary` of `sim.sensitivity`, `sim.sweep` and `sim.optimize`): entries
//! such as `ota.shcomp M1+M2 w 1u..60u` in, the documents of a private project out in which each
//! one is a var of the bench. Nothing else of those tools changes: they move bench vars.
//!
//! How: the size becomes a parameter of its cell, and the parameter is passed down the one path of
//! cells from the bench to it (`over`). The texts are a view's (`view.zig`): no document and no
//! file is touched, and a run of them is a staged run, which no gate takes as evidence.
//!
//! Refused, with the reason: a cell that two different cells instantiate, a size or a parameter
//! that is not a number, a count of devices, tied devices of different sizes, a path through a kit.
//!
//! Contents: Knob, Use, parse, Over, How, over, fileOf.
// tidy: allow-file(allocation-in-loop, missing-reserve) cold, once a call, in its arena

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../../../entity/doc/doc.zig");
const draw = @import("../../netlist/draw/draw.zig");
const elab = @import("../../../entity/elab/elab.zig");
const expr = @import("../../../entity/expr/expr.zig");
const format = @import("../../../entity/format/format.zig");
const json = @import("../../../entity/json/json.zig");
const platform = @import("../../platform/platform.zig");
const run_entity = @import("../../../entity/run/run.zig");
const run_mod = @import("../../run/run.zig");
const spines = @import("../../spines/spines.zig");
const toolcenter = @import("../../../entity/toolcenter/toolcenter.zig");
const call_mod = @import("call.zig");
const ports = @import("ports.zig");
const reads = @import("reads.zig");
const Extra = spines.load.Extra;
const Harness = call_mod.Harness;
const Opened = spines.open.Opened;
const Out = std.ArrayList(u8);
const Res = platform.Res;
const threeDigits = run_entity.optimizer.threeDigits;
const NONE = elab.names.NONE;

/// Bytes of one entry, points of one size in a sweep (5 when it names none), runs of all.
const ENTRY_MAX = 256;
const POINTS = 5;
const POINTS_MAX = 64;
const RUNS_MAX = 2048;

/// One entry of `vary`, its texts in the call's arena.
pub const Knob = struct {
    /// As it is told: `ota.shcomp M1+M2 w`.
    label: []const u8,
    /// Project-relative, and the file.
    cell: []const u8,
    abs: []const u8,
    /// Devices of the cell that are sized together; none: `field` is a parameter of the cell.
    devices: []const []const u8,
    field: []const u8,
    range: ?[2]f64 = null,
    points: u32 = POINTS,
    /// Its value now, and the op targets that take a new one (`set`): found by `over`.
    value: f64 = 0,
    set: []const []const u8 = &.{},
};

/// What the range of an entry is for.
pub const Use = enum { slope, sweep, search };

/// Reads the entries of `list`; the first that is wrong, with the form.
pub fn parse(
    h: *Harness,
    a: Allocator,
    args: toolcenter.Args,
    use: Use,
) Allocator.Error!Res([]Knob) {
    const items = args.list("vary");
    assert(items.len <= toolcenter.row.LIST_MAX);
    const out = try a.alloc(Knob, items.len);
    var runs: usize = 1;
    for (items, out, 0..) |n, *k, i| {
        const entry = args.tree.asStr(n).?;
        const form = "write `ota.shcomp M1+M2 w 1u..60u` (devices sized together) or " ++
            "`ota.shcomp gm_id 8..20` (a parameter of the cell)";
        if (entry.len > ENTRY_MAX) return bad(a, "an entry is at most {d} bytes", .{ENTRY_MAX});
        k.* = switch (try parseOne(h, a, entry)) {
            .ok => |x| x orelse return bad(a, "`{s}`: {s}", .{ entry, form }),
            .err => |why| return bad(a, "`{s}`: {s}", .{ entry, why }),
        };
        if (use != .slope and k.range == null) {
            return bad(a, "`{s}`: needs a range, as in `1u..60u`", .{entry});
        }
        runs *|= k.points;
        for (out[0..i]) |*o| if (sameSize(o, k)) |what| {
            return bad(a, "{s} {s} is in two entries", .{ what, k.field });
        };
    }
    if (use == .sweep and runs > RUNS_MAX) return bad(a, "{d} points, at most {d}: end an entry " ++
        "with a smaller count, as in `1u..60u 3`", .{ runs, RUNS_MAX });
    return .{ .ok = out };
}

/// The device (or cell) both entries size; null when they share none.
fn sameSize(x: *const Knob, y: *const Knob) ?[]const u8 {
    if (!eql(x.abs, y.abs) or !eql(x.field, y.field)) return null;
    if (x.devices.len == 0 and y.devices.len == 0) return x.cell;
    for (x.devices) |d| for (y.devices) |e| if (eql(d, e)) return d;
    return null;
}

/// One entry; null: not of the form.
fn parseOne(h: *Harness, a: Allocator, entry: []const u8) Allocator.Error!Res(?Knob) {
    assert(entry.len <= ENTRY_MAX);
    var words: std.ArrayList([]const u8) = .empty;
    var it = std.mem.tokenizeAny(u8, entry, " \t\r\n");
    while (it.next()) |w| try words.append(a, w);
    var w = words.items;
    var k: Knob = .{ .label = "", .cell = "", .abs = "", .devices = &.{}, .field = "" };
    if (w.len > 2 and std.mem.indexOf(u8, w[w.len - 2], "..") != null) {
        k.points = std.fmt.parseInt(u32, w[w.len - 1], 10) catch return .{ .ok = null };
        if (k.points < 2 or k.points > POINTS_MAX) return .{ .err = "2 to 64 points" };
        w = w[0 .. w.len - 1];
    }
    if (w.len > 2) if (std.mem.indexOf(u8, w[w.len - 1], "..")) |dots| {
        const last = w[w.len - 1];
        const lo = number(last[0..dots]) orelse return .{ .ok = null };
        const hi = number(last[dots + 2 ..]) orelse return .{ .ok = null };
        if (!(lo < hi)) return .{ .err = "the range goes from the smaller to the larger" };
        if (threeDigits(lo) != lo or threeDigits(hi) != hi) {
            return .{ .err = "a bound has three digits at most, as the sizes tried" };
        }
        k.range = .{ lo, hi };
        w = w[0 .. w.len - 1];
    };
    if (w.len < 2 or w.len > 3) return .{ .ok = null };
    if (!std.mem.endsWith(u8, w[0], ".shcomp")) {
        return .{ .err = "starts with the cell, a .shcomp (a bench's vars: an optimize or sweep " ++
            "record, or `params`)" };
    }
    k.abs = switch (try reads.resolve(h, a, w[0])) {
        .ok => |p| p,
        .err => |why| return .{ .err = why },
    };
    k.cell = try reads.tidy(a, w[0]);
    k.field = w[w.len - 1];
    var devices: std.ArrayList([]const u8) = .empty;
    if (w.len == 3) {
        var names = std.mem.tokenizeScalar(u8, w[1], '+');
        while (names.next()) |d| try devices.append(a, d);
        if (devices.items.len == 0) return .{ .ok = null };
    }
    k.devices = devices.items;
    k.label = try std.mem.join(a, " ", if (w.len == 3) &.{ k.cell, w[1], k.field } else &.{
        k.cell, k.field,
    });
    return .{ .ok = k };
}

/// `10u` as a number; null for anything else.
fn number(text: []const u8) ?f64 {
    return switch (expr.num_text.parseNum(std.mem.trim(u8, text, " \t\"'"))) {
        .ok => |x| if (std.math.isFinite(x)) x else null,
        .err => null,
    };
}

/// What `over` adds to a bench besides the vars.
pub const How = struct {
    use: Use,
    /// The corners a search is over (none: every one the bench has), and the simulations it may
    /// take and those each candidate takes of other benches; a bench that is none of its own
    /// record (another bench of the search) has `budget` 0.
    corners: []const []const u8 = &.{},
    budget: u32 = 0,
    others: u32 = 0,
};

/// A bench whose sizes are vars.
pub const Over = struct {
    /// Every document that is not the disk's.
    files: []const Extra,
    /// The var of each knob.
    names: []const []const u8,
    /// `search`: its record, and the corners of one candidate (one at least).
    record: []const u8 = "",
    corners: []const ?[]const u8 = &.{},
    /// The cell of each knob, as elaborations name it.
    cells: []const []const u8 = &.{},
};

/// The documents of bench `abs` over `extra` with each of `knobs` a var of it, or why they cannot
/// be. A knob's `value` and `set` are written.
// tidy: allow(too-many-parameters) a bench, the view of it and what it is for
pub fn over(
    h: *Harness,
    a: Allocator,
    sim: ports.Sim,
    abs: []const u8,
    extra: []const Extra,
    knobs: []Knob,
    how: How,
) Allocator.Error!Res(Over) {
    assert(knobs.len > 0);
    const ctx = h.ports.ctx.?;
    var o = switch (try spines.open.openFileOver(ctx, a, h.ports.root, abs, 0, extra)) {
        .ok => |x| x,
        .io, .design => |e| return .{ .err = e },
    };
    defer o.deinit();
    const dialect = run_mod.prepare.emitDialect(sim.desc);
    const funcs = h.ports.funcs orelse elab.no_funcs;
    const req: elab.Request = .{ .env = sim.env, .dialect = dialect };
    var e = switch (try spines.open.elaborateAll(h.gpa, &o, o.top, req, funcs)) {
        .ok => |x| x,
        .err => |why| return .{ .err = why },
    };
    defer e.deinit(h.gpa);
    if (e.top == NONE) return .{ .err = "the bench has no schematic" };
    var w: Work = .{ .h = h, .a = a, .o = &o, .e = &e, .bench = abs };
    return w.run(knobs, how) catch |x| switch (x) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Refused => .{ .err = w.why },
    };
}

/// The file of indexed cell `row`, absolute; null for a builtin library's.
pub fn fileOf(a: Allocator, o: *const Opened, row: u32) Allocator.Error!?[]const u8 {
    const lib = o.project.cells.rows.items(.lib)[row];
    if (lib >= o.lib_dir.len) return null;
    const dir = o.lib_dir[lib] orelse return null;
    return try spines.load.join(a, dir, try spines.load.cellRelpath(a, &o.project, row));
}

/// One document that changes: its cell in the elaboration and its ops so far.
const Doc = struct {
    cell: u32,
    path: []const u8,
    text: []const u8,
    d: *const doc.Document,
    sheet: draw.sheet.Sheet,
    ops: Out = .empty,
};

/// The instances (op keys) of one cell in the document above it.
const Link = struct { doc: usize, ids: []const []const u8 };

/// One knob's way: the document of its cell and the links up to the bench.
const Way = struct { doc: usize, links: []const Link };

const Fail = error{Refused} || Allocator.Error;

const COUNT = " is a count or a choice, not a size: stage each value and run it";

const Work = struct {
    h: *Harness,
    a: Allocator,
    o: *const Opened,
    e: *const elab.Elab,
    bench: []const u8,
    docs: std.ArrayList(Doc) = .empty,
    why: []const u8 = "",

    fn no(w: *Work, comptime f: []const u8, args: anytype) Fail {
        w.why = try std.fmt.allocPrint(w.a, f, args);
        return error.Refused;
    }

    fn run(w: *Work, knobs: []Knob, how: How) Fail!Res(Over) {
        assert(w.docs.items.len == 0);
        const a = w.a;
        const top = try w.docOf(w.e.defs.cell.items[w.e.top]);
        const ways = try a.alloc(Way, knobs.len);
        for (ways, knobs) |*x, *k| x.* = try w.way(k);
        const names = try a.alloc([]const u8, knobs.len);
        for (names, knobs, 0..) |*n, *k, i| n.* = try w.nameOf(k, names[0..i]);
        const cells = try a.alloc([]const u8, knobs.len);
        for (cells, ways) |*c, x| {
            const ci = w.docs.items[x.doc].cell;
            c.* = try a.dupe(u8, w.e.names.get(w.e.cells.items[ci].cell));
        }
        for (knobs, names, ways) |*k, n, x| {
            try w.sized(k, x.doc, n);
            const now = try run_entity.num.numText(a, k.value);
            try w.docs.items[x.doc].ops.print(a, "insert param {s} {s}\n", .{ n, now });
            for (x.links) |l| {
                const ops = &w.docs.items[l.doc].ops;
                if (l.doc != top) try ops.print(a, "insert param {s} {s}\n", .{ n, now });
                for (l.ids) |id| try ops.print(a, "set_attr inst {s} {s} {s}\n", .{ id, n, n });
            }
            const ops = &w.docs.items[top].ops;
            try ops.print(a, "insert var {s} {s}\n", .{ n, now });
            if (k.range) |r| try ops.print(a, "  min {s}\n  max {s}\n", .{
                try run_entity.num.numText(a, r[0]), try run_entity.num.numText(a, r[1]),
            });
        }
        var out: Over = .{ .files = &.{}, .names = names, .cells = cells };
        switch (how.use) {
            .slope => {},
            .sweep => for (knobs, names) |*k, n| try w.sweep(top, k, n),
            .search => try w.search(top, names, how, &out),
        }
        out.files = try w.files();
        return .{ .ok = out };
    }

    /// The document of cell `ci`, read once.
    fn docOf(w: *Work, ci: u32) Fail!usize {
        assert(ci < w.e.cells.items.len);
        for (w.docs.items, 0..) |*d, i| if (d.cell == ci) return i;
        const a = w.a;
        const row = w.e.cells.items[ci].row;
        const is_top = ci == w.e.defs.cell.items[w.e.top];
        const path = if (is_top) w.bench else try fileOf(a, w.o, row) orelse
            return w.no("{s} is a builtin cell", .{w.cellName(ci)});
        if (w.h.kits) |*k| if (k.isKit(path)) {
            return w.no("{s} is a kit's cell: its sizes stay as they are", .{w.cellName(ci)});
        };
        const p = &w.o.project;
        const d = p.doc(if (is_top) w.o.top else p.openHandle(row).?).?;
        try w.docs.append(a, .{
            .cell = ci,
            .path = path,
            .text = try d.canonical(a),
            .d = d,
            .sheet = try draw.sheet.fromDoc(a, d),
        });
        return w.docs.items.len - 1;
    }

    fn cellName(w: *const Work, ci: u32) []const u8 {
        return w.e.names.get(w.e.cells.items[ci].cell);
    }

    /// The cell of knob `k` and the cells from it up to the bench, each with one kind of parent.
    fn way(w: *Work, k: *const Knob) Fail!Way {
        const a = w.a;
        const e = w.e;
        const bench = std.fs.path.basename(w.bench);
        const ci: u32 = for (e.cells.items, 0..) |*c, i| {
            if (c.row == NONE) continue;
            const path = try fileOf(a, w.o, c.row) orelse continue;
            if (platform.paths.order(path, k.abs) == .eq) break @intCast(i);
        } else return w.no("{s} simulates no {s}", .{ bench, k.cell });
        const top = e.defs.cell.items[e.top];
        var links: std.ArrayList(Link) = .empty;
        var at = ci;
        // Bounded: a cell holds no instance of one above it.
        for (0..e.cells.items.len) |_| {
            if (at == top) break;
            const up = try w.above(at, k, bench);
            try links.append(a, up.link);
            at = up.cell;
        }
        assert(at == top);
        assert(links.items.len > 0); // a .shcomp is no bench
        if (k.devices.len == 0) try w.unset(k, links.items[0]);
        return .{ .doc = try w.docOf(ci), .links = links.items };
    }

    const Above = struct { cell: u32, link: Link };

    /// The one cell that holds instances of cell `at`, and those.
    fn above(w: *Work, at: u32, k: *const Knob, bench: []const u8) Fail!Above {
        assert(at != w.e.defs.cell.items[w.e.top]);
        const e = w.e;
        var parent: ?u32 = null;
        var ids: std.ArrayList(doc.ObjId) = .empty;
        for (e.defs.cell.items, e.defs.used.items, 0..) |pc, used, d| {
            if (!used and d != e.top) continue;
            const rows = e.instsOf(@intCast(d));
            for (rows[0]..rows[1]) |r| {
                if (e.insts.ignore.items[r] != .no) continue;
                switch (e.insts.target.items[r]) {
                    .def => |x| if (e.defs.cell.items[x] != at) continue,
                    .leaf => |x| {
                        if (e.impls.cell.items[x] != at) continue;
                        return w.no("{s} simulates a model of {s}, not its schematic", .{
                            bench, w.cellName(at),
                        });
                    },
                }
                if (parent != null and parent.? != pc) return w.no("{s} is reached by two ways " ++
                    "in {s}, through {s} and through {s}: name a bench that has one of them, " ++
                    "or stage a size and run it", .{
                    k.cell, bench, w.cellName(parent.?), w.cellName(pc),
                });
                parent = pc;
                const id = e.insts.id.items[r];
                if (std.mem.indexOfScalar(doc.ObjId, ids.items, id) == null) {
                    try ids.append(w.a, id);
                }
            }
        }
        const pc = parent orelse return w.no("{s} simulates no {s}", .{ bench, k.cell });
        const i = try w.docOf(pc);
        const d = &w.docs.items[i];
        var keys: std.ArrayList([]const u8) = .empty;
        for (d.d.instances.items(.id), d.sheet.insts) |id, *x| {
            if (std.mem.indexOfScalar(doc.ObjId, ids.items, id) != null) {
                try keys.append(w.a, x.id);
            }
        }
        assert(keys.items.len == ids.items.len); // an instance is a record of its cell
        return .{ .cell = pc, .link = .{ .doc = i, .ids = keys.items } };
    }

    /// A parameter that an instance in `l` sets is that instance's, not the cell's.
    fn unset(w: *Work, k: *const Knob, l: Link) Fail!void {
        const d = &w.docs.items[l.doc];
        for (d.sheet.insts) |*x| for (l.ids) |id| if (eql(id, x.id)) for (x.params) |p| {
            if (eql(p.key, k.field)) return w.no("{s} in {s} sets {s} itself, so the cell's own " ++
                "value is not used: vary it there", .{ x.name, w.cellName(d.cell), k.field });
        };
    }

    /// Finds the value of `k` and writes var `n` in its place in document `i`.
    fn sized(w: *Work, k: *Knob, i: usize, n: []const u8) Fail!void {
        const a = w.a;
        const d = &w.docs.items[i];
        var set: std.ArrayList([]const u8) = .empty;
        if (k.devices.len == 0) {
            k.value = try w.param(k, d);
            try set.append(a, try std.fmt.allocPrint(a, "set_field param {s} 1", .{k.field}));
            try d.ops.print(a, "{s} {s}\n", .{ set.items[0], n });
            k.set = set.items;
            return;
        }
        for (k.devices, 0..) |name, x| {
            const at = d.sheet.find(name) orelse
                return w.no("{s} has no device {s} (netlist.read lists them)", .{ k.cell, name });
            const got = try w.size(k, d, at);
            if (x > 0 and got.value != k.value) {
                const now = try run_entity.num.numText(a, got.value);
                const first = try run_entity.num.numText(a, k.value);
                return w.no("{s} {s} is {s} and {s} is {s}: tied devices are one size, so give " ++
                    "each an entry", .{ name, k.field, now, k.devices[0], first });
            }
            k.value = got.value;
            const op = try std.fmt.allocPrint(a, "set_attr inst {s} {s}", .{
                d.sheet.insts[at].id, k.field,
            });
            try set.append(a, op);
            if (got.text) try d.ops.print(a, "{s} \"{{{s}}}\"\n", .{ op, n }) else {
                try d.ops.print(a, "{s} {s}\n", .{ op, n });
            }
        }
        k.set = set.items;
        assert(k.set.len == k.devices.len);
    }

    /// The value of the cell's own parameter `k.field`.
    fn param(w: *Work, k: *const Knob, d: *const Doc) Fail!f64 {
        const f = &w.e.cells.items[d.cell];
        const at = if (w.e.names.find(k.field)) |n| f.param(n) else null;
        const p = at orelse return w.no("{s} has no parameter `{s}`; it has {s}", .{
            k.cell, k.field, try w.params(f),
        });
        const text = (try d.d.record(w.a, .at(.params, p))).fields[1];
        if (f.param_computed.items[p]) return w.no("{s} of {s} is computed", .{ k.field, k.cell });
        if (f.param_kind.items[p] != .number or isCount(k.field)) {
            return w.no("{s} of {s}" ++ COUNT, .{ k.field, k.cell });
        }
        return w.literal(k.cell, k.field, text);
    }

    const Size = struct { value: f64, text: bool };

    /// The value of `k.field` on instance `at` of `d`, and whether its parameter is a text.
    fn size(w: *Work, k: *const Knob, d: *const Doc, at: u32) Fail!Size {
        const e = w.e;
        const inst = &d.sheet.insts[at];
        assert(d.sheet.insts.len == d.d.instances.len);
        const id = d.d.instances.items(.id)[at];
        const r = w.rowOf(d.cell, id) orelse
            return w.no("{s} is not simulated (it is ignored)", .{inst.name});
        const f = &e.cells.items[
            switch (e.insts.target.items[r]) {
                .def => |x| e.defs.cell.items[x],
                .leaf => |x| e.impls.cell.items[x],
            }
        ];
        const p = (if (e.names.find(k.field)) |n| f.param(n) else null) orelse
            return w.no("{s} has no parameter `{s}`; it has {s}", .{
                inst.name, k.field, try w.params(f),
            });
        if (f.param_computed.items[p]) return w.no("{s} of {s} is computed", .{
            k.field, inst.name,
        });
        const kind = f.param_kind.items[p];
        if (kind == .int or kind == .bool or kind == .choice or isCount(k.field)) {
            return w.no("{s} of {s}" ++ COUNT, .{ k.field, inst.name });
        }
        for (inst.params) |x| if (eql(x.key, k.field)) {
            const text = try std.mem.join(w.a, " ", x.values);
            return .{
                .value = try w.literal(inst.name, k.field, text),
                .text = kind == .str,
            };
        };
        // No line of its own: the device's default.
        const range = e.paramsOf(r);
        const name = e.names.get(e.insts.param_text.items[range[0] + p]);
        return .{ .value = try w.literal(inst.name, k.field, name), .text = kind == .str };
    }

    /// An elaborated row of instance `id` of cell `ci`.
    fn rowOf(w: *const Work, ci: u32, id: doc.ObjId) ?usize {
        const e = w.e;
        for (e.defs.cell.items, 0..) |c, d| {
            if (c != ci) continue;
            const rows = e.instsOf(@intCast(d));
            for (rows[0]..rows[1]) |r| {
                if (e.insts.id.items[r] == id and e.insts.ignore.items[r] == .no) return r;
            }
        }
        return null;
    }

    /// The number `text` is; a size that depends on something is not a knob of its own.
    fn literal(w: *Work, who: []const u8, field: []const u8, text: []const u8) Fail!f64 {
        const v = number(text) orelse return w.no("{s} of {s} is `{s}`, not a number: " ++
            "vary what it is made of (`<cell> <parameter> <from>..<to>`)", .{ field, who, text });
        if (v == 0) return w.no("{s} of {s} is 0: there is no size to move", .{ field, who });
        return v;
    }

    fn params(w: *Work, f: anytype) Fail![]const u8 {
        var out: Out = .empty;
        for (f.param_name.items, 0..) |n, i| {
            if (i == 12) break;
            try out.print(w.a, "{s}{s}", .{ if (i > 0) ", " else "", w.e.names.get(n) });
        }
        return if (out.items.len > 0) out.items else "none";
    }

    /// A name no document has, in any case (a simulator has one case): `M1_M2_w`.
    fn nameOf(w: *Work, k: *const Knob, taken: []const []const u8) Fail![]const u8 {
        var out: Out = .empty;
        for (k.devices) |d| try out.print(w.a, "{s}_", .{d});
        if (k.devices.len == 0) try out.print(w.a, "{s}_", .{std.fs.path.stem(k.cell)});
        try out.appendSlice(w.a, k.field);
        for (out.items) |*c| if (!std.ascii.isAlphanumeric(c.*)) {
            c.* = '_';
        };
        if (!std.ascii.isAlphabetic(out.items[0])) try out.insert(w.a, 0, 'k');
        // Bounded: every text is finite, and the name grows.
        while (w.has(out.items) or held(taken, out.items)) try out.append(w.a, '_');
        return out.items;
    }

    fn has(w: *const Work, name: []const u8) bool {
        for (w.docs.items) |*d| if (std.ascii.findIgnoreCase(d.text, name) != null) return true;
        return false;
    }

    fn sweep(w: *Work, top: usize, k: *const Knob, n: []const u8) Fail!void {
        const r = k.range.?;
        const form = if (r[0] > 0) "log" else "lin";
        try w.docs.items[top].ops.print(w.a, "insert sweep {s}\n  var {s}\n  {s} {s} {s} {d}\n", .{
            n,                                     n,
            form,                                  try run_entity.num.numText(w.a, r[0]),
            try run_entity.num.numText(w.a, r[1]), k.points,
        });
    }

    /// The record of a search for the most slack, or only the corners of another bench of it.
    fn search(w: *Work, top: usize, names: []const []const u8, how: How, out: *Over) Fail!void {
        const a = w.a;
        assert(how.use == .search);
        var perr: run_entity.PlanError = .{};
        const bench = std.fs.path.basename(w.bench);
        const plan = run_entity.plan.read(a, w.docs.items[top].d, &perr) catch |x| switch (x) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Plan => return w.no("{s}: {s}", .{ perr.record, perr.detail }),
        };
        if (plan.specs.len == 0) return w.no("{s} has no spec to meet", .{bench});
        var corners: std.ArrayList(?[]const u8) = .empty;
        for (how.corners) |c| {
            if (plan.corner(c) == null) return w.no("{s} has no corner `{s}`", .{ bench, c });
            try corners.append(a, c);
        }
        if (how.corners.len == 0) for (plan.corners) |c| {
            try corners.append(a, try a.dupe(u8, c.name));
        };
        const ops = &w.docs.items[top].ops;
        if (how.budget > 0) {
            const each: u32 = @intCast(@max(corners.items.len, 1) + how.others);
            const least = each * @as(u32, @intCast(names.len + 2));
            if (how.budget < least) return w.no("a candidate is {d} simulations: give `budget` " ++
                "{d} at least for {d} sizes", .{ each, least, names.len });
            var name: Out = .empty;
            try name.appendSlice(a, "sizes");
            while (w.has(name.items) or held(names, name.items)) try name.append(a, '_');
            out.record = name.items;
            try ops.print(a, "insert optimize {s}\n  algo maximin\n", .{name.items});
            for (names) |n| try ops.print(a, "  vary {s}\n", .{n});
            for (corners.items) |c| try ops.print(a, "  corner {s}\n", .{c.?});
            try ops.print(a, "  budget {d}\n", .{how.budget / each});
        }
        if (corners.items.len == 0) try corners.append(a, null);
        out.corners = corners.items;
    }

    /// The view's documents, the changed ones in place of theirs.
    fn files(w: *Work) Fail![]const Extra {
        const a = w.a;
        assert(w.docs.items.len >= 2); // the bench and a cell
        var out: std.ArrayList(Extra) = .empty;
        next: for (w.o.extra) |x| {
            for (w.docs.items) |*d| {
                if (platform.paths.order(d.path, x.path) == .eq) continue :next;
            }
            try out.append(a, x);
        }
        for (w.docs.items) |*d| {
            const kind: format.FileKind = if (eql(d.path, w.bench)) .shbench else .shcomp;
            const ops = switch (try doc.optext.opsFromText(a, d.ops.items, kind)) {
                .ok => |x| x,
                .err => |x| return w.no("{s}: {s}", .{ w.cellName(d.cell), x[0].code.asStr() }),
            };
            var said: Out = .empty;
            var copy = doc.Document.fromText(w.h.gpa, d.text, 1, &said) catch |x| switch (x) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return w.no("{s} does not read back", .{w.cellName(d.cell)}),
            };
            defer copy.deinit(w.h.gpa);
            var rng: format.IdRng = .init(7);
            switch (try doc.edit.apply(&copy, w.h.gpa, a, ops, .{}, &rng)) {
                .ok => {},
                .rejected => |x| return w.no("{s}: {s}", .{
                    w.cellName(d.cell), x[0].code.asStr(),
                }),
            }
            try out.append(a, .{ .path = d.path, .bytes = try copy.canonical(a) });
        }
        return out.items;
    }
};

/// Whether parameter `name` says how many devices, not how large.
fn isCount(name: []const u8) bool {
    for ([_][]const u8{ "m", "mult", "multi", "mf", "nf", "ng", "fingers", "nfin" }) |x| {
        if (std.ascii.eqlIgnoreCase(x, name)) return true;
    }
    return false;
}

fn held(names: []const []const u8, name: []const u8) bool {
    for (names) |n| if (std.ascii.eqlIgnoreCase(n, name)) return true;
    return false;
}

fn eql(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
}

fn bad(a: Allocator, comptime f: []const u8, args: anytype) Allocator.Error!Res([]Knob) {
    return .{ .err = try std.fmt.allocPrint(a, "`vary`: " ++ f, args) };
}
