//! What the first live evaluation found in the tools, through the tool door, on a copy of the
//! examples' project (an OTA and its bench).
// tidy: allow-file(missing-assertion) tests: expect* are the checks
// tidy: allow-file(allocation-in-loop, missing-reserve) test fixtures

const std = @import("std");
const t = std.testing;
const Allocator = std.mem.Allocator;
const toolcenter = @import("../../../entity/toolcenter/toolcenter.zig");
const call = @import("call.zig");
const errors = @import("errors.zig");
const Listed = @import("ports.zig").Listed;
const session = @import("../eval/session.zig");

const PROJECT = "src/interactor/harness/data/evals/fixtures/examples";
const BENCH = "ota/ota_tb.shbench";
const READ = "{\"cell\":\"" ++ BENCH ++ "\"}";

const Fx = struct {
    w: session.World,
    h: call.Harness,

    fn init(f: *Fx) !void {
        try f.w.init();
        try f.w.copyFixture(PROJECT);
        f.h = f.w.harness(.{ .root = "" });
    }

    fn deinit(f: *Fx) void {
        f.h.deinit();
        f.w.deinit();
    }

    fn ok(f: *Fx, name: []const u8, args: []const u8) ![]const u8 {
        const r = try f.h.call(f.w.arena.allocator(), name, args);
        if (r == .done) return r.done;
        std.debug.print("{s} failed: {s}\n", .{ name, if (r == .err) r.err else "not done" });
        return error.TestUnexpectedResult;
    }

    /// The error of the call as the model reads it.
    fn bad(f: *Fx, name: []const u8, args: []const u8) ![]const u8 {
        const a = f.w.arena.allocator();
        const r = try f.h.call(a, name, args);
        if (r == .err) return errors.say(&f.h, a, name, f.h.class, r.err);
        std.debug.print("{s} should have failed: {s}\n", .{ name, r.done });
        return error.TestUnexpectedResult;
    }
};

fn has(text: []const u8, part: []const u8) !void {
    if (session.has(text, part)) return;
    std.debug.print("missing `{s}` in:\n{s}\n", .{ part, text });
    return error.TestExpectedEqual;
}

fn hasNot(text: []const u8, part: []const u8) !void {
    if (!session.has(text, part)) return;
    std.debug.print("unwanted `{s}` in:\n{s}\n", .{ part, text });
    return error.TestExpectedEqual;
}

test "netlist.read of a bench says what it measures: no second read of the file" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const r = try f.ok("netlist.read", READ);
    try has(r, "\"vars\":[\"CL=1p min 0.5p max 2p dist gauss 30f\",\"VIN=0.9\"]");
    try has(r, "\"outputs\":[\"vend = at(v(out), 0.9u)\"]");
    try has(r, "\"specs\":[\"vend min 0.5 max 1.3\"]");
    try has(r, "\"corners\":[\"tt lib ../models/models.lib tt\"]");
    try has(r, "\"montecarlo\":[\"mismatch samples 2 seed 1\"]");
    try has(r, "\"sweeps\":[\"vin var VIN values 0.8 0.9\"]");
    try has(r, "\"analyses\":[\".op\",\".tran 1n 1u\"]");
    try has(r, "\"code\":[{\"name\":\"tran\",\"lang\":\"spice\",\"text\":\"VS vdd 0 1.8\\n");
    try has(r, "CLOAD out 0 {CL}\\n.op\\n.tran 1n 1u\"}]");
    // A cell has none of it.
    const cell = try f.ok("netlist.read", "{\"cell\":\"ota/ota.shcomp\"}");
    try hasNot(cell, "\"specs\":");
    try hasNot(cell, "\"code\":");
}

