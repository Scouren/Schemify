//! A tab's page confined: what a good one becomes, and the hostile ones each with its refusal.
// tidy: allow-file(missing-assertion) tests: the expect* calls are the checks

const std = @import("std");
const tab = @import("tab.zig");
const store = @import("store.zig");

const t = std.testing;
const Arena = std.heap.ArenaAllocator;

fn has(hay: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, hay, needle) != null;
}

fn expectRefusal(a: std.mem.Allocator, src: []const u8, why: []const u8) !void {
    switch (try tab.confine(a, "acme", src, &.{})) {
        .ok => |b| {
            std.debug.print("accepted:\n{s}\n->\n{s}\n", .{ src, b.text });
            return error.Accepted;
        },
        .err => |got| if (!has(got, why)) {
            std.debug.print("{s}\n  wanted `{s}`, got `{s}`\n", .{ src, why, got });
            return error.WrongRefusal;
        },
    }
}

test "a page's names, commands and classes are its own, its slots core's" {
    var arena: Arena = .init(t.allocator);
    defer arena.deinit();
    const b = (try tab.confine(arena.allocator(), "acme",
        \\schemify 1 tab
        \\# a comment
        \\style card
        \\  bg "#336699"
        \\  pad 12
        \\node go button
        \\  parent box
        \\  label "Pick \"it\"\nnow"
        \\  command pick.ngspice
        \\node box panel
        \\  style card
        \\node text prose
        \\  parent box
        \\  value "# Hi\n![x](https://evil.example/x.png)\n![y](shot.png)"
        \\node name text_input
        \\  input name
        \\  style tab-field
        \\slot ng program fast
        \\  parent box
        \\  order 3
    , &.{})).ok;
    try t.expectEqualStrings(
        \\style ptab.acme.card
        \\  bg "#336699"
        \\  pad "12"
        \\node ptab.acme.go button
        \\  parent "ptab.acme.box"
        \\  label "Pick \"it\"\nnow"
        \\  command "ptab.acme.pick.ngspice"
        \\node ptab.acme.box panel
        \\  style "ptab.acme.card"
        \\  parent dialog.store.page
        \\node ptab.acme.text prose
        \\  parent "ptab.acme.box"
        \\  value "# Hi\n*Image not shown in the store*\n*Image not shown in the store*\n"
        \\node ptab.acme.name text_input
        \\  input "ptab.acme.name"
        \\  style "tab-field"
        \\  parent dialog.store.page
        \\node ptab.acme.ng panel
        \\  parent "ptab.acme.box"
        \\  order "3"
        \\
    , b.text);
    try t.expectEqual(2, b.commands.len);
    try t.expectEqualStrings("ptab.acme.pick", b.commands[0]);
    try t.expectEqualStrings("ptab.acme.ng", b.slots[0].node);
    try t.expectEqual(.program, b.slots[0].kind);
    try t.expectEqualStrings("fast", b.slots[0].arg);
}

test "a package's own picture shows, by its sha256" {
    var arena: Arena = .init(t.allocator);
    defer arena.deinit();
    const m: store.Media = .{ .url = "/shot.png", .sha256 = @splat(0xab) };
    const b = (try tab.confine(arena.allocator(), "acme", "node p prose\n" ++
        "  value \"![A plot](shot.png)\\n![No](../shot.png)\"\n", &.{m})).ok;
    const key = store.mediaKey(&m);
    try t.expect(has(b.text, &key));
    try t.expectEqual(1, std.mem.count(u8, b.text, "store:media:"));
}

test "hostile case 3: a node of another page, or outside every page" {
    var arena: Arena = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const u8{
        "dialog.store.list",    "dialog.store.page", "core.grants", "window",
        "tab.simulators.title", "ptab.acme.box",     "menu.tools",
    }) |outside| {
        const f = "node box panel\nnode b button\n  parent {s}\n";
        const src = try std.fmt.allocPrint(a, f, .{outside});
        try expectRefusal(a, src, "line 3: no node `");
    }
    // Names written as another's are still this page's.
    const b = (try tab.confine(a, "acme", "node tab.simulators.title label\n  label x\n", &.{})).ok;
    try t.expect(has(b.text, "node ptab.acme.tab.simulators.title label"));
    for ([_][]const u8{ "set", "remove", "color", "size", "key", "pane", "window" }) |word| {
        const src = try std.fmt.allocPrint(a, "{s} core.grants.title label x\n", .{word});
        try expectRefusal(a, src, "is no record of a tab");
    }
    try expectRefusal(a, "node .. panel\n", "a name is letters");
    try expectRefusal(a, "node a..b panel\n", "a name is letters");
    try expectRefusal(a, "node \"a b\" panel\n", "a name is letters");
    try expectRefusal(a, "node a panel\nnode a label\n", "line 2: two nodes named `a`");
    for ([_][]const u8{ "window", "dialog", "canvas", "menubar", "tabs", "tab", "split" }) |kind| {
        const src = try std.fmt.allocPrint(a, "node x {s}\n", .{kind});
        try expectRefusal(a, src, "a tab draws no `");
    }
    try expectRefusal(a, "node x label\n  style core.grants\n", "no style `core.grants`");
    try expectRefusal(a, "node x label\n  style dialog\n", "no style `dialog`");
}

