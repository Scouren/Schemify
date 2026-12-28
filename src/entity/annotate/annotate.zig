//! `annotate`: back-annotation's pure half: the extracted netlist's scan, pick, pin match, plan and
//! escape (`scan.zig`), one corner model file's names and includes (`kit_lines.zig`) and the top
//! cell's port bits (`ports.zig`). The spine (`cellOps`, benches, configs) is
//! `interactor/import/annotate.zig`.

pub const scan = @import("scan.zig");
pub const kit_lines = @import("kit_lines.zig");
pub const ports = @import("ports.zig");
