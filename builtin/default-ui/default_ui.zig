//! The window's own look: its nodes and styles (`ui.lua`), its keys (`keymap.lua`) and the default
//! theme (`modern.lua`), as the records the build makes of them (`build.zig` `records`).

pub const ui = @embedFile("ui.records");
pub const keymap = @embedFile("keymap.records");
pub const modern = @embedFile("modern.records");