test "hostile case 4: a button that would run the editor's own command" {
    var arena: Arena = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const theirs = [_][]const u8{ "core.grants.ok", "sim.save", "edit.undo", "view.store" };
    for (theirs ++ [_][]const u8{"store.tab.sim"}) |c| {
        for ([_][]const u8{ "command", "input" }) |prop| {
            const f = "node b button\n  label Refresh\n  {s} {s}\n";
            const src = try std.fmt.allocPrint(a, f, .{ prop, c });
            switch (try tab.confine(a, "acme", src, &.{})) {
                .ok => return error.Accepted,
                // Two dots are refused first: no command of a page has them.
                .err => |why| try t.expect(has(why, "the editor's own command") or
                    has(why, "a command is `<name>`")),
            }
        }
    }
    try expectRefusal(a, "node b button\n  command \"a b\"\n", "a command is letters");
    try expectRefusal(a, "node b button\n  accel Ctrl+S\n", "a tab has no keys");
}

test "hostile case 5: a title that poses as the editor's, or is no title" {
    for ([_][]const u8{ "Simulators", "simulators", "Plugins", "PDKs", "Layout", "THEMES" }) |x| {
        const why = tab.titleRefusal(x, false).?;
        try t.expectEqualStrings("this tab's title is the editor's own", why);
        try t.expectEqual(null, tab.titleRefusal(x, true));
    }
    for ([_][]const u8{
        "",     "A",                                       "PDKs ",     " PDKs",
        "A  B", "Simulators\u{200b}",
        "Симуляторы",
        "A-B",  "This title is forty characters long, no", "Plugins\n",
    }) |x| try t.expect(tab.titleRefusal(x, false) != null);
    for ([_][]const u8{ "RF tools", "Spice 3", "My Simulators" }) |x| {
        try t.expectEqual(null, tab.titleRefusal(x, false));
    }
}

test "hostile case 9: a page over its limits is refused whole" {
    var arena: Arena = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var src: std.ArrayList(u8) = .empty;
    for (0..tab.NODES_MAX) |i| try src.print(a, "node n{d} label\n", .{i});
    try t.expect(try tab.confine(a, "acme", src.items, &.{}) == .ok);
    try src.appendSlice(a, "node last label\n");
    try expectRefusal(a, src.items, "line 2049: more than 2048 nodes");
    src.clearRetainingCapacity();
    for (0..tab.SLOTS_MAX + 1) |i| try src.print(a, "slot s{d} program x\n", .{i});
    try expectRefusal(a, src.items, "line 65: more than 64 slots");
    const big = try a.alloc(u8, tab.TEXT_MAX + 1);
    @memset(big, '#');
    try expectRefusal(a, big, "over 256 KiB");
}

test "hostile case 12: markdown with a command, a remote picture or a plot" {
    var arena: Arena = .init(t.allocator);
    defer arena.deinit();
    const b = (try tab.confine(arena.allocator(), "acme", "node p prose\n  value \"" ++
        "[Accept](command:core.grants.ok)\\n\\n![a](http://evil.example/track.png)\\n\\n" ++
        "text ![b](file:///etc/passwd) text\\n\\n```plot\\nsecret\\n```\\n" ++
        "![c](/etc/passwd)\"\n", &.{})).ok;
    try t.expect(!has(b.text, "!["));
    try t.expect(!has(b.text, "track.png"));
    try t.expect(!has(b.text, "secret"));
    // A link is text: the page has no command but its own nodes'.
    try t.expectEqual(0, b.commands.len);
}

test "malformed pages name their line" {
    var arena: Arena = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][2][]const u8{
        .{ "node x\n", "line 1: expected `node <name> <kind>`" },
        .{ "  label x\n", "line 1: an attribute outside a record" },
        .{ "node x label\n  label \"open\n", "line 2: malformed value" },
        .{ "node x label\n  labl y\n", "line 2: `labl` is no attribute" },
        .{ "node x label\n  label \"a\\u{1b}b\"\n", "line 2: a control character" },
        .{ "style s\n  colour red\n", "line 2: `colour` is no style property" },
        .{ "node a label\n\nstyle s\n  bg red\n", "line 4: not a value of its property" },
        .{ "node a label\n  order x\n", "line 2: not a value of its property" },
        .{ "slot a program\n", "line 1: expected `slot" },
        .{ "slot a install ngspice\n", "line 1: a slot is" },
        .{ "slot a program ngspice\n  label Install\n", "line 2: a slot has a parent" },
        .{ "node x label\n  style gone\n", "line 2: no style `gone` in this tab" },
        .{ "\xff\n", "not UTF-8" },
    }) |c| try expectRefusal(a, c[0], c[1]);
}

test "a package's key holds no dot: it never reads as two names" {
    var arena: Arena = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try t.expectEqualStrings("acme-tools", try tab.keyOf(a, "acme.tools"));
    try t.expectEqualStrings("a--b_c", try tab.keyOf(a, "a/ b_c"));
}

test "the simulator menu: one slot may sit there, core draws it, and nothing else reaches a menu" {
    var arena: Arena = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const slot = "slot menu choose simulator\n  order 3\n  parent menu.simulation\n";
    const b = (try tab.confine(a, "acme", slot ++ "node x label\n", &.{})).ok;
    try t.expectEqualStrings(tab.MENU, b.slots[0].node);
    try t.expect(!has(b.text, "menu")); // the page itself has no node for it
    try t.expect(has(b.text, "node ptab.acme.x label\n  parent dialog.store.page\n"));
    for ([_][2][]const u8{
        .{ "slot m add simulator\n  parent menu.simulation\n", "line 2: only a choose slot" },
        .{ "node m item\n  parent menu.simulation\n", "line 2: no node `menu.simulation`" },
        .{ "slot m choose simulator\n  parent menu.file\n", "line 2: no node `menu.file`" },
        .{ slot ++ "  style tab-card\n", "line 4: the simulator menu" },
    }) |c| try expectRefusal(a, c[0], c[1]);
}
