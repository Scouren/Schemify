//! The golden text form of edits, rejects and composed tables, byte for byte the form the oracle
//! prints (tests/fixtures/ui/PROVENANCE): strings quoted with `\\`, `\"` and `\xNN` for control
//! bytes (live ones prefixed `~`), enum words as records spell them, health and reject kinds as
//! Rust names.

const std = @import("std");
const assert = std.debug.assert;
const ui = @import("../ui.zig");
const keymap = @import("../../keymap/keymap.zig");

const Strings = ui.Strings;
const Sym = ui.Sym;
const Edit = ui.Edit;
const UiTables = ui.UiTables;
const Writer = std.Io.Writer;

fn q(w: *Writer, s: *const Strings, sym: Sym) !void {
    if (sym.isLive()) try w.writeByte('~');
    try w.writeByte('"');
    for (s.get(sym)) |b| switch (b) {
        '\\' => try w.writeAll("\\\\"),
        '"' => try w.writeAll("\\\""),
        0...0x1f, 0x7f => try w.print("\\x{x:0>2}", .{b}),
        else => try w.writeByte(b),
    };
    try w.writeByte('"');
}

/// `snake_case` tag → the `CamelCase` variant name.
fn camel(w: *Writer, tag: []const u8) !void {
    assert(tag.len > 0);
    var up = true;
    for (tag) |c| {
        if (c == '_') {
            up = true;
            continue;
        }
        try w.writeByte(if (up) std.ascii.toUpper(c) else c);
        up = false;
    }
}

fn row(w: *Writer, r: u16) !void {
    if (r == ui.NO_NODE) return w.writeByte('-');
    try w.print("{d}", .{r});
}

/// One `reject <line> <Reason>` line per reject.
pub fn rejects(w: *Writer, rej: []const ui.Reject) !void {
    for (rej) |r| {
        try w.print("reject {d} ", .{r.line});
        try camel(w, @tagName(r.reason));
        try w.writeByte('\n');
    }
}

/// One `e …` line.
pub fn edit(w: *Writer, s: *const Strings, e: Edit) !void {
    assert(s.len() > 0);
    const before = w.end;
    try w.writeAll("e ");
    switch (e) {
        .node => |n| {
            try w.writeAll("node ");
            try q(w, s, n.id);
            try w.print(" {s}", .{@tagName(n.kind)});
        },
        .set => |x| {
            try w.writeAll("set ");
            try q(w, s, x.id);
            try w.print(" {s} ", .{@tagName(x.prop)});
            try q(w, s, x.value);
        },
        .parent => |x| {
            try w.writeAll("parent ");
            try q(w, s, x.id);
            try w.writeByte(' ');
            try q(w, s, x.parent);
        },
        .order => |x| {
            try w.writeAll("order ");
            try q(w, s, x.id);
            try w.print(" {d}", .{x.order});
        },
        .remove => |x| {
            try w.writeAll("remove ");
            try q(w, s, x.id);
        },
        else => try editStyleKey(w, s, e),
    }
    try w.writeByte('\n');
    assert(w.end > before);
}

fn editStyleKey(w: *Writer, s: *const Strings, e: Edit) !void {
    assert(s.len() > 0);
    assert(e != .node);
    assert(e != .set);
    switch (e) {
        .style => |x| {
            try w.writeAll("style ");
            try q(w, s, x.selector);
            try w.print(" {s} {d}", .{ @tagName(x.prop), x.value });
        },
        .style_ref => |x| {
            try w.writeAll("styleref ");
            try q(w, s, x.selector);
            try w.print(" {s} ", .{@tagName(x.prop)});
            try q(w, s, x.token);
        },
        .token => |x| {
            try w.writeAll("token ");
            try q(w, s, x.name);
            try w.writeByte(' ');
            try q(w, s, x.value);
        },
        .key => |x| {
            try w.print("key {x:0>8} {d} ", .{ @backingInt(x.chord), @backingInt(x.when) });
            try q(w, s, x.command);
        },
        .pane => |x| {
            try w.writeAll("pane ");
            try q(w, s, x.id);
            try w.writeByte(' ');
            try q(w, s, x.title);
            try w.print(" {s} {d}", .{ @tagName(x.dock), x.size });
        },
        else => unreachable,
    }
}