test "netlist.read of a bench: model cards are withheld and counted, long code is cut" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.w.arena.allocator();
    const text = f.w.read(BENCH).?;
    const card = "\n  | .model nx nmos level=1\n  | + vto=0.4321\n  | R9 after 0 1k\n";
    try f.w.write(BENCH, try std.mem.concat(a, u8, &.{ text, card[1..] }));
    const r = try f.ok("netlist.read", READ);
    try hasNot(r, "0.4321");
    try has(r, "R9 after 0 1k");
    try has(r, "\"withheld\":\"2 lines of model cards");
    var long: std.ArrayList(u8) = .empty;
    try long.appendSlice(a, text);
    for (0..2000) |i| try long.print(a, "  | * line {d} of a bench that goes on and on\n", .{i});
    try f.w.write(BENCH, long.items);
    const cut = try f.ok("netlist.read", READ);
    try t.expect(cut.len < 8 << 10);
    try has(cut, "more lines: doc.read");
    try has(cut, "\"specs\":[\"vend min 0.5 max 1.3\"]");
}

test "doc.read says how many lines were withheld, what they were and what to use" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const path = "{\"path\":\"models/models.lib\"}";
    const r = try f.ok("doc.read", path);
    try hasNot(r, "vto"); // the scrub is as it was
    try has(r, "\"lines_total\":13");
    try has(r, "\"withheld\":\"6 lines of model cards");
    try has(r, "pdk.devices");
    const page = try f.ok("doc.read", "{\"path\":\"models/models.lib\",\"limit\":3}");
    try has(page, "\"withheld\":\"1 line of model cards");
    try hasNot(try f.ok("doc.read", "{\"path\":\"" ++ BENCH ++ "\"}"), "withheld");
}

test "doc.read counts the lines of a kit's files apart" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const line = "vth0_thing = 0.4523 tox = 4.1e-9\n";
    try f.w.write(".schemify/pdks/x/all.spice", line);
    const deck = ".include .schemify/pdks/x/all.spice\n" ++ line ++ ".model n nmos\nR1 a b 1\n";
    try f.w.write("a.sp", deck);
    const r = try f.ok("doc.read", "{\"path\":\"a.sp\"}");
    try hasNot(r, "0.4523");
    try has(r, "\"withheld\":\"1 line of model cards and 1 line of a kit's files");
}

test "a held resource is busy: wait for the task, then repeat; nothing that contradicts it" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.w.arena.allocator();
    for ([_][2][]const u8{
        .{ "sim.mc: t2 holds it: wait for it (task.status)", "Wait for t2 (task.status), then" },
        .{
            "sim.run: all 4 job slots or the 1 licence seat are in use: wait for one (task.list)",
            "Wait for one to end (task.list, task.status), then",
        },
        .{
            "64 tasks are running: wait for one (task.status)",
            "Wait for one to end (task.list, task.status), then",
        },
        .{
            "ota/tb.shbench: its run is still going: wait for it with task.status (task.list " ++
                "names it)",
            "Wait for one to end (task.list, task.status), then",
        },
    }) |row| {
        const class = errors.classify(null, row[0]);
        try t.expectEqualStrings("busy", @tagName(class));
        const said = try errors.say(&f.h, a, "sim.run", class, row[0]);
        try has(said, "[busy] ");
        try has(said, row[1]);
        try has(said, "repeat this call");
        try hasNot(said, "refused");
    }
    const other = errors.classify(null, "netlist.stage: the name M1 is in use in this cell");
    try t.expectEqualStrings("refused", @tagName(other));
}

test "an unknown name near a deferred tool says how that tool is reached, with its arguments" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const r = try f.bad("waves.list.placeholder", "{}");
    try has(r, "nearest: waves.list");
    try has(r, "waves.list is reached through tools.call {\"name\":\"waves.list\",\"args\":{");
    try has(r, "\"bench\":");
    const none = try f.bad("project.info.placeholder", "{}");
    try has(none, "tools.call {\"name\":\"project.info\",\"args\":{}}");
    // An essential tool is called by its name.
    try hasNot(try f.bad("doc.reed", "{}"), "tools.call {");
}

