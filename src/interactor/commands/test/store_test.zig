//! The store overlay's commands through `dispatch`: the Store button opens the overlay and asks for
//! the index; tabs, search, sort and pick change the view; Install asks in the core permission
//! dialog with each grant and its reason, Cancel installs nothing, Allow queues the install with
//! every grant; an update marks the new grants; the core buttons answer only their own node and
//! never the stream.
// tidy: allow-file(missing-assertion) tests: expect* are the checks

const std = @import("std");
const t = std.testing;
const doc = @import("../../../entity/doc/doc.zig");
const format = @import("../../../entity/format/format.zig");
const session_mod = @import("../../../entity/session/session.zig");
const store = @import("../../../entity/store/store.zig");
const ed = @import("../editor.zig");
const dispatch = @import("../dispatch.zig");
const apply = @import("../apply.zig");
const Editor = ed.Editor;
const gpa = t.allocator;

const SIZER =
    \\entry sizer
    \\publisher openfat
    \\kind plugin
    \\license MIT
    \\categories sizing docs
    \\summary gm/Id lookup tables, sizing and design-centering.
    \\readme https://example.org/sizer/README.md
    \\release 0.5.0 url https://example.org/sizer-0.5.0.wasm 1111111111111111111111111111111111111111111111111111111111111111
    \\grant read_project Needed to read_project for the sizing tables
    \\grant read:PDK_ROOT Needed to read:PDK_ROOT for the sizing tables
    \\release 0.4.1 url https://example.org/sizer-0.4.1.wasm 2222222222222222222222222222222222222222222222222222222222222222
    \\grant read_project Needed to read_project for the sizing tables
    \\
;

fn editor() !Editor {
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    defer diags.deinit(gpa);
    const p = try doc.project.Project.init(gpa, null, null, 7, &diags);
    const s = try session_mod.Session.init(gpa, "/p", &.{"/p"});
    return .init(gpa, p, s);
}

fn run(e: *Editor, name: []const u8, arg: []const u8, node: []const u8, who: ed.Caller) !void {
    var reqs: apply.Reqs = .empty;
    defer reqs.deinit(gpa);
    _ = try dispatch.dispatch(e, &reqs, name, arg, node, who);
}

fn click(e: *Editor, name: []const u8) !void {
    return run(e, name, "", name, .user);
}

/// The listing a live index of `SIZER` gives, `have` as installed.
fn listing(a: std.mem.Allocator, have: store.items.Have, granted: []const []const u8) ![]store.items.Item {
    var err: store.Error = undefined;
    const entry = try a.create(store.Entry);
    entry.* = try store.entryFile(a, SIZER, &err);
    const index = try a.create(store.Index);
    index.* = .{
        .serial = 1,
        .published_day = 0,
        .expires_day = 1,
        .entries = entry[0..1],
        .revoked = &.{},
        .key = 1,
    };
    const packs: []const store.items.Pack = if (have == .no) &.{} else &.{.{
        .name = "sizer",
        .have = have,
        .granted = granted,
    }};
    return store.items.items(a, .{ .index = index, .packs = packs });
}

test "the Store button opens the overlay and the view follows its commands" {
    var e = try editor();
    defer e.deinit();
    try click(&e, "view.store");
    try t.expectEqual(.store, std.meta.activeTag(e.dialogs.open));
    try t.expectEqualStrings("dialog.store", e.dialogs.shown.?);
    try t.expect(e.store.take().len == 1 and e.store.take()[0] == .refresh);
    e.store.takeDone();
    try run(&e, "store.tab.theme", "", "core.store.tab.theme", .user);
    try t.expectEqual(.theme, e.store.view.tab);
    try run(&e, "store.search", "draw schematics", "dialog.store.search", .user);
    try t.expectEqualStrings("draw schematics", e.store.view.query);
    try run(&e, "store.sort.name", "", "dialog.store.sort.name", .user);
    try t.expect(e.store.view.by_name);
    try run(&e, "store.category.light", "", "dialog.store.cat.light", .user);
    try t.expectEqualStrings("light", e.store.view.category.?);
    try click(&e, "store.close");
    try t.expect(!e.dialogs.modal());
    // The next open is fresh, on the last tab.
    try run(&e, "pdk.panel", "", "", .user);
    try t.expectEqual(.pdk, e.store.view.tab);
    try t.expectEqual(@as(usize, 0), e.store.view.query.len);
}

