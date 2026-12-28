//! What a staged change of a document does, as its card's lines, and the way from them to the
//! canvas: `lines` (the preview's diff in words), `show` (a click on a line: the change under
//! review, its object selected and in view), `go` (a click on a name a tool's row shows: the
//! object of that name selected). They change the view and the selection, never a document.
//! Allocation failure is the only error; the rest is said in the status line.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const editor = @import("../commands/editor.zig");
const harness = @import("../harness/harness.zig");
const doc = @import("../../entity/doc/doc.zig");
const Chat = @import("chat.zig").Chat;
const staged = @import("staged.zig");

const Editor = editor.Editor;
const DocDiff = doc.docdiff.DocDiff;
const DocHandle = doc.open.DocHandle;

/// Objects a card lists; the others are counted.
const LINES_MAX = 24;
/// Single steps a card lists.
const STEPS_MAX = 32;
/// Values of one object a line names, and bytes of a value.
const PROPS_MAX = 4;
const VALUE_MAX = 40;
/// Bytes of a name a click may look for.
pub const NAME_MAX = 64;

/// A card's lines (`chat.pane.Card.lines`), how many objects they leave out, and whether one of
/// those is part of the circuit.
pub const Lines = struct { text: []u8 = &.{}, more: u32 = 0, cut: bool = false };

/// What document `h` becomes with stage `id` (and those it stands on), in words, in the frame's
/// arena; none when it applies no more.
pub fn lines(e: *Editor, h: DocHandle, id: u16) Allocator.Error!Lines {
    const a = e.frame.allocator();
    var got = switch (try e.project.previewDiff(e.gpa, a, h, id)) {
        .ok => |x| x,
        .err => return .{ .cut = true },
    };
    defer got.doc.deinit(e.gpa);
    defer got.diff.deinit(e.gpa);
    return said(a, &got.diff);
}

fn said(a: Allocator, d: *const DocDiff) Allocator.Error!Lines {
    var out: std.ArrayList(u8) = .empty;
    var n: u32 = 0;
    var more: u32 = 0;
    var whole = true;
    for (0..d.len()) |i| {
        if (!electrical(d.kind[i])) continue;
        if (n == LINES_MAX) {
            more += 1;
            continue;
        }
        // tidy: allow(allocation-in-loop) the frame's arena, once for each card
        whole = try line(a, &out, d, i) and whole;
        n += 1;
    }
    const cut = more > 0 or !whole;
    // A redraw alone: what moved is for Review to show.
    if (n == 0) more = @intCast(d.len());
    assert(n <= LINES_MAX);
    return .{ .text = out.items, .more = more, .cut = cut };
}

/// The single steps of stack `ids` of `h` (`chat.pane.Card.steps`): each stage's label and what it
/// changes of the document with the ones before it.
pub fn steps(e: *Editor, h: DocHandle, ids: []const u16) Allocator.Error![]u8 {
    assert(ids.len > 0);
    const a = e.frame.allocator();
    var out: std.ArrayList(u8) = .empty;
    const now_doc = e.project.doc(h) orelse return out.items;
    var before = try now_doc.clone(e.gpa, e.project.origins.take());
    defer before.deinit(e.gpa);
    for (ids[0..@min(ids.len, STEPS_MAX)]) |id| {
        const s = for (doc.requests.stages(&e.project, h)) |*s| {
            if (s.id == id) break s;
        } else break;
        // tidy: allow(allocation-in-loop) the frame's arena, when the person looks at the steps
        try out.print(a, "S{d} ", .{id});
        try word(a, &out, trimMark(s.label));
        try out.append(a, '\n');
        const now = switch (try e.project.preview(e.gpa, a, h, id)) {
            .ok => |x| x,
            .err => break,
        };
        var d = DocDiff.of(e.gpa, &before, &now) catch |err| {
            var x = now;
            x.deinit(e.gpa);
            return err;
        };
        defer d.deinit(e.gpa);
        before.deinit(e.gpa);
        before = now;
        const what = try said(a, &d);
        try out.appendSlice(a, what.text);
        if (what.more > 0) try out.print(a, "0 > {d} more\n", .{what.more});
    }
    return out.items;
}

/// A stage's label without the agent's mark.
pub fn trimMark(label: []const u8) []const u8 {
    const mark = harness.checkpoint.AGENT_MARK;
    return if (std.mem.endsWith(u8, label, mark)) label[0 .. label.len - mark.len] else label;
}

/// Whether a record of kind `k` is part of the circuit, not of its drawing.
fn electrical(k: @FieldType(doc.Target, "kind")) bool {
    return switch (k) {
        .wire, .line, .rect, .arc, .circle, .poly, .stext, .text, .shape, .header => false,
        else => true,
    };
}

/// Row `i` of `d` as a line; whether all that changes of it is in the line.
fn line(a: Allocator, out: *std.ArrayList(u8), d: *const DocDiff, i: usize) !bool {
    assert(i < d.len());
    const sign: u8 = switch (d.change[i]) {
        .added => '+',
        .removed => '-',
        .modified => '~',
        .moved => '>',
    };
    try out.print(a, "{d} {c} ", .{ i, sign });
    try word(a, out, editor.visual_cmd.text.name(d, i));
    if (d.kind[i] != .inst) try out.print(a, " ({t})", .{d.kind[i]});
    const props = d.props(i);
    for (props[0..@min(props.len, PROPS_MAX)], 0..) |p, k| {
        try out.appendSlice(a, if (k == 0) "  " else ", ");
        try word(a, out, p.name);
        try out.append(a, ' ');
        try word(a, out, p.old);
        try out.appendSlice(a, " -> ");
        try word(a, out, p.new);
    }
    if (props.len > PROPS_MAX) try out.print(a, ", +{d}", .{props.len - PROPS_MAX});
    try out.append(a, '\n');
    for (props) |p| if (p.old.len > VALUE_MAX or p.new.len > VALUE_MAX) return false;
    return props.len <= PROPS_MAX;
}

