//! `E012`, `E002` and the single-connection `W016` of a cell's own pins are about its schematic. A
//! cell that is only a model has none, so checking it is silent; netlisting it as a top, or a
//! schematic that is picked while empty, still reports.

// tidy: allow-file(allocation-in-loop, missing-reserve) test fixtures: built once per case

const std = @import("std");
const testing = std.testing;
const doc = @import("../../doc/doc.zig");
const common = @import("common.zig");
const incremental = @import("incremental.zig");
const el = @import("elaborate.zig");
const state = @import("../state.zig");
const gpa = common.gpa;

const PINS = "\npin a in 0 0\npin b out 20 0\n\n";
const MODEL = "impl va veriloga\n";
const SCH = "impl sch schematic\n";
const BODY = "\nbody va\n  | module x(a, b); endmodule\n";
const ALL = "E012 a E012 b W016 a W016 b ";

fn codes(a: std.mem.Allocator, rows: anytype, names: anytype) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    for (rows) |v| try out.print(a, "{s} {s} ", .{ v.code.asStr(), names.get(v.param) });
    return out.items;
}

test "only a cell with a schematic is asked for its ports" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const drawn = "port 000001 0 0 R0 a\nport 000002 40 0 R0 b\nwire 000003 0 0 40 0\n";
    const Case = struct {
        kind: []const u8 = "shcomp",
        head: []const u8 = "",
        impls: []const u8,
        rest: []const u8,
        want: []const u8,
    };
    const card = "impl osdi veriloga\n  model card\n";
    for ([_]Case{
        .{ .kind = "shprim", .impls = MODEL, .rest = BODY, .want = "" },
        .{ .kind = "shprim", .impls = card, .rest = "", .want = "" },
        // A schematic that is not begun, beside the model the cell stands for.
        .{ .head = "  default va\n", .impls = SCH ++ MODEL, .rest = BODY, .want = "" },
        // It is what the cell stands for.
        .{
            .head = "  default sch\n",
            .impls = SCH ++ MODEL,
            .rest = BODY,
            .want = "E002 sch " ++ ALL,
        },
        .{ .impls = SCH, .rest = "", .want = "E002 sch " ++ ALL },
        // One line drawn, beside the model: it is a schematic, and misses its ports.
        .{
            .head = "  default va\n",
            .impls = SCH ++ MODEL,
            .rest = "port 000001 0 0 R0 a\nwire 000003 0 0 40 0\n" ++ BODY,
            .want = "E002 sch E012 b W016 a W016 b ",
        },
        .{ .head = "  default va\n", .impls = SCH ++ MODEL, .rest = drawn ++ BODY, .want = "E003" },
    }) |c| {
        const parts = [_][]const u8{
            "schemify 1 ", c.kind, "\n", c.head, PINS, c.impls, "\n", c.rest,
        };
        const path = try std.fmt.allocPrint(a, "x.{s}", .{c.kind});
        var s = try incremental.Session.init(&.{.{ path, try std.mem.concat(a, u8, &parts) }});
        defer s.deinit();
        var st = try s.build();
        defer st.deinit(gpa);
        var e = try el.run(&s.pr.p, s.h, .{ .checking = true });
        defer e.deinit(gpa);
        for ([_][]const u8{
            try codes(a, st.violations.rows.items, &st.names),
            try codes(a, e.violations.rows.items, &e.names),
        }) |got| {
            if (std.mem.eql(u8, c.want, "E003")) {
                try testing.expect(std.mem.startsWith(u8, got, "E003"));
            } else try testing.expectEqualStrings(c.want, got);
        }
    }
}

test "netlisting a model as the top still reports: there is nothing to write" {
    const text = "schemify 1 shprim\n" ++ PINS ++ MODEL ++ BODY;
    var pr = try common.Proj.init(&.{.{ "x.shprim", text }});
    defer pr.deinit();
    var e = try el.run(&pr.p, pr.last(), .{});
    defer e.deinit(gpa);
    try testing.expect(e.violations.blocking());
    try testing.expectEqual(2, e.violations.count(.E012));
}

test "a bench that picks an empty schematic hears of it, one that takes the model does not" {
    const x = "schemify 1 shcomp\n  default va\n" ++ PINS ++ SCH ++ MODEL ++ BODY;
    const tb = "schemify 1 shbench\n\ninst 000001 ./x\n  at 0 0 R0\n  name X1\n\n" ++
        "wire 000002 0 0 0 20\nwire 000003 0 20 20 20\nwire 000004 20 20 20 0\n\n" ++
        "config s\n  cell ./x sch\n";
    var pr = try common.Proj.init(&.{ .{ "x.shcomp", x }, .{ "tb.shbench", tb } });
    defer pr.deinit();
    for ([_]?[]const u8{ null, "s" }) |config| for ([_]bool{ false, true }) |checking| {
        var e = try el.run(&pr.p, pr.last(), .{ .config = config, .checking = checking });
        defer e.deinit(gpa);
        const want: usize = if (config == null) 0 else 2;
        try testing.expectEqual(want, e.violations.count(.E012));
    };
}

test "the first line drawn asks for the ports, and undoing it stops that" {
    const text = "schemify 1 shcomp\n  default va\n" ++ PINS ++ SCH ++ MODEL ++ BODY;
    var s = try incremental.Session.init(&.{.{ "x.shcomp", text }});
    defer s.deinit();
    var st = try s.build();
    defer st.deinit(gpa);
    const ops = (try doc.optext.opsFromText(s.ar(), "insert wire 000001 0 0 40 0\n", .shcomp)).ok;
    for (0..2) |_| {
        try testing.expectEqual(0, st.violations.rows.items.len);
        _ = try st.recompute(gpa, s.src(), (try s.commit(ops)).?);
        try testing.expectEqual(2, st.violations.count(.E012));
        const undone = try s.edit(.undo);
        _ = try st.recompute(gpa, s.src(), undone[1]);
    }
    try testing.expectEqual(0, st.violations.rows.items.len);
}
