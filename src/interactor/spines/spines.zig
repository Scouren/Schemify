//! `spines`: the design spines the headless CLI and the editor share: the load spine (`load.zig`),
//! opening a design and elaborating it whole (`open.zig`), the hierarchy walk of `schemify tree`
//! (`walk.zig`), the simulator choice (`sim.zig`), the dialect table, violation lines, netlist file
//! names and the process environment as assignments.
//!
//! Files, through the caller's `std.Io`; no globals (`--project` is
//! `platform.Context.project_override`). Texts the spines return live in the caller's arena.
//! Goldens: `tests/fixtures/cli/{load,open,walk}.expected`.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../../entity/doc/doc.zig");
const elab = @import("../../entity/elab/elab.zig");

pub const load = @import("load.zig");
pub const project_file = @import("project_file.zig");
pub const open = @import("open.zig");
pub const walk = @import("walk.zig");
pub const sim = @import("sim.zig");

pub const Ctx = load.Ctx;
pub const Loaded = load.Loaded;
pub const Opened = open.Opened;
pub const OpenRes = open.OpenRes;
pub const elaborateAll = open.elaborateAll;
pub const Walk = walk.Walk;

/// One core dialect: CLI word, dialect, netlist file extension.
const DialectRow = struct { word: []const u8, dialect: elab.Dialect, ext: []const u8 };

/// The core dialects. The order is load-bearing: the editor's `CycleDialect` steps through
/// it with `(i + 1) % 8`. Words and extensions are each unique (checked at compile time).
pub const DIALECTS = [_]DialectRow{
    .{ .word = "ngspice", .dialect = .ngspice, .ext = "spice" },
    .{ .word = "espice", .dialect = .espice, .ext = "sp" },
    .{ .word = "xyce", .dialect = .xyce, .ext = "cir" },
    .{ .word = "ltspice", .dialect = .ltspice, .ext = "net" },
    .{ .word = "hspice", .dialect = .hspice, .ext = "hsp" },
    .{ .word = "cdl", .dialect = .cdl, .ext = "cdl" },
    .{ .word = "spectre", .dialect = .spectre, .ext = "scs" },
    .{ .word = "verilog", .dialect = .verilog, .ext = "v" },
};

comptime {
    for (DIALECTS, 0..) |x, i| {
        assert(std.mem.eql(u8, x.word, x.dialect.asStr()));
        for (DIALECTS[i + 1 ..]) |y| {
            if (std.mem.eql(u8, x.word, y.word)) @compileError("two dialects share a word");
            if (std.mem.eql(u8, x.ext, y.ext)) @compileError("two dialects share an extension");
        }
    }
}

/// Where the editor writes the netlist of cell `stem` in dialect `d`:
/// `<root>/.schemify/netlist/<stem>.<ext>`. Asserts `stem` is a file stem, not a path.
pub fn netlistFile(
    a: Allocator,
    root: []const u8,
    stem: []const u8,
    d: elab.Dialect,
) Allocator.Error![]const u8 {
    assert(stem.len > 0); // a file stem
    assert(std.mem.indexOfAny(u8, stem, "/\\") == null); // a file stem, not a path
    const ext = for (DIALECTS) |x| {
        if (x.dialect == d) break x.ext;
    } else "spice";
    return std.fmt.allocPrint(a, "{s}/.schemify/netlist/{s}.{s}", .{ root, stem, ext });
}

/// One violation as the CLI prints it and the agent reads it:
/// `{code} {cell}[ {path}][ {instance}][ {param}]: {detail}`; the instance by its name in `p`, the
/// project of the documents checked (null: left out).
pub fn violationLine(
    a: Allocator,
    p: ?*const doc.project.Project,
    names: *const elab.Names,
    v: *const elab.Violation,
) Allocator.Error![]const u8 {
    assert(v.detail != elab.names.NONE);
    var out: std.ArrayList(u8) = .empty;
    const cell = if (v.cell != elab.names.NONE) names.get(v.cell) else "";
    try out.print(a, "{s} {s}", .{ v.code.asStr(), cell });
    if (v.path != elab.names.NONE) try out.print(a, " {s}", .{names.get(v.path)});
    if (p) |x| if (try instanceName(a, x, v.object)) |n| try out.print(a, " {s}", .{n});
    if (v.param != elab.names.NONE) try out.print(a, " {s}", .{names.get(v.param)});
    try out.print(a, ": {s}", .{names.get(v.detail)});
    assert(out.items.len >= 6);
    return out.items;
}

/// The name of instance `id` in whichever open document of `p` has it: ids are unique in practice.
fn instanceName(
    a: Allocator,
    p: *const doc.project.Project,
    id: doc.ObjId,
) Allocator.Error!?[]const u8 {
    if (id == .none) return null;
    var hs: std.ArrayList(doc.open.DocHandle) = .empty;
    try p.handles(a, &hs);
    for (hs.items) |h| {
        const d = p.doc(h) orelse continue;
        const at = d.findId(id) orelse continue;
        if (at.table != .instances) return null;
        const name = d.strings.get(d.instances.items(.name)[at.row]);
        return if (name.len > 0) name else null;
    }
    return null;
}

/// The process environment for `${NAME}` expansion and the design hash, sorted by
/// (name, value) so neither depends on the OS's listing order.
pub fn envPairs(
    a: Allocator,
    environ: *const std.process.Environ.Map,
) Allocator.Error![]doc.Assignment {
    assert(environ.count() < 1 << 24);
    const out = try a.alloc(doc.Assignment, environ.count());
    var it = environ.iterator();
    var n: usize = 0;
    while (it.next()) |e| : (n += 1) out[n] = .{ .name = e.key_ptr.*, .value = e.value_ptr.* };
    assert(n == out.len);
    std.mem.sortUnstable(doc.Assignment, out, {}, lessPair);
    return out;
}

fn lessPair(_: void, x: doc.Assignment, y: doc.Assignment) bool {
    assert(y.name.len < 1 << 30);
    assert(x.name.len < 1 << 30);
    const o = std.mem.order(u8, x.name, y.name);
    return if (o == .eq) std.mem.order(u8, x.value, y.value) == .lt else o == .lt;
}

test {
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(load);
    std.testing.refAllDecls(open);
    std.testing.refAllDecls(walk);
    std.testing.refAllDecls(sim);
    _ = @import("test_spines.zig");
}
