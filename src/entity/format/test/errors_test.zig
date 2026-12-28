//! Negative space: every diagnostic code the reader declares, with its position. `E021` is tested
//! in reader.zig with a small limit.

const std = @import("std");
const format = @import("../format.zig");
const common = @import("common.zig");

const gpa = std.testing.allocator;
const expect = std.testing.expect;
const BENCH = "schemify 1 shbench\n";

/// Asserts `t` fails with `code` at `line:col` (col 0 = not checked), all errors.
fn fails(t: []const u8, code: format.Code, line: u32, col: u32) !void {
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    defer diags.deinit(gpa);
    if (format.parse(gpa, t, &diags)) |doc| {
        var d = doc;
        d.deinit(gpa);
        std.debug.print("parsed but should fail:\n{s}\n", .{t});
        return error.TestUnexpectedResult;
    } else |e| try std.testing.expectEqual(error.Invalid, e);
    for (diags.items) |d| try expect(!d.code.isWarning());
    for (diags.items) |d| {
        if (d.code != code) continue;
        errdefer std.debug.print("{f}\nfor:\n{s}\n", .{ d, t });
        try std.testing.expectEqual(line, d.line);
        if (col != 0) try std.testing.expectEqual(col, d.col);
        return;
    }
    for (diags.items) |d| std.debug.print("{f}\n", .{d});
    std.debug.print("no {s} for:\n{s}\n", .{ code.asStr(), t });
    return error.TestUnexpectedResult;
}

fn ok(t: []const u8) !void {
    var doc = try common.parsed(gpa, t);
    doc.deinit(gpa);
}

fn notOk(t: []const u8) !void {
    var doc = (try common.tryParse(gpa, t)) orelse return;
    doc.deinit(gpa);
    return error.TestUnexpectedResult;
}

fn fixedPoint(t: []const u8) !void {
    var doc = try common.parsed(gpa, t);
    defer doc.deinit(gpa);
    const w = try format.write(gpa, &doc);
    defer gpa.free(w);
    try std.testing.expectEqualStrings(t, w);
}

test "stroke attributes on every graphic" {
    try ok("schemify 1 shprim\npin A in 0 0\nimpl s spice\nline 0 0 1 0\n  width 2\n" ++
        "  dash 1\nrect 0 0 1 1\n  width 2\n" ++
        "arc 0 0 1 0 90\n  dash 3\ncircle 0 0 1\n  width 3\n  dash 2\npoly 0 0 1 0 1 1\n" ++
        "  width 2\n");
    try fails(
        "schemify 1 shprim\npin A in 0 0\nimpl s spice\ncircle 0 0 1\n  width thick\n",
        .E029,
        5,
        0,
    );
}

test "E022 coordinates" {
    try fails("schemify 1 shbench\nwire 0abc 0 0 1.0005 0\n", .E022, 2, 15);
    try fails("schemify 1 shbench\nnoconn 0abc 2147484 0\n", .E022, 2, 13);
    try fails("schemify 1 shbench\ninst 0abc ./x\n  at 0.1234 0 R0\n  name X\n", .E022, 3, 6);
    try ok("schemify 1 shbench\nnoconn 0abc 2147483.647 -2147483.648\n");
    try ok("schemify 1 shbench\nnoconn 0abc 1.5000 0\n");
}

test "E023 rank order" {
    try fails(
        "schemify 1 shcomp\nimpl s schematic\ninst 0abc ./x\n  at 0 0 R0\n  name X\npin A in 0 0\n",
        .E023,
        6,
        1,
    );
    try ok("schemify 1 shbench\nwire 1abc 0 0 1 0\ninst 0abc ./x\n  at 0 0 R0\n  name X\n");
}

test "E024 duplicate names and attributes" {
    try fails("schemify 1 shprim\npin A in 0 0\npin A out 1 1\nimpl s spice\n", .E024, 3, 1);
    try fails(
        "schemify 1 shbench\ninst 0abc ./x\n  at 0 0 R0\n  at 1 1 R0\n  name X\n",
        .E024,
        4,
        3,
    );
    try fails("schemify 1 lock\nlocked lib a git x 0\nlocked lib a git y 1\n", .E024, 3, 1);
    try ok("schemify 1 shbench\nvar W 1\noutput W 1\ncorner tt\n  lib m tt\n  lib m ff\n");
    try ok("schemify 1 lock\nlocked lib a git x 0\nlocked plugin a git x 0\n");
}

