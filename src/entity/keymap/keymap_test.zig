//! The tests (same inputs, same expectations), the keymap context test of over hand-built rows, and
//! the chord golden `tests/fixtures/editor/chords.tsv`.

const std = @import("std");
const assert = std.debug.assert;
const t = std.testing;
const keymap = @import("keymap.zig");
const cmds = @import("commands.zig");
const Cmd = @import("../commands/cmd.zig").Cmd;
const Commands = cmds.Commands;
const Target = cmds.Target;

fn expectArg(c: *const Commands, name: []const u8, want: Target, arg: []const u8) !void {
    const got = c.resolveArg(name);
    try t.expectEqual(want, got[0]);
    try t.expectEqualStrings(arg, got[1]);
}

test "user rows resolve first and never meet a core name" {
    var c: Commands = .{};
    defer c.deinit(t.allocator);
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    try c.setUserRows(t.allocator, arena.allocator(), &.{ "Netlist2", "Annotate" });
    try t.expectEqual(Target.user, c.resolve("Netlist2"));
    try t.expectEqual(Target.user, c.resolve("Annotate"));
    try t.expectEqual(Target.unknown, c.resolve("netlist2")); // case-sensitive
    try t.expectEqual(Target{ .core = .undo }, c.resolve("edit.undo"));
    try t.expectEqualStrings("Annotate", c.user.get(0)); // sorted
    const e = c.epoch;
    try c.setUserRows(t.allocator, arena.allocator(), &.{ "Annotate", "Netlist2" });
    try t.expectEqual(e, c.epoch); // unchanged: no write
    try c.setUserRows(t.allocator, arena.allocator(), &.{});
    try t.expectEqual(Target.unknown, c.resolve("Netlist2")); // a deleted command is gone
}

test "suffix arguments only for commands that take one" {
    const c: Commands = .{};
    try expectArg(&c, "layers.set_current.3", .{ .core = .set_layer }, "3");
    try expectArg(&c, "sim.dialect.xyce", .{ .core = .set_dialect }, "xyce");
    try expectArg(&c, "edit.undo", .{ .core = .undo }, "");
    try t.expectEqual(Target.unknown, c.resolveArg("edit.undo.x")[0]);
    try t.expectEqual(Target.unknown, c.resolveArg("layers.set_current.")[0]);
    try t.expectEqual(Target.unknown, c.resolve(""));
}

test "an old command name resolves as its current one and is never listed" {
    var c: Commands = .{};
    defer c.deinit(t.allocator);
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    try t.expectEqual(Target.unknown, c.resolve("cktimg.import")); // no plugin yet
    const recs = [_]cmds.PluginRecord{.{ .key = "command netlist.import", .owner = 3 }};
    try c.setPluginRows(t.allocator, arena.allocator(), &recs);
    try t.expectEqual(Target{ .plugin = 3 }, c.resolve("netlist.import"));
    try t.expectEqual(Target{ .plugin = 3 }, c.resolve("cktimg.import"));
    try expectArg(&c, "cktimg.import", .{ .plugin = 3 }, "");
    try expectArg(&c, "netlist.import.7", .{ .plugin = 3 }, "7");
    try expectArg(&c, "netlist.other.7", .unknown, "");
    try t.expectEqualStrings("netlist.import", cmds.current("cktimg.import"));
    try t.expectEqualStrings("edit.undo", cmds.current("edit.undo"));
    for (0..c.plugin.len()) |i| {
        try t.expect(std.mem.indexOf(u8, c.plugin.get(i), "cktimg") == null);
    }
    for (std.enums.values(Cmd)) |k| try t.expect(std.mem.indexOf(u8, k.name(), "cktimg") == null);
}

test "two plugins declaring one command: the later record wins (D8)" {
    var c: Commands = .{};
    defer c.deinit(t.allocator);
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const recs = [_]cmds.PluginRecord{
        .{ .key = "command git.diff", .owner = 1 },
        .{ .key = "menu git.diff", .owner = 9 },
        .{ .key = "command a.b", .owner = 2 },
        .{ .key = "command git.diff", .owner = 4 },
        .{ .key = "command edit.undo", .owner = 5 },
    };
    try c.setPluginRows(t.allocator, arena.allocator(), &recs);
    try t.expectEqual(@as(usize, 3), c.plugin.len());
    try t.expectEqual(Target{ .plugin = 4 }, c.resolve("git.diff"));
    try t.expectEqual(Target{ .plugin = 5 }, c.resolve("edit.undo")); // a plugin over core
    try t.expectEqual(Target{ .plugin = 2 }, c.resolve("a.b"));
}

