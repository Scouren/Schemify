//! Elaboration: values, connectivity, hierarchy, violations, annotations.

const std = @import("std");

pub const names = @import("names.zig");
pub const netexpr = @import("netexpr.zig");
pub const violations = @import("violations.zig");
pub const values = @import("values.zig");
pub const progs = @import("progs.zig");
pub const nets = @import("nets.zig");
pub const iface = @import("iface.zig");
pub const connect = @import("connect.zig");
pub const geometry = @import("geometry.zig");
pub const bits = @import("bits.zig");
pub const bit_rows = @import("bit_rows.zig");
pub const netcheck = @import("netcheck.zig");
pub const cells = @import("cells.zig");
pub const overrides = @import("overrides.zig");
pub const graph = @import("graph.zig");
pub const eval = @import("eval.zig");
pub const gate = @import("gate.zig");
pub const check = @import("check.zig");
pub const ordset = @import("ordset.zig");
pub const live = @import("live.zig");
pub const live_index = @import("live_index.zig");
pub const live_comps = @import("live_comps.zig");
pub const live_patch = @import("live_patch.zig");
pub const touched = @import("touched.zig");
pub const state = @import("state.zig");
pub const state_findings = @import("state_findings.zig");
pub const state_revalue = @import("state_revalue.zig");
pub const tables = @import("tables.zig");
pub const prepare = @import("prepare.zig");
pub const impls = @import("impls.zig");
pub const rows = @import("rows.zig");
pub const defs = @import("defs.zig");
pub const bench = @import("bench.zig");
pub const elaborate = @import("elaborate.zig");
pub const annotate = @import("annotate.zig");
pub const ports = @import("ports.zig");
pub const port_match = @import("port_match.zig");
pub const port_lines = @import("port_lines.zig");
pub const checks = @import("checks.zig");

/// See `names.Name`.
pub const Name = names.Name;
/// See `names.Names`.
pub const Names = names.Names;
/// See `values.Val`.
pub const Val = values.Val;
/// See `values.Funcs`.
pub const Funcs = values.Funcs;
/// See `values.no_funcs`.
pub const no_funcs = values.no_funcs;
/// See `violations.Code`.
pub const Code = violations.Code;
/// See `violations.Violation`.
pub const Violation = violations.Violation;
/// See `violations.Violations`.
pub const Violations = violations.Violations;
/// See `nets.CellNets`.
pub const CellNets = nets.CellNets;
/// See `iface.Iface`.
pub const Iface = iface.Iface;
/// See `checks.Checks`.
pub const Checks = checks.Checks;
/// See `state.CellState`.
pub const CellState = state.CellState;
/// See `state.Passes`.
pub const Passes = state.Passes;
/// See `tables.Elab`.
pub const Elab = tables.Elab;
/// See `tables.Dialect`.
pub const Dialect = tables.Dialect;
/// See `prepare.Request`.
pub const Request = prepare.Request;
/// See `elaborate.elaborate`.
pub const elaborateTop = elaborate.elaborate;
/// See `annotate.Annotations`.
pub const Annotations = annotate.Annotations;
/// See `ports.implPorts`.
pub const implPorts = ports.implPorts;

comptime {
    std.debug.assert(@sizeOf(Violation) == 24);
    std.debug.assert(@sizeOf(Val) == 24);
    std.debug.assert(@sizeOf(nets.NameBit) == 8);
}

test {
    std.testing.refAllDecls(@This());
    inline for (.{
        names,         netexpr,    violations, values,
        nets,          iface,      connect,    bits,
        bit_rows,      netcheck,   cells,      overrides,
        graph,         eval,       gate,       check,
        ordset,        live,       live_index, live_comps,
        live_patch,    touched,    state,      state_findings,
        state_revalue, tables,     prepare,    impls,
        rows,          defs,       bench,      elaborate,
        annotate,      ports,      geometry,   progs,
        checks,        port_match, port_lines,
    }) |m| std.testing.refAllDecls(m);
    _ = @import("test/connectivity.zig");
    _ = @import("test/incremental.zig");
    _ = @import("test/elaborate.zig");
    _ = @import("test/port_match.zig");
    _ = @import("test/model_only.zig");
    _ = @import("test/golden.zig");
    _ = @import("test/corpus.zig");
}
