//! The record text: kinds, strings and edits read, refused and written back, UTF-8 included.

const std = @import("std");
const t = std.testing;
const ui = @import("../ui.zig");
const keymap = @import("../../keymap/keymap.zig");

const records = ui.records;
const Strings = ui.Strings;
const Sym = ui.Sym;
const Contribution = ui.Contribution;
const Edit = ui.Edit;
const Reject = ui.Reject;
const gpa = t.allocator;

const Parsed = struct {
    c: Contribution = .{},
    rej: std.ArrayList(Reject) = .empty,

    fn deinit(p: *Parsed) void {
        p.c.deinit(gpa);
        p.rej.deinit(gpa);
    }

    fn lines(p: *const Parsed, out: []u32) []u32 {
        for (p.rej.items, 0..) |r, i| out[i] = r.line;
        return out[0..p.rej.items.len];
    }
};

fn parse(s: *Strings, text: []const u8) !Parsed {
    var p: Parsed = .{};
    try records.parse(gpa, s, text, &p.c, &p.rej);
    return p;
}

fn expectReasons(p: *const Parsed, want: []const Reject) !void {
    try t.expectEqualSlices(Reject, want, p.rej.items);
}

test "spellings round trip" {
    inline for (.{ ui.Kind, ui.Prop, ui.StyleProp, ui.Dock }) |E| {
        for (std.enums.values(E)) |v| try t.expectEqual(v, E.parse(@tagName(v)).?);
    }
    try t.expectEqual(null, ui.Dock.parse("top"));
    try t.expectEqual(3, ui.StyleProp.face.parseValue("mono"));
    try t.expectEqual(0, ui.StyleProp.face.parseValue("regular"));
    try t.expectEqual(null, ui.StyleProp.face.parseValue("Bold"));
    try t.expectEqual(1, ui.StyleProp.@"align".parseValue("center"));
    try t.expectEqual(2, ui.StyleProp.mark.parseValue("2"));
    try t.expectEqual(80, ui.StyleProp.@"max-share".parseValue("80"));
    try t.expectEqual(null, ui.StyleProp.@"max-share".parseValue("101"));
    try t.expectEqual(1, ui.StyleProp.reveal.parseValue("1"));
    try t.expectEqual(null, ui.StyleProp.reveal.parseValue("2"));
    try t.expectEqual(null, ui.StyleProp.reveal.parseValue("yes"));
    try t.expectEqual(null, ui.Kind.parse("Window"));
    try t.expectEqual(null, ui.Prop.parse(""));
}

test "intern is idempotent and empty is none" {
    var s: Strings = .{};
    defer s.deinit(gpa);
    try t.expectEqual(Sym.none, try s.intern(gpa, ""));
    const a = try s.intern(gpa, "file.save");
    try t.expectEqual(a, try s.intern(gpa, "file.save"));
    try t.expect(a != try s.intern(gpa, "file.open"));
    try t.expectEqualStrings("file.save", s.get(a));
    try t.expectEqual(null, s.find("nope"));
    try t.expectEqual(3, s.len());
}

test "live generations reuse and free" {
    var s: Strings = .{};
    defer s.deinit(gpa);
    const save = try s.intern(gpa, "Save");
    s.beginLive();
    const tab = try s.internLive(gpa, "top.shcomp");
    const msg = try s.internLive(gpa, "mouse = 0 0");
    try t.expectEqual(save, try s.internLive(gpa, "Save")); // permanent wins
    try t.expectEqual(tab, try s.internLive(gpa, "top.shcomp")); // deduplicated
    s.endLive(gpa);
    try t.expect(tab.isLive() and msg.isLive() and !save.isLive());
    try t.expectEqualStrings("top.shcomp", s.get(tab));
    try t.expectEqualStrings("mouse = 0 0", s.get(msg));
    var buf: [64]u8 = undefined;
    for (1..10_000) |i| {
        s.beginLive();
        try t.expectEqual(tab, try s.internLive(gpa, "top.shcomp")); // kept text keeps its handle
        const text = try std.fmt.bufPrint(&buf, "mouse = {d} {d}", .{ i, i });
        const m = try s.internLive(gpa, text);
        try t.expect(m != msg); // new text, new handle
        s.endLive(gpa);
        try t.expectEqualStrings(text, s.get(m));
        try t.expectEqual(2, s.liveLen()); // dropped text is freed
    }
    try t.expectEqual(2, s.len()); // the permanent region did not grow
    try t.expectEqual(tab, s.find("top.shcomp").?);
    try t.expectEqual(null, s.find("mouse = 0 0")); // freed
}