test "install asks with every grant; cancel installs nothing; allow queues it" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var e = try editor();
    defer e.deinit();
    try click(&e, "view.store");
    e.store.takeDone();
    e.store.items = try listing(arena.allocator(), .no, &.{});
    e.store.list = .index;
    try run(&e, "store.pick", "0", "dialog.store.item.0", .user);
    try t.expectEqualStrings("sizer", e.store.view.pick);
    try t.expectEqualStrings("sizer", e.store.take()[0].page); // its README
    e.store.takeDone();
    // A consent command never runs from the command stream, nor from another node.
    try run(&e, "core.store.install", "", "core.store.install", .stream);
    try t.expect(std.mem.indexOf(u8, e.status(), "needs you") != null);
    try run(&e, "core.store.install", "", "dialog.store.x", .user);
    try t.expectEqualStrings("core.store.install: answers only its own button", e.status());
    try click(&e, "core.store.install");
    try t.expectEqualStrings("core.grants", e.dialogs.shown.?);
    const c = e.store.consent.?;
    try t.expectEqualStrings("Install", c.verb);
    try t.expectEqualStrings("0.5.0", c.version);
    try t.expectEqual(@as(usize, 2), c.rows.len);
    try t.expectEqualStrings("read_project", c.rows[0].word);
    try t.expect(!c.rows[0].new);
    try t.expectEqual(@as(usize, 0), e.store.take().len); // nothing before Allow
    try click(&e, "core.grants.cancel");
    try t.expectEqualStrings("nothing installed", e.status());
    try t.expectEqualStrings("dialog.store", e.dialogs.shown.?);
    try t.expectEqualStrings("sizer", e.store.view.pick); // the view as it was
    e.store.takeDone();
    // The button in its row of the list asks the same, with nothing picked before.
    try run(&e, "store.pick", "", "", .user);
    try run(&e, "core.store.get.sizer", "", "dialog.store.item.0", .user);
    try t.expectEqualStrings("core.store.get: answers only its own button", e.status());
    try click(&e, "core.store.get.sizer");
    try t.expectEqualStrings("sizer", e.store.view.pick);
    e.store.takeDone();
    try click(&e, "core.grants.ok");
    const r = e.store.take()[0].install;
    try t.expectEqualStrings("sizer", r.name);
    try t.expectEqualStrings("0.5.0", r.version);
    try t.expectEqual(@as(usize, 2), r.grant.len);
    try t.expectEqualStrings("read:PDK_ROOT", r.grant[1]);
}

test "an update asks only for the new grants; a rollback asks nothing" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var e = try editor();
    defer e.deinit();
    try click(&e, "view.store");
    e.store.takeDone();
    e.store.items = try listing(arena.allocator(), .{ .store = "0.4.1" }, &.{"read_project"});
    e.store.list = .index;
    try t.expectEqualStrings("0.5.0", e.store.items[0].update.?);
    try run(&e, "store.pick", "sizer", "", .user);
    e.store.takeDone();
    try click(&e, "core.store.update");
    const c = e.store.consent.?;
    try t.expectEqualStrings("Update", c.verb);
    try t.expect(!c.rows[0].new and c.rows[1].new);
    try click(&e, "core.grants.cancel");
    e.store.takeDone();
    const both = [_][]const u8{ "read_project", "read:PDK_ROOT" };
    e.store.items = try listing(arena.allocator(), .{ .store = "0.5.0" }, &both);
    try click(&e, "core.store.rollback");
    try t.expectEqualStrings("0.4.1", e.store.take()[0].install.version); // at once
    e.store.takeDone();
    try click(&e, "core.store.uninstall");
    try t.expectEqualStrings("sizer", e.store.take()[0].uninstall);
}

test "a previewed listing installs nothing" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var e = try editor();
    defer e.deinit();
    try click(&e, "view.store");
    e.store.items = try listing(arena.allocator(), .no, &.{});
    e.store.list = .preview;
    try run(&e, "store.pick", "sizer", "", .user);
    e.store.takeDone();
    try click(&e, "core.store.install");
    try t.expectEqualStrings("sizer: this is a preview: publish the listing first", e.status());
    try t.expect(!e.dialogs.modal() or e.dialogs.open == .store);
}
