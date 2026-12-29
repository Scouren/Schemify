//! Accept on a text that moved since the agent staged its change: what the person wrote meanwhile
//! is kept. Through the agent's tools, the person's own edits and the chat's buttons.
// tidy: allow-file(missing-assertion) tests: expect* are the checks

const std = @import("std");
const t = std.testing;
const editor = @import("../commands/editor.zig");
const harness = @import("../harness/harness.zig");
const doc = @import("../../entity/doc/doc.zig");
const World = @import("test_staged.zig").World;

const BASE = [_][]const u8{
    "module amp(a, b);", "  // gain", "  analog begin", "    x = 1;", "  end", "endmodule",
};

/// The open cell with a Verilog-A body of `BASE`.
fn start(w: *World) !void {
    try w.init();
    errdefer w.deinit(); // its threads would outlive a test that fails here
    try w.ed().say(""); // that the cell opened
    try mine(w, "insert impl va veriloga\nset_attr schemify 0 default sch\n");
    try mine(w, try record(w, "insert body va", &BASE));
    try w.frame();
}

/// `head` with `lines` under it, as op text.
fn record(w: *World, head: []const u8, lines: []const []const u8) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(w.arena.allocator());
    try out.writer.print("{s}\n", .{head});
    for (lines) |l| try out.writer.print("  | {s}\n", .{l});
    return out.written();
}

/// `BASE` with line `at` as `text`.
fn with(w: *World, at: usize, text: []const u8) ![]const []const u8 {
    const out = try w.arena.allocator().dupe([]const u8, &BASE);
    out[at] = text;
    return out;
}

/// The person's own edit, one undo step.
fn mine(w: *World, ops: []const u8) !void {
    const e = w.ed();
    var reqs: editor.apply.Reqs = .empty;
    defer reqs.deinit(t.allocator);
    const got = try doc.optext.opsFromText(w.arena.allocator(), ops, .shcomp);
    const tx: doc.Transaction = .{ .label = "mine", .ops = got.ok };
    try e.say("");
    try editor.apply.pushReq(e, &reqs, e.session.docs.handle.items[0], .{ .tx = tx });
    _ = try editor.apply.applyReqs(e, &reqs);
    try t.expectEqualStrings("", e.status());
}

/// The agent stages `lines` as the body.
fn stage(w: *World, lines: []const []const u8, label: []const u8) !void {
    var args: std.Io.Writer.Allocating = .init(w.arena.allocator());
    const ops = try record(w, "put body va va", lines);
    const form = .{ .path = "amp.shcomp", .ops = ops, .label = label };
    try std.json.Stringify.value(form, .{}, &args.writer);
    try w.ok("edit.stage", args.written());
}

/// The person's edit through Edit file: the cell's text with `old` as `new`, OK.
fn editFile(w: *World, old: []const u8, new: []const u8) !void {
    const e = w.ed();
    const a = w.arena.allocator();
    const was = try e.project.doc(e.session.docs.handle.items[0]).?.canonical(a);
    const text = try std.mem.replaceOwned(u8, a, was, old, new);
    var reqs: editor.apply.Reqs = .empty;
    defer reqs.deinit(t.allocator);
    const open = "properties.edit_file_danger";
    _ = try editor.dispatch.dispatch(e, &reqs, open, "", open, .user);
    const ok = "dialog.edit_file.ok";
    _ = try editor.dispatch.dispatch(e, &reqs, ok, text, ok, .user);
    _ = try editor.apply.applyReqs(e, &reqs);
}

fn body(w: *World) ![]const u8 {
    const d = w.ed().project.doc(w.ed().session.docs.handle.items[0]).?;
    return editor.cell_ops.bodyText(w.arena.allocator(), d, "va");
}

fn waiting(w: *World) usize {
    const e = w.ed();
    return doc.requests.stages(&e.project, e.session.docs.handle.items[0]).len;
}

