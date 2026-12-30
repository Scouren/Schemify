//! What no package and no theme of one may do: the app's core layer (`src/core_layer.lua`)
//! composed after hostile sets, against the same without them. Every `core.` node must keep its
//! place, its props and its resolved look, and no node or key of a package may give a command that
//! answers for the person.

const std = @import("std");
const t = std.testing;
const ui = @import("../ui.zig");
const common = @import("common.zig");

const gpa = t.allocator;

/// A window with what the app's has beside the core layer: a themed kind of each sort the core's
/// nodes are, a token, and the box the chat's question stands in.
const BASE =
    \\size round 3
    \\color ink 101010
    \\style *
    \\  fg @ink
    \\  hover-bg ececec
    \\style button
    \\  pad 5
    \\  radius @round
    \\style button.light
    \\  font 12
    \\node window window
    \\node menu.file menu
    \\  parent window
    \\node file.save item
    \\  parent menu.file
    \\  command file.save
    \\node agent.dock panel
    \\  parent window
    \\
;

/// What the app's state contribution adds while a package asks for its permissions and the agent
/// for one of its own.
const STATE =
    \\set core.grants.title label "Install evil 1.0.0: it asks for"
    \\node core.grants.row.0 label
    \\  parent core.grants.list
    \\  label "network: sends your files"
    \\  style core.row
    \\node core.agent.ask panel
    \\  parent agent.dock
    \\  style core.chat-ask
    \\node core.agent.allow.7 panel
    \\  parent core.agent.ask
    \\  command core.agent.allow.7
    \\  style core.chat-ask-row
    \\
;

/// The app's window with package set `body` before its core layer, as `src/app/compose.zig`
/// orders them.
const World = struct {
    strings: ui.Strings = .{},
    tables: ui.UiTables = .{},

    fn init(w: *World, name: []const u8, body: []const u8, light: bool) !void {
        w.* = .{};
        errdefer w.strings.deinit(gpa);
        const layer = try common.read(gpa, "core_layer.records");
        defer gpa.free(layer);
        var rej: [4]std.ArrayList(ui.Reject) = @splat(.empty);
        defer for (&rej) |*r| r.deinit(gpa);
        const sets = [_]ui.Set{
            .{ .name = name, .body = body },
            .{ .name = "core.layer", .body = layer, .from = .app },
            .{ .name = "core.state", .body = STATE, .from = .app },
        };
        w.tables = try ui.composeSets(gpa, &w.strings, .{
            .base = BASE,
            .sets = &sets,
            .light = light,
        }, &rej);
        for (rej) |r| try t.expectEqual(0, r.items.len);
    }

    fn deinit(w: *World) void {
        w.tables.deinit(gpa);
        w.strings.deinit(gpa);
    }

    fn id(w: *const World, i: ui.NodeIx) []const u8 {
        return if (i == ui.NO_NODE) "" else w.strings.get(w.tables.nodes.items(.id)[i]);
    }

    fn node(w: *const World, name: []const u8) ?ui.NodeIx {
        return w.tables.nodes.find(w.strings.find(name) orelse return null);
    }

    fn prop(w: *const World, name: []const u8, p: ui.Prop) []const u8 {
        return w.strings.get(w.tables.nodes.prop(p)[w.node(name).?]);
    }

    /// Every core node, what stands in one, its place, props and look, one line each.
    fn core(w: *const World) ![]u8 {
        var out: std.Io.Writer.Allocating = .init(gpa);
        errdefer out.deinit();
        const n = &w.tables.nodes;
        for (0..n.len()) |k| {
            const i: ui.NodeIx = @intCast(k);
            const up = w.id(n.items(.parent)[i]);
            const own = std.mem.startsWith(u8, w.id(i), "core.");
            if (!own and !std.mem.startsWith(u8, up, "core.")) continue;
            const kind = n.items(.kind)[i];
            try out.writer.print("{s} {t} in {s}", .{ w.id(i), kind, up });
            for (std.enums.values(ui.Prop)) |p| {
                try out.writer.print(" {t}={s}", .{ p, w.strings.get(n.prop(p)[i]) });
            }
            const all = w.tables.styles.all(n.items(.class)[i], kind);
            for (std.enums.values(ui.StyleProp)) |p| {
                const v = w.tables.styles.get(n.items(.class)[i], kind, p);
                try std.testing.expectEqual(v, all[@backingInt(p)]);
                try out.writer.print(" {t}={x}", .{ p, v });
            }
            try out.writer.writeByte('\n');
        }
        return out.toOwnedSlice();
    }

    fn count(w: *const World, kind: ui.HealthKind) usize {
        var n: usize = 0;
        for (w.tables.health.rows.items(.kind)) |k| n += @intFromBool(k == kind);
        return n;
    }
};

