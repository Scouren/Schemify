//! The netlist as a `sprack` Python script made only of builder calls. `emitScript` lowers the
//! elaboration (the rows rendered from their templates, as for the text writer) and turns every
//! part into calls: the circuit, `global_`, `param`, `lib`/`include`/`temp`, one `with c.subckt(…)`
//! per definition, a device call per row, `hdl` and `model` for the once-only text, the impl bodies
//! read as statements. There is no `code()` call and no dialect text: what maps to no builder call
//! is a gap line, never written. The bench's analyses and `.control` blocks are kept apart
//! (`Script.analyses`): the run appends its own, then `finish` adds `c.write(out, dialect)`, the
//! only place a dialect is named.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const elab = @import("../../entity/elab/elab.zig");
const dialect = @import("dialect.zig");
const layout = @import("layout.zig");
const lowering = @import("lower.zig");
const py = @import("py.zig");
const rd = @import("spice_read.zig");
const plan_mod = @import("plan.zig");
const deck_mod = @import("deck.zig");
const script_rows = @import("script_rows.zig");
const NameMap = @import("name_map.zig").NameMap;
const List = std.ArrayList(u8);

/// A kit whose model files are in another dialect: its word and the corner lines (indices
/// into the bench's corner lines, ascending) whose files are in it.
pub const Kit = struct { dialect: []const u8, corner_lines: []const u32 };

/// One script, in parts; `gpa`-owned (`deinit`).
pub const Script = struct {
    /// `import sprack`, the circuit, its structure and devices.
    netlist: List = .empty,
    /// The bench's analyses and `.control` blocks, appended by the run before `c.write`.
    analyses: List = .empty,
    /// One line per construct with no builder call: `<where>: `<text>`: <why>`.
    gaps: List = .empty,

    /// Frees the parts.
    pub fn deinit(s: *Script, gpa: Allocator) void {
        assert(s.analyses.items.len == 0 or s.netlist.items.len > 0);
        assert(s.netlist.items.len == 0 or std.mem.startsWith(
            u8,
            s.netlist.items,
            "import sprack",
        ));
        s.netlist.deinit(gpa);
        s.analyses.deinit(gpa);
        s.gaps.deinit(gpa);
    }

    /// Appends the run's own analyses, given as SPICE cards (`.tran 1n 1u`, `.op`); a card
    /// with no builder is a gap. `scratch` is reset by the caller.
    pub fn appendAnalyses(s: *Script, gpa: Allocator, scratch: Allocator, text: []const u8) !void {
        assert(text.len < std.math.maxInt(u32));
        const before = s.gaps.items.len;
        var r: rd.Reader = .{
            .a = scratch,
            .gpa = gpa,
            .net = &s.netlist,
            .ana = &s.analyses,
            .gaps = &s.gaps,
            .where = "run",
        };
        try r.feed(text);
        try r.finish();
        assert(s.gaps.items.len >= before);
    }

    /// Appends `card` as a code block in `target`'s own dialect (`c.code`): SPRack writes it
    /// as it is for a `target` deck and refuses it for any other, which is what a card of one
    /// simulator's own (ngspice's `.option seed=n`, no spelling elsewhere) needs.
    pub fn appendCode(s: *Script, gpa: Allocator, card: []const u8, target: []const u8) !void {
        assert(card.len > 0);
        assert(target.len > 0);
        try s.analyses.appendSlice(gpa, "c.code(");
        try py.quoted(gpa, &s.analyses, card);
        try s.analyses.appendSlice(gpa, ", ");
        try py.quoted(gpa, &s.analyses, target);
        try s.analyses.appendSlice(gpa, ")\n");
    }

    /// The whole `deck.py`: netlist, analyses, then `c.write(out_file, target)` (`target` a
    /// SPRack dialect word or a `.spgrammar` path).
    pub fn finish(
        s: *const Script,
        gpa: Allocator,
        out_file: []const u8,
        target: []const u8,
        out: *List,
    ) !void {
        assert(out_file.len > 0);
        assert(target.len > 0);
        try out.appendSlice(gpa, s.netlist.items);
        try out.appendSlice(gpa, s.analyses.items);
        // LTspice compresses waveforms unless told not to: an option of LTspice's own, so it is
        // written only for that target, in its terms.
        if (std.mem.eql(u8, target, "ltspice")) {
            try out.appendSlice(gpa, "c.options(plotwinsize=\"0\", numdgt=\"15\", " ++
                "dialect=\"ltspice\")\n");
        }
        try out.appendSlice(gpa, "\nc.write(");
        try py.quoted(gpa, out, out_file);
        try out.appendSlice(gpa, ", ");
        try py.quoted(gpa, out, target);
        try out.appendSlice(gpa, ")\n");
    }
};