test "file.list: an empty directory name is the project root, as null is" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const root = try f.ok("file.list", "{\"dir\":null}");
    try t.expectEqualStrings(root, try f.ok("file.list", "{\"dir\":\"\"}"));
    try t.expectEqualStrings(root, try f.ok("file.list", "{\"glob\":null,\"dir\":\" \"}"));
    try t.expectEqualStrings(root, try f.ok("file.list", "{\"dir\":\"\",\"glob\":null}"));
    // An optional text written "" is no text, whichever it is (three of three live seeds).
    try t.expectEqualStrings(root, try f.ok("file.list", "{\"dir\":\"\",\"glob\":\" \"}"));
    const lines = try f.ok("file.search", "{\"query\":\"schemify\",\"glob\":null}");
    const blank = "{\"query\":\"schemify\",\"glob\":\"\"}";
    try t.expectEqualStrings(lines, try f.ok("file.search", blank));
    _ = try f.bad("file.search", "{\"query\":\"\"}");
    _ = try f.bad("file.list", "{\"dir\":\"..\"}");
    _ = try f.bad("doc.read", "{\"path\":\"\"}"); // a required name is still needed
    // Asked first, then answered: the same arguments.
    f.h.policy = .{ .user = "ask file.list\n" };
    const a = f.w.arena.allocator();
    const asked = (try f.h.call(a, "file.list", "{\"dir\":\"\"}")).ask.id;
    try t.expectEqualStrings(root, (try f.h.answer(a, asked, true)).done);
}

const Loaded = struct {
    fn list(_: *anyopaque, _: Allocator) Allocator.Error![]const Listed {
        return &.{ .{ .name = "cktimg", .version = "1.2.0" }, .{ .name = "notes" } };
    }
};

test "packages.list without a store connection lists what this run has loaded" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    var here: u8 = 0;
    f.h.ports.plugins = .{ .ctx = &here, .list = Loaded.list };
    const r = try f.ok("packages.list", "{\"kind\":null}");
    try has(r, "{\"packages\":[{\"kind\":\"plugin\",\"name\":\"cktimg\",\"version\":\"1.2.0\"");
    try has(r, "\"name\":\"notes\",\"version\":null");
    try has(r, "\"note\":");
    _ = try f.ok("packages.list", "{\"kind\":\"plugin\"}");
    // Of the other kinds this run knows nothing, and an empty list would say there are none.
    _ = try f.bad("packages.list", "{\"kind\":\"pdk\"}");
    // A run with rows but no list of packages names them by their tools.
    f.h.ports.plugins = null;
    var dyn: toolcenter.Dynamic = .empty;
    defer dyn.deinit(t.allocator);
    const src = "schemify 1 tools\n\ntool mine.one\n  group design\n  effect read\n" ++
        "  runs plugin\n  doc\n    | One.\n  example\n    | {}\n";
    const added = try dyn.add(t.allocator, 3, src, .read);
    if (added != .ok) std.debug.print("rows: {s}\n", .{added.rejected.why});
    try t.expect(added == .ok);
    f.h.ports.dyn = &dyn;
    try has(try f.ok("packages.list", "{\"kind\":null}"), "\"name\":\"mine\"");
    f.h.ports.dyn = null;
    try has(try f.bad("packages.list", "{\"kind\":null}"), "not reachable from this run");
}

test "tools.list of everything answers the groups, and stays small" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    for ([_][]const u8{ "{\"limit\":100}", "{\"limit\":60,\"source\":\"core\"}" }) |args| {
        const r = try f.ok("tools.list", args);
        try t.expect(r.len < 2 << 10);
        try has(r, "\"groups\":[");
        try has(r, "\"group\":\"waves\",\"tools\":");
        try has(r, "\"total\":1");
    }
    try has(try f.ok("tools.list", "{\"group\":\"waves\"}"), "{\"tools\":[{\"name\":\"waves.");
    // The default page of every group is cut by size, and the next one starts where it ended.
    const page = try f.ok("tools.list", "{\"group\":null,\"source\":null}");
    try t.expect(page.len < 7 << 10);
    const rows = std.mem.count(u8, page, "{\"name\":");
    var buf: [64]u8 = undefined;
    try has(page, try std.fmt.bufPrint(&buf, "more tools: offset {d}\"", .{rows}));
    try has(try f.ok("tools.list", "{\"limit\":5}"), "\"more\":\"");
    try has(try f.ok("tools.list", "{\"limit\":5,\"offset\":100}"), "{\"tools\":[{\"name\"");
}

