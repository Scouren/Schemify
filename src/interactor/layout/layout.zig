//! `layout`: the layout bridge, local only: kits under NDA never leave the person's machine, so
//! decks run here. No layout is generated here: the agent draws one with an rla script (Secular).
//!
//! - `tech`: each open kit's layers, for the GDS summary and preview.
//! - `wrapper` and `deck`: layout tools as data (`layout.records`), the built-in Magic and
//!   KLayout rows among them, and where their kit files are. The checks run in a plugin.
//! - `lyrdb`: KLayout marker databases for LVS mismatches and probed nets.
//! - `runs`: the files at the recompute paths (`.schemify/tools/<check>/<block>/`),
//!   and `report`: their verdicts read back. One implementation for the agent's tools and
//!   the person's Layout pane.
//! - `workspace` and `setup`: the person's Layout pane state (verdicts shown, preview)
//!   and what its commands resolve from the user's configuration (kit, row, programs).
//! - `foundry`: what a GDS draws over the kit's own cells, a DRC violation of its own.
//! - `summary` and `shapes`: the LVS rows, capacitance per net and the GDS preview shapes.
//!
//! Programs, kit directories and the project root come in as paths; processes and files go
//! through `platform`.

const std = @import("std");

pub const tech = @import("tech.zig");
pub const report_gds = @import("report_gds.zig");
pub const geometry_review = @import("geometry_review.zig");
pub const shapes = @import("shapes.zig");
pub const foundry = @import("foundry.zig");
pub const gds_info = @import("gds_info.zig");
pub const lyrdb = @import("lyrdb.zig");
pub const files = @import("files.zig");
pub const spice = @import("spice.zig");
pub const signoff = @import("signoff.zig");
pub const summary = @import("summary.zig");
pub const evidence = @import("evidence.zig");
pub const report = @import("report.zig");
pub const runs = @import("runs.zig");
pub const workspace = @import("workspace.zig");
pub const setup = @import("setup.zig");

test {
    // Importing `config` links its C Lua, whose callbacks live in `Config.load`'s files.
    _ = &@import("../../entity/config/config.zig").Config.load;
    std.testing.refAllDecls(@This());
    inline for (.{
        tech,
        report_gds,
        shapes,
        gds_info,
        lyrdb,
        files,
        spice,
        signoff,
        summary,
        evidence,
        report,
        runs,
        workspace,
        setup,
    }) |m|
        std.testing.refAllDecls(m);
    _ = @import("test_golden.zig");
    _ = @import("test_hierarchy.zig");
}
