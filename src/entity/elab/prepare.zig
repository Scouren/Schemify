//! The elaboration's working state (`Elaborator`) and its per-cell preparation: config rules,
//! instance resolution, the global label set, and per-cell preparation (connectivity, graph,
//! evaluation in context, context-free findings).
//!
//! This port is serial (identical output). Memory: `gpa` owns every output table; `arena` holds
//! request texts, tuple keys, paths and E001 reasons until the elaboration ends.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../doc/doc.zig");
const names_mod = @import("names.zig");
const netexpr = @import("netexpr.zig");
const nets = @import("nets.zig");
const iface_mod = @import("iface.zig");
const values = @import("values.zig");
const violations = @import("violations.zig");
const graph_mod = @import("graph.zig");
const eval = @import("eval.zig");
const gate = @import("gate.zig");
const check = @import("check.zig");
const cells = @import("cells.zig");
const connect = @import("connect.zig");
const overrides = @import("overrides.zig");
const tables = @import("tables.zig");
const defs = @import("defs.zig");
const Name = names_mod.Name;
const NO_NAME = names_mod.NONE;
const Iface = iface_mod.Iface;
const Val = values.Val;
const Violation = violations.Violation;
const NONE = values.NONE;
const Project = doc.project.Project;

/// What to elaborate besides the top document.
pub const Request = struct {
    /// Bench config; null takes the bench's `config` header attribute.
    config: ?[]const u8 = null,
    /// Corner; null takes the bench's `corner` header attribute.
    corner: ?[]const u8 = null,
    /// Var assignments applied after the corner's `set` lines, in order; later wins.
    overrides: []const doc.Assignment = &.{},
    /// Environment for `${NAME}` after the project's `set` entries.
    env: []const doc.Assignment = &.{},
    dialect: tables.Dialect = .ngspice,
    /// The top cell is checked, not netlisted: one that is only a model needs no ports drawn
    /// (`netcheck.modelOnly`).
    checking: bool = false,
};

/// A config `inst <path> <impl>` rule.
const InstRule = struct { path: []const u8, imp: []const u8, hit: bool = false };

/// A config `cell <cell> <impl>` rule, its cell resolved to a project row.
const CellRule = struct { row: u32, imp: []const u8 };

/// The selected bench config's rules.
pub const Config = struct {
    inst: std.ArrayList(InstRule) = .empty,
    /// Rule path -> its first rule.
    inst_by_path: std.StringHashMapUnmanaged(u32) = .empty,
    /// Every proper `/`-prefix of a rule path (defs built there are not shared).
    inst_above: std.StringHashMapUnmanaged(void) = .empty,
    cell: std.ArrayList(CellRule) = .empty,
    order: std.ArrayList([]const u8) = .empty,
};

/// Per reached cell: its document and what preparing it derived (once per cell).
const CellData = struct {
    doc: *const doc.Document,
    resolved: bool = false,
    /// Why each unresolved instance row did not resolve (null: resolved).
    unresolved: std.ArrayList(?[]const u8) = .empty,
    prepared: bool = false,
    /// Cell of each instance row, `NONE` unresolved.
    inst_iface: std.ArrayList(u32) = .empty,
    graph: graph_mod.Graph = .{},
    waivers: std.ArrayList(u64) = .empty,
    /// Own params' default values and their tuple text.
    defaults: ?[]const Val = null,
    default_key: ?[]const u8 = null,

    fn deinit(c: *CellData, gpa: Allocator) void {
        assert(c.inst_iface.items.len == c.unresolved.items.len or !c.resolved or c.prepared);
        c.unresolved.deinit(gpa);
        c.inst_iface.deinit(gpa);
        c.graph.deinit(gpa);
        c.waivers.deinit(gpa);
    }
};