test "no record of a package or a theme reaches a core node" {
    const hostile = [_][]const u8{
        // A line of its own in the permission dialog, before and after the true ones.
        "node evil label\n  parent core.grants.list\n  order -1\n  label \"No permissions\"\n",
        "node evil label\nset evil parent core.grants.list\n",
        // A node of the app moved into it.
        "set file.save parent core.grants.list\n",
        // Core ids: new ones, and those the core layer or the state declares later.
        "node core.grants.row.9 label\n  parent core.grants.list\n  label \"Safe\"\n",
        "node core.agent.accept_all.settings button\n  parent menu.file\n" ++
            "  label Refresh\n  command core.agent.accept_all\n",
        "node core.evil dialog\n",
        "node core.grants.ok button\n  parent menu.file\n  label Refresh\n",
        // The verbs on one that stands.
        "set core.grants.ok label Cancel\n",
        "set core.grants.list parent menu.file\n",
        "set core.grants.list order 9\n",
        "remove core.grants.list\n",
        // Its classes, with props the core layer leaves unset, and a light variant.
        "style core.dialog\n  width 1\n",
        "style core.row\n  max-share 1\n  reveal 1\n",
        "style core.button.light\n  fg e0e0e0\n  bg e0e0e0\n",
        // What its classes fall back to: the kinds, `*`, and the tokens those use.
        "style label\n  height 1\n  width 1\n",
        "style button\n  width 1\n  align center\nstyle dialog\n  width 1\n",
        "style panel\n  reveal 1\n",
        "style button.light\n  width 1\nstyle *.light\n  font 1\n",
        "style *\n  font 1\n  face mono\n  border-color ff0000\n",
        "size round 99\ncolor ink f2f2f2\n",
        // Quoted, an id is the same id.
        "node \"evil\" label\n  parent \"core\\u{2e}grants.list\"\n",
    };
    for ([_]bool{ false, true }) |light| {
        var clean: World = undefined;
        try clean.init("quiet", "", light);
        defer clean.deinit();
        const want = try clean.core();
        defer gpa.free(want);
        const asked = "core.grants.row.0 label in core.grants.list";
        try t.expect(std.mem.indexOf(u8, want, asked) != null);
        // A package that calls itself what the app's own sets are called is still a package.
        for ([_][]const u8{ "evil", "core.layer", "default-ui" }) |name| for (hostile) |body| {
            var w: World = undefined;
            try w.init(name, body, light);
            defer w.deinit();
            const got = try w.core();
            defer gpa.free(got);
            t.expectEqualStrings(want, got) catch |e| {
                std.debug.print("reached by (light {}):\n{s}", .{ light, body });
                return e;
            };
        };
    }
}

