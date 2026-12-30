//! Composition: last wins with
//! health rows, immediate-mode recomposition, live strings that do not grow the table, `patchLast`
//! equal to `compose`, keymap contexts and layered unbinding.

const std = @import("std");
const assert = std.debug.assert;
const t = std.testing;
const ui = @import("../ui.zig");
const keymap = @import("../../keymap/keymap.zig");
const common = @import("common.zig");

const Strings = ui.Strings;
const Sym = ui.Sym;
const Contribution = ui.Contribution;
const UiTables = ui.UiTables;
const Reject = ui.Reject;
const Fixture = common.Fixture;
const Chord = keymap.Chord;
const When = keymap.When;
const gpa = t.allocator;

fn chord(c: []const u8) Chord {
    return Chord.parse(c) orelse std.debug.panic("chord {s}", .{c});
}

fn lookup(tb: *const UiTables, c: []const u8) ?Sym {
    const raw = tb.keymap.lookup(chord(c)) orelse return null;
    return @fromBackingInt(raw);
}

fn lookupIn(tb: *const UiTables, s: *const Strings, c: []const u8, mask: u32) []const u8 {
    const raw = tb.keymap.lookupIn(chord(c), mask) orelse return "";
    return s.get(@fromBackingInt(raw));
}

test "default ui composes without health rows" {
    var f = try Fixture.init(gpa, &.{});
    defer f.deinit(gpa);
    try t.expectEqual(0, f.tables.health.rows.len);
    const n = &f.tables.nodes;
    try t.expect(n.len() > 300);
    const parent = n.items(.parent);
    const end = n.items(.end);
    for (0..n.len()) |i| {
        const p = parent[i];
        try t.expect(p == ui.NO_NODE or p < i);
        try t.expect(end[i] > i and end[i] <= n.len());
        if (p != ui.NO_NODE) try t.expect(end[i] <= end[p]);
    }
    const want = [_][]const u8{
        "File",      "Edit",       "Options", "View", "Properties", "Layers",  "Tools",    "Symbol",
        "Highlight", "Simulation", "Waves",   "Help", "-",          "Netlist", "Simulate",
        "", "", // the room before the project's name, and the name
    };
    const bar = f.node("menubar");
    var c = bar + 1;
    var k: usize = 0;
    while (c < end[bar]) : (c = n.next(c)) {
        try t.expectEqualStrings(want[k], f.text(.label, c));
        k += 1;
    }
    try t.expectEqual(want.len, k);
    try t.expectEqual(f.sym("file.save"), lookup(&f.tables, "Ctrl+S").?);
    try t.expectEqual(f.sym("view.zoom_in"), lookup(&f.tables, "shift+z").?);
    try t.expectEqual(f.sym("options.draw_grid"), lookup(&f.tables, "%").?);
}

test "plugins override last wins with health report" {
    const p1 = "set file.save label \"Save!\"\nremove menu.help\nnode tools.count_nets item\n" ++
        "  parent menu.tools\n  label \"Count nets\"\n  command count_nets.run\n  order -1\n" ++
        "style item\n  pad 9\nkey Ctrl+S count_nets.run\nset ghost label x\nnode stray item\n" ++
        "  parent nowhere\n";
    const p2 = "set file.save label \"Save!!\"\n";
    var f = try Fixture.init(gpa, &.{ p1, p2 });
    defer f.deinit(gpa);
    const H = struct { ui.HealthKind, []const u8, u8, u8 };
    const want = [_]H{
        .{ .prop_overridden, "file.save", 1, 0 },
        .{ .node_removed, "menu.help", 1, 0 },
        .{ .style_overridden, "item", 1, 0 },
        .{ .key_overridden, "file.save", 1, 0 },
        .{ .unknown_target, "ghost", 1, 1 },
        .{ .prop_overridden, "file.save", 2, 0 },
        .{ .orphaned, "stray", 1, 1 },
    };
    const h = f.tables.health.rows.slice();
    try t.expectEqual(want.len, h.len);
    for (want, 0..) |w, i| {
        try t.expectEqual(w[0], h.items(.kind)[i]);
        try t.expectEqualStrings(w[1], f.strings.get(h.items(.target)[i]));
        try t.expectEqual(w[2], h.items(.by)[i]);
        try t.expectEqual(w[3], h.items(.over)[i]);
    }
    const n = &f.tables.nodes;
    try t.expectEqualStrings("Save!!", f.text(.label, f.node("file.save"))); // last wins
    try t.expectEqual(null, n.find(f.sym("menu.help"))); // subtree removed
    try t.expectEqual(null, n.find(f.sym("help.about")));
    const first_tool = f.node("menu.tools") + 1; // order -1 sorts first
    try t.expectEqual(f.sym("tools.count_nets"), n.items(.id)[first_tool]);
    try t.expectEqual(f.sym("count_nets.run"), lookup(&f.tables, "Ctrl+S").?);
    try t.expectEqual(1, n.items(.owner)[f.node("tools.count_nets")]);
}

