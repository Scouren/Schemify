//! A field that loses the keyboard gives its text back when its command sets a value.
//! What a field gives back is all of its text or nothing: a value longer than the edit buffer is
//! read only and says so, and a paste with no room for all of it is refused and said. For every
//! kind of field, whatever its node is called.
// tidy: allow-file(missing-assertion) window tests: expect* are the checks

const std = @import("std");
const t = std.testing;
const lcgf = @import("lcgf");
const ui = @import("../../../entity/ui/ui.zig");
const view = @import("../ui.zig");

const gpa = t.allocator;
const limits: lcgf.context.Limits = .{ .nodes = 4096, .texts = 2048, .strings = 1 << 18 };
const Event = lcgf.input.Input.Event;
const ENTER = 0x28;
const BACKSPACE = 0x2a;
const CAP = ui.FIELD_MAX;

const Rig = struct {
    const BYTES = lcgf.context.Context.requiredBytes(limits);
    var buf: [BYTES]u8 align(lcgf.mem.column_align) = undefined;
    var ch: view.Chrome = .{};
    strings: ui.Strings = .{},
    tb: ui.UiTables = .{},
    ctx: lcgf.context.Context = undefined,
    out: lcgf.context.Output = undefined,
    /// What the field gave back, the last of it, and how much it refused.
    gave: std.ArrayList(u8) = .empty,
    times: u32 = 0,
    commands: u32 = 0,
    refused: u32 = 0,

    fn init(r: *Rig, kind: []const u8, value: []const u8) !void {
        return r.initFor(kind, value, "c");
    }

    fn initFor(r: *Rig, kind: []const u8, value: []const u8, command: []const u8) !void {
        r.* = .{};
        var text: std.Io.Writer.Allocating = .init(gpa);
        defer text.deinit();
        const w = &text.writer;
        try w.print("style box\n  width 600\nnode w window\nnode any.name {s}\n  parent w\n" ++
            "  style box\n  command {s}\n  input i\n  value \"", .{ kind, command });
        for (value) |b| if (b == '\n') try w.writeAll("\\n") else try w.writeByte(b);
        try w.writeAll("\"\n");
        var c: ui.Contribution = .{};
        defer c.deinit(gpa);
        var rej: std.ArrayList(ui.Reject) = .empty;
        defer rej.deinit(gpa);
        try ui.records.parse(gpa, &r.strings, text.written(), &c, &rej);
        try t.expectEqual(@as(usize, 0), rej.items.len);
        r.tb = try ui.compose(gpa, &r.strings, &c, &.{}, false);
        ch = .{};
        r.ctx = try .init(&buf, limits);
        // The person clicks it.
        for ([_]bool{ false, false, true, false, false }) |left| r.step(&.{}, "", left);
    }

    fn deinit(r: *Rig) void {
        r.gave.deinit(gpa);
        r.tb.deinit(gpa);
        r.strings.deinit(gpa);
    }

    fn key(r: *Rig, code: u8) void {
        const down: Event = .{ .kind = .press, .code = code };
        r.step(&.{ down, .{ .kind = .release, .code = code } }, "", false);
        r.step(&.{}, "", false);
    }

    /// Enter, or in a text area Ctrl+Enter: Enter starts a line there.
    fn submit(r: *Rig, kind: []const u8) void {
        const area = std.mem.eql(u8, kind, "text_area");
        r.step(&.{.{ .kind = .press, .code = ENTER, .mods = .{ .ctrl = area } }}, "", false);
        r.step(&.{.{ .kind = .release, .code = ENTER }}, "", false);
    }

    fn paste(r: *Rig, text: []const u8) void {
        r.step(&.{.{ .kind = .text, .len = @intCast(text.len) }}, text, false);
        r.step(&.{}, "", false);
    }

    fn step(r: *Rig, events: []const Event, text: []const u8, left: bool) void {
        const in: lcgf.input.Input = .{
            .viewport = .{ 800, 600 },
            .pointer = .{ 20, 10 },
            .buttons = .{ .left = left },
            .events = events,
            .text = text,
        };
        const m: view.Model = .{ .t = &r.tb, .s = &r.strings };
        var intents: view.Intents = .{};
        var f = r.ctx.begin(&in);
        view.draw(&f, &m, &ch, &intents);
        r.out = f.end(.{});
        for (intents.slice()) |i| switch (i) {
            .command => |c| {
                r.commands += 1;
                r.take(c.arg);
            },
            .input => |c| r.take(c.text),
            .refused => r.refused += 1,
            else => {},
        };
    }

    fn take(r: *Rig, text: []const u8) void {
        r.times += 1;
        r.gave.clearRetainingCapacity();
        r.gave.appendSlice(gpa, text) catch @panic("OOM");
    }

    /// Whether the window shows `words`.
    fn shows(r: *const Rig, words: []const u8) bool {
        return for (r.ctx.strings) |s| {
            if (std.mem.indexOf(u8, s.buf[0..s.len], words) != null) break true;
        } else false;
    }
};