const LONE = "label n09999 900 -30 R0 stray\n";
const LONE_R = "inst d09999 core:res\n  at 900 0 R0\n  name R9\n  value 1k\n";

test "check and netlist.emit: no W016 for a net the bench's code drives, and every other one" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.w.arena.allocator();
    for ([_][]const u8{ "check", "netlist.emit" }) |tool| {
        try hasNot(try f.ok(tool, READ), "W016");
    }
    // The source of `ib` gone: that net really has one connection, and the code's other words
    // (a comment, a .print, an expression) connect nothing.
    const text = f.w.read(BENCH).?;
    const gone = try std.mem.replaceOwned(u8, a, text, "IB vdd ib 10u", "* IB vdd ib 10u");
    const words = try std.mem.concat(a, u8, &.{ gone, "  | .print tran v(ib)\n" });
    try f.w.write(BENCH, words);
    for ([_][]const u8{ "check", "netlist.emit" }) |tool| {
        const r = try f.ok(tool, READ);
        try has(r, "net `ib` has a single connection");
        try hasNot(r, "net `vdd` has");
    }
    // A value that is spelled as a net, and a wrong name in the code, hide nothing.
    const value = try std.mem.replaceOwned(u8, a, text, "IB vdd ib 10u", "IB vdd ibx ib");
    try f.w.write(BENCH, value);
    try has(try f.ok("check", READ), "net `ib` has a single connection");
    for ([_][]const u8{
        ".subckt s a b\n  | IB vdd ib 10u\n  | .ends", // a subcircuit's nets are its own
        ".control\n  | let ib vdd\n  | .endc",
        "XB vdd ibx ib w=1", // the subcircuit's name
        "EB vdd ibx value={v(ib)}",
    }) |line| {
        const other = try std.mem.replaceOwned(u8, a, text, "IB vdd ib 10u", line);
        try f.w.write(BENCH, other);
        const r = try f.ok("check", READ);
        try has(r, "net `ib` has a single connection");
    }
    // A continued line connects, whatever the case.
    const split = try std.mem.replaceOwned(u8, a, text, "IB vdd ib 10u", "IB\n  | + VDD IB 10u");
    try f.w.write(BENCH, split);
    try hasNot(try f.ok("check", READ), "W016");
}

test "check: a cell's own lone net is told even when the bench's code has a net of that name" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.w.arena.allocator();
    const cell = f.w.read("ota/ota.shcomp").?;
    const l = std.mem.indexOf(u8, cell, "\nlabel ").?;
    const p = std.mem.indexOf(u8, cell, "\nport ").?;
    const all = .{ cell[0..l], "\n", LONE_R, cell[l .. p - 1], "\n", LONE, cell[p..] };
    try f.w.write("ota/ota.shcomp", try std.mem.concat(a, u8, &all));
    const text = f.w.read(BENCH).?;
    try f.w.write(BENCH, try std.mem.concat(a, u8, &.{ text, "  | RX stray 0 1k\n" }));
    try has(try f.ok("check", "{\"cell\":\"ota/ota.shcomp\"}"), "single connection");
    try has(try f.ok("check", READ), "net `stray` has a single connection");
}

const CARDS = "* before\n.model nx nmos level=1\n+ vto=0.4321\n+ kp=3.21e-4\n* between\n" ++
    "R1 a b\n+ 7.5k\n  .MODEL px pmos\n\t+ vto=-0.4321\n* after\n";