/// What `emitScript` reads the rows as, and the kit's corner lines.
pub const Options = struct {
    /// A SPICE-syntax dialect.
    source: dialect.Dialect,
    kit: ?Kit = null,
    /// The simulator the title names; "": the source's.
    target: []const u8 = "",
};

/// Writes the script of `e` (elaborated for the run's target, or for ngspice when the target
/// does not read SPICE syntax: the rows' `format` text is read as SPICE) into `out` (empty),
/// and its name map into `map` (empty; keyed by the emitted element names). `scratch` is the
/// caller's per-call arena.
pub fn emitScript(
    gpa: Allocator,
    scratch: *std.heap.ArenaAllocator,
    e: *const elab.Elab,
    opts: Options,
    out: *Script,
    map: *NameMap,
) !void {
    const source = opts.source;
    const kit = opts.kit;
    assert(source != .spectre); // Spectre reads ngspice rows
    assert(out.netlist.items.len == 0);
    const a = scratch.allocator();
    const plans = try a.create(plan_mod.Plans);
    plans.* = try .init(a, e, source);
    const deck = try lowering.lowerWith(gpa, scratch, e, source, map, plans);
    const rows: script_rows.Rows = .{
        .e = e,
        .plans = plans,
        .d = source,
        .respellings = try deck_mod.xspiceSpellings(a, e, plans, source),
    };
    try out.netlist.appendSlice(gpa, "import sprack\n\nc = sprack.Circuit(");
    const by = if (opts.target.len > 0) opts.target else source.asStr();
    try py.quoted(gpa, &out.netlist, try deck_mod.title(a, e, by));
    try out.netlist.appendSlice(gpa, ")\n");
    var r: rd.Reader = .{
        .a = a,
        .gpa = gpa,
        .net = &out.netlist,
        .ana = &out.analyses,
        .gaps = &out.gaps,
        .where = deck.top.name,
    };
    try header(&r, &deck, source, kit);
    if (source == .cdl) {
        // CDL (LVS) netlists the top cell as a subcircuit too, its tuple on the line.
        try openDef(&r, &deck.top);
        try block(&r, rows, &deck.top, .{ .name = "s", .indent = 4 });
        try closeDef(&r);
    } else {
        // The top's own ports (a component as top): Verilog's top module port list.
        if (deck.top.ports.len > 0) try topPorts(&r, &deck.top);
        try block(&r, rows, &deck.top, .{});
    }
    r.where = "bench code";
    for (deck.code) |l| try readText(&r, rows, l);
    try r.finish();
    for (deck.defs) |*b| {
        try openDef(&r, b);
        try block(&r, rows, b, .{ .name = "s", .indent = 4 });
        try closeDef(&r);
    }
    try onceOnly(&r, &deck, source);
    assert(std.mem.startsWith(u8, out.netlist.items, "import sprack\n"));
}