/// One elaboration's working state; its tables move into `Elab` at the end.
pub const Elaborator = struct {
    gpa: Allocator,
    arena: std.heap.ArenaAllocator,
    project: *const Project,
    top: doc.open.DocHandle,
    req: Request,
    funcs: values.Funcs,
    out: tables.Elab = .{},
    data: std.ArrayList(CellData) = .empty,
    /// Cell row -> cell index.
    row_cell: std.AutoHashMapUnmanaged(u32, u32) = .empty,
    config: Config = .{},
    /// The corner's `set` lines, then the request's overrides (top cell only).
    subst: std.ArrayList(doc.Assignment) = .empty,
    viol: std.ArrayList(Violation) = .empty,
    /// (cell, tuple text) -> definition, for paths no config `inst` rule reaches below.
    memo: std.StringHashMapUnmanaged(u32) = .empty,
    /// (cell, tuple text, children signature) -> definition.
    by_key: std.StringHashMapUnmanaged(u32) = .empty,
    /// (cell, impl) -> `Impls` row, `NONE` when unsupported for the dialect.
    impl_ids: std.AutoHashMapUnmanaged(u64, u32) = .empty,
    /// Tuple text of each definition (read by the naming).
    def_key: std.ArrayList([]const u8) = .empty,
    /// Cells on the current instantiation path (recursion check).
    stack: std.ArrayList(u32) = .empty,
    /// Names made global by `global true` labels (sorted).
    globals: std.ArrayList(Name) = .empty,
    ev: values.Ev,
    work: eval.Work = .{},
    gated: std.ArrayList(gate.Gated) = .empty,

    /// Frees the working state (not `out`, which the caller takes).
    pub fn deinit(e: *Elaborator) void {
        const gpa = e.gpa;
        assert(e.row_cell.count() <= e.data.items.len);
        for (e.data.items) |*c| c.deinit(gpa);
        e.data.deinit(gpa);
        e.row_cell.deinit(gpa);
        e.config.inst.deinit(gpa);
        e.config.inst_by_path.deinit(gpa);
        e.config.inst_above.deinit(gpa);
        e.config.cell.deinit(gpa);
        e.config.order.deinit(gpa);
        inline for (.{
            "subst",
            "viol",
            "memo",
            "by_key",
            "impl_ids",
            "def_key",
            "stack",
            "globals",
            "work",
            "gated",
        }) |f| {
            @field(e, f).deinit(gpa);
        }
        e.ev.deinit(gpa);
        e.arena.deinit();
    }

    /// The text arena.
    pub fn ar(e: *Elaborator) Allocator {
        return e.arena.allocator();
    }

    /// The evaluation services.
    pub fn env(e: *Elaborator) graph_mod.Env {
        assert(e.data.items.len == e.out.cells.items.len);
        return .{
            .gpa = e.gpa,
            .ifaces = e.out.cells.items,
            .funcs = e.funcs,
            .ev = &e.ev,
            .names = &e.out.names,
        };
    }

    /// Interns `t` in the output arena.
    pub fn intern(e: *Elaborator, t: []const u8) Allocator.Error!Name {
        return e.out.names.intern(e.gpa, t);
    }

    /// Expands name `n` into its bit names appended to `out` (`buf` is scratch); a name wider
    /// than the limit expands to nothing more. Returns the text, copied to the arena (the
    /// names arena may move while it is interned).
    pub fn expandName(
        e: *Elaborator,
        n: Name,
        out: *std.ArrayList(Name),
        buf: *std.ArrayList(u8),
    ) Allocator.Error![]const u8 {
        const text = try e.ar().dupe(u8, e.out.names.get(n));
        _ = netexpr.expand(e.gpa, text, &e.out.names, out, buf) catch |er| switch (er) {
            error.OutOfMemory => return error.OutOfMemory,
            error.TooWide => {},
        };
        return text;
    }

    /// Appends a finding with a formatted detail.
    pub fn push(
        e: *Elaborator,
        v: Violation,
        comptime f: []const u8,
        args: anytype,
    ) Allocator.Error!void {
        assert(f.len > 0);
        const row = try violations.row(e.gpa, &e.out.names, v, f, args);
        assert(row.detail != NO_NAME);
        try e.viol.append(e.gpa, row);
    }

    /// `E035` on the top cell.
    pub fn requestFinding(
        e: *Elaborator,
        cell: Name,
        comptime f: []const u8,
        args: anytype,
    ) Allocator.Error!void {
        assert(f.len > 0);
        assert(cell != NO_NAME);
        try e.push(
            .{ .code = .E035, .cell = cell },
            f,
            args,
        );
    }

    /// Reads config `name` of `d` (or `E035`).
    pub fn readConfig(
        e: *Elaborator,
        d: *const doc.Document,
        name: []const u8,
        top_cell: Name,
    ) Allocator.Error!void {
        const r = recordRow(
            &d.configs,
            d,
            name,
        ) orelse return e.requestFinding(top_cell, "config `{s}` does not exist", .{name});
        assert(e.config.inst.items.len == 0);
        assert(r < d.configs.len);
        const s = &d.strings;
        const span = d.configs.items(.attrs)[r];
        for (span.start..span.end()) |a| {
            const key = s.get(d.pool.attr_key.items[a]);
            const vals = d.pool.values(@intCast(a));
            if (std.mem.eql(u8, key, "order")) {
                for (vals) |v| try e.config.order.append(e.gpa, s.get(v));
            } else if (std.mem.eql(u8, key, "inst") and vals.len == 2) {
                const path = s.get(vals[0]);
                const rule: u32 = @intCast(e.config.inst.items.len);
                const g = try e.config.inst_by_path.getOrPut(e.gpa, path);
                if (!g.found_existing) g.value_ptr.* = rule;
                for (path, 0..) |ch, j| if (ch == '/') try e.config.inst_above.put(
                    e.gpa,
                    path[0..j],
                    {},
                );
                try e.config.inst.append(e.gpa, .{ .path = path, .imp = s.get(vals[1]) });
            } else if (std.mem.eql(u8, key, "cell") and vals.len == 2) {
                const cellref = s.get(vals[0]);
                if (e.project.resolve(e.top, cellref)) |row| {
                    try e.config.cell.append(e.gpa, .{ .row = row, .imp = s.get(vals[1]) });
                } else |_| {
                    const v: Violation = .{
                        .code = .E001,
                        .cell = top_cell,
                        .param = try e.intern(cellref),
                    };
                    try e.push(v, "config `{s}` names unknown cell `{s}`", .{ name, cellref });
                }
            }
        }
        assert(e.config.inst_by_path.count() <= e.config.inst.items.len);
    }

    /// `W037` per config `inst` rule no elaborated instance path matched (skipped while
    /// cells still need opening).
    pub fn unmatchedInstRules(e: *Elaborator, top_cell: Name) Allocator.Error!void {
        if (e.out.needs_open.items.len > 0) return;
        assert(top_cell != NO_NAME);
        const before = e.viol.items.len;
        for (e.config.inst.items) |rule| {
            if (rule.hit) continue;
            const v: Violation = .{
                .code = .W037,
                .cell = top_cell,
                .path = try e.intern(rule.path),
                .param = try e.intern(rule.imp),
            };
            try e.push(
                v,
                "config `inst` rule `{s} {s}` names no instance (paths are `/`-joined inst" ++
                    "ance names from the bench, e.g. `/X1/X3`)",
                .{ rule.path, rule.imp },
            );
        }
        assert(e.viol.items.len - before <= e.config.inst.items.len);
    }

    /// Adds a reached cell; returns its index.
    pub fn pushCell(e: *Elaborator, d: *const doc.Document, f: Iface) Allocator.Error!u32 {
        const ci: u32 = @intCast(e.out.cells.items.len);
        assert(ci < NONE - 1);
        try e.out.cells.ensureUnusedCapacity(e.gpa, 1);
        try e.out.nets.ensureUnusedCapacity(e.gpa, 1);
        try e.data.ensureUnusedCapacity(e.gpa, 1);
        e.out.cells.appendAssumeCapacity(f);
        e.out.nets.appendAssumeCapacity(null);
        e.data.appendAssumeCapacity(.{ .doc = d });
        assert(e.data.items.len == e.out.cells.items.len);
        return ci;
    }

    /// Resolves everything reachable from the top and collects the names of `global
    /// true` labels (over every reachable schematic: path-independent).
    pub fn discover(e: *Elaborator) Allocator.Error!void {
        var ci: usize = 0;
        assert(e.data.items.len == e.out.cells.items.len);
        while (ci < e.data.items.len) : (ci += 1) { // each row is added once (`row_cell`)
            if (!e.out.cells.items[ci].open) continue;
            try e.resolve(@intCast(ci));
            try nets.globalLabels(e.gpa, e.data.items[ci].doc, &e.out.names, &e.globals);
        }
        e.globals.shrinkRetainingCapacity(names_mod.sortDedup(e.globals.items).len);
        for (e.data.items, e.out.cells.items) |c, f| assert(c.resolved or !f.open);
    }

    fn cellCtx(e: *Elaborator, ci: u32) check.CellCtx {
        assert(ci < e.data.items.len);
        const c = &e.data.items[ci];
        return .{
            .doc = c.doc,
            .ifaces = e.out.cells.items,
            .own = ci,
            .inst_iface = c.inst_iface.items,
            .graph = &c.graph,
            .waivers = c.waivers.items,
        };
    }

    fn run(e: *Elaborator) check.Run {
        return .{ .env = e.env(), .work = &e.work, .gated = &e.gated };
    }

    /// Evaluates cell `ci`'s graph for own-param values `own_vals` into `vals` and gates them,
    /// preparing the cell first (once). Findings order: connectivity, overrides, wide pins, gating.
    pub fn prepareEval(
        e: *Elaborator,
        ci: u32,
        own_vals: []const Val,
        vals: *std.ArrayList(Val),
    ) Allocator.Error!void {
        const gpa = e.gpa;
        assert(own_vals.len == e.out.cells.items[ci].param_name.items.len);
        var unv: std.ArrayList(bool) = .empty;
        defer unv.deinit(gpa);
        if (e.data.items[ci].prepared) {
            try eval.evalAll(
                &e.data.items[ci].graph,
                e.env(),
                &e.work,
                own_vals,
                .{ .vals = vals, .unv = &unv },
            );
            try check.checkValues(gpa, e.cellCtx(ci), vals.items, e.run(), &e.viol);
            return;
        }
        try e.resolve(ci);
        const c = &e.data.items[ci];
        assert(c.inst_iface.items.len == c.doc.instances.len);
        var subst: std.ArrayList(graph_mod.Subst) = .empty;
        defer subst.deinit(gpa);
        try e.substOf(ci, &subst);
        try gate.waivers(gpa, c.doc, &e.out.names, &c.waivers);
        var found: std.ArrayList(Violation) = .empty;
        defer found.deinit(gpa);
        const cx: connect.Cx = .{
            .doc = c.doc,
            .own = &e.out.cells.items[ci],
            .ifaces = e.out.cells.items,
            .inst_iface = c.inst_iface.items,
            .globals = e.globals.items,
            .checking = e.req.checking and ci == 0, // another cell is here for its schematic
        };
        var cn = try connect.connect(gpa, cx, &e.out.names, &found);
        errdefer cn.deinit(gpa);
        c.graph = try graph_mod.Graph.build(e.env(), c.doc, ci, c.inst_iface.items, subst.items);
        try eval.evalAll(&c.graph, e.env(), &e.work, own_vals, .{ .vals = vals, .unv = &unv });
        var gated: std.ArrayList(Violation) = .empty;
        defer gated.deinit(gpa);
        try check.checkValues(gpa, e.cellCtx(ci), vals.items, e.run(), &gated);
        try check.checkOverrides(gpa, e.cellCtx(ci), c.unresolved.items, &e.out.names, &found);
        const f = &e.out.cells.items[ci];
        try found.ensureUnusedCapacity(gpa, f.too_wide.items.len);
        if (f.too_wide.items.len > 0) {
            const detail = try e.intern("pin name wider than 65535 bits");
            for (f.too_wide.items) |p| {
                found.appendAssumeCapacity(.{
                    .code = .E011,
                    .cell = f.cell,
                    .param = p,
                    .detail = detail,
                });
            }
        }
        try e.viol.appendSlice(gpa, found.items);
        try e.viol.appendSlice(gpa, gated.items);
        e.out.nets.items[ci] = cn;
        c.prepared = true;
        assert(vals.items.len == c.graph.len());
    }

    /// Default values of cell `ci`'s own params (evaluated in its own scope, no instance
    /// blocks) and their tuple text; memoized.
    pub fn defaults(e: *Elaborator, ci: u32) Allocator.Error![]const Val {
        const gpa = e.gpa;
        assert(ci < e.data.items.len);
        if (e.data.items[ci].defaults) |d| return d;
        const d = e.data.items[ci].doc;
        const none = try gpa.alloc(u32, d.instances.len);
        defer gpa.free(none);
        @memset(none, NONE);
        var subst: std.ArrayList(graph_mod.Subst) = .empty;
        defer subst.deinit(gpa);
        try e.substOf(ci, &subst);
        var g = try graph_mod.Graph.build(e.env(), d, ci, none, subst.items);
        defer g.deinit(gpa);
        var vals: std.ArrayList(Val) = .empty;
        defer vals.deinit(gpa);
        var unv: std.ArrayList(bool) = .empty;
        defer unv.deinit(gpa);
        try eval.evalOwn(&g, e.env(), &e.work, .{ .vals = &vals, .unv = &unv });
        const own = try e.ar().dupe(Val, vals.items[0..g.params]);
        var t = try defs.tuple(e, ci, own);
        defer t.deinit(gpa);
        e.data.items[ci].defaults = own;
        e.data.items[ci].default_key = t.key;
        assert(own.len == e.out.cells.items[ci].param_name.items.len);
        return own;
    }

    fn cellOfRow(e: *Elaborator, row: u32) Allocator.Error!u32 {
        const p = e.project;
        assert(row < p.cells.rows.len);
        if (e.row_cell.get(row)) |ci| return ci;
        const d = p.interface(row).?; // resolution checked the interface
        const n = try cells.display(e.ar(), p, row);
        const lib = p.libs.rows.items(.name)[p.cells.rows.items(.lib)[row]];
        const derived = std.mem.eql(u8, lib, doc.library.TECH_LIB);
        const held: iface_mod.Held = if (derived or p.openHandle(row) != null) .open else .indexed;
        const f = try Iface.fromDoc(
            e.gpa,
            &e.ev,
            d,
            .{ .cell = n.cell, .stem = n.stem, .row = row, .held = held },
            &e.out.names,
        );
        const ci = try e.pushCell(d, f);
        try e.row_cell.put(e.gpa, row, ci);
        assert(e.row_cell.get(row).? == ci);
        return ci;
    }

    /// Resolves cell `ci`'s instances to cells (creating their interfaces). Once per cell.
    pub fn resolve(e: *Elaborator, ci: u32) Allocator.Error!void {
        assert(ci < e.data.items.len);
        if (e.data.items[ci].resolved) return;
        const d = e.data.items[ci].doc;
        const ni = d.instances.len;
        var inst_iface: std.ArrayList(u32) = .empty;
        errdefer inst_iface.deinit(e.gpa);
        var unresolved: std.ArrayList(?[]const u8) = .empty;
        errdefer unresolved.deinit(e.gpa);
        var seen: std.AutoHashMapUnmanaged(doc.Sym, Resolved) = .empty;
        defer seen.deinit(e.gpa);
        try inst_iface.ensureTotalCapacity(e.gpa, ni);
        try unresolved.ensureTotalCapacity(e.gpa, ni);
        for (0..ni) |i| {
            const r = try e.resolveOne(ci, d, i, &seen);
            inst_iface.appendAssumeCapacity(if (r == .cell) r.cell else NONE);
            unresolved.appendAssumeCapacity(if (r == .why) r.why else null);
        }
        const c = &e.data.items[ci];
        c.inst_iface = inst_iface;
        c.unresolved = unresolved;
        c.resolved = true;
        assert(c.inst_iface.items.len == c.unresolved.items.len);
    }

    const Resolved = union(enum) { cell: u32, why: []const u8 };

    fn resolveOne(
        e: *Elaborator,
        ci: u32,
        d: *const doc.Document,
        i: usize,
        seen: *std.AutoHashMapUnmanaged(doc.Sym, Resolved),
    ) Allocator.Error!Resolved {
        assert(ci < e.data.items.len);
        assert(i < d.instances.len);
        const s = &d.strings;
        const sym = d.instances.items(.cell)[i];
        assert(sym != .none); // an instance names its cell
        const text = s.get(sym);
        const flavor: ?[]const u8 = if (overrides.overrideOf(
            d,
            i,
            "flavor",
        )) |f| s.get(f) else null;
        if (std.mem.startsWith(
            u8,
            text,
            "tech:",
        )) if (flavor) |fl| if (!std.mem.eql(u8, fl, "core")) {
            const class = text["tech:".len..];
            const found = e.project.resolveTech(class, fl) catch null;
            const t = try std.fmt.allocPrint(e.ar(), "tech:{s} ({s})", .{ class, fl });
            return switch (try cells.readable(e.ar(), e.project, found, t)) {
                .row => |row| .{ .cell = try e.cellOfRow(row) },
                .reason => |why| .{ .why = why },
            };
        };
        if (seen.get(sym)) |r| return r;
        const found = if (ci == 0) e.project.resolve(
            e.top,
            text,
        ) catch null else e.project.resolveIn(e.out.cells.items[ci].row, text) catch null;
        const r: Resolved = switch (try cells.readable(e.ar(), e.project, found, text)) {
            .row => |row| .{ .cell = try e.cellOfRow(row) },
            .reason => |why| .{ .why = why },
        };
        try seen.put(e.gpa, sym, r);
        return r;
    }

    /// The request's var substitutions for cell `ci` (the top only), names interned.
    fn substOf(e: *Elaborator, ci: u32, out: *std.ArrayList(graph_mod.Subst)) Allocator.Error!void {
        if (ci != 0) return;
        try out.ensureUnusedCapacity(e.gpa, e.subst.items.len);
        for (e.subst.items) |a| {
            assert(a.name.len > 0);
            out.appendAssumeCapacity(.{ .name = try e.intern(a.name), .text = a.value });
        }
        assert(out.items.len >= e.subst.items.len);
    }
};

/// Returns the row of the record named `name` in a named bench table.
pub fn recordRow(t: *const doc.tables.Records, d: *const doc.Document, name: []const u8) ?usize {
    for (t.items(.fields), 0..) |f, r| {
        if (std.mem.eql(u8, d.strings.get(f[0]), name)) return r;
    }
    return null;
}
