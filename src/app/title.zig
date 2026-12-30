//! The window's title, which task bars and window switchers show: what is in front, and the project
//! it is of, so that two windows can be told apart.

const std = @import("std");
const Allocator = std.mem.Allocator;
const editor = @import("../interactor/commands/editor.zig");

const APP = "Schemify";

/// `ota5t.shcomp* - asap7 - Schemify`, the star for unsaved changes. In `a`.
pub fn of(a: Allocator, e: *const editor.Editor) Allocator.Error![]const u8 {
    const project = std.fs.path.basename(e.session.root);
    const tabs = &e.session.tabs;
    if (tabs.tabs.items.len == 0) return std.fmt.allocPrint(a, "{s} - {s}", .{ project, APP });
    const front = if (tabs.textView()) |t| t.title else if (e.active()) |x|
        e.session.docs.name(x[0])
    else
        return std.fmt.allocPrint(a, "{s} - {s}", .{ project, APP });
    const star = if (e.active()) |x| e.project.isDirty(x[0]) else false;
    const f = "{s}{s} - {s} - {s}";
    return std.fmt.allocPrint(a, f, .{ front, if (star) "*" else "", project, APP });
}