/// The click on the card's button for all its changes.
fn accept(w: *World) !void {
    const c = for (w.chat().pane.cards.items) |c| {
        if (c.state == .open and c.file == null) break c;
    } else return error.NoCard;
    const name = .{ c.doc[0], c.doc[1], c.hash, c.stages.len };
    const a = w.arena.allocator();
    try w.click(.agent_approve, try std.fmt.allocPrint(a, "s{d}_{d}_{x:0>16}_{d}", name));
}

test "Accept keeps the lines the person changed since a body was staged" {
    var w: World = undefined;
    try start(&w);
    defer w.deinit();
    try stage(&w, try with(&w, 3, "    x = 2;"), "theirs");
    try w.frame();
    try mine(&w, try record(&w, "put body va va", try with(&w, 1, "  // gain, mine")));
    try w.frame();
    try accept(&w);
    try t.expectEqual(@as(usize, 0), waiting(&w));
    const got = try body(&w);
    try t.expect(std.mem.indexOf(u8, got, "x = 2;") != null);
    try t.expect(std.mem.indexOf(u8, got, "gain, mine") != null);
    try t.expect(std.mem.indexOf(u8, w.chat().notice.items, "your own changes of body va") != null);
    try t.expect(std.mem.indexOf(u8, w.chat().h.told.items, "merged with lines") != null);
}

test "the design alone taken back: the question shuts, and the cards say so" {
    var w: World = undefined;
    try start(&w);
    defer w.deinit();
    const c = w.chat();
    _ = try c.conv.rows.push(t.allocator, .user, .ok, "size it", "");
    try w.frame(); // which takes the checkpoint of that message
    try stage(&w, try with(&w, 3, "    x = 2;"), "theirs");
    try w.ok("file.stage", "{\"path\":\"a.py\",\"text\":\"x = 1\\n\",\"label\":\"gen\"}");
    try w.frame();
    try accept(&w);
    try w.click(.agent_approve, try w.mark());
    try t.expect(w.file("a.py") != null);
    for (c.pane.cards.items) |x| try t.expectEqual(.accepted, x.state);
    try w.click(.agent_edit, "0");
    try t.expect(w.drawn("node core.agent.restore.0 button\n"));
    try w.click(.agent_restore, "0");
    try t.expect(c.pane.back == null and w.file("a.py") == null);
    try t.expect(std.mem.indexOf(u8, try body(&w), "x = 1;") != null);
    try t.expectEqual(2, c.pane.cards.items.len);
    for (c.pane.cards.items) |x| try t.expectEqual(.undone, x.state);
    try t.expect(w.drawn("label \"Taken back\"") and !w.drawn("label \"Accepted\""));
}

test "lines both changed: Accept refuses once, says where, and tells the agent" {
    var w: World = undefined;
    try start(&w);
    defer w.deinit();
    try stage(&w, try with(&w, 3, "    x = 2;"), "theirs");
    try w.frame();
    const both = try with(&w, 3, "    x = mine;");
    try mine(&w, try record(&w, "put body va va", both));
    try w.frame();
    const old = w.chat().pane.cards.items[0].hash;
    try accept(&w);
    try t.expectEqual(@as(usize, 1), waiting(&w));
    try t.expect(std.mem.indexOf(u8, try body(&w), "x = mine;") != null);
    try t.expect(std.mem.indexOf(u8, w.chat().notice.items, "the same lines of body va") != null);
    try t.expect(std.mem.indexOf(u8, w.chat().h.told.items, "was not accepted") != null);
    try t.expect(w.chat().pane.cards.items[0].hash != old); // another button
    // Told to read it again, the agent reads the person's line, not its own over it.
    const now = try w.call("doc.read", "{\"path\":\"amp.shcomp\"}");
    try t.expect(std.mem.indexOf(u8, now.done, "x = mine;") != null);
    const ops = try record(&w, "put body va va", try with(&w, 3, "    x = 3;"));
    var args: std.Io.Writer.Allocating = .init(w.arena.allocator());
    const more = .{ .path = "amp.shcomp", .ops = ops, .label = "more" };
    try std.json.Stringify.value(more, .{}, &args.writer);
    const stuck = try w.call("edit.stage", args.written());
    try t.expect(std.mem.indexOf(u8, stuck.err, "no longer apply") != null);
    try accept(&w); // asked once: now it is what the person wants
    try t.expectEqual(@as(usize, 0), waiting(&w));
    try t.expect(std.mem.indexOf(u8, try body(&w), "x = 2;") != null);
}

