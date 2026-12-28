//! The tables `elaborate` writes and a netlister walks: definitions, their instance rows, leaf
//! impls and the bench header, all as SoA columns with CSR ranges, names as `Name`s into
//! `Elab.names`. No `doc` access is needed to read them. Up to 2^24 definition rows; read-only once
//! built.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../doc/doc.zig");
const names_mod = @import("names.zig");
const nets = @import("nets.zig");
const iface_mod = @import("iface.zig");
const values = @import("values.zig");
const violations = @import("violations.zig");
const Name = names_mod.Name;
const NONE: u32 = std.math.maxInt(u32);

/// Netlist dialects. Owned here because impl support (`E013`) and code-block selection depend on
/// it.
pub const Dialect = enum(u8) {
    ngspice,
    xyce,
    cdl,
    spectre,
    verilog,
    /// ngspice text, Verilog-A through `.hdl`, `verilog` leaves as `N` devices.
    espice,
    /// SPICE text with quoted corner paths.
    hspice,
    /// SPICE text, no `.control` blocks, no Verilog-A.
    ltspice,

    /// The dialect word.
    pub fn asStr(d: Dialect) []const u8 {
        const s = @tagName(d);
        assert(s.len >= 3);
        return s;
    }

    /// Parses the dialect word.
    pub fn parse(word: []const u8) error{UnknownWord}!Dialect {
        const d = std.meta.stringToEnum(Dialect, word) orelse return error.UnknownWord;
        assert(std.mem.eql(u8, d.asStr(), word));
        return d;
    }

    /// `format <dialect>` words an impl may use for this dialect, most specific first.
    pub fn formatWords(d: Dialect) []const []const u8 {
        return switch (d) {
            .ngspice => &.{"spice"},
            .espice => &.{ "espice", "spice" },
            .xyce => &.{ "xyce", "spice" },
            .hspice => &.{ "hspice", "spice" },
            .ltspice => &.{ "ltspice", "spice" },
            .cdl => &.{ "cdl", "spice" },
            .spectre => &.{"spectre"},
            .verilog => &.{"verilog"},
        };
    }

    /// Whether a bench `code` block of `lang` is emitted.
    pub fn takesCode(d: Dialect, lang: []const u8) bool {
        const eq = std.mem.eql;
        return switch (d) {
            .cdl => false,
            .ngspice => eq(u8, lang, "spice") or eq(u8, lang, "ngspice"),
            .espice => eq(u8, lang, "spice") or eq(u8, lang, "ngspice") or eq(u8, lang, "espice"),
            .xyce, .hspice, .ltspice => eq(u8, lang, "spice") or eq(u8, lang, d.asStr()),
            .spectre, .verilog => eq(u8, lang, d.asStr()),
        };
    }
};

/// Whether a leaf impl of `lang` netlists on `d` without a `format` line of its own.
pub fn hasDefaultTemplate(lang: []const u8, d: Dialect) bool {
    const eq = std.mem.eql;
    const ok = if (eq(u8, lang, "spice"))
        d != .spectre and d != .verilog
    else if (eq(u8, lang, "veriloga"))
        d == .ngspice or d == .espice
    else if (eq(u8, lang, "verilog"))
        d == .ngspice or d == .espice or d == .verilog
    else
        false;
    assert(!ok or d != .spectre);
    return ok;
}

/// What an instance row instantiates: a definition or a leaf impl, by row.
pub const Target = union(enum) { def: u32, leaf: u32 };

/// Param entry flag: the param is `computed`.
pub const COMPUTED: u8 = 1;
/// Param entry flag: the value equals the instantiated cell's default.
pub const DEFAULT: u8 = 2;
/// Param entry flag: the instance overrides it.
pub const OVERRIDDEN: u8 = 4;

/// Frees every list field of `T` in `t`.
fn freeLists(comptime T: type, t: *T, gpa: Allocator) void {
    inline for (@typeInfo(T).@"struct".field_names) |f| @field(t, f).deinit(gpa);
}

