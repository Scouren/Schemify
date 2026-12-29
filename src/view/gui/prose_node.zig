//! A `math` or `prose` node of the UI walk: its box, its selection and the colours its classes
//! give, around the blocks `prose.zig` draws.

const std = @import("std");
const assert = std.debug.assert;
const lcgf = @import("lcgf");
const ui = @import("../../entity/ui/ui.zig");
const keyed = @import("keyed.zig");
const look = @import("look.zig");
const overlay = @import("overlay.zig");
const prose = @import("prose.zig");
const scroll = @import("scroll.zig");
const select = @import("select.zig");
const view = @import("ui.zig");

const NodeIx = ui.NodeIx;
const Props = look.Props;
const Walk = view.Walk;

/// A math or prose node: a box with the node's id (so its rect can be found) around its
/// Markdown drawn as blocks (`prose.zig`; a `math` node's value is one display formula), inside
/// its style's frame (`pad`, `bg`, border). One with a command runs it on a click, but text that can
/// be selected on a click on a word that names something.
pub fn node(w: *Walk, i: NodeIx, p: Props) void {
    assert(w.depth > 0);
    const id = view.idOf(w.m.t, i);
    var s = look.sized(look.frame(p), p, view.inOf(w.parent().?));
    s.dir = .y;
    s.cross = .start;
    const name = w.m.t.nodes.items(.id)[i];
    const output = std.mem.eql(u8, w.m.s.get(name), scroll.OUTPUT ++ ".text");
    if (!output) s.gap = @max(s.gap, @round(p.fontPx() * 0.45));
    const n = w.f.open(id, s);
    const r = w.f.lastRect(id);
    const selectable = output or std.mem.startsWith(u8, w.m.s.get(name), "agent.");
    const formula = w.m.t.nodes.items(.kind)[i] == .math;
    const sel: ?*select.Select = if (selectable) &w.ch.select else null;
    if (sel) |x| {
        const key = @as(u64, @backingInt(name)) + 1;
        x.begin(w.f, key, w.f.interact(n, .button), w.ch.focus != .none);
    }
    prose.draw(w.f, .{
        .sel = sel,
        .id = id,
        .src = w.str(i, .value),
        .base = look.text(p, p.color(.fg)),
        .pics = w.ch.pictures,
        .width = @max(r.x1 - r.x0 - s.pad[0] - s.pad[2], 0),
        .height = @max(p.px(.height) - s.pad[1] - s.pad[3], 0),
        .how = if (output) .output else if (formula) .formula else .markdown,
        .good = classColor(w, "chat-plus"),
        .bad = classColor(w, "chat-minus"),
        // Not the consent cards': a theme gives these colours.
        .code = if (selectable) classColor(w, "chat-code") else null,
        .link = if (selectable) classColor(w, "chat-link") else null,
        .verdicts = selectable and std.mem.endsWith(u8, w.m.s.get(name), ".show"),
    }, &w.ch.prose);
    const does = w.m.t.nodes.items(.command)[i] != .none;
    if (sel == null and does) {
        const got = w.f.interact(n, .button);
        overlay.tipTarget(w, i, got);
        if (got.clicked or keyed.pressed(w, i, got)) w.out.push(.{ .command = .{ .node = i } });
    }
    if (sel) |x| {
        x.end(w.f);
        // What an open call shows: a click on a word of it goes to what the word names.
        if (does and x.clicked()) if (x.word()) |said| {
            w.out.push(.{ .command = .{ .node = i, .arg = said } });
        };
    }
    w.f.close();
}

/// The text colour of class `class`; null when the UI has none of that name.
fn classColor(w: *const Walk, class: []const u8) ?lcgf.types.Color {
    const sym = w.m.s.find(class) orelse return null;
    const row = w.m.t.styles.row(sym);
    if (row == ui.NO_STYLE) return null;
    return Props.ofClass(w.m.t, row, .label).color(.fg);
}