test "the person's change through Edit file is kept, and asked about where both changed" {
    var w: World = undefined;
    try start(&w);
    defer w.deinit();
    try stage(&w, try with(&w, 3, "    x = 2;"), "theirs");
    try w.frame();
    try editFile(&w, BASE[1], "  // mine");
    try editFile(&w, BASE[3], "    x = mine;");
    try w.frame();
    const yours = try body(&w);
    try accept(&w);
    try t.expectEqualStrings(yours, try body(&w));
    try t.expectEqual(@as(usize, 1), waiting(&w));
    try accept(&w); // it takes the line both changed, and no other
    const got = try body(&w);
    try t.expect(std.mem.indexOf(u8, got, "    x = 2;") != null);
    try t.expect(std.mem.indexOf(u8, got, "  // mine") != null);
}

test "a block or file written from an old read is refused to the agent" {
    var w: World = undefined;
    try start(&w);
    defer w.deinit();
    const read = "{\"path\":\"amp.shcomp\"}";
    try w.ok("doc.read", read);
    try mine(&w, "set_attr inst m00001 w 3u\n"); // no block: what it read stands
    try stage(&w, try with(&w, 3, "    x = 2;"), "one");
    try stage(&w, try with(&w, 3, "    x = 3;"), "two"); // it knows its own change
    try mine(&w, try record(&w, "put body va va", try with(&w, 1, "  // mine")));
    const ops = try record(&w, "put body va va", try with(&w, 3, "    x = 4;"));
    var args: std.Io.Writer.Allocating = .init(w.arena.allocator());
    const three = .{ .path = "amp.shcomp", .ops = ops, .label = "three" };
    try std.json.Stringify.value(three, .{}, &args.writer);
    const no = try w.call("edit.stage", args.written());
    try t.expect(std.mem.indexOf(u8, no.err, "since it was read") != null);
    try t.expectEqual(@as(usize, 2), waiting(&w));
    try w.ok("doc.read", read);
    try w.ok("edit.stage", args.written());
    // The same for a file.
    const file = "{\"path\":\"m.va\",\"text\":\"theirs\\n\",\"label\":\"f\"}";
    try w.ok("file.stage", file); // new
    try w.tmp.dir.writeFile(t.io, .{ .sub_path = "m.va", .data = "one\n" });
    try w.ok("doc.read", "{\"path\":\"m.va\"}");
    try w.tmp.dir.writeFile(t.io, .{ .sub_path = "m.va", .data = "mine\n" });
    const late = try w.call("file.stage", file);
    try t.expect(std.mem.indexOf(u8, late.err, "since it was read") != null);
}

test "a model or script that changed since it was shown is not written; shown again, it is" {
    for ([_][]const u8{ "m.va", "run.py" }) |name| {
        var w: World = undefined;
        try w.init();
        defer w.deinit();
        try w.tmp.dir.writeFile(t.io, .{ .sub_path = name, .data = "one\ntwo\nthree\n" });
        var args: std.Io.Writer.Allocating = .init(w.arena.allocator());
        const form = .{ .path = name, .text = "one\ntwo\n3\n", .label = "theirs" };
        try std.json.Stringify.value(form, .{}, &args.writer);
        try w.ok("file.stage", args.written());
        try w.frame();
        try w.tmp.dir.writeFile(t.io, .{ .sub_path = name, .data = "mine\ntwo\nthree\n" });
        try w.click(.agent_approve, try w.mark());
        try t.expectEqualStrings("mine\ntwo\nthree\n", w.file(name).?);
        try t.expectEqual(@as(usize, 1), w.chat().h.files.items.len);
        const said = w.chat().notice.items;
        try t.expect(std.mem.indexOf(u8, said, "it changed since it was shown") != null);
        try w.click(.agent_accept_all, "");
        try t.expectEqualStrings("one\ntwo\n3\n", w.file(name).?);
    }
}