test "recomposition is immediate mode" {
    var with = try Fixture.init(gpa, &.{"remove menu.file\n"});
    defer with.deinit(gpa);
    try t.expectEqual(null, with.tables.nodes.find(with.sym("file.save")));
    var without = try Fixture.init(gpa, &.{});
    defer without.deinit(gpa);
    try t.expect(without.tables.nodes.find(without.sym("file.save")) != null);
}

/// Parses `text` live as the fixture's one (state) plugin and recomposes.
fn live(f: *Fixture, text: []const u8, out: *Contribution) !void {
    var rej: std.ArrayList(Reject) = .empty;
    defer rej.deinit(gpa);
    try ui.records.parseLive(gpa, &f.strings, text, out, &rej);
    try t.expectEqual(0, rej.items.len);
}

test "state text that changes every frame does not grow strings" {
    var f = try Fixture.init(gpa, &.{});
    defer f.deinit(gpa);
    try f.names.append(gpa, try f.strings.intern(gpa, "app.state"));
    try f.plugins.append(gpa, .{});
    const len = f.strings.len();
    var buf: [128]u8 = undefined;
    for (0..2000) |i| {
        const text = try std.fmt.bufPrint(&buf, "set status.msg label \"mouse = {d} {d}\"\n" ++
            "set tab.0 label top.shcomp\n", .{ i, i * 7 });
        var c: Contribution = .{};
        try live(&f, text, &c);
        f.plugins.items[0].deinit(gpa);
        f.plugins.items[0] = c;
        try f.recompose(gpa);
        const label = f.tables.nodes.prop(.label)[f.node("status.msg")];
        try t.expect(label.isLive());
        var want: [64]u8 = undefined;
        const w = try std.fmt.bufPrint(&want, "mouse = {d} {d}", .{ i, i * 7 });
        try t.expectEqualStrings(w, f.strings.get(label));
        try t.expectEqual(2, f.strings.liveLen()); // one generation: the message and the tab
    }
    try t.expectEqual(len, f.strings.len()); // the permanent table did not grow
    for (0..10) |i| {
        const text = try std.fmt.bufPrint(&buf, "set status.msg label \"mouse = {d} {d}\"\n" ++
            "set tab.0 label top.shcomp\n", .{ 5000 + i, (5000 + i) * 7 });
        var c = try common.parseClean(gpa, &f.strings, text);
        c.deinit(gpa);
    }
    // Permanent parsing grows per new text: ten messages and the tab.
    try t.expectEqual(len + 11, f.strings.len());
}

/// Every column a frame reads of two composed tables, compared.
fn sameTables(a: *const UiTables, b: *const UiTables) bool {
    const n = &a.nodes;
    const m = &b.nodes;
    if (n.len() != m.len()) return false;
    inline for (.{ .id, .kind, .parent, .end, .owner, .class }) |field| {
        const T = @FieldType(ui.tables.Node, @tagName(field));
        if (!std.mem.eql(T, n.items(field), m.items(field))) return false;
    }
    for (std.enums.values(ui.Prop)) |p| if (!std.mem.eql(Sym, n.prop(p), m.prop(p))) return false;
    for (n.items(.id)) |id| if (n.find(id) != m.find(id)) return false;
    const ha = a.health.rows.slice();
    const hb = b.health.rows.slice();
    if (ha.len != hb.len) return false;
    if (!std.mem.eql(ui.HealthKind, ha.items(.kind), hb.items(.kind))) return false;
    if (!std.mem.eql(Sym, ha.items(.target), hb.items(.target))) return false;
    if (!std.mem.eql(u8, ha.items(.by), hb.items(.by))) return false;
    if (!std.mem.eql(u8, ha.items(.over), hb.items(.over))) return false;
    if (!std.mem.eql(Chord, a.keymap.chord.items, b.keymap.chord.items)) return false;
    if (!std.mem.eql(u32, a.keymap.command.items, b.keymap.command.items)) return false;
    return std.mem.eql(Sym, a.owners.items, b.owners.items);
}

