//! The default UI's records, embedded in the app. A module root, so `@embedFile` reaches the files
//! here.

pub const ui = @embedFile("ui.records");
pub const keymap = @embedFile("keymap.records");
pub const modern = @embedFile("themes/modern/modern.records");
