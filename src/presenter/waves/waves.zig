//! presenter/waves: the painter's pure reductions over the wave tables: display decimation with its
//! per-step cache, and digital lanes. The rest of the waves presenter is the dock (`dock.zig`:
//! lanes, ticks, readouts), drawn by the view.

const std = @import("std");

const decimate = @import("decimate.zig");
const lanes = @import("lanes.zig");
const dock_mod = @import("dock.zig");

/// One pixel vertex.
pub const Vertex = decimate.Vertex;
/// Min/max per pixel column.
pub const decimateStep = decimate.decimate;
/// One trace step's cached polyline.
pub const DecimateCache = decimate.DecimateCache;
/// The waves dock: lanes, ticks, polylines and the cursor readout of a plot.
pub const dock = dock_mod;
/// A dock as an SVG picture.
pub const svg = @import("svg.zig");
/// One run of a digital lane.
pub const Run = lanes.Run;
/// A step's digital runs.
pub const logicRuns = lanes.logicRuns;

test {
    std.testing.refAllDecls(decimate);
    std.testing.refAllDecls(lanes);
    _ = dock_mod;
    _ = svg;
    _ = @import("test.zig");
}
