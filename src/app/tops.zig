//! Scroll panes that start at their top when they show another thing: a section or a search of
//! Settings, a tab or a package of the Marketplace, the page of another cell. Their rows are other
//! rows then, and where the last ones were scrolled to says nothing about them.

const std = @import("std");
const assert = std.debug.assert;
const editor = @import("../interactor/commands/editor.zig");
const Screen = @import("../app.zig").Screen;
const Hash = std.hash.Wyhash;

const Of = enum { form, settings, listing, package, search, cell };
/// The panes, by node id, and what each shows something of.
const PANES = [_]struct { []const u8, Of }{
    .{ "props.form.body", .form },
    .{ "dialog.settings.list", .settings },
    .{ "dialog.store.list", .listing },
    .{ "dialog.store.detail", .package },
    .{ "search.list", .search },
    .{ "cell.page", .cell },
    .{ "docs.page", .cell },
    .{ "explorer.cell", .cell },
};

/// What each pane showed last.
pub const Shown = [PANES.len]u64;

/// After the UI is presented (`focus.take`): the panes that show another thing than before start at
/// their top.
pub fn take(s: *Screen) void {
    for (PANES, &s.tops) |pane, *was| {
        const now = subject(&s.ed, pane[1]);
        if (was.* == now) continue;
        was.* = now;
        if (s.strings.find(pane[0])) |id| s.chrome.keep(id, 0);
    }
}

fn subject(e: *const editor.Editor, of: Of) u64 {
    var h: Hash = .init(0);
    const v = &e.store.view;
    switch (of) {
        .form => add(&h, std.mem.asBytes(&e.form.visit)),
        .settings => {
            add(&h, @tagName(e.settings.scope));
            add(&h, e.settings.group orelse "");
            add(&h, e.settings.query);
        },
        .listing => for ([_][]const u8{
            @tagName(v.tab), v.pack, v.category orelse "", v.query, if (v.by_name) "name" else "",
        }) |x| add(&h, x),
        .package => for ([_][]const u8{ @tagName(v.tab), v.pick }) |x| add(&h, x),
        .search => add(&h, e.find.query),
        .cell => if (e.active()) |x| add(&h, std.mem.asBytes(&x[0])),
    }
    return h.final();
}

/// Adds `x` with its length, so that what ends one text cannot begin the next.
fn add(h: *Hash, x: []const u8) void {
    assert(x.len < 1 << 32);
    h.update(std.mem.asBytes(&x.len));
    h.update(x);
}