test "doc.read: no page that starts inside a model card shows the rest of the card" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.w.arena.allocator();
    try f.w.write("cards.sp", CARDS);
    const kits = @import("../../../entity/harness/harness.zig").kits;
    const clean = (try kits.scrub(a, CARDS, &.{}, &.empty)).text;
    // Every page against the obvious twin: the whole file scrubbed, then looked at.
    for (0..12) |offset| for (1..12) |limit| {
        const fmt = "{{\"path\":\"cards.sp\",\"offset\":{d},\"limit\":{d}}}";
        const r = try f.ok("doc.read", try std.fmt.allocPrint(a, fmt, .{ offset, limit }));
        const Page = struct { text: []const u8, lines_total: usize, more: []const u8 = "" };
        const page = try std.json.parseFromSliceLeaky(Page, a, r, .{
            .ignore_unknown_fields = true,
        });
        try t.expectEqual(@as(usize, 10), page.lines_total);
        var lines = std.mem.tokenizeScalar(u8, page.text, '\n');
        while (lines.next()) |l| try has(clean, l);
        // Pages go on by lines of the file, so one after the other shows all of what may be.
        if (offset + limit >= 10) continue;
        const next = try std.fmt.allocPrint(a, "offset {d}", .{offset + limit});
        try t.expect(std.mem.endsWith(u8, page.more, next));
    };
    // What is left out is counted; a continued element is no card.
    const inside = try f.ok("doc.read", "{\"path\":\"cards.sp\",\"offset\":2,\"limit\":1}");
    try has(inside, "\"text\":\"\",\"withheld\":\"1 line of model cards");
    const rest = try f.ok("doc.read", "{\"path\":\"cards.sp\",\"offset\":3}");
    try has(rest, "\"text\":\"R1 a b\\n+ 7.5k\",\"withheld\":\"5 lines of model");
    try has(try f.ok("doc.read", "{\"path\":\"cards.sp\",\"offset\":6,\"limit\":1}"), "+ 7.5k");
}

test "file.search and artifact.read scrub the whole text before they cut it" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.w.arena.allocator();
    try f.w.write("cards.sp", CARDS);
    try has(try f.ok("file.search", "{\"query\":\"0.4321\"}"), "\"total\":0");
    try has(try f.ok("file.search", "{\"query\":\"kp=3\"}"), "\"total\":0");
    const id = try @import("state.zig").keep(&f.h, CARDS);
    for (0..CARDS.len) |offset| {
        const fmt = "{{\"id\":\"{s}\",\"offset\":{d}}}";
        const r = try f.ok("artifact.read", try std.fmt.allocPrint(a, fmt, .{ &id, offset }));
        try hasNot(r, "vto");
        try hasNot(r, "kp=3");
    }
}

test "a comment or a blank line inside a card does not end it" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.w.arena.allocator();
    const gaps = [_][]const u8{
        "* note", "", "  ", "\t* note", "$ note", "; note", "// n", "\r",
    };
    for (gaps) |gap| {
        const card = "R0 a b 1\n.model nx nmos\n+ vto=0.4321\n{s}\n+ kp=3.21e-4\n{s}\n{s}\n" ++
            "+ tox=4.1n\nR1 a b 7.5k\n+ tc=1\n";
        const text = try std.fmt.allocPrint(a, card, .{ gap, gap, gap });
        try f.w.write("cards.sp", text);
        for (0..10) |offset| {
            const fmt = "{{\"path\":\"cards.sp\",\"offset\":{d}}}";
            const r = try f.ok("doc.read", try std.fmt.allocPrint(a, fmt, .{offset}));
            for ([_][]const u8{ "vto", "kp=3", "tox" }) |hid| try hasNot(r, hid);
        }
        const whole = try f.ok("doc.read", "{\"path\":\"cards.sp\"}");
        try has(whole, "\"text\":\"R0 a b 1\\nR1 a b 7.5k\\n+ tc=1\"");
        for ([_][]const u8{ "kp=3", "tox" }) |hid| {
            const ask = "{{\"query\":\"{s}\",\"glob\":\"cards.sp\"}}";
            const q = try std.fmt.allocPrint(a, ask, .{hid});
            try has(try f.ok("file.search", q), "\"total\":0");
        }
    }
}

const PASTED = "vth0_thing = 0.4523 tox = 4.1e-9";