/// Definitions: one per distinct (cell, evaluated param tuple, children), in creation
/// order, children before parents.
const Defs = struct {
    /// Cell (index into `Elab.cells`).
    cell: std.ArrayList(u32) = .empty,
    /// Subckt / module name.
    name: std.ArrayList(Name) = .empty,
    /// Reachable from the top through instances that are not ignored.
    used: std.ArrayList(bool) = .empty,
    /// CSR (`defs + 1`) into the tuple columns: non-computed params sorted by name.
    param_start: std.ArrayList(u32) = .empty,
    param_name: std.ArrayList(Name) = .empty,
    param_text: std.ArrayList(Name) = .empty,
    /// CSR into `port_net`: ordinary pin bits, then inherited pin bits.
    port_start: std.ArrayList(u32) = .empty,
    port_net: std.ArrayList(Name) = .empty,
    /// CSR into the inherited-pin columns (declared, then propagated sorted by name).
    inh_start: std.ArrayList(u32) = .empty,
    inh_pin: std.ArrayList(Name) = .empty,
    inh_default: std.ArrayList(Name) = .empty,
    /// CSR into `Insts` rows.
    inst_start: std.ArrayList(u32) = .empty,
    /// The `Impls` row holding the schematic impl's `body`, or `NONE`.
    body: std.ArrayList(u32) = .empty,
    /// CSR into `code`: a `.shcomp`'s code lines for the dialect, `${}` expanded.
    code_start: std.ArrayList(u32) = .empty,
    code: std.ArrayList(Name) = .empty,

    /// Frees every column.
    pub fn deinit(d: *Defs, gpa: Allocator) void {
        assert(d.name.items.len == d.cell.items.len);
        freeLists(Defs, d, gpa);
    }
};

/// Instance rows of all definitions, grouped by definition, each group sorted by name.
const Insts = struct {
    /// Local element name (`X1[3]`, `M1`).
    name: std.ArrayList(Name) = .empty,
    /// Source instance id in the definition's cell document.
    id: std.ArrayList(doc.ObjId) = .empty,
    target: std.ArrayList(Target) = .empty,
    ignore: std.ArrayList(nets.Ignore) = .empty,
    /// CSR into `conn`: per pin bit, ordinary pins then the target's inherited pins;
    /// `NONE` unconnected.
    conn_start: std.ArrayList(u32) = .empty,
    conn: std.ArrayList(Name) = .empty,
    /// CSR into the param columns (schema order).
    param_start: std.ArrayList(u32) = .empty,
    param_name: std.ArrayList(Name) = .empty,
    /// Canonical value text.
    param_text: std.ArrayList(Name) = .empty,
    param_val: std.ArrayList(values.Val) = .empty,
    /// `COMPUTED | DEFAULT | OVERRIDDEN`.
    param_flags: std.ArrayList(u8) = .empty,

    /// Frees every column.
    pub fn deinit(i: *Insts, gpa: Allocator) void {
        assert(i.id.items.len == i.name.items.len);
        freeLists(Insts, i, gpa);
    }
};

/// Leaf impls instances use, one row per (cell, impl).
const Impls = struct {
    cell: std.ArrayList(u32) = .empty,
    /// Impl index within the cell's interface.
    index: std.ArrayList(u32) = .empty,
    /// The `format` template for the dialect, or `NONE` for the lang's default.
    template: std.ArrayList(Name) = .empty,
    /// CSR into `body`: `body` lines, emitted once per netlist.
    body_start: std.ArrayList(u32) = .empty,
    body: std.ArrayList(Name) = .empty,

    /// Frees every column.
    pub fn deinit(i: *Impls, gpa: Allocator) void {
        assert(i.index.items.len == i.cell.items.len);
        freeLists(Impls, i, gpa);
    }
};

/// A corner line kind, in file order.
pub const CornerLine = enum(u8) { lib, include, temp };