fn stateText(buf: []u8, i: u32, title: []const u8) ![]const u8 {
    return std.fmt.bufPrint(buf, "set tab.0 label {s}\nnode row.x label\n  parent status\n" ++
        "  label \"r{d}\"\nset status.msg label \"mouse = {d} {d}\"\n" ++
        "set nosuch.node label v{d}\n" ++
        "set status.msg label \"last {d}\"\n", .{ title, i % 3, i, i * 7, i, i % 5 });
}

fn composeWith(f: *Fixture, c: *const Contribution) !UiTables {
    const plugins = [_]ui.Plugin{.{ .name = f.names.items[0], .contribution = c }};
    return ui.compose(gpa, &f.strings, &f.base, &plugins, false);
}

test "patch last equals compose" {
    var f = try Fixture.init(gpa, &.{});
    defer f.deinit(gpa);
    try f.names.append(gpa, try f.strings.intern(gpa, "app.state"));
    var buf: [512]u8 = undefined;
    var old: Contribution = .{};
    defer old.deinit(gpa);
    try live(&f, try stateText(&buf, 0, "a"), &old);
    var tables = try composeWith(&f, &old);
    defer tables.deinit(gpa);
    var patched: usize = 0;
    for (1..300) |i| {
        const titles = [_][]const u8{ "a", "b.shcomp", "c*" };
        var new: Contribution = .{};
        try live(&f, try stateText(&buf, @intCast(i), titles[i % 3]), &new);
        try t.expect(ui.patchLast(&tables, &old, &new)); // values only
        var full = try composeWith(&f, &new);
        defer full.deinit(gpa);
        try t.expect(sameTables(&tables, &full)); // patched == composed
        if (!old.eql(&new)) patched += 1;
        old.deinit(gpa);
        old = new;
    }
    try t.expect(patched > 250);
    try refusals(&f);
}

/// Negative space: each pair is refused and changes nothing.
fn refusals(f: *Fixture) !void {
    var a: [512]u8 = undefined;
    const s1 = try stateText(&a, 1, "a");
    var pairs: [5][2][]const u8 = undefined;
    var bufs: [5][2][600]u8 = undefined;
    const set_at = std.mem.indexOf(u8, s1, "set nosuch.node").?;
    const last_at = std.mem.indexOf(u8, s1, "set status.msg label \"last 1\"").?;
    const extra = "{s}node extra label\n  parent status\n";
    pairs[0] = .{ s1, try std.fmt.bufPrint(&bufs[0][1], extra, .{s1}) };
    pairs[1] = .{ s1, try std.fmt.bufPrint(&bufs[1][1], "{s}set status.grid{s}", .{
        s1[0..set_at], s1[set_at + "set nosuch.node".len ..],
    }) };
    pairs[2] = .{ s1, try std.fmt.bufPrint(&bufs[2][1], "set tab.0 style a{s}", .{
        s1["set tab.0 label a".len..],
    }) };
    pairs[3] = .{ s1, try std.fmt.bufPrint(&bufs[3][1], "{s}node status.msg label{s}", .{
        s1[0..last_at], s1[last_at + "set status.msg label \"last 1\"".len ..],
    }) };
    const re = "set row.y label v{d}\nnode row.y label\n  parent status\n";
    pairs[4] = .{
        try std.fmt.bufPrint(&bufs[4][0], re, .{1}),
        try std.fmt.bufPrint(&bufs[4][1], re, .{2}),
    };
    for (pairs) |pair| {
        var old: Contribution = .{};
        defer old.deinit(gpa);
        var rej: std.ArrayList(Reject) = .empty;
        defer rej.deinit(gpa);
        try ui.records.parseLive(gpa, &f.strings, pair[0], &old, &rej);
        var before = try composeWith(f, &old);
        defer before.deinit(gpa);
        var new: Contribution = .{};
        defer new.deinit(gpa);
        rej.clearRetainingCapacity();
        try ui.records.parseLive(gpa, &f.strings, pair[1], &new, &rej);
        var tb = try composeWith(f, &old);
        defer tb.deinit(gpa);
        try t.expect(!ui.patchLast(&tb, &old, &new));
        try t.expect(sameTables(&tb, &before)); // a refusal changes nothing
    }
}

/// Composes `layers` in order (the first is the base, the rest `layer1`, …).
fn layered(s: *Strings, layers: []const []const u8) !UiTables {
    var parsed: [8]Contribution = undefined;
    var plugins: [8]ui.Plugin = undefined;
    assert(layers.len <= parsed.len);
    for (layers, 0..) |text, i| parsed[i] = try common.parseClean(gpa, s, text);
    defer for (parsed[0..layers.len]) |*c| c.deinit(gpa);
    for (1..layers.len) |i| {
        var buf: [16]u8 = undefined;
        const name = try std.fmt.bufPrint(&buf, "layer{d}", .{i});
        plugins[i - 1] = .{ .name = try s.intern(gpa, name), .contribution = &parsed[i] };
    }
    return ui.compose(gpa, s, &parsed[0], plugins[0 .. layers.len - 1], false);
}