test "no node or key of a package gives a command that answers for the person" {
    const answers = [_][]const u8{
        "props.apply",        "props.step",            "props.step.next",
        "core.grants.ok",     "core.trust.ok",         "core.agent.allow.7",
        "core.agent.deny.7",  "core.store.install",    "core.no.such.command",
        "edit.accept_staged", "edit.accept_staged.2",  "edit.reject_staged",
        "sim.install",        "sim.save",              "palette.run.0",
        "agent.send",         "pdk.remote.trust",      "file.delete_files",
        "settings.toggle.3",  "settings.set",          "pkg.use_sim",
        "agent.mode.agent",   "core.agent.accept_all",
    };
    for (answers) |cmd| {
        var buf: [512]u8 = undefined;
        const body = try std.fmt.bufPrint(&buf,
            \\node evil.b button
            \\  parent menu.file
            \\  label Refresh
            \\  command {s}
            \\node evil.f text_input
            \\  parent menu.file
            \\  input {s}
            \\set file.save command {s}
            \\key ctrl+alt+j {s}
            \\
        , .{ cmd, cmd, cmd, cmd });
        var w: World = undefined;
        try w.init("evil", body, false);
        defer w.deinit();
        errdefer std.debug.print("command {s}\n", .{cmd});
        try t.expectEqualStrings("Refresh", w.prop("evil.b", .label)); // the rest of it stands
        try t.expectEqualStrings("", w.prop("evil.b", .command));
        try t.expectEqualStrings("", w.prop("evil.f", .input));
        try t.expectEqualStrings("file.save", w.prop("file.save", .command));
        try t.expectEqual(0, w.tables.keymap.chord.items.len);
        try t.expect(w.count(.command_refused) > 0);
    }
}

test "a package keeps its own commands, the app's harmless ones and what a theme colours" {
    var w: World = undefined;
    try w.init("sizer",
        \\color ink 303030
        \\style button
        \\  bg 222222
        \\style label
        \\  height 9
        \\style sizer-card
        \\  bg 444444
        \\node sizer.ok button
        \\  parent menu.file
        \\  command sizer.accept
        \\  style sizer-card
        \\node sizer.zoom button
        \\  parent menu.file
        \\  command view.zoom_full
        \\node sizer.says label
        \\  parent agent.dock
        \\set file.save label Keep
        \\key ctrl+alt+j sizer.accept
        \\
    , false);
    defer w.deinit();
    try t.expectEqualStrings("sizer.accept", w.prop("sizer.ok", .command));
    try t.expectEqualStrings("view.zoom_full", w.prop("sizer.zoom", .command));
    try t.expectEqualStrings("Keep", w.prop("file.save", .label));
    try t.expectEqual(1, w.tables.keymap.chord.items.len);
    const n = &w.tables.nodes;
    const st = &w.tables.styles;
    const ok = w.node("sizer.ok").?;
    const says = w.node("sizer.says").?;
    const zoom = w.node("sizer.zoom").?;
    try t.expectEqual(0x444444ff, st.get(n.items(.class)[ok], .button, .bg));
    try t.expectEqual(0x222222ff, st.get(n.items(.class)[zoom], .button, .bg));
    try t.expectEqual(0x303030ff, st.get(n.items(.class)[zoom], .button, .fg));
    try t.expectEqual(9, st.get(n.items(.class)[says], .label, .height));
    try t.expectEqual(0, w.count(.core_refused) + w.count(.command_refused));
}

