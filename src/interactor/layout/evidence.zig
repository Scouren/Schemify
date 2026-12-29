//! Check evidence: what a `layout.check` provider answered for a block, kept at
//! `.schemify/tools/<check>/<block>/result.json` so the readers (`report`: the recomputes, the
//! Layout pane, `layout.report`) never parse a tool's own report format. The file is the
//! provider's JSON object, stamped with the hash of the GDS the check started on (`stamp`,
//! `gds_sha256`): it counts only for a GDS with that hash. An object without a stamp counts
//! when it is newer than the GDS.
//!
//! The provider's object (docs/plugins/layout-check.md):
//!   clean       true | false | null (null: the run gave no verdict, `why` says why)
//!   by_rule     {rule id: violations} (drc, erc)
//!   markers_total, markers [{rule, layer, box_nm}]
//!   mismatches  [text] (lvs: what the comparison says differs)
//!   opens       [net] (lvs: nets left open in the extraction; absent: not checked)
//!   property_errors  true | false (lvs: device properties differ; absent: not checked)
//!   caps, conly_caps  {coupling, ground, coupling_f, ground_f} (pex: rc extraction and the
//!               capacitance-only reference), netlist (pex: the extraction's project path)
//!   why         text (no verdict)
//! The core adds `over_foundry [{cell, box_nm}]` with the stamp: what the GDS draws over the
//! kit's own cells (`foundry.zig`), one more rule of a DRC, whatever the deck says; and to an LVS
//! `netlist_sha256`, the hash of the schematic's netlist it compared.
//!
//! Contents: `Check`, `Result`, `rel`, `hashOf`, `stamp`, `stampNetlist`, `write`, `parse`.
// tidy: allow-file(allocation-in-loop, missing-reserve) cold, per call, in an arena

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const platform = @import("../platform/platform.zig");
const spice = @import("spice.zig");

/// The checks a provider answers.
pub const Check = enum { drc, erc, lvs, pex };

/// Most rules, mismatches and opens one result keeps.
pub const LIST_MAX: usize = 500;

/// Boxes one rule keeps.
pub const AT_MAX: usize = 5;

/// A rule, how often it is broken, and where: at most `AT_MAX` boxes (x0, y0, x1, y1, nm).
pub const Rule = struct { name: []const u8, n: u32, at: []const [4]i32 = &.{} };

/// A provider's answer, parsed.
pub const Result = struct {
    clean: ?bool = null,
    why: []const u8 = "",
    /// Violations per rule, `LIST_MAX` rules at most; `total` counts all of them.
    rules: []const Rule = &.{},
    total: u32 = 0,
    mismatches: []const []const u8 = &.{},
    opens: ?[]const []const u8 = null,
    property_errors: ?bool = null,
    netlist: []const u8 = "",
    /// Hex SHA-256 of the GDS the check started on ("": not stamped).
    gds_sha256: []const u8 = "",
    /// Of the netlist an LVS compared it with.
    netlist_sha256: []const u8 = "",
    /// The program that ran, and its own report, project-relative ("": not said).
    tool: []const u8 = "",
    report: []const u8 = "",
    caps: ?spice.Caps = null,
    conly: ?spice.Caps = null,
};

/// The project-relative path of `check`'s evidence for `block`.
pub fn rel(a: Allocator, check: Check, block: []const u8) Allocator.Error![]const u8 {
    assert(block.len > 0);
    return std.fmt.allocPrint(a, ".schemify/tools/{t}/{s}/result.json", .{ check, block });
}

/// Hex SHA-256 of a file's bytes, as `stamp` writes it.
pub fn hashOf(bytes: []const u8) [64]u8 {
    var d: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &d, .{});
    return std.fmt.bytesToHex(d, .lower);
}

/// `stampOver` of a GDS that draws over no foundry cell, or was not looked at.
pub fn stamp(a: Allocator, json: []const u8, sha: *const [64]u8) Allocator.Error![]const u8 {
    return stampOver(a, json, sha, "[]");
}