test "E025 kind rules" {
    try fails("schemify 1 shcomp\npin A in 0 0\n", .E025, 1, 1);
    try fails("schemify 1 shcomp\nimpl a schematic\nimpl b schematic\n", .E025, 1, 1);
    try fails("schemify 1 shprim\npin A in 0 0\nimpl s schematic\n", .E025, 1, 1);
    try fails("schemify 1 shprim\nimpl s spice\n", .E025, 1, 1);
    try fails("schemify 1 shprim\npin A in 0 0\n", .E025, 1, 1);
    try fails("schemify 1 shprim\npin A in 0 0\nimpl s spice\nimpl v veriloga\n", .E025, 1, 1);
    try ok("schemify 1 shprim\n  default s\npin A in 0 0\nimpl s spice\nimpl v veriloga\n");
    try notOk(
        "schemify 1 shcomp\nimpl s schematic\nimpl v spice\n  format spice x\n" ++
            "  format cdl y\n  default s\n",
    );
}

test "E026 zero-length wire" {
    try fails("schemify 1 shbench\nwire 0abc 5 5 5.000 5\n", .E026, 2, 1);
    try ok("schemify 1 shbench\nwire 0abc 5 5 5 5.001\n");
}

test "E027 unknown record" {
    try fails("schemify 1 shbench\nhologram 1 2\n  knob 3\n", .E027, 2, 1);
    try fails("schemify 1 shbench\npin A in 0 0\n", .E027, 2, 1);
    try fails("schemify 1 config\ninst 0abc ./x\n", .E027, 2, 1);
    const comp = "schemify 1 shcomp\nimpl s schematic\n";
    try ok(comp ++ "code m spice\n  | .model d d\n");
    try fails(comp ++ "corner tt\n", .E027, 3, 1);
    try fails(comp ++ "output g 1\n", .E027, 3, 1);
    try fails("schemify 1 shprim\npin A in 0 0\nimpl s spice\ncode m spice\n", .E027, 4, 1);
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    defer diags.deinit(gpa);
    try std.testing.expectError(
        error.Invalid,
        format.parse(gpa, "schemify 1 shbench\nhologram 1 2\n  knob 3\n  | x\n", &diags),
    );
    try std.testing.expectEqual(@as(usize, 1), diags.items.len);
    try ok("schemify 2 shbench\nhologram 1 2\n  knob 3\n");
}

test "journal files keep every record at version 1" {
    const body = "tx 3 17 \"move it\"\n  | set_attr inst 0abc at 1 2 R0\n\n# why\n" ++
        "inverse 3\n  knob 1\n  | put inst 0abc ./x\n\ntx 2 1 b\n";
    try fails(BENCH ++ body, .E027, 2, 1);
    const t = "schemify 1 journal\n\n" ++ body;
    var doc = try common.parsed(gpa, t);
    defer doc.deinit(gpa);
    try std.testing.expectEqual(format.FileKind.journal, doc.fileKind());
    try std.testing.expectEqual(@as(u32, 4), doc.recordCount());
    for ([_][]const u8{ "tx", "inverse", "tx" }, 1..) |w, r| {
        try std.testing.expectEqualStrings(w, doc.recordWord(@intCast(r)));
        try std.testing.expectEqual(format.RecordKind.unknown, doc.recordKind(@intCast(r)));
    }
    try std.testing.expectEqual(@as(usize, 1), doc.commentTexts(2).len());
    try std.testing.expectEqualStrings(" why", doc.commentTexts(2).get(0));
    try fixedPoint(t);
    try fails("schemify 1 journal\ntx \"open\n", .E028, 2, 0);
}

