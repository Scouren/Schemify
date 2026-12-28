//! A module that traps on every command, `tab.open` the first: its tab keeps the page it came with.
const schemify = @import("schemify");

comptime {
    schemify.exportPlugin(@This());
}

pub fn onEvent(ev: schemify.Event, _: *schemify.Out) void {
    if (ev == .command) @trap();
}
