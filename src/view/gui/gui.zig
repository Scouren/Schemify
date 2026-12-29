//! The editor's LCGF view (module `gui`): the UI walker over the composed tables (`ui`), its looks,
//! rows, overlays and key chords, and the canvas node (the window is `lcgf_app`'s, run by
//! src/app.zig). app. Reads presenter models and the composed UI; writes only `Intent` rows and its
//! own `Chrome` (widget state). `zig build test -- view.gui.` runs its tests without the editor.

pub const ui = @import("ui.zig");
pub const keys = @import("keys.zig");
pub const field = @import("field.zig");
pub const look = @import("look.zig");
pub const row = @import("row.zig");
pub const cut = @import("cut.zig");
pub const overlay = @import("overlay.zig");
pub const canvas = @import("canvas.zig");
pub const icons = @import("icons.zig");
pub const waves = @import("waves.zig");
pub const layout_preview = @import("layout_preview.zig");
pub const prose = @import("prose.zig");
pub const select = @import("select.zig");
pub const lines = @import("lines.zig");
pub const pictures = @import("pictures.zig");

test {
    const std = @import("std");
    std.testing.refAllDecls(ui);
    std.testing.refAllDecls(keys);
    std.testing.refAllDecls(look);
    std.testing.refAllDecls(row);
    std.testing.refAllDecls(overlay);
    _ = cut;
    _ = canvas;
    _ = icons;
    _ = waves;
    _ = layout_preview;
    _ = prose;
    _ = select;
    _ = pictures;
    _ = @import("tall.zig");
    _ = @import("test/tall_test.zig");
    _ = @import("test/icons_test.zig");
    _ = @import("test/window_test.zig");
    _ = @import("test/clip_test.zig");
    _ = @import("test/fold_test.zig");
    _ = @import("test/field_test.zig");
    _ = @import("test/form_test.zig");
    _ = @import("test/parts_test.zig");
}