test "E028 lexical" {
    try fails("\u{feff}schemify 1 shbench\n", .E028, 1, 1);
    try fails("", .E028, 1, 1);
    try fails("schematic 1 shbench\n", .E028, 1, 1);
    try fails("schemify one shbench\n", .E028, 1, 10);
    try fails("schemify 0 shbench\n", .E028, 1, 10);
    try fails("schemify 1 shthing\n", .E028, 1, 12);
    try fails("schemify 1 shbench extra\n", .E028, 1, 20);
    try fails("schemify1 shbench\n", .E028, 1, 1);
    try fails("schemify 1 shbench\nschemify 1 shbench\n", .E028, 2, 1);
    try fails("schemify 1 shbench\n1wire 0abc 0 0 1 0\n", .E028, 2, 1);
    try fails("schemify 1 shbench\nwi$re 0abc 0 0 1 0\n", .E028, 2, 3);
    try fails("schemify 1 shbench\nvar W \"unterminated\n", .E028, 2, 7);
    try fails("schemify 1 shbench\nvar W \"bad \\q escape\"\n", .E028, 2, 12);
    try fails("schemify 1 shbench\nvar W \"\\u{d800}\"\n", .E028, 2, 8);
    try fails("schemify 1 shbench\nvar W \"\\u{1234567}\"\n", .E028, 2, 8);
    inline for (.{ "+41", "-41", "+", " 41" }) |sign| {
        try fails("schemify 1 shbench\nvar W \"\\u{" ++ sign ++ "}\"\n", .E028, 2, 8);
    }
    try fails("schemify 1 shbench\nvar W \"a\"b\n", .E028, 2, 10);
    try fails("schemify 1 shbench\nvar W a\"b\n", .E028, 2, 8);
    try fails("schemify 1 shbench\nvar W #x\n", .E028, 2, 7);
    try fails("schemify 1 shbench\nvar W |x\n", .E028, 2, 7);
    try fails("schemify 1 shbench\nvar W a\rb\n", .E028, 2, 8);
    try fails("schemify 1 shbench\nvar W a\x01b\n", .E028, 2, 8);
    try fails("schemify 1 shbench\nprose 0abc\n  |text\n", .E028, 3, 4);
    try fails("schemify 1 shbench\nprose 0abc\n  | a\rb\n", .E028, 3, 6);
    try fails("schemify 1 shbench\n# a\rb\nprose 0abc\n", .E028, 2, 4);
    try fails("schemify 1 shbench\nprose 0abc\n  \"key\" x\n", .E028, 3, 3);
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    defer diags.deinit(gpa);
    try std.testing.expectError(
        error.Invalid,
        format.parse(gpa, "schemify 1 shbench\nvar W \xff\n", &diags),
    );
    const d = diags.items[0];
    try std.testing.expectEqual(format.Code.E028, d.code);
    try std.testing.expectEqual(@as(u32, 2), d.line);
    try std.testing.expectEqual(@as(u32, 7), d.col);
    try std.testing.expectEqual(format.NO_RECORD, d.record);
    try ok("schemify 1 shbench\r\nvar W \"\\u{1F600}\\t\"\r\n");
    try ok("schemify\t01\tshbench  \nvar W 1");
    try ok("schemify 1 shbench\nprose 0abc\n  |\n  | x\n\t|  y\n");
    try notOk("schemify 1 shbench\nvar W \"a\\\"b\" c#d e|f\n");
}

test "E029 shapes" {
    try fails("schemify 1 shbench\nwire 0abc 0 0 1\n", .E029, 2, 1);
    try fails("schemify 1 shbench\nwire 0abc 0 0 1 0 9\n", .E029, 2, 1);
    try fails("schemify 1 shbench\nwire 0abc 0 0 1u 0\n", .E029, 2, 15);
    try fails("schemify 1 shbench\nwire 0ABC 0 0 1 0\n", .E029, 2, 6);
    try fails("schemify 1 shbench\nwire 0abcdefghjkmnp 0 0 1 0\n", .E029, 2, 6);
    try fails("schemify 1 shbench\nlabel 0abc 0 0 R45 vin\n", .E029, 2, 16);
    try fails("schemify 1 shprim\npin A sideways 0 0\nimpl s spice\n", .E029, 2, 7);
    try fails("schemify 1 shprim\npin A in 0 0\nimpl s spice\npoly 0 0 1 1 2\n", .E029, 4, 1);
    try fails(
        "schemify 1 shprim\npin A in 0 0\nimpl s spice\nrect 0 0 1 1\n  fill yes\n",
        .E029,
        5,
        8,
    );
    try fails(
        "schemify 1 shprim\npin A in 0 0\nimpl s spice\nstext 0 0 R0 x\n  hcenter true\n",
        .E029,
        5,
        3,
    );
    try fails("schemify 1 shbench\ninst 0abc ./x\n  name X\n", .E029, 2, 1);
    try fails("schemify 1 shbench\ninst 0abc ./x\n  at 0 0\n  name X\n", .E029, 3, 3);
    try fails("schemify 1 shbench\nwaive 0abc 1abc W\n", .E029, 2, 1);
    try fails("schemify 1 shbench\nconstraint 0abc match\n  member X1\n", .E029, 3, 10);
    try fails("schemify 1 shbench\nmontecarlo mc\n  samples many\n", .E029, 3, 11);
    try fails("schemify 1 shbench\nvar R 1k\n  dist weird 5\n", .E029, 3, 8);
    try fails("schemify 1 shbench\nvar R 1k\n  dist gauss\n", .E029, 3, 3);
    try fails("schemify 1 shbench\nvar R 1k\n  dist gauss 5 abs\n", .E029, 3, 16);
    try fails("schemify 1 shbench\nvar R 1k\n  dist gauss 5\n  dist uniform 5\n", .E024, 4, 3);
    try fails("schemify 1 shbench\noptimize o\n  seed one\n", .E029, 3, 8);
    try fails("schemify 1 shbench\noptimize o\n  corner\n", .E029, 3, 3);
    try fixedPoint("schemify 1 shbench\n\nvar R 1k\n  min 1\n  max 9k\n  dist gauss 5 rel\n\n" ++
        "optimize o\n  goal g target 1m weight 2\n  goal h max\n  vary R\n  " ++
        "config a\n  config b\n  corner ff\n  corner ss\n  seed 7\n");
    try fails("schemify 1 shbench\nvar W 1\n  | text\n", .E029, 2, 1);
    try fails("schemify 1 shbench\n  | text\n", .E029, 1, 1);
    try fails("schemify 1 project\nlib core svn x\n", .E029, 2, 10);
    try ok(
        "schemify 1 shbench\nwire 0abc 0 0 1 0\n  future 1 2 3\ninst 1abc ./x\n  at 0 0 R0\n" ++
            "  name X\n  anything goes here\n",
    );
}

