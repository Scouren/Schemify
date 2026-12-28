//! `toolcenter`: the one table of the in-app agent's tools. Pure: no I/O, no globals. Core rows
//! come from `tools.records` at compile time, commands are computed rows, and package rows live in
//! a `Dynamic` the caller owns. The harness is the only caller of a tool; the CLI and the settings
//! page only list rows (`listing.cli` is `schemify tools`).
//!
//! Direction: `commands` ← `toolcenter` ← `interactor/harness`; `json` for arguments and
//! the catalogue. Failure: allocation and the caller's writers; bad input is a row.

pub const row = @import("row.zig");
pub const records = @import("records.zig");
pub const table = @import("table.zig");
pub const dynamic = @import("dynamic.zig");
pub const policy = @import("policy.zig");
pub const args = @import("args.zig");
pub const catalogue = @import("catalogue.zig");
pub const listing = @import("listing.zig");

pub const Tool = row.Tool;
pub const Verb = row.Verb;
pub const Effect = row.Effect;
pub const Dynamic = dynamic.Dynamic;
pub const Policy = policy.Policy;
pub const Args = args.Args;