test "no plugin row takes the name of a command that answers for the person" {
    var c: Commands = .{};
    defer c.deinit(t.allocator);
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    // A row wins over the core's: these would send the click on Deny or Accept to the plugin.
    const names = [_][]const u8{
        "core.agent.deny",    "core.agent.deny.7",    "core.trust.ok",   "core.new",
        "edit.accept_staged", "edit.accept_staged.2", "settings.toggle", "sim.install",
    };
    var recs: [names.len + 1]cmds.PluginRecord = undefined;
    for (names, recs[0..names.len]) |n, *r| {
        try t.expect(cmds.personOnly(n));
        const key = try std.mem.concat(arena.allocator(), u8, &.{ "command ", n });
        r.* = .{ .key = key, .owner = 4 };
    }
    recs[names.len] = .{ .key = "command sizer.accept", .owner = 4 };
    try c.setPluginRows(t.allocator, arena.allocator(), &recs);
    try t.expectEqual(1, c.plugin.len());
    try expectArg(&c, "core.agent.deny.7", .{ .core = .agent_deny }, "7");
    try expectArg(&c, "edit.accept_staged", .{ .core = .accept_staged }, "");
    const free = [_][]const u8{ "sizer.accept", "edit.undo", "view.zoom_full", "agent.cancel", "" };
    for (free) |n| try t.expect(!cmds.personOnly(n));
}

test "chords parse and print as recorded (chords.tsv)" {
    const gpa = t.allocator;
    const golden = try std.Io.Dir.cwd().readFileAlloc(
        t.io,
        "tests/fixtures/editor/chords.tsv",
        gpa,
        .limited(1 << 20),
    );
    defer gpa.free(golden);
    var lines = std.mem.splitScalar(u8, golden, '\n');
    var n: usize = 0;
    while (lines.next()) |line| {
        if (line.len == 0 or std.mem.startsWith(u8, line, "when\t")) continue;
        var cols = std.mem.splitScalar(u8, line, '\t');
        const input = cols.next().?;
        const shown = cols.next().?;
        const chord = keymap.Chord.parse(input);
        if (std.mem.eql(u8, shown, "ERR")) {
            try t.expectEqual(@as(?keymap.Chord, null), chord);
            continue;
        }
        const packed_want = try std.fmt.parseInt(u32, cols.next().?, 16);
        try t.expectEqual(packed_want, @backingInt(chord.?));
        var buf: [64]u8 = undefined;
        var w = std.Io.Writer.fixed(&buf);
        try chord.?.format(&w);
        try t.expectEqualStrings(shown, w.buffered());
        try t.expectEqual(chord, keymap.Chord.parse(w.buffered()));
        n += 1;
    }
    try t.expect(n > 150);
}

test "active contexts match the golden masks" {
    const W = keymap.When;
    for (std.enums.values(W)[1..]) |w| {
        try t.expectEqual(@as(u32, 3 | w.bit()), keymap.activeContexts(.canvas, w));
        try t.expectEqual(@as(u32, 0x401), keymap.activeContexts(.dialog, w));
        try t.expectEqual(@as(u32, 0x800), keymap.activeContexts(.typing, w));
        try t.expectEqual(@as(?W, w), W.parse(@tagName(w)));
    }
    try t.expectEqual(@as(?W, null), W.parse("always"));
    try t.expectEqual(@as(?W, null), W.parse("Canvas"));
}

test "the most specific active context wins" {
    const W = keymap.When;
    const ch = keymap.Chord.parse;
    // Symbols: 1 global.w, 2 canvas.w, 3 wire.w, 4 dlg.w, 5 field.enter.
    const w = ch("w").?;
    const enter = ch("Enter").?;
    const rows = [_]keymap.Keymap.Row{
        .{ .chord = w, .when = .always, .command = 1 },
        .{ .chord = w, .when = .canvas, .command = 2 },
        .{ .chord = w, .when = .@"tool.wire", .command = 3 },
        .{ .chord = w, .when = .dialog, .command = 4 },
        .{ .chord = enter, .when = .@"text-input", .command = 5 },
    };
    var k: keymap.Keymap = .{};
    defer k.deinit(t.allocator);
    try k.set(t.allocator, &rows);
    const select = keymap.activeContexts(.canvas, .@"tool.select");
    const wire = keymap.activeContexts(.canvas, .@"tool.wire");
    const dialog = keymap.activeContexts(.dialog, .@"tool.wire");
    const typing = keymap.activeContexts(.typing, .@"tool.wire");
    try t.expectEqual(@as(?u32, 2), k.lookupIn(w, select));
    try t.expectEqual(@as(?u32, 3), k.lookupIn(w, wire));
    try t.expectEqual(@as(?u32, 4), k.lookupIn(w, dialog));
    try t.expectEqual(@as(?u32, null), k.lookupIn(w, typing));
    try t.expectEqual(@as(?u32, 5), k.lookupIn(enter, typing));
    try t.expectEqual(@as(?u32, null), k.lookupIn(enter, select));
    try t.expectEqual(@as(?u32, 1), k.lookup(w));
    const unbind = [_]keymap.Keymap.Row{
        .{ .chord = w, .when = .always, .command = 1 },
        .{ .chord = w, .when = .canvas, .command = keymap.Keymap.UNBOUND },
    };
    try k.set(t.allocator, &unbind);
    try t.expectEqual(@as(?u32, null), k.lookupIn(w, select)); // a contextual unbind
    try t.expectEqual(@as(?u32, 1), k.lookupIn(w, W.always.bit() | W.dialog.bit()));
}