test "W001 duplicate ids warn and point at the later record" {
    var doc = try common.parsed(
        gpa,
        "schemify 1 shbench\nwire 0abc 0 0 1 0\nlabel 0abc 0 0 R0 n\nprose 0abc\n",
    );
    defer doc.deinit(gpa);
    const w = doc.getWarnings();
    try std.testing.expectEqual(@as(usize, 2), w.len);
    for (w) |d| try std.testing.expectEqual(format.Code.W001, d.code);
    try std.testing.expectEqual(@as(u32, 3), w[0].line);
    try std.testing.expectEqual(@as(u32, 2), w[0].record);
    try std.testing.expectEqual(@as(u32, 4), w[1].line);
    try std.testing.expectEqual(@as(u32, 3), w[1].record);
    var bench = try common.parsed(gpa, BENCH);
    defer bench.deinit(gpa);
    try std.testing.expectEqual(@as(usize, 0), bench.getWarnings().len);
}

test "errors are collected in line order and capped" {
    var t: std.ArrayList(u8) = .empty;
    defer t.deinit(gpa);
    try t.appendSlice(gpa, BENCH);
    for (0..200) |i| try t.print(gpa, "wire 0a{d} 0 0 0 0\n", .{i});
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    defer diags.deinit(gpa);
    try std.testing.expectError(error.Invalid, format.parse(gpa, t.items, &diags));
    try std.testing.expectEqual(@as(usize, 64), diags.items.len);
    for (1..diags.items.len) |i| try expect(diags.items[i - 1].line <= diags.items[i].line);
    var buf: [8192]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try format.formatAll(diags.items, &w);
    try expect(std.mem.startsWith(u8, w.buffered(), "2:1: E026 zero-length wire: "));
}

test "shape forms and arity" {
    try fixedPoint("schemify 1 shbench\n\nshape 0abc line 0 0 10 0\n  layer 7\n" ++
        "shape 0abd rect 0 0 10 5\nshape 0abe arc 0 0 5 0 90\n" ++
        "shape 0abf circle 0 0 5\nshape 0abg poly 0 0 10 0 10 10\n  closed true\n");
    inline for (.{
        "shape 0abc line 0 0 10\n", "shape 0abc rect 0 0 10 5 1\n", "shape 0abc arc 0 0 5 0\n",
        "shape 0abc circle 0 0\n",  "shape 0abc poly 0 0 10\n",     "shape 0abc poly 0 0\n",
    }) |bad| try fails(BENCH ++ bad, .E029, 2, 1);
    try fails(BENCH ++ "shape 0abc oval 0 0 5\n", .E029, 2, 0);
    try fails(BENCH ++ "shape 0abc line 0 0 x 0\n", .E029, 2, 0);
    try fails(
        "schemify 1 shprim\npin A in 0 0\nimpl s spice\nshape 0abc line 0 0 1 0\n",
        .E027,
        4,
        0,
    );
}

test "techmap records" {
    try fixedPoint("schemify 1 techmap\n  pdk sky130\n  vdd 1.8\n\nclass nmos core\n" ++
        "  cell sky130_fd_pr:nfet_01v8\n" ++
        "  param W w/1u\n  param L l/1u\n  limits l min 0.15u\nclass nmos io\n" ++
        "  cell sky130_fd_pr:nfet_g5v0d10v5\n  vdd 3.3\n");
    const tm = "schemify 1 techmap\n";
    try fails(tm ++ "class nmos core\n  param W w\n", .E029, 2, 0);
    try fails(tm ++ "class nmos core\n  cell a:b\nclass nmos core\n  cell a:c\n", .E024, 4, 0);
    try fails(tm ++ "class nmos core\n  cell a:b\n  limits l least 1\n", .E029, 4, 0);
    try fails(tm ++ "inst 0abc x:y\n  at 0 0 R0\n", .E027, 2, 0);
    try ok("schemify 1 project\nlib tech map .schemify/pdks/sky130/v1/tech.map\n");
    // `plugin <name> [path <file>]`: the shape of the rest is the package reader's (locate).
    try fails("schemify 1 project\nplugin\n", .E029, 2, 0);
}
