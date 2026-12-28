//! The editor's panes beside the canvas: which pane each dock shows and its file (`docks.zig`,
//! `layout_file.zig`), the Explorer's groups, tree and marks (`explorer.zig`), the Search pane's
//! hits (`find.zig`) and the command palette's rows (`palette.zig`). Module root of `entity/panes`;

const std = @import("std");

pub const docks = @import("docks.zig");
pub const layout_file = @import("layout_file.zig");
pub const find = @import("find.zig");
pub const explorer = @import("explorer.zig");
pub const palette = @import("palette.zig");

test {
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(docks);
    std.testing.refAllDecls(layout_file);
    std.testing.refAllDecls(find);
    std.testing.refAllDecls(explorer);
    std.testing.refAllDecls(palette);
    _ = @import("panes_test.zig");
}
