//! The drawing as image files: SVG, PDF (a page per drawing) and EPS written from the canvas tables
//! (`canvas.CanvasPrims`), fitted to a `Page`. The PNG export is the raster's (`presenter/raster`);
//! these writers walk the very tables that raster draws. Arcs are true arcs (SVG `A`, PostScript
//! `arc`/`arcn`, PDF Béziers); PDF and EPS texts print in the embedded UI faces (`face.zig`).
//!
//! Every writer returns owned bytes; the only failure is `error.OutOfMemory`. Output is
//! deterministic: no hash order reaches the bytes, fixed decimals, arc points rounded to
//! milli-units so platform `sin`/`cos` last-bit differences do not show.

pub const look = @import("look.zig");
pub const face = @import("face.zig");
pub const ops = @import("ops.zig");
const svg_mod = @import("svg.zig");
pub const pdf_mod = @import("pdf.zig");
pub const eps_mod = @import("eps.zig");

/// See `look.Look`.
pub const Look = look.Look;
/// See `look.Page`.
pub const Page = look.Page;
/// See `look.PAPER`.
pub const PAPER = look.PAPER;
/// See `look.bounds`.
pub const bounds = look.bounds;
/// See `look.padded`.
pub const padded = look.padded;
/// See `look.subset`.
pub const subset = look.subset;
/// See `svg.svg`.
pub const svg = svg_mod.svg;
/// See `svg.escape`.
pub const escape = svg_mod.escape;
/// See `svg.counts`.
pub const svgCounts = svg_mod.counts;
/// See `pdf.pdf`.
pub const pdf = pdf_mod.pdf;
/// See `pdf.Drawing`.
pub const Drawing = pdf_mod.Drawing;
/// See `eps.eps`.
pub const eps = eps_mod.eps;