/// `n` bytes, in lines of 50 with `lines`, a two-byte letter over each byte a buffer may end at.
fn valueOf(a: std.mem.Allocator, n: usize, lines: bool) ![]u8 {
    const v = try a.alloc(u8, n);
    for (v, 0..) |*b, i| {
        b.* = if (lines and i % 50 == 49) '\n' else 'a' + @as(u8, @intCast(i % 26));
    }
    for ([_]usize{ 8192, CAP }) |at| if (at < n) {
        v[at - 1 ..][0..2].* = "é".*;
    };
    return v;
}

test "a field gives back all of its text or nothing" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const sizes = [_]usize{ 0, 8191, 8192, 8193, 13_000, CAP - 1, CAP, CAP + 1, CAP + 9000 };
    for ([_][]const u8{ "text_input", "text_area" }) |kind| for (sizes) |n| {
        const value = try valueOf(arena.allocator(), n, kind.len == "text_area".len);
        var r: Rig = undefined;
        try r.init(kind, value);
        defer r.deinit();
        r.submit(kind); // as it is
        if (n > CAP) {
            for ([_]u8{ BACKSPACE, ENTER }) |k| r.key(k);
            r.paste("x");
            r.submit(kind);
            try t.expectEqual(@as(u32, 0), r.times);
            try t.expect(r.shows("Read-only"));
            continue;
        }
        try t.expectEqualStrings(value, r.gave.items);
        try t.expect(!r.shows("Read-only"));
        if (n == 0) continue;
        // The focused field, and the one that gave the keyboard back with Enter.
        for ([_]bool{ true, false, false }) |left| r.step(&.{}, "", left);
        r.key(BACKSPACE);
        const less = value.len - r.gave.items.len;
        try t.expect(less == 1 or less == 2); // a letter
    };
}

test "a field that loses the keyboard gives its text back when its command sets a value" {
    for ([_][]const u8{ "cell.set", "agent.send" }, 0..) |command, k| {
        var r: Rig = undefined;
        try r.initFor("text_input", "600m", command);
        defer r.deinit();
        r.paste("x");
        r.ctx.inter.focus = 0; // Tab, or a press elsewhere
        r.step(&.{}, "", false);
        try t.expectEqual(@as(u32, @intFromBool(k == 0)), r.commands);
        if (k == 0) try t.expect(std.mem.indexOfScalar(u8, r.gave.items, 'x') != null);
        r.step(&.{}, "", false);
        try t.expect(r.commands < 2); // once
    }
}

test "Enter starts a line in a text area, Ctrl+Enter gives it back" {
    var r: Rig = undefined;
    try r.init("text_area", "a");
    defer r.deinit();
    r.key(ENTER);
    try t.expectEqual(@as(u32, 0), r.commands);
    try t.expect(std.mem.indexOfScalar(u8, r.gave.items, '\n') != null);
    r.submit("text_area");
    try t.expectEqual(@as(u32, 1), r.commands);
}

test "a paste with no room for all of it changes nothing and is said" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    for ([_][]const u8{ "text_input", "text_area" }) |kind| {
        const value = try valueOf(arena.allocator(), CAP - 10, false);
        var r: Rig = undefined;
        try r.init(kind, value);
        defer r.deinit();
        r.paste("0123456789é");
        try t.expectEqual(@as(u32, 0), r.times);
        try t.expectEqual(@as(u32, 1), r.refused);
        r.paste("0123456789");
        try t.expectEqual(@as(usize, CAP), r.gave.items.len);
        try t.expectEqual(@as(u32, 1), r.refused);
        r.paste("x"); // it is full
        try t.expectEqual(@as(u32, 2), r.refused);
        try t.expectEqual(@as(usize, CAP), r.gave.items.len);
        // With all of it selected there is room for as much again.
        r.step(&.{.{ .kind = .press, .code = 0x04, .mods = .{ .ctrl = true } }}, "", false);
        r.paste(try valueOf(arena.allocator(), CAP, false));
        try t.expectEqual(@as(u32, 2), r.refused);
        try t.expectEqualStrings(try valueOf(arena.allocator(), CAP, false), r.gave.items);
    }
}
