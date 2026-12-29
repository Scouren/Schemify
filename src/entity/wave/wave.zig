//! wave: waveform data. The `.raw` reader (and HSPICE's ASCII files), the column store (`RawPlot`),
//! the calculator binding to expr, and the viewer tables (`Waves`) with their one writer
//! (`Waves.apply`). Pure data: no I/O, no globals, no threads.
//!
//! ```
//! parseRaw(bytes)         -> list of RawPlot    one per analysis block, column-major f64
//! groupDatasets(plots)    -> list of RawPlot    consecutive `.step` blocks become steps
//! Waves.apply(Request)    -> traces, panes, x view, cursors (the viewer's only writer;
//! Waves.reload(datasets)     reload swaps in new results keeping the traces)
//! ```
//!
//! Display decimation and digital lanes are the painter's (src/presenter/waves).

const std = @import("std");

const pane = @import("pane.zig");
const axis = @import("axis.zig");
const plot = @import("plot.zig");
const raw = @import("raw.zig");
const digital = @import("digital.zig");
const request = @import("request.zig");
const waves = @import("waves.zig");
/// The calculator binding (`eval`, `bind`, `opDataset`, `opValue`, `signalExpr`).
pub const calc = @import("calc.zig");
const si = @import("si.zig");

/// Most stacked panes in one viewer.
pub const max_panes = pane.max_panes;
/// Most traces in one viewer.
pub const max_traces = pane.max_traces;
/// Most datasets in one viewer (`u8` indices).
pub const max_datasets = pane.max_datasets;
/// Most histogram bins per pane.
pub const max_bins = pane.max_bins;
/// Most bits per bus.
pub const max_bus_bits = pane.max_bus_bits;
/// New traces' colours, in order.
pub const trace_colors = pane.trace_colors;
/// The colour picker's swatches.
pub const palette = pane.palette;
/// 1 px or 2 px.
pub const LineStyle = pane.LineStyle;
/// Cursor A or B.
pub const Cursor = pane.Cursor;
/// Analog, digital, histogram.
pub const PaneMode = pane.PaneMode;
/// Bus value radix.
pub const Radix = pane.Radix;
/// One pane's properties.
pub const PaneProps = pane.PaneProps;

/// Linear or log.
pub const AxisScale = axis.AxisScale;
/// A visible range in data units.
pub const Axis = axis.Axis;
/// An axis mapped onto pixels.
pub const Scale = axis.Scale;
/// An axis zoomed about a point of it, and one moved or narrowed to a part of it.
pub const zoom = axis.zoom;
pub const window = axis.window;
/// The least and the largest sample, and those with x in a range.
pub const span = axis.span;
pub const extent = axis.extent;
/// See `axis.interpolate`.
pub const interpolate = axis.interpolate;
/// The axis that covers a range, with room beside it.
pub const fitRange = axis.fitRange;
/// Count of the leading samples below a value (binary search).
pub const partitionLess = axis.partitionLess;
/// Count of the leading samples at or below a value (binary search).
pub const partitionLessEq = axis.partitionLessEq;

/// One analysis block, column-major.
pub const RawPlot = plot.RawPlot;
/// One `Variables:` entry.
pub const Variable = plot.Variable;
/// Variable classification.
pub const VarKind = plot.VarKind;
/// One sweep step.
pub const Step = plot.Step;
/// A run whose curve is among a plot's steps.
pub const Run = plot.Run;
/// Why a file could not be read.
pub const RawError = plot.RawError;
/// Every reader failure, allocation included.
pub const ReadError = plot.Error;
/// A reader failure's details and display text.
pub const Diag = plot.Diag;
/// Merges consecutive blocks with the same variables.
pub const groupDatasets = plot.groupDatasets;
/// Frees a list of plots.
pub const freePlots = plot.freePlots;
/// Reads a `.raw` / HSPICE file.
pub const parseRaw = raw.parseRaw;

/// Logic level of a sample.
pub const logic = digital.logic;
/// Rust's saturating `as u32`.
pub const satU32 = digital.satU32;
/// Histogram bins.
pub const binCounts = digital.binCounts;

/// One change to the viewer tables.
pub const Request = request.Request;
/// What `apply` did.
pub const Applied = request.Applied;
/// Why `apply` refused.
pub const Refusal = request.Refusal;
/// Applied or refused.
pub const Outcome = request.Outcome;

/// The viewer tables.
pub const Waves = waves.Waves;
/// A trace's x and y columns.
pub const TraceColumns = waves.TraceColumns;
/// A range of step indices.
pub const StepRange = waves.StepRange;
/// A refusal's display text in an arena.
pub const refusalText = waves.refusalText;
/// Frees a dataset slice.
pub const freeDatasets = waves.freeDatasets;

/// Engineering labels (`3.3n`).
pub const formatSi = si.formatSi;
/// `formatSi` appended to a list.
pub const appendSi = si.appendSi;
/// Longest `formatSi` text.
pub const si_max = si.si_max;

test {
    inline for (.{
        pane,                  axis,                     digital,              plot,
        @import(
            "reader.zig",
        ),
        @import("binary.zig"), raw,                      si,                   calc,
        request,
        @import(
            "trace.zig",
        ),
        waves,                 @import("autoscale.zig"), @import("apply.zig"), @import("tr0.zig"),
    }) |f| std.testing.refAllDecls(f);
    _ = @import("test/raw.zig");
    _ = @import("test/oracle.zig");
    _ = @import("test/calc.zig");
    _ = @import("test/view.zig");
    _ = @import("test/panes.zig");
    _ = @import("test/fuzz.zig");
    _ = @import("test/golden.zig");
}