/// Bench data for the netlist header. Empty for a non-bench top.
pub const Bench = struct {
    /// Bench var names, sorted, and their canonical value text.
    var_name: std.ArrayList(Name) = .empty,
    var_text: std.ArrayList(Name) = .empty,
    /// Selected corner lines, file order; CSR into `corner_args`.
    corner_kind: std.ArrayList(CornerLine) = .empty,
    corner_start: std.ArrayList(u32) = .empty,
    corner_args: std.ArrayList(Name) = .empty,
    /// The line's path began with a `${NAME}` of the project's `set` table.
    corner_project: std.ArrayList(bool) = .empty,
    /// Code blocks for the dialect, sorted by name; CSR into `code_lines`.
    code_name: std.ArrayList(Name) = .empty,
    code_lang: std.ArrayList(Name) = .empty,
    code_start: std.ArrayList(u32) = .empty,
    code_lines: std.ArrayList(Name) = .empty,

    /// Frees every column.
    pub fn deinit(b: *Bench, gpa: Allocator) void {
        assert(b.var_name.items.len == b.var_text.items.len);
        freeLists(Bench, b, gpa);
    }
};

/// One elaboration: everything a netlister needs, no `doc` access required.
pub const Elab = struct {
    names: names_mod.Names = .{},
    /// Reached cells' interfaces (index 0 is the top).
    cells: std.ArrayList(iface_mod.Iface) = .empty,
    /// Connectivity of cells whose schematic was elaborated.
    nets: std.ArrayList(?nets.CellNets) = .empty,
    defs: Defs = .{},
    insts: Insts = .{},
    impls: Impls = .{},
    /// The top definition, or `NONE`.
    top: u32 = NONE,
    /// Global net names used anywhere (`0` included), sorted by text.
    globals: std.ArrayList(Name) = .empty,
    bench: Bench = .{},
    violations: violations.Violations = .{},
    /// Cell rows to open, then elaborate again; sorted, unique.
    needs_open: std.ArrayList(u32) = .empty,

    /// Frees everything.
    pub fn deinit(e: *Elab, gpa: Allocator) void {
        assert(e.cells.items.len == e.nets.items.len);
        for (e.cells.items) |*f| f.deinit(gpa);
        for (e.nets.items) |*n| if (n.*) |*cn| cn.deinit(gpa);
        inline for (.{
            "names",
            "cells",
            "nets",
            "defs",
            "insts",
            "impls",
            "globals",
            "bench",
            "violations",
            "needs_open",
        }) |f| {
            @field(e, f).deinit(gpa);
        }
        e.* = undefined;
    }

    /// The instance rows of definition `d`.
    pub fn instsOf(e: *const Elab, d: u32) struct { usize, usize } {
        assert(d < e.defs.cell.items.len);
        const s = e.defs.inst_start.items;
        assert(s[d] <= s[d + 1]);
        return .{ s[d], s[d + 1] };
    }

    /// The connection names of instance row `r`.
    pub fn conns(e: *const Elab, r: usize) []const Name {
        assert(r < e.insts.name.items.len);
        return nets.csr(Name, e.insts.conn_start.items, e.insts.conn.items, r);
    }

    /// The port nets of definition `d`.
    pub fn ports(e: *const Elab, d: u32) []const Name {
        assert(d < e.defs.cell.items.len);
        return nets.csr(Name, e.defs.port_start.items, e.defs.port_net.items, d);
    }

    /// The param entries of instance row `r` as a range of the param columns.
    pub fn paramsOf(e: *const Elab, r: usize) struct { usize, usize } {
        assert(r < e.insts.name.items.len);
        const s = e.insts.param_start.items;
        return .{ s[r], s[r + 1] };
    }

    /// Counts the leaf instances of the flattened hierarchy under definition `d` (ignored
    /// rows excluded). Children precede parents, so one pass over `0..=d` in row order
    /// computes every count bottom-up: O(definitions + rows), no recursion.
    pub fn flatLeaves(e: *const Elab, gpa: Allocator, d: u32) Allocator.Error!u64 {
        assert(d < e.defs.cell.items.len);
        const memo = try gpa.alloc(u64, d + 1);
        defer gpa.free(memo);
        assert(e.insts.ignore.items.len == e.insts.target.items.len);
        for (0..d + 1) |x| {
            var n: u64 = 0;
            const r = e.instsOf(@intCast(x));
            for (r[0]..r[1]) |row| {
                if (e.insts.ignore.items[row] != .no) continue;
                n += switch (e.insts.target.items[row]) {
                    .leaf => 1,
                    .def => |c| blk: {
                        assert(c < x); // a child definition precedes its parent
                        break :blk memo[c];
                    },
                };
            }
            memo[x] = n;
        }
        return memo[d];
    }
};
