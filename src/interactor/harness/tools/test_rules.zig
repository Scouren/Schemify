//! The rules files reach the gate: each layer's precedence, a project file that may only tighten,
//! the site policy's `agent off`, and a deny rule refusing a call before any executor. Calls go
//! through the real door (`Harness.call`).
// tidy: allow-file(missing-assertion) tests: expect* are the checks
// tidy: allow-file(allocation-in-loop, missing-reserve) test fixtures

const std = @import("std");
const t = std.testing;
const call = @import("call.zig");
const rules = @import("rules.zig");
const session = @import("../eval/session.zig");

/// A leaves row whose executor needs a gateway link the test has none of: past the gate it
/// answers with its own error, never "denied".
const ROW = "ui.screenshot";
const ARGS = "{}";

/// What `ROW` answers under the files written: "ask" (the unattended no), "allow" (it
/// reached the executor), "deny" (a rule refused it). `org` is the site policy's text.
fn verdict(org: []const u8, project: []const u8, user: []const u8) ![]const u8 {
    var w: session.World = undefined;
    try w.init();
    defer w.deinit();
    const a = w.arena.allocator();
    try w.write("site/policy", org);
    if (project.len > 0) try w.write(rules.PROJECT, project);
    if (user.len > 0) try w.write("state/" ++ rules.USER, user);
    const state = try std.fs.path.join(a, &.{ w.root, "state" });
    const org_path = try std.fs.path.join(a, &.{ w.root, "site/policy" });
    var notes: std.ArrayList([]const u8) = .empty;
    const pol = try rules.load(t.io, a, w.root, state, org_path, &notes);
    var h = call.Harness.init(t.allocator, .{
        .root = w.root,
        .ctx = &w.ctx,
        .unattended = .no,
    }, pol);
    defer h.deinit();
    const r = try h.call(a, ROW, ARGS);
    const text = r.err;
    if (std.mem.startsWith(u8, text, "denied by you")) return "ask";
    // Anything else past the gate came from the executor (here: no window).
    return if (std.mem.startsWith(u8, text, "denied")) "deny" else "allow";
}

test "rules files: the default asks; each layer's line decides, the strongest wins" {
    try t.expectEqualStrings("ask", try verdict("", "", ""));
    // The person's allow; their deny.
    try t.expectEqualStrings("allow", try verdict("", "", "allow ui.screenshot\n"));
    try t.expectEqualStrings("deny", try verdict("", "", "# mine\ndeny ui.*\n"));
    // The project may only tighten: its allow is inert, its deny holds over the person's allow.
    try t.expectEqualStrings("ask", try verdict("", "allow ui.screenshot\n", ""));
    try t.expectEqualStrings("deny", try verdict("", "deny ui.screenshot\n", "allow ui.screenshot\n"));
    // The site's `agent deny` holds over the person's allow; `agent off` over everything.
    const site = "agent deny ui.screenshot\n";
    try t.expectEqualStrings("deny", try verdict(site, "", "allow ui.screenshot\n"));
    try t.expectEqualStrings("deny", try verdict("agent off\n", "", "allow ui.screenshot\n"));
    // A rule for another tool changes nothing.
    try t.expectEqualStrings("ask", try verdict("", "", "allow web.fetch\n"));
}

test "rules files: org_allows follows `agent off`; a bad line is noted and inert" {
    var w: session.World = undefined;
    try w.init();
    defer w.deinit();
    const a = w.arena.allocator();
    try w.write("site/policy", "gateway https://x.example\nagent off\n");
    try w.write(rules.PROJECT, "deny\nmaybe ui.screenshot\n");
    const org_path = try std.fs.path.join(a, &.{ w.root, "site/policy" });
    var notes: std.ArrayList([]const u8) = .empty;
    const pol = try rules.load(t.io, a, w.root, "", org_path, &notes);
    try t.expect(!rules.orgAllows(&pol));
    try t.expectEqual(@as(usize, 1), notes.items.len);
    try t.expect(session.has(notes.items[0], "tools.rules:1:"));
    var none: std.ArrayList([]const u8) = .empty;
    const open = try rules.load(t.io, a, w.root, "", "/nonexistent/policy", &none);
    try t.expect(rules.orgAllows(&open));
}