/// The composed tables, as the oracle's `dump`.
pub fn tables(w: *Writer, s: *const Strings, t: *const UiTables) !void {
    try w.print("strings {d} live {d}\nowners", .{ s.len(), s.liveLen() });
    for (t.owners.items, 0..) |o, i| {
        assert(i < 256);
        try w.writeByte(' ');
        try q(w, s, o);
    }
    try w.writeByte('\n');
    try nodes(w, s, &t.nodes);
    try styles(w, s, &t.styles);
    const k = &t.keymap;
    try w.print("keys {d}\n", .{k.chord.items.len});
    for (k.chord.items, k.when.items, k.command.items) |c, wh, cmd| {
        try w.print("k {x:0>8} {f} {d} ", .{ @backingInt(c), c, @backingInt(wh) });
        const sym: Sym = if (cmd == keymap.Keymap.UNBOUND) .none else @fromBackingInt(cmd);
        try q(w, s, sym);
        try w.writeByte('\n');
    }
    const p = t.panes.rows.slice();
    try w.print("panes {d}\n", .{p.len});
    for (0..p.len) |i| {
        try w.writeAll("p ");
        try q(w, s, p.items(.id)[i]);
        try w.writeByte(' ');
        try q(w, s, p.items(.title)[i]);
        try w.print(" {s} {d}\n", .{ @tagName(p.items(.dock)[i]), p.items(.size)[i] });
    }
    const h = t.health.rows.slice();
    try w.print("health {d}\n", .{h.len});
    for (0..h.len) |i| {
        try w.writeAll("h ");
        try camel(w, @tagName(h.items(.kind)[i]));
        try w.writeByte(' ');
        try q(w, s, h.items(.target)[i]);
        try w.print(" {d} {d}\n", .{ h.items(.by)[i], h.items(.over)[i] });
    }
}

fn nodes(w: *Writer, s: *const Strings, n: *const ui.UiNodes) !void {
    try w.print("nodes {d}\n", .{n.len()});
    const r = n.rows.slice();
    for (0..n.len()) |i| {
        try w.print("n {d} ", .{i});
        try q(w, s, r.items(.id)[i]);
        try w.print(" {s} ", .{@tagName(r.items(.kind)[i])});
        try row(w, r.items(.parent)[i]);
        try w.print(" {d} {d} ", .{ r.items(.end)[i], r.items(.owner)[i] });
        try row(w, r.items(.class)[i]);
        for (std.enums.values(ui.Prop)) |p| {
            const v = n.prop(p)[i];
            if (v == .none) continue;
            try w.print(" {s}=", .{@tagName(p)});
            try q(w, s, v);
        }
        try w.writeByte('\n');
        assert(n.find(r.items(.id)[i]).? == i);
    }
}

fn styles(w: *Writer, s: *const Strings, st: *const ui.UiStyles) !void {
    assert(st.rows.len < ui.NO_STYLE);
    assert(st.default_row == ui.NO_STYLE or st.default_row < st.rows.len);
    try w.print("styles {d} default ", .{st.rows.len});
    try row(w, st.default_row);
    try w.writeByte('\n');
    for (std.enums.values(ui.Kind)) |k| {
        const r = st.kind_row[@backingInt(k)];
        if (r != ui.NO_STYLE) try w.print("kind {s} {d}\n", .{ @tagName(k), r });
    }
    const rows = st.rows.slice();
    for (0..rows.len) |r| {
        const set = rows.items(.set)[r];
        try w.print("s {d} ", .{r});
        try q(w, s, rows.items(.selector)[r]);
        try w.print(" {x:0>8}", .{set});
        for (std.enums.values(ui.StyleProp)) |p| {
            if (set & (@as(u32, 1) << @intCast(@backingInt(p))) == 0) continue;
            try w.print(" {s}={d}", .{ @tagName(p), rows.items(.value)[r][@backingInt(p)] });
        }
        try w.writeByte('\n');
    }
}