/// `with c.subckt(name, *ports, **tuple) as s:` of block `b`.
fn openDef(r: *rd.Reader, b: *const layout.Block) !void {
    assert(b.name.len > 0);
    assert(r.def_end == 0);
    const a = r.a;
    r.where = b.name;
    const args = try a.alloc(py.Arg, b.ports.len + 1);
    args[0] = .{ .str = b.name };
    for (args[1..], b.ports) |*x, p| x.* = .{ .str = p.name };
    const kws = try a.alloc(py.Kw, b.params.len + @intFromBool(b.ports.len > 0));
    for (kws[0..b.params.len], b.params) |*k, p| k.* = .{ .k = p.name, .v = .{ .str = p.value } };
    if (b.ports.len > 0) kws[b.params.len] = .{
        .k = "dirs",
        .v = .{ .raw = try dirs(a, b.ports) },
    };
    try py.with(r.gpa, r.net, .{}, .{ .method = "subckt", .args = args, .kws = kws }, "s");
    r.def_end = r.net.items.len;
}

/// Port directions as SPRack spells them (`in`, `out`, `inout`), a raw Python list.
fn dirs(a: Allocator, ports: []const layout.Port) ![]const u8 {
    assert(ports.len > 0);
    const words = try a.alloc([]const u8, ports.len);
    for (words, ports) |*w, p| w.* = switch (p.dir) {
        .input => "in",
        .output => "out",
        .inout => "inout",
    };
    return py.seq(a, words, true);
}

/// `c.ports(*nets, dirs=[…])`: the top's ports, for Verilog's top module (other dialects
/// leave it out).
fn topPorts(r: *rd.Reader, b: *const layout.Block) !void {
    const a = r.a;
    assert(b.ports.len > 0);
    assert(r.depth == 0);
    const args = try a.alloc(py.Arg, b.ports.len);
    for (args, b.ports) |*x, p| x.* = .{ .str = p.name };
    const kws = try a.dupe(py.Kw, &.{.{ .k = "dirs", .v = .{ .raw = try dirs(a, b.ports) } }});
    try r.emit(.netlist, .{ .method = "ports", .args = args, .kws = kws });
}

/// Ends the block `openDef` opened (`pass` when it holds nothing).
fn closeDef(r: *rd.Reader) !void {
    assert(r.depth == 0);
    assert(r.def_end > 0);
    if (r.net.items.len == r.def_end) try r.net.appendSlice(r.gpa, "    pass\n");
    r.def_end = 0;
}

/// Globals (`0` is ground everywhere), bench vars, corner lines; CDL (a netlist for LVS) has
/// neither vars nor corner lines
fn header(r: *rd.Reader, deck: *const layout.Deck, source: dialect.Dialect, kit: ?Kit) !void {
    assert(r.depth == 0);
    const a = r.a;
    // As the writer: structural Verilog has no global nets, vars or corner lines; CDL (LVS) no vars
    // or corner lines.
    if (source == .verilog) return;
    var nodes: std.ArrayList(py.Arg) = .empty;
    for (deck.globals) |g| if (!std.mem.eql(u8, g, "0")) try nodes.append(a, .{ .str = g });
    if (nodes.items.len > 0) try r.emit(.netlist, .{ .method = "global_", .args = nodes.items });
    if (source == .cdl) return;
    for (deck.top.params) |p| {
        try r.emit(
            .netlist,
            .{ .method = "param", .kws = &.{.{ .k = p.name, .v = .{ .str = p.value } }} },
        );
    }
    var corner: usize = 0;
    for (deck.setup, 0..) |s, k| {
        const lines = if (kit) |kt| kt.corner_lines else &.{};
        const in_kit = corner < lines.len and lines[corner] == k;
        corner += @intFromBool(in_kit);
        // A kit's library files are in its own dialect: SPRack translates them per target.
        const kw: []const py.Kw = if (in_kit and s.kind != .temp)
            try a.dupe(py.Kw, &.{.{ .k = "dialect", .v = .{ .str = kit.?.dialect } }})
        else
            &.{};
        const call: py.Call = switch (s.kind) {
            .lib => .{ .method = "lib", .args = try strs(a, &.{ s.path, s.section }), .kws = kw },
            .include => .{ .method = "include", .args = try strs(a, &.{s.path}), .kws = kw },
            .temp => .{ .method = "temp", .args = try strs(a, &.{s.path}) },
        };
        try r.emit(.netlist, call);
    }
    if (kit) |kt| assert(corner == kt.corner_lines.len);
}