test "window and spacer cover the rows" {
    try t.expectEqual([2]u32{ 0, 0 }, records.window(0, 19, 0, 64));
    try t.expectEqual([2]u32{ 0, 10 }, records.window(0, 19, 10, 64));
    try t.expectEqual([2]u32{ 0, 64 }, records.window(-5, 19, 1000, 64));
    // First visible row 152: 8 above, rounded down to 16.
    try t.expectEqual([2]u32{ 144, 208 }, records.window(152.0 * 19.0, 19, 1000, 64));
    try t.expectEqual([2]u32{ 992, 1000 }, records.window(1e9, 19, 1000, 64));
    var s: Strings = .{};
    defer s.deinit(gpa);
    const max = ui.LENGTH_MAX;
    const cases = [_][2]u32{
        .{ 0, 0 }, .{ 19, 1 }, .{ 12 * 16_383, 0 }, .{ 19 * 2000, 1 }, .{ 1 << 15, 0 },
    };
    for (cases) |c| {
        const px = c[0];
        const gap = c[1];
        var text: std.ArrayList(u8) = .empty;
        defer text.deinit(gpa);
        try records.spacer(gpa, &text, "list", "list.gap", px, gap);
        var p = try parse(&s, text.items);
        defer p.deinit();
        try expectReasons(&p, &.{});
        var nodes: u32 = 0;
        var heights: u32 = 0;
        var it = std.mem.splitScalar(u8, text.items, '\n');
        while (it.next()) |line| {
            if (std.mem.startsWith(u8, line, "node ")) nodes += 1;
            const trimmed = std.mem.trim(u8, line, " ");
            if (std.mem.startsWith(u8, trimmed, "height ")) {
                heights += try std.fmt.parseInt(u32, trimmed["height ".len..], 10);
            }
        }
        const full = px / max;
        // Each `-full` style is written once and used by every full piece.
        const spanned = if (full > 0) heights + (full - 1) * (max - gap) else heights;
        try t.expectEqual(px, spanned + gap * nodes);
        try t.expectEqual(px == 0, p.c.edits.items.len == 0);
    }
}

test "parses nodes attrs styles keys" {
    var s: Strings = .{};
    defer s.deinit(gpa);
    const text = "# comment\nnode file.save item\n  parent menu.file\n" ++
        "  label \"Save \\\"it\\\"\"\n" ++
        "  order -3\n\nstyle item\n  bg 102030\n  dir row\nkey Ctrl+S file.save\n" ++
        "set file.save checked 1\nremove x\n";
    var p = try parse(&s, text);
    defer p.deinit();
    try expectReasons(&p, &.{});
    const save = s.find("file.save").?;
    const e = p.c.edits.items;
    try t.expectEqualDeep(Edit{ .node = .{ .id = save, .kind = .item } }, e[0]);
    try t.expectEqualDeep(Edit{ .parent = .{ .id = save, .parent = s.find("menu.file").? } }, e[1]);
    const label = s.find("Save \"it\"").?;
    try t.expectEqualDeep(Edit{ .set = .{ .id = save, .prop = .label, .value = label } }, e[2]);
    try t.expectEqualDeep(Edit{ .order = .{ .id = save, .order = -3 } }, e[3]);
    const item = s.find("item").?;
    const bg: Edit = .{ .style = .{ .selector = item, .prop = .bg, .value = 0x102030ff } };
    try t.expectEqualDeep(bg, e[4]);
    try t.expectEqualDeep(Edit{ .style = .{ .selector = item, .prop = .dir, .value = 1 } }, e[5]);
    const chord = keymap.Chord.parse("ctrl-s").?;
    const k: Edit = .{ .key = .{ .chord = chord, .when = .always, .command = save } };
    try t.expectEqualDeep(k, e[6]);
    try t.expectEqual(9, e.len);
}

test "rejects each bad line and keeps the rest" {
    var s: Strings = .{};
    defer s.deinit(gpa);
    const text = "node a bogus_kind\n  label orphaned\nnode b item\n  colour red\n  label ok\n" ++
        "style x\n  bg \"#12\"\nfrob a\nkey Ctrl+ nope\nnode \"unterminated item\n  | verbatim\n" ++
        "node c item extra\n";
    var p = try parse(&s, text);
    defer p.deinit();
    try expectReasons(&p, &.{
        .{ .line = 1, .reason = .unknown_kind },   .{ .line = 2, .reason = .orphan_attr },
        .{ .line = 4, .reason = .unknown_prop },   .{ .line = 7, .reason = .bad_value },
        .{ .line = 8, .reason = .unknown_record }, .{ .line = 9, .reason = .bad_value },
        .{ .line = 10, .reason = .syntax },        .{ .line = 11, .reason = .syntax },
        .{ .line = 12, .reason = .arity },
    });
    try t.expectEqual(2, p.c.edits.items.len); // node b + its label survive
}

