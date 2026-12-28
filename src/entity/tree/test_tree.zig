//! The tests, and the ladder goldens: each of the 6 JSON lines of the `ladder.json` flattens to
//! rows whose `text` is the matching block of `ladder.txt` and whose `toJson` writes the line back
//! byte for byte.

const std = @import("std");
const assert = std.debug.assert;
const testing = std.testing;
const json = @import("../json/json.zig");
const tree = @import("tree.zig");

const gpa = testing.allocator;

// tidy: allow-fn(too-many-parameters) mirrors the test helper; test code only
fn node(
    depth: u16,
    path: []const u8,
    cell: []const u8,
    imp: []const u8,
    lang: []const u8,
    va: u32,
    end: u32,
) tree.Node {
    assert(end > 0);
    assert(cell.len > 0);
    return .{
        .depth = depth,
        .path = path,
        .cell = cell,
        .imp = imp,
        .lang = lang,
        .flags = .{ .veriloga = std.mem.eql(u8, lang, "veriloga"), .elaborated = true },
        .devices = 0,
        .va = va,
        .end = end,
    };
}

test "veriloga is the lang or a spice body loading an hdl" {
    try testing.expect(tree.isVeriloga("veriloga", ""));
    try testing.expect(tree.isVeriloga("spice", ".model m x\n  .HDL \"a.va\""));
    try testing.expect(!tree.isVeriloga("spice", ".include \"a.hdl\"\n* .hdl"));
    try testing.expect(!tree.isVeriloga("spice", ""));
    try testing.expect(!tree.isVeriloga("schematic", ".hdl \"a.va\""));
    try testing.expect(!tree.isVeriloga("verilog", ".hdl \"a.v\""));
}

test "text draws siblings and pads columns" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var nodes: tree.Nodes = .empty;
    for ([_]tree.Node{
        node(0, "", "top", "schematic", "schematic", 1, 4),
        node(1, "/A", "a", "schematic", "schematic", 1, 3),
        node(2, "/A/B", "b", "beh", "veriloga", 1, 3),
        node(1, "/C", "c", "schematic", "schematic", 0, 4),
    }) |n| try nodes.append(a, n);
    var out: std.ArrayList(u8) = .empty;
    try tree.text(a, nodes.slice(), &out);
    try testing.expectEqualStrings(
        \\top        schematic       va=1
        \\├─ A a     schematic       va=1
        \\│  └─ B b  beh (veriloga)  va=1
        \\└─ C c     schematic       va=0
        \\count_va = 1
        \\
    , out.items);
}

const Open = struct { obj: json.Node, row: u32, next: u32 };

/// Pre-order rows from a tree JSON line, with an explicit stack.
fn flatten(a: std.mem.Allocator, t: *const json.Tree, root: json.Node, nodes: *tree.Nodes) !void {
    assert(nodes.len == 0);
    var stack: std.ArrayList(Open) = .empty;
    for (t.items(t.get(root, "roots").?)) |r| {
        try stack.append(a, .{ .obj = r, .row = try push(a, t, r, 0, nodes), .next = 0 });
        while (stack.items.len > 0) {
            const top = &stack.items[stack.items.len - 1];
            const kids = t.items(t.get(top.obj, "children").?);
            if (top.next == kids.len) {
                nodes.items(.end)[top.row] = @intCast(nodes.len);
                stack.items.len -= 1;
                continue;
            }
            const k = kids[top.next];
            top.next += 1;
            const depth: u16 = @intCast(stack.items.len);
            try stack.append(a, .{ .obj = k, .row = try push(a, t, k, depth, nodes), .next = 0 });
        }
    }
    assert(stack.items.len == 0);
}

fn push(
    a: std.mem.Allocator,
    t: *const json.Tree,
    o: json.Node,
    depth: u16,
    nodes: *tree.Nodes,
) !u32 {
    assert(t.tagOf(o) == .obj);
    const s = struct {
        fn f(tt: *const json.Tree, oo: json.Node, k: []const u8) []const u8 {
            return tt.asStr(tt.get(oo, k).?).?;
        }
        fn b(tt: *const json.Tree, oo: json.Node, k: []const u8) bool {
            return tt.asBool(tt.get(oo, k).?).?;
        }
        fn n(tt: *const json.Tree, oo: json.Node, k: []const u8) u32 {
            return @intFromFloat(tt.asNum(tt.get(oo, k).?).?);
        }
    };
    const row: u32 = @intCast(nodes.len);
    try nodes.append(a, .{
        .depth = depth,
        .path = s.f(t, o, "path"),
        .cell = s.f(t, o, "cell"),
        .imp = s.f(t, o, "impl"),
        .lang = s.f(t, o, "lang"),
        .flags = .{
            .veriloga = s.b(t, o, "veriloga"),
            .fundamental = s.b(t, o, "fundamental"),
            .elaborated = s.b(t, o, "elaborated"),
        },
        .va = s.n(t, o, "va"),
        .devices = s.n(t, o, "devices"),
        .end = row + 1,
    });
    assert(nodes.len == row + 1);
    return row;
}

test "golden: the recorded ladder text and JSON" {
    const io = testing.io;
    const js = try std.Io.Dir.cwd().readFileAlloc(
        io,
        "tests/fixtures/cli/tree/ladder.json",
        gpa,
        .limited(1 << 20),
    );
    defer gpa.free(js);
    const txt = try std.Io.Dir.cwd().readFileAlloc(
        io,
        "tests/fixtures/cli/tree/ladder.txt",
        gpa,
        .limited(1 << 20),
    );
    defer gpa.free(txt);
    var blocks = std.mem.splitSequence(u8, txt, "# retired: ");
    _ = blocks.next();
    var lines = std.mem.tokenizeScalar(u8, js, '\n');
    var n: u32 = 0;
    while (lines.next()) |line| : (n += 1) {
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var t: json.Tree = .empty;
        const root = (try json.parse(&t, a, line)).ok;
        var nodes: tree.Nodes = .empty;
        try flatten(a, &t, root, &nodes);
        var out: std.ArrayList(u8) = .empty;
        try tree.text(a, nodes.slice(), &out);
        const block = blocks.next().?;
        const body = block[std.mem.indexOfScalar(u8, block, '\n').? + 1 ..];
        try testing.expectEqualStrings(body, out.items);
        var t2: json.Tree = .empty;
        const back = try tree.toJson(&t2, a, null, nodes.slice());
        var w: std.ArrayList(u8) = .empty;
        try json.write(&t2, back, a, &w);
        try testing.expectEqualStrings(line, w.items);
    }
    try testing.expectEqual(6, n);
}