test "the most specific active context wins" {
    var s: Strings = .{};
    defer s.deinit(gpa);
    var tb = try layered(&s, &.{"key w global.w\nkey w canvas.w when canvas\n" ++
        "key w wire.w when tool.wire\nkey w dlg.w when dialog\n" ++
        "key Enter field.enter when text-input\n"});
    defer tb.deinit(gpa);
    const select = keymap.activeContexts(.canvas, .@"tool.select");
    const wire = keymap.activeContexts(.canvas, .@"tool.wire");
    const dialog = keymap.activeContexts(.dialog, .@"tool.wire");
    const typing = keymap.activeContexts(.typing, .@"tool.wire");
    try t.expectEqualStrings("canvas.w", lookupIn(&tb, &s, "w", select));
    try t.expectEqualStrings("wire.w", lookupIn(&tb, &s, "w", wire));
    try t.expectEqualStrings("dlg.w", lookupIn(&tb, &s, "w", dialog));
    try t.expectEqualStrings("", lookupIn(&tb, &s, "w", typing));
    try t.expectEqualStrings("field.enter", lookupIn(&tb, &s, "Enter", typing));
    try t.expectEqualStrings("", lookupIn(&tb, &s, "Enter", select));
    try t.expectEqualStrings("global.w", lookupIn(&tb, &s, "w", When.always.bit()));
    try t.expectEqual(s.find("global.w").?, lookup(&tb, "w").?);
    try t.expectEqual(5, tb.keymap.chord.items.len); // one row per (chord, context)
}

test "unbinding follows the layer order" {
    var s: Strings = .{};
    defer s.deinit(gpa);
    var tb = try layered(&s, &.{
        "key a core.a\nkey b core.b\nkey c core.c\n",
        "key a ui.a\nkey b ui.b\nkey d ui.d\n",
        "key b -\nkey d plugin.d\nkey e plugin.e when tool.wire\n",
        "key d -\nkey e -\n",
        "key b user.b\nkey e - when tool.wire\nkey c - when canvas\n",
    });
    defer tb.deinit(gpa);
    const canvas = keymap.activeContexts(.canvas, .@"tool.select");
    const wire = keymap.activeContexts(.canvas, .@"tool.wire");
    try t.expectEqualStrings("ui.a", lookupIn(&tb, &s, "a", canvas));
    try t.expectEqualStrings("user.b", lookupIn(&tb, &s, "b", canvas));
    try t.expectEqualStrings("", lookupIn(&tb, &s, "d", canvas));
    try t.expectEqualStrings("", lookupIn(&tb, &s, "e", wire));
    try t.expectEqualStrings("", lookupIn(&tb, &s, "c", canvas));
    const outside = keymap.activeContexts(.dialog, .always);
    try t.expectEqualStrings("core.c", lookupIn(&tb, &s, "c", outside));
    var overridden: usize = 0;
    for (tb.health.rows.items(.kind)) |k| overridden += @intFromBool(k == .key_overridden);
    try t.expectEqual(6, overridden);
}

test "bad key records are rejected" {
    var s: Strings = .{};
    defer s.deinit(gpa);
    var c: Contribution = .{};
    defer c.deinit(gpa);
    var rej: std.ArrayList(Reject) = .empty;
    defer rej.deinit(gpa);
    const text = "key a b when nowhere\nkey a b if canvas\nkey a b when\nkey a - when dialog\n";
    try ui.records.parse(gpa, &s, text, &c, &rej);
    try t.expectEqualSlices(Reject, &.{
        .{ .line = 1, .reason = .bad_value },
        .{ .line = 2, .reason = .syntax },
        .{ .line = 3, .reason = .arity },
    }, rej.items);
    try t.expectEqual(1, c.edits.items.len); // the unbind parses
}

test "chords print as records that read back" {
    var s: Strings = .{};
    defer s.deinit(gpa);
    const text = try common.defaultUi(gpa);
    defer gpa.free(text);
    var c = try common.parseClean(gpa, &s, text);
    defer c.deinit(gpa);
    var n: usize = 0;
    for (c.edits.items) |e| {
        if (e != .key) continue;
        var buf: [64]u8 = undefined;
        const printed = try std.fmt.bufPrint(&buf, "{f}", .{e.key.chord});
        try t.expectEqual(e.key.chord, Chord.parse(printed).?);
        n += 1;
    }
    try t.expect(n > 100);
}