test "pane records" {
    var s: Strings = .{};
    defer s.deinit(gpa);
    const text = "pane pdk PDKs dock left size 300\npane a.b A dock left size 1\n" ++
        "pane x X dock top size 1\npane y Y dock left size 70000\npane z Z side left size 1\n" ++
        "pane w W dock left\n";
    var p = try parse(&s, text);
    defer p.deinit();
    try expectReasons(&p, &.{
        .{ .line = 2, .reason = .bad_value }, .{ .line = 3, .reason = .bad_value },
        .{ .line = 4, .reason = .bad_value }, .{ .line = 5, .reason = .syntax },
        .{ .line = 6, .reason = .arity },
    });
    const pane: Edit = .{ .pane = .{
        .id = s.find("pdk").?,
        .title = s.find("PDKs").?,
        .dock = .left,
        .size = 300,
    } };
    try t.expectEqual(1, p.c.edits.items.len);
    try t.expectEqualDeep(pane, p.c.edits.items[0]);
}

test "tokens and references" {
    var s: Strings = .{};
    defer s.deinit(gpa);
    const text = "color accent 3a7bd5\nsize pad 6\ncolor bad 12\nsize bad2 red\nstyle x\n" ++
        "  bg @accent\n  fg @\n";
    var p = try parse(&s, text);
    defer p.deinit();
    var buf: [8]u32 = undefined;
    try t.expectEqualSlices(u32, &.{ 3, 4, 7 }, p.lines(&buf));
    const accent = s.find("accent").?;
    const token: Edit = .{ .token = .{ .name = accent, .value = s.find("3a7bd5").? } };
    try t.expectEqualDeep(token, p.c.edits.items[0]);
    const x = s.find("x").?;
    const ref: Edit = .{ .style_ref = .{ .selector = x, .prop = .bg, .token = accent } };
    try t.expectEqualDeep(ref, p.c.edits.items[2]);
    var q = try parse(&s, "color a @accent\ncolor b @\nsize c @pad\n");
    defer q.deinit();
    try t.expectEqualSlices(u32, &.{ 2, 3 }, q.lines(&buf));
    try t.expectEqualStrings("@accent", s.get(q.c.edits.items[0].token.value));
}

test "unicode escapes" {
    var s: Strings = .{};
    defer s.deinit(gpa);
    var p = try parse(&s, "node a label\n  label \"\\u{3a9}\\u{1F600}\"\n");
    defer p.deinit();
    try expectReasons(&p, &.{});
    try t.expectEqualStrings("Ω😀", s.get(p.c.edits.items[1].set.value));
    var q = try parse(&s, "node a label\n  label \"\\u{}\"\n");
    defer q.deinit();
    try t.expectEqual(1, q.rej.items.len);
}

test "a line that is not UTF-8 is a syntax reject" {
    var s: Strings = .{};
    defer s.deinit(gpa);
    var p = try parse(&s, "node a item\n  label bad\xffutf8\n  label \"bad\xc3\"\n  label ok\n");
    defer p.deinit();
    try expectReasons(&p, &.{
        .{ .line = 2, .reason = .syntax },
        .{ .line = 3, .reason = .syntax },
    });
    try t.expectEqual(2, p.c.edits.items.len);
}

test "parse fails cleanly on every allocation failure" {
    const text = "node a item\n  label \"x\"\nstyle s\n  bg 102030\nkey Ctrl+S a\n";
    try t.checkAllAllocationFailures(gpa, struct {
        fn run(a: std.mem.Allocator, src: []const u8) !void {
            var s: Strings = .{};
            defer s.deinit(a);
            var c: Contribution = .{};
            defer c.deinit(a);
            var rej: std.ArrayList(Reject) = .empty;
            defer rej.deinit(a);
            try records.parse(a, &s, src, &c, &rej);
            var live: Contribution = .{};
            defer live.deinit(a);
            var lrej: std.ArrayList(Reject) = .empty;
            defer lrej.deinit(a);
            try records.parseLive(a, &s, src, &live, &lrej);
        }
    }.run, .{text});
}

fn fuzzOne(_: void, smith: *t.Smith) anyerror!void {
    var buf: [1 << 14]u8 = undefined;
    const text = buf[0..smith.slice(&buf)];
    var s: Strings = .{};
    defer s.deinit(gpa);
    var p = parse(&s, text) catch |e| switch (e) {
        error.CapacityExceeded => return, // a declared refusal
        else => return e,
    };
    defer p.deinit();
    // The live parse of the same text gives the same edits and rejects.
    var q: Parsed = .{};
    defer q.deinit();
    try records.parseLive(gpa, &s, text, &q.c, &q.rej);
    try t.expectEqual(p.c.edits.items.len, q.c.edits.items.len);
    try t.expectEqualSlices(Reject, p.rej.items, q.rej.items);
}

test "fuzz: the records parser is total" {
    try t.fuzz({}, fuzzOne, .{});
}
