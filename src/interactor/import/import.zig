//! `import`: back-annotation: the `schemify annotate` spine (`annotate.zig`), its edits
//! (`annotate_ops.zig`) and the corner kit check (`annotate_kit.zig`). xschem import stays the
//! interop plugin's.

pub const annotate = @import("annotate.zig");
pub const annotate_ops = @import("annotate_ops.zig");
pub const annotate_kit = @import("annotate_kit.zig");

test {
    const std = @import("std");
    std.testing.refAllDecls(annotate);
    std.testing.refAllDecls(annotate_ops);
    std.testing.refAllDecls(annotate_kit);
    _ = @import("test_annotate_spine.zig");
}