test "compose fails cleanly on every allocation failure" {
    var s: Strings = .{};
    defer s.deinit(gpa);
    const base = try common.parseClean(gpa, &s, "node w window\nnode a item\n  parent w\n" ++
        "  style x\nstyle x\n  bg @c\ncolor c 112233\nkey Ctrl+S a\npane p P dock left size 9\n" ++
        "node o item\n  parent nowhere\n");
    var b = base;
    defer b.deinit(gpa);
    try t.checkAllAllocationFailures(gpa, struct {
        fn run(a: std.mem.Allocator, strings: *const Strings, c: *const Contribution) !void {
            var tb = try ui.compose(a, strings, c, &.{}, true);
            tb.deinit(a);
        }
    }.run, .{ &s, &b });
}

test "a light window takes a token's light value, and a later plain one over it" {
    const base = "color a 101010\ncolor a.light f0f0f0\ncolor b 202020\ncolor b.light e0e0e0\n" ++
        "style *\n  font 13\nstyle menubar\n  bg @a\n  fg @b\n  height 25\n  border 1\n";
    const theme: ui.Set = .{ .name = "package", .body = "color b 303030\n" };
    for ([_]bool{ false, true }) |light| {
        var s: Strings = .{};
        defer s.deinit(gpa);
        var rej: [2]std.ArrayList(Reject) = @splat(.empty);
        var tb = try ui.composeSets(gpa, &s, .{
            .base = base,
            .sets = &.{theme},
            .light = light,
        }, &rej);
        defer tb.deinit(gpa);
        const bar = tb.styles.row(s.find("menubar").?);
        const a: u32 = if (light) 0xf0f0f0ff else 0x101010ff;
        try t.expectEqual(a, tb.styles.lookup(bar, .bg));
        try t.expectEqual(0x303030ff, tb.styles.lookup(bar, .fg)); // the package's, in both
        // Larger: every length grows, a line stays whole.
        tb.styles.scale(150);
        try t.expectEqual(38, tb.styles.lookup(bar, .height));
        try t.expectEqual(1, tb.styles.lookup(bar, .border));
        try t.expectEqual(20, tb.styles.get(bar, .menubar, .font));
        // A node's whole look is each prop's own answer.
        for (0..tb.styles.rows.len + 1) |r| for (std.enums.values(ui.Kind)) |kind| {
            const class: u16 = if (r == tb.styles.rows.len) ui.NO_STYLE else @intCast(r);
            for (tb.styles.all(class, kind), std.enums.values(ui.StyleProp)) |v, p| {
                try t.expectEqual(tb.styles.get(class, kind, p), v);
            }
        };
        try t.expectEqual(a, tb.styles.lookup(bar, .bg));
    }
}

test "a package that restyles the whole window colours the classes it does not know" {
    const base = "color ground 101010\ncolor ink f0f0f0\nstyle *\n  fg @ink\n" ++
        "style menubar\n  bg @ground\nstyle toolbar\n  bg @ground\n" ++
        "style core.dialog\n  bg @ground\n";
    const looks = [_][]const u8{
        "style *\n  fg 00ff00\nstyle menubar\n  bg 202040\n", // a theme of classes alone
        "style menubar\n  bg 202040\n", // one class restyled is that class's
        "color ground 303030\nstyle *\n  fg 00ff00\nstyle menubar\n  bg 202040\n",
    };
    for (looks, [_]u32{ 0x202040ff, 0x101010ff, 0x303030ff }) |look, want| {
        var s: Strings = .{};
        defer s.deinit(gpa);
        var rej: [2]std.ArrayList(Reject) = @splat(.empty);
        const set: ui.Set = .{ .name = "package", .body = look };
        var tb = try ui.composeSets(gpa, &s, .{ .base = base, .sets = &.{set} }, &rej);
        defer tb.deinit(gpa);
        const row = struct {
            fn bg(x: *const UiTables, strings: *const Strings, name: []const u8) ?u32 {
                return x.styles.lookup(x.styles.row(strings.find(name).?), .bg);
            }
        }.bg;
        try t.expectEqual(0x202040ff, row(&tb, &s, "menubar"));
        try t.expectEqual(want, row(&tb, &s, "toolbar"));
        // Never what the person is asked.
        try t.expectEqual(0x101010ff, row(&tb, &s, "core.dialog"));
    }
}
