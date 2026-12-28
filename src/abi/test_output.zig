//! Tests of `output.zig`: its proptests as seeded loops, and the `output_parse.txt` golden (Rust
//! Unicode `trim` of `edit` ops).

const std = @import("std");
const testing = std.testing;
const assert = std.debug.assert;
const output = @import("output.zig");
const Output = output.Output;
const Out = output.Out;
const text = @import("text.zig");
const golden = @import("golden.zig");

fn parseAll(a: std.mem.Allocator, bytes: []const u8) ![]const Output {
    var list: std.ArrayList(Output) = .empty;
    var it = text.chunks(bytes);
    while (it.next()) |chunk| try list.append(a, try Output.parse(a, chunk));
    return list.items;
}

test "builder output parses back" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var out: Out = .{};
    try out.contributeUi(a, "node tools.x item\n  parent menu.tools\n  label \"X\"\n");
    try out.contributeScoped(a, .annotations, "erc pass", "mark R1 warn \"hi\"\n");
    try out.contribute(a, .functions, "");
    try out.edit(a, 4, .commit, "move R1", "set_attr R1 at 10 20\n");
    try out.stage(a, 4, "size", "set_attr M1 w 2u");
    try out.run(a, "lib:tb", "default", "tt", &.{
        .{ .name = "vdd", .value = "1.8" },
        .{ .name = "w", .value = "two words" },
    });
    try out.timer(a, 7, 250);
    try out.logAt(a, .warn, "line\nbreak \"q\"");
    try out.state(a, "set tab.0 label \"a b\"\n");
    try out.state(a, "");
    try out.command(a, "file.save", "");
    try out.command(a, "cell.set", "cell.hdr.doc two words");
    const got = try parseAll(a, out.bytes());
    try testing.expectEqual(12, got.len);
    try testing.expectEqualStrings("set tab.0 label \"a b\"", got[8].state.body);
    try testing.expectEqualStrings("", got[9].state.body);
    try testing.expectEqualStrings("file.save", got[10].command.name);
    try testing.expectEqualStrings("", got[10].command.arg);
    try testing.expectEqualStrings("cell.hdr.doc two words", got[11].command.arg);
    try testing.expectEqual(.ui, got[0].contribute.kind);
    try testing.expectEqualStrings("", got[0].contribute.scope);
    const ui = "node tools.x item\n  parent menu.tools\n  label \"X\"";
    try testing.expectEqualStrings(ui, got[0].contribute.body);
    try testing.expectEqualStrings("erc pass", got[1].contribute.scope);
    try testing.expectEqualStrings("", got[2].contribute.body);
    try testing.expectEqual(4, got[3].edit.doc);
    try testing.expectEqual(.commit, got[3].edit.mode);
    try testing.expectEqual(.stage, got[4].edit.mode);
    try testing.expectEqualStrings("two words", got[5].run.vary[1].value);
    try testing.expectEqual(output.TimerRec{ .id = 7, .ms = 250 }, got[6].timer);
    try testing.expectEqual(.warn, got[7].log.level);
    try testing.expectEqualStrings("line\nbreak \"q\"", got[7].log.text);
}

test "malformed records are parse errors" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const bad = [_][]const u8{
        "frobnicate 1",                  "contribute",             "contribute nonsense",
        "contribute annotations",        "contribute ui extra",    "contribute ui\n  attr x",
        "edit x commit l\n  | op",       "edit 1 maybe l\n  | op", "edit 1 commit l",
        "edit 1 commit l extra\n  | op", "run a b",                "run a b c\n  vary x",
        "run a b c\n  other x y",        "timer 1",                "timer 1 2\n  | body",
        "timer 1 99999999999",           "log loud x",             "log info",
        "log info \"open",               "  orphan",               "state extra",
        "state\n  attr x",               "command",                "command \"a b\"",
        "command x a b",                 "command x\n  | body",
    };
    for (bad) |b| try testing.expectError(error.Parse, Output.parse(arena.allocator(), b));
}

const Rng = struct {
    s: u64,
    fn next(r: *Rng) u64 {
        r.s ^= r.s << 13;
        r.s ^= r.s >> 7;
        r.s ^= r.s << 17;
        return r.s;
    }
};

fn randomAscii(r: *Rng, a: std.mem.Allocator, max: u64, alphabet: ?[]const u8) ![]const u8 {
    var s: std.ArrayList(u8) = .empty;
    for (0..r.next() % (max + 1)) |_| {
        const b: u8 = if (alphabet) |al| al[r.next() % al.len] else @intCast(
            0x20 + r.next() % 0x5f,
        );
        try s.append(a, b);
    }
    assert(s.items.len <= max);
    return s.items;
}

test "logs and scopes round trip, parse never panics (seeded)" {
    var r: Rng = .{ .s = 0x5eed_f00d_1234_abcd };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    for (0..10_000) |_| {
        _ = arena.reset(.retain_capacity);
        const a = arena.allocator();
        const msg = try randomAscii(&r, a, 32, null);
        const scope = try randomAscii(&r, a, 8, null);
        var out: Out = .{};
        try out.log(a, msg);
        try out.contributeScoped(a, .annotations, scope, "mark a info b");
        const got = try parseAll(a, out.bytes());
        try testing.expectEqual(2, got.len);
        try testing.expectEqualStrings(msg, got[0].log.text);
        try testing.expectEqualStrings(scope, got[1].contribute.scope);
        const noise = try randomAscii(&r, a, 96, "abz \n|\"\\");
        var it = text.chunks(noise);
        while (it.next()) |chunk| _ = Output.parse(a, chunk) catch {};
    }
}

test "golden: output_parse" {
    const cases = golden.load(testing.allocator, "output_parse.txt") orelse return error.NoGolden;
    defer golden.free(testing.allocator, cases);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    for (cases.rows) |row| {
        const got = Output.parse(arena.allocator(), row.input);
        const ok = std.mem.startsWith(u8, row.output, "Ok(");
        try testing.expectEqual(ok, if (got) |_| true else |_| false);
    }
}

test "the SDK core's state, command, compare and text records parse back in the host" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var buf: [4096]u8 = undefined;
    var o: @import("schemify_sdk").Out = .init(&buf);
    o.state("set status.msg label \"hi\"\n");
    o.command("file.save", "");
    o.command("view.theme", "two words");
    o.compare(3, "HEAD~1", "schemify 1 shcomp\n\nimpl sch schematic\n");
    o.textTab("a \"title\"", "one\n\ntwo");
    try testing.expect(!o.overflow);
    const got = try parseAll(arena.allocator(), o.slice());
    try testing.expectEqual(5, got.len);
    try testing.expectEqualStrings("set status.msg label \"hi\"", std.mem.trimEnd(u8, got[0].state.body, "\n"));
    try testing.expectEqualStrings("file.save", got[1].command.name);
    try testing.expectEqualStrings("two words", got[2].command.arg);
    try testing.expectEqual(3, got[3].compare.doc);
    try testing.expectEqualStrings("a \"title\"", got[4].text.title);
}