test "a record's prefix hides neither a card nor a kit's line: doc.read, file.search" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.w.arena.allocator();
    try f.w.write(".schemify/pdks/x/all.spice", PASTED ++ "\n");
    const text = f.w.read(BENCH).?;
    const more = "  | .include .schemify/pdks/x/all.spice\n  | " ++ PASTED ++
        "\n  | .model nx nmos level=1\n  | * note\n  | + vto=0.4321\n  | R9 a 0 1k\n";
    try f.w.write("tb.shbench", try std.mem.concat(a, u8, &.{ text, more }));
    const r = try f.ok("doc.read", "{\"path\":\"tb.shbench\"}");
    try hasNot(r, "0.4321");
    try hasNot(r, "0.4523");
    try has(r, "R9 a 0 1k");
    try has(r, "3 lines of model cards and 1 line of a kit's files");
    for ([_][]const u8{ "0.4321", "0.4523" }) |hid| {
        const q = try std.fmt.allocPrint(a, "{{\"query\":\"{s}\"}}", .{hid});
        try has(try f.ok("file.search", q), "\"total\":0");
    }
}

test "file.stage keeps the lines that doc.read withheld, or is refused" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.w.arena.allocator();
    try f.w.write("cards.sp", CARDS);
    const args = struct {
        fn of(al: Allocator, text: []const u8) ![]const u8 {
            const v = .{ .path = "cards.sp", .text = text, .label = "x" };
            return std.fmt.allocPrint(al, "{f}", .{std.json.fmt(v, .{})});
        }
    };
    const shown = "* before\nR1 a b\n+ 7.5k\n";
    const why = try f.bad("file.stage", try args.of(a, shown));
    try has(why, "file.stage: cards.sp: doc.read withholds 7 lines of it");
    try hasNot(why, "vto");
    try t.expectEqual(@as(usize, 0), f.h.files.items.len);
    // One line short of them is still a loss; all of them, with the rest changed, is none.
    const short = try std.mem.replaceOwned(u8, a, CARDS, "+ kp=3.21e-4\n", "");
    try has(try f.bad("file.stage", try args.of(a, short)), "withholds 1 line of it");
    const kept = try std.mem.replaceOwned(u8, a, CARDS, "R1 a b", "R1 a c");
    _ = try f.ok("file.stage", try args.of(a, kept));
    // A file that has none, and one that is not there yet.
    try f.w.write("cards.sp", "R1 a b 1k\n");
    _ = try f.ok("file.stage", try args.of(a, shown));
    try f.w.tmp.dir.deleteFile(t.io, "cards.sp");
    _ = try f.ok("file.stage", try args.of(a, shown));
}

/// A stage door that takes everything: the guard is before it.
const Takes = struct {
    n: u32 = 0,

    fn port(s: *Takes) @import("ports.zig").Stage {
        return .{ .ctx = s, .run = run, .text = none };
    }

    fn run(
        ctx: *anyopaque,
        _: []const u8,
        _: []const u8,
        _: []const u8,
    ) Allocator.Error!?[]const u8 {
        const s: *Takes = @ptrCast(@alignCast(ctx));
        s.n += 1;
        return null;
    }

    fn none(_: *anyopaque, _: Allocator, _: []const u8) Allocator.Error!?[]const u8 {
        return null;
    }
};

test "edit.stage: a code block written anew keeps the lines that were withheld, or is refused" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.w.arena.allocator();
    var takes: Takes = .{};
    f.h.ports.stage = takes.port();
    const text = f.w.read(BENCH).?;
    const card = "  | .model nx nmos level=1\n  | + vto=0.4321\n  | R9 a 0 1k\n";
    try f.w.write(BENCH, try std.mem.concat(a, u8, &.{ text, card }));
    const args = struct {
        fn of(al: Allocator, ops: []const u8) ![]const u8 {
            const v = .{ .path = BENCH, .ops = ops, .label = "x" };
            return std.fmt.allocPrint(al, "{f}", .{std.json.fmt(v, .{})});
        }
    };
    const put = "put code tran tran spice\n  | VS vdd 0 1.8\n  | .tran 1n 1u\n";
    const anew = "delete code tran\ninsert code tran spice\n  | VS vdd 0 1.8\n";
    const renamed = "delete code tran\ninsert code other spice\n  | VS vdd 0 1.8\n";
    const gone = "delete code tran\n";
    for ([_][]const u8{ put, anew, renamed, gone }) |ops| {
        const why = try f.bad("edit.stage", try args.of(a, ops));
        try has(why, "doc.read withholds 2 lines of it");
        try hasNot(why, "vto");
    }
    try t.expectEqual(@as(u32, 0), takes.n);
    const whole = "put code tran tran spice\n  | VS vdd 0 1.7\n  | .model nx nmos level=1\n" ++
        "  | + vto=0.4321\n";
    const other = "insert code more spice\n  | RX a 0 1k\n";
    const value = "set_field var CL 1 2p\n";
    for ([_][]const u8{ whole, other, value }) |ops| {
        _ = try f.ok("edit.stage", try args.of(a, ops));
    }
    try t.expectEqual(@as(u32, 3), takes.n);
}