/// The provider's object `json` with the core's own members first: the hash of the GDS its check
/// started on and `over`, what that GDS draws over foundry cells (a JSON array). An object with
/// one of these of its own then does not parse (a provider never stamps); text that is no object
/// comes back as it is.
pub fn stampOver(
    a: Allocator,
    json: []const u8,
    sha: *const [64]u8,
    over: []const u8,
) Allocator.Error![]const u8 {
    assert(over.len >= 2);
    const own = "\"gds_sha256\":\"{s}\",\"over_foundry\":{s}";
    return first(a, json, try std.fmt.allocPrint(a, own, .{ sha, over }));
}

/// `json` with the hash of the netlist an LVS compared, a member of the core's like `stamp`'s.
pub fn stampNetlist(
    a: Allocator,
    json: []const u8,
    sha: *const [64]u8,
) Allocator.Error![]const u8 {
    return first(a, json, try std.fmt.allocPrint(a, "\"netlist_sha256\":\"{s}\"", .{sha}));
}

/// Object `json` with `members` before its own; text that is no object as it is.
fn first(a: Allocator, json: []const u8, members: []const u8) Allocator.Error![]const u8 {
    assert(members.len > 0);
    const t = std.mem.trim(u8, json, " \t\r\n");
    if (t.len < 2 or t[0] != '{') return json;
    const rest = std.mem.trimStart(u8, t[1..], " \t\r\n");
    const comma = if (rest[0] == '}') "" else ",";
    return std.fmt.allocPrint(a, "{{{s}{s}{s}", .{ members, comma, rest });
}

/// Writes `json` (the provider's object, stamped) as the evidence of `check` on `block` under
/// `root`; null, or why not. Text that is not a JSON object is refused: nothing is written.
pub fn write(
    io: Io,
    a: Allocator,
    root: []const u8,
    check: Check,
    block: []const u8,
    json: []const u8,
) Allocator.Error!?[]const u8 {
    assert(root.len > 0);
    if (try parse(a, json) == null) return "the provider answered something that is no check result";
    const path = try std.fs.path.join(a, &.{ root, try rel(a, check, block) });
    if (std.fs.path.dirname(path)) |dir| Io.Dir.cwd().createDirPath(io, dir) catch |e|
        return try platform.fail(a, dir, e);
    Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = json }) catch |e|
        return try platform.fail(a, path, e);
    return null;
}

/// The result in `text`, or null when it is not a JSON object.
pub fn parse(a: Allocator, text: []const u8) Allocator.Error!?Result {
    const root = std.json.parseFromSliceLeaky(std.json.Value, a, text, .{}) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (root != .object) return null;
    const o = root.object;
    var r: Result = .{};
    if (o.get("clean")) |c| if (c == .bool) {
        r.clean = c.bool;
    };
    r.why = str(o, "why");
    r.netlist = str(o, "netlist");
    r.mismatches = try strs(a, o, "mismatches");
    if (o.get("opens")) |v| if (v == .array) {
        r.opens = try strs(a, o, "opens");
    };
    if (o.get("property_errors")) |v| if (v == .bool) {
        r.property_errors = v.bool;
    };
    r.gds_sha256 = str(o, "gds_sha256");
    r.netlist_sha256 = str(o, "netlist_sha256");
    r.tool = str(o, "tool");
    r.report = str(o, "report");
    try rulesOf(a, o, &r);
    r.caps = capsOf(o, "caps");
    r.conly = capsOf(o, "conly_caps");
    assert(r.rules.len <= LIST_MAX);
    return r;
}