fn strs(a: Allocator, xs: []const []const u8) ![]const py.Arg {
    assert(xs.len < std.math.maxInt(u32));
    assert(xs.len < std.math.maxInt(u32));
    const out = try a.alloc(py.Arg, xs.len);
    for (out, xs) |*o, x| o.* = .{ .str = x };
    return out;
}

/// One line of SPICE text (a Verilog source's text is not read: a gap).
fn readText(r: *rd.Reader, rows: script_rows.Rows, l: []const u8) !void {
    assert(r.depth <= r.open.len);
    if (rows.d == .verilog) {
        const t = std.mem.trim(u8, l, " \t\n");
        if (t.len == 0 or std.mem.startsWith(u8, t, "//")) return;
        return r.gap(t, "Verilog text (a `format verilog` row or `code`) is not read", .{});
    }
    try r.feed(l);
}

/// One block's rows (on their default template from elab, else from their text) and its
/// cell's own code lines, in `scope`.
fn block(r: *rd.Reader, rows: script_rows.Rows, b: *const layout.Block, scope: py.Scope) !void {
    assert(r.depth == 0);
    assert(b.rows.len == b.lines.len());
    r.base = scope;
    defer r.base = .{};
    const lead = dialect.comment(rows.d);
    for (0..b.lines.len()) |i| {
        const l = std.mem.trimEnd(u8, b.lines.get(i), "\n");
        if (std.mem.startsWith(u8, l, lead) and std.mem.indexOf(u8, l, " error in ") != null) {
            try r.gap(l, "the row's template failed", .{});
            continue;
        }
        if (try script_rows.structural(r, rows, b.rows[i])) continue;
        try readText(r, rows, l);
        try r.finish();
    }
    for (b.raw) |l| try readText(r, rows, l);
    try r.finish();
    assert(r.depth == 0);
}

/// Verilog-A loads, generated models, bodies.
/// The models and loads of Verilog leaves are their `verilog` calls'; a Verilog source's
/// bodies are those calls' `code`.
fn onceOnly(r: *rd.Reader, deck: *const layout.Deck, source: dialect.Dialect) !void {
    assert(r.depth == 0);
    assert(!r.script);
    const a = r.a;
    r.where = "once-only";
    for (deck.osdi_loads) |l| try r.emit(
        .netlist,
        .{ .method = "hdl", .args = try strs(a, &.{l}) },
    );
    for (deck.models, 0..) |m, i| {
        // They are one row each already: the same name again is another model.
        for (deck.models[0..i]) |o| if (std.ascii.eqlIgnoreCase(o.name, m.name)) try r.gap(
            m.name,
            "two models have this name (of `{s}` and `{s}`), and a simulator keeps one: " ++
                "give one cell another `model`",
            .{ o.kind, m.kind },
        );
        if (m.verilog) continue;
        var kws: std.ArrayList(py.Kw) = .empty;
        try kws.append(a, .{ .k = "type", .v = .{ .str = m.kind } });
        if (m.simulation) |sim| {
            const t = try rd.val(a, sim);
            try kws.append(a, .{ .k = "simulation", .v = t });
        }
        try r.emit(
            .netlist,
            .{ .method = "model", .args = try strs(a, &.{m.name}), .kws = kws.items },
        );
    }
    if (source == .verilog) return;
    for (deck.bodies[deck.verilog_loads..]) |body| {
        try r.feed(body);
        try r.finish();
    }
}