test "python.run: the cut start of a stream shows no rest of a card" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.w.arena.allocator();
    const op_mod = @import("python_op.zig");
    _ = try f.ok("file.list", "{}"); // the door knows the kits from its first call
    const dir = try std.fs.path.join(a, &.{ f.w.root, "run" });
    const op: op_mod.Op = .{ .dir = dir, .rel = "run", .request = "{}" };
    for ([_][]const u8{
        ".model nx nmos level=1\n+ ", // cut inside the card's line
        ".model nx nmos level=1\n* note\n\n+ ", // and after a comment
    }) |head| {
        // Every place the 4 KiB can begin at, from inside the card's head on.
        for (0..head.len + 24) |from| {
            var s: std.ArrayList(u8) = .empty;
            try s.appendSlice(a, head);
            try s.appendSlice(a, "vto=0.4321\n+ kp=3.21e-4\nend of cards\n");
            const pad = op_mod.STREAM_MAX + from - s.items.len;
            try s.appendNTimes(a, 'x', pad - 1);
            try s.append(a, '\n');
            try f.w.write("run/stdout.txt", s.items);
            try f.w.write("run/stderr.txt", s.items);
            const l = try op_mod.left(&f.h, a, op);
            for ([_]@import("../../platform/platform.zig").fs.Tail{ l.stdout, l.stderr }) |stream| {
                const said = try op_mod.text(a, stream);
                try hasNot(said, "vto");
                try hasNot(said, "kp=3");
                try hasNot(said, "0.4321");
                try has(said, "xxx");
            }
        }
    }
    // A stream that was not cut keeps its first line, and a card in it goes by its `.model` line.
    try f.w.write("run/stdout.txt", "+ 1 test passed\n.model nx nmos\n+ vto=0.4321\nok\n");
    const l = try op_mod.left(&f.h, a, op);
    try t.expectEqualStrings("+ 1 test passed\nok\n", try op_mod.text(a, l.stdout));
}

test "sim.log: no page that starts inside a model card shows the rest of the card" {
    var f: Fx = undefined;
    try f.init();
    defer f.deinit();
    const a = f.w.arena.allocator();
    const dir = ".schemify/runs/0123456789abcdef";
    try f.w.write("tb.shbench", f.w.read(BENCH).?);
    try f.w.write(dir ++ "/bench", "tb\n");
    try f.w.write(dir ++ "/results", "x\n");
    try f.w.write(dir ++ "/0/stdout.log", CARDS);
    const kits = @import("../../../entity/harness/harness.zig").kits;
    const clean = (try kits.scrub(a, CARDS, &.{}, &.empty)).text;
    for (0..12) |offset| for (1..12) |limit| {
        const fmt = "{{\"bench\":\"tb.shbench\",\"offset\":{d},\"limit\":{d}}}";
        const r = try f.ok("sim.log", try std.fmt.allocPrint(a, fmt, .{ offset, limit }));
        const Page = struct { text: []const u8, lines_total: usize };
        const page = try std.json.parseFromSliceLeaky(Page, a, r, .{
            .ignore_unknown_fields = true,
        });
        try t.expectEqual(@as(usize, 10), page.lines_total);
        var lines = std.mem.tokenizeScalar(u8, page.text, '\n');
        while (lines.next()) |l| try has(clean, l);
    };
}