/// `o`'s rules with their boxes into `r`: `by_rule`, sorted, and one for each foundry cell the
/// GDS draws over (first, and then the result is not clean whatever the deck said).
fn rulesOf(a: Allocator, o: std.json.ObjectMap, r: *Result) Allocator.Error!void {
    assert(r.rules.len == 0);
    var rules: std.ArrayList(Rule) = .empty;
    var total: u32 = 0;
    if (o.get("over_foundry")) |v| if (v == .array) for (v.array.items) |x| {
        if (x != .object or rules.items.len >= LIST_MAX) continue;
        const of = str(x.object, "cell");
        const name = try std.fmt.allocPrint(a, "drawn over foundry cell {s}", .{of});
        r.clean = false;
        total +%= 1;
        const k = for (rules.items, 0..) |y, i| {
            if (std.mem.eql(u8, y.name, name)) break i;
        } else rules.items.len;
        if (k == rules.items.len) try rules.append(a, .{ .name = name, .n = 0 });
        rules.items[k].n += 1;
        try addBox(a, &rules.items[k], x);
    };
    const own = rules.items.len;
    if (o.get("by_rule")) |v| if (v == .object) {
        var it = v.object.iterator();
        while (it.next()) |e| {
            const n = count(e.value_ptr.*);
            total +%= n;
            if (rules.items.len < LIST_MAX) try rules.append(a, .{ .name = e.key_ptr.*, .n = n });
        }
        std.mem.sort(Rule, rules.items[own..], {}, byName);
    };
    if (o.get("markers")) |v| if (v == .array) {
        var at: std.StringHashMapUnmanaged(usize) = .empty;
        for (rules.items[own..], own..) |x, i| try at.put(a, x.name, i);
        for (v.array.items) |m| {
            if (m != .object) continue;
            const i = at.get(str(m.object, "rule")) orelse continue;
            try addBox(a, &rules.items[i], m);
        }
    };
    r.rules = rules.items;
    r.total = total;
    assert(r.rules.len <= LIST_MAX);
}

/// Adds the `box_nm` of marker `m` to `rule`'s boxes, when it is one and there is room.
fn addBox(a: Allocator, rule: *Rule, m: std.json.Value) Allocator.Error!void {
    assert(m == .object);
    if (rule.at.len >= AT_MAX) return;
    const b = m.object.get("box_nm") orelse return;
    if (b != .array or b.array.items.len != 4) return;
    var box: [4]i32 = undefined;
    for (&box, b.array.items) |*k, v| k.* = switch (v) {
        .integer => |i| std.math.cast(i32, i) orelse return,
        .float => |f| if (@abs(f) < 2e9) @intFromFloat(@round(f)) else return,
        else => return,
    };
    const at = try a.alloc([4]i32, rule.at.len + 1);
    @memcpy(at[0..rule.at.len], rule.at);
    // Corners in order (a new value: `box` written from itself would be read half written).
    at[rule.at.len] = .{
        @min(box[0], box[2]), @min(box[1], box[3]),
        @max(box[0], box[2]), @max(box[1], box[3]),
    };
    rule.at = at;
    assert(rule.at.len <= AT_MAX);
}

fn byName(_: void, x: Rule, y: Rule) bool {
    return std.mem.order(u8, x.name, y.name) == .lt;
}

fn str(o: std.json.ObjectMap, key: []const u8) []const u8 {
    const v = o.get(key) orelse return "";
    return if (v == .string) v.string else "";
}

fn count(v: std.json.Value) u32 {
    return switch (v) {
        .integer => |i| @intCast(std.math.clamp(i, 0, std.math.maxInt(u32))),
        .float => |f| @intFromFloat(std.math.clamp(f, 0, 4.0e9)),
        else => 0,
    };
}

fn strs(a: Allocator, o: std.json.ObjectMap, key: []const u8) Allocator.Error![]const []const u8 {
    const v = o.get(key) orelse return &.{};
    if (v != .array) return &.{};
    var out: std.ArrayList([]const u8) = .empty;
    for (v.array.items) |x| {
        if (x == .string and out.items.len < LIST_MAX) try out.append(a, x.string);
    }
    return out.items;
}

fn num(o: std.json.ObjectMap, key: []const u8) f64 {
    const v = o.get(key) orelse return 0;
    return switch (v) {
        .integer => |i| @floatFromInt(i),
        .float => |f| if (std.math.isFinite(f)) f else 0, // a provider's number: untrusted
        else => 0,
    };
}

fn capsOf(o: std.json.ObjectMap, key: []const u8) ?spice.Caps {
    const v = o.get(key) orelse return null;
    if (v != .object) return null;
    return .{
        .coupling = count(v.object.get("coupling") orelse .null),
        .ground = count(v.object.get("ground") orelse .null),
        .coupling_f = num(v.object, "coupling_f"),
        .ground_f = num(v.object, "ground_f"),
    };
}