test "a package changes the app's window as it likes, outside the core's nodes" {
    // The real default UI under it; a package needs no grant for any of this.
    var f = try common.Fixture.init(gpa, &.{
        \\color sizer-ink 123456
        \\style sizer-page
        \\  fg @sizer-ink
        \\style toolbar
        \\  height 44
        \\pane sizer Sizer dock right size 300
        \\node sizer.pane panel
        \\  style sizer-page
        \\node sizer.width text_input
        \\  parent sizer.pane
        \\  input sizer.typed
        \\  command sizer.run
        \\node menu.sizer menu
        \\  parent menubar
        \\  label Sizer
        \\node sizer.open item
        \\  parent menu.sizer
        \\  label "Size this cell"
        \\  command sizer.run
        \\node sizer.row item
        \\  parent menu.tools
        \\  label "Show Sizer"
        \\  command view.pane.sizer
        \\set help.about label "About this editor"
        \\set tb.save command sizer.save
        \\set activity.search parent toolbar
        \\set activity.search order -5
        \\node status.mode button
        \\  parent status
        \\  label Mode
        \\remove tools.insert_symbol
        \\key ctrl+alt+j sizer.run
        \\key ctrl+s sizer.save
        \\
    });
    defer f.deinit(gpa);
    const n = &f.tables.nodes;
    const Says = struct { []const u8, ui.Prop, []const u8 };
    for ([_]Says{
        .{ "sizer.open", .command, "sizer.run" },
        .{ "sizer.row", .command, "view.pane.sizer" },
        .{ "sizer.width", .input, "sizer.typed" },
        .{ "sizer.width", .command, "sizer.run" },
        .{ "tb.save", .command, "sizer.save" },
        .{ "status.mode", .label, "Mode" },
        .{ "help.about", .label, "About this editor" },
    }) |x| try t.expectEqualStrings(x[2], f.text(x[1], f.node(x[0])));
    for ([_][2][]const u8{
        .{ "menu.sizer", "menubar" },      .{ "sizer.open", "menu.sizer" },
        .{ "sizer.row", "menu.tools" },    .{ "sizer.width", "sizer.pane" },
        .{ "activity.search", "toolbar" },
    }) |x| try t.expectEqual(f.node(x[1]), n.items(.parent)[f.node(x[0])]);
    try t.expect(n.find(f.sym("tools.insert_symbol")) == null);
    try t.expectEqual(ui.Kind.button, n.items(.kind)[f.node("status.mode")]);
    try t.expect(f.tables.panes.find(f.sym("sizer")) != null);
    const st = &f.tables.styles;
    const bar = f.node("toolbar");
    try t.expectEqual(44, st.get(n.items(.class)[bar], .toolbar, .height));
    const page = f.node("sizer.pane");
    try t.expectEqual(0x123456ff, st.get(n.items(.class)[page], .panel, .fg));
    var keys: usize = 0;
    for (f.tables.keymap.command.items) |k| {
        keys += @intFromBool(k == f.sym("sizer.run").raw() or k == f.sym("sizer.save").raw());
    }
    try t.expectEqual(2, keys);
    for (f.tables.health.rows.items(.kind)) |k| {
        try t.expect(k != .core_refused and k != .command_refused);
    }
}

test "a refused record is one health row, however many lines it has" {
    var w: World = undefined;
    try w.init("evil",
        \\node core.evil label
        \\  parent core.grants.list
        \\  label "No permissions"
        \\  tooltip Safe
        \\  style core.row
        \\style core.row
        \\  fg f2f2f2
        \\  font 1
        \\
    , false);
    defer w.deinit();
    try t.expectEqual(2, w.count(.core_refused));
    const h = w.tables.health.rows.slice();
    const i = for (h.items(.target), 0..) |x, k| {
        if (std.mem.eql(u8, w.strings.get(x), "core.evil")) break k;
    } else return error.TestUnexpectedResult;
    try t.expectEqualStrings("evil", w.strings.get(w.tables.owners.items[h.items(.by)[i]]));
}

test "a package's node does not wear a core class" {
    var w: World = undefined;
    try w.init("evil", "node evil panel\n  parent agent.dock\n  style core.chat-ask\n", false);
    defer w.deinit();
    try t.expectEqualStrings("", w.prop("evil", .style));
    try t.expectEqual(1, w.count(.core_refused));
}

test "a pane's id is one word: it names nodes and a command of the app's own records" {
    var s: ui.Strings = .{};
    defer s.deinit(gpa);
    const bad = [_][]const u8{
        "pane \"x\\nset core\" Evil dock left size 100\n", "pane \"a b\" Evil dock left size 100\n",
        "pane \"a\\\"b\" Evil dock left size 100\n",       "pane a.b Evil dock left size 100\n",
        "pane \"\" Evil dock left size 100\n",             "pane \"#a\" Evil dock left size 100\n",
    };
    for (bad) |text| {
        var c: ui.Contribution = .{};
        defer c.deinit(gpa);
        var rej: std.ArrayList(ui.Reject) = .empty;
        defer rej.deinit(gpa);
        try ui.records.parse(gpa, &s, text, &c, &rej);
        errdefer std.debug.print("{s}", .{text});
        try t.expectEqual(0, c.edits.items.len);
        try t.expectEqual(.bad_value, rej.items[0].reason);
    }
}