/// A value on one line, nothing in it hidden, at most `VALUE_MAX` bytes of it; `-` for none.
fn word(a: Allocator, out: *std.ArrayList(u8), v: []const u8) Allocator.Error!void {
    if (v.len == 0) return out.appendSlice(a, "-");
    var n = @min(v.len, VALUE_MAX);
    while (n > 0 and n < v.len and v[n] & 0xc0 == 0x80) n -= 1;
    const from = out.items.len;
    try out.appendSlice(a, try staged.visible(a, v[0..n]));
    for (out.items[from..]) |*c| if (c.* == '\n' or c.* == '\t') {
        c.* = ' ';
    };
    if (n < v.len) try out.appendSlice(a, "…");
}

/// `<card>_<row>`: that open card's change on the canvas, its object selected.
pub fn show(c: *Chat, e: *Editor, arg: []const u8) !void {
    const k, const row = std.mem.cutScalar(u8, arg, '_') orelse return;
    const at = std.fmt.parseInt(u32, k, 10) catch return;
    _ = std.fmt.parseInt(u32, row, 10) catch return;
    if (at >= c.pane.cards.items.len) return;
    const card = c.pane.cards.items[at];
    if (card.state != .open or card.file != null) return;
    var buf: [48]u8 = undefined;
    const name = .{ card.doc[0], card.doc[1], card.stage };
    const stage = try std.fmt.bufPrint(&buf, "d{d}_{d}_{d}", name);
    _ = try editor.visual_cmd.showStaged(e, stage);
    // The diff of the stage just picked is built now, not at the next frame: the row is in it.
    try editor.visual_cmd.track(e);
    _ = try editor.visual_cmd.run(e, &c.reqs, .diff_jump, row);
    assert(c.reqs.items.len == 0); // a jump asks for no edit
}

/// `<row> <word>`: what `word`, clicked in row `row` of the shown conversation, names, selected
/// and in view: a device (`M1`, `X1/M1`, `M1.g`) or a net, in the cell the row is about when that
/// is open, else on the sheet shown.
// ponytail: a path's leaf is looked for on the sheet shown, then in each open document, not
// down the path's own instances; walk the hierarchy when two open cells share a name.
pub fn go(c: *Chat, e: *Editor, arg: []const u8) !void {
    const k, const name = std.mem.cutScalar(u8, arg, ' ') orelse return;
    const row = std.fmt.parseInt(u32, k, 10) catch return;
    const v = &c.conv;
    if (row >= v.rows.len() or name.len == 0 or name.len > NAME_MAX) return;
    const a = e.frame.allocator();
    const about = v.rows.showOf(row).target;
    if (std.mem.endsWith(u8, about, ".shcomp")) {
        const abs = try std.fs.path.join(a, &.{ c.setup.root, about });
        if (e.session.docs.handleOf(&e.project, abs)) |h| if (try select(e, h, name)) return;
    }
    if (e.active()) |x| if (try select(e, x[0], name)) return;
    if (std.mem.indexOfScalar(u8, name, '/') != null) for (e.session.docs.handle.items) |h| {
        if (try select(e, h, name)) return;
    };
    try e.sayf("nothing named {s} on this sheet", .{try staged.visible(a, name)});
}

/// Selects what `name` names in document `h`, its tab shown; false when it names nothing there.
fn select(e: *Editor, h: DocHandle, name: []const u8) !bool {
    const a = e.frame.allocator();
    const d = e.project.doc(h) orelse return false;
    const id = try find(a, d, name) orelse return false;
    const here = if (e.active()) |x| x[0].eql(h) else false;
    if (!here) try editor.opening.showOpened(e, h);
    const pick: editor.ui_port.Pick = switch (id) {
        .object => |text| .{ .ids = &.{text}, .zoom = true },
        .net => |net| .{ .net = net, .zoom = true },
    };
    const got = try editor.ui_port.selectSet(e, a, pick);
    if (got == .err) try e.say(got.err);
    e.flags.ui_stale = true;
    return true;
}

const Found = union(enum) { object: []const u8, net: []const u8 };

/// The object or net of `d` that `name` names, with the path before it and the pin after it
/// taken off when the whole names nothing.
fn find(a: Allocator, d: *const doc.Document, name: []const u8) Allocator.Error!?Found {
    var tries: [3][]const u8 = undefined;
    tries[0] = std.mem.trim(u8, name, ".:/");
    const leaf = std.mem.lastIndexOfAny(u8, tries[0], "/");
    tries[1] = if (leaf) |i| tries[0][i + 1 ..] else tries[0];
    tries[2] = std.mem.sliceTo(tries[1], '.');
    assert(tries[2].len <= name.len);
    for (tries) |x| {
        if (x.len == 0) continue;
        const rows = d.instances.slice();
        for (rows.items(.id), rows.items(.name)) |id, n| {
            var buf: [13]u8 = undefined;
            const text = id.str(&d.strings, &buf);
            const named = std.ascii.eqlIgnoreCase(d.strings.get(n), x);
            // tidy: allow(allocation-in-loop) the one match
            if (named or std.mem.eql(u8, text, x)) return .{ .object = try a.dupe(u8, text) };
        }
    }
    for (tries) |x| {
        if (x.len == 0) continue;
        const q: editor.shell.Query = .{ .field = "net", .value = x, .exact = true };
        // tidy: allow(allocation-in-loop) three tries at most
        if ((try editor.shell.find(a, d, q)).len > 0) return .{ .net = x };
    }
    return null;
}