test "a DRC result parses: rules sorted, the total counts every rule" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r = (try parse(a, "{\"clean\":false,\"by_rule\":{\"met1.2\":2,\"met1.1\":1}," ++
        "\"mismatches\":[\"x\"],\"opens\":[\"n1\"]}")).?;
    try std.testing.expectEqual(@as(?bool, false), r.clean);
    try std.testing.expectEqual(@as(u32, 3), r.total);
    try std.testing.expectEqualStrings("met1.1", r.rules[0].name);
    try std.testing.expectEqual(@as(u32, 2), r.rules[1].n);
    try std.testing.expectEqualStrings("x", r.mismatches[0]);
    try std.testing.expectEqualStrings("n1", r.opens.?[0]);
}

test "a pex result carries both extractions; no verdict is null; not an object is refused" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const r = (try parse(a, "{\"clean\":null,\"caps\":{\"coupling\":2,\"ground\":3," ++
        "\"coupling_f\":3e-15,\"ground_f\":1e-14},\"conly_caps\":{\"coupling\":0,\"ground\":1," ++
        "\"coupling_f\":0,\"ground_f\":2e-14},\"why\":\"w\"}")).?;
    try std.testing.expectEqual(@as(?bool, null), r.clean);
    try std.testing.expectEqual(@as(u32, 2), r.caps.?.coupling);
    try std.testing.expectEqual(@as(f64, 2e-14), r.conly.?.ground_f);
    try std.testing.expect(r.opens == null);
    try std.testing.expect(try parse(a, "[1]") == null);
    try std.testing.expect(try parse(a, "nope") == null);
}

test "a stamp is the object's first member, and a provider's own stamp is refused" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sha = hashOf("gds");
    const r = (try parse(a, try stamp(a, " {\"clean\":true,\"property_errors\":false}\n", &sha))).?;
    try std.testing.expectEqualStrings(&sha, r.gds_sha256);
    try std.testing.expectEqual(@as(?bool, false), r.property_errors);
    try std.testing.expect((try parse(a, try stamp(a, "{ }", &sha))) != null);
    for ([_][]const u8{ "{\"gds_sha256\":\"00\"}", "{\"over_foundry\":[]}" }) |json| {
        try std.testing.expect(try parse(a, try stamp(a, json, &sha)) == null);
    }
    try std.testing.expectEqualStrings("[1]", try stamp(a, "[1]", &sha));
    const both = (try parse(a, try stampNetlist(a, try stamp(a, "{}", &sha), &sha))).?;
    try std.testing.expectEqualStrings(&sha, both.netlist_sha256);
    try std.testing.expectEqualStrings(&sha, both.gds_sha256);
}

test "markers give a rule its first boxes; drawing over a foundry cell is a rule of its own" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const sha = hashOf("gds");
    const over = "[{\"cell\":\"inv\",\"box_nm\":[1,2,3,4]}," ++
        "{\"cell\":\"inv\",\"box_nm\":[5,6,7,8]}]";
    const r = (try parse(a, try stampOver(a, "{\"clean\":true,\"by_rule\":{\"b\":9,\"a\":1}," ++
        "\"markers\":[{\"rule\":\"a\",\"box_nm\":[0,0,1e10,1]}," ++
        "{\"rule\":\"a\",\"box_nm\":[0,0,\"1\",1]}," ++
        "{\"rule\":\"c\",\"box_nm\":[0,0,1,1]},{\"rule\":\"a\",\"box_nm\":[2,3,-1,0.6]},null," ++
        "{\"rule\":\"drawn over foundry cell inv\",\"box_nm\":[0,0,1,1]}]}", &sha, over))).?;
    try std.testing.expectEqual(@as(?bool, false), r.clean);
    try std.testing.expectEqual(@as(u32, 12), r.total);
    try std.testing.expectEqual(@as(usize, 3), r.rules.len);
    try std.testing.expectEqualStrings("drawn over foundry cell inv", r.rules[0].name);
    try std.testing.expectEqual(@as(u32, 2), r.rules[0].n);
    const drawn = [_][4]i32{ .{ 1, 2, 3, 4 }, .{ 5, 6, 7, 8 } };
    try std.testing.expectEqualSlices([4]i32, &drawn, r.rules[0].at);
    try std.testing.expectEqualSlices([4]i32, &.{.{ -1, 1, 2, 3 }}, r.rules[1].at);
    try std.testing.expectEqual(@as(usize, 0), r.rules[2].at.len);
}
