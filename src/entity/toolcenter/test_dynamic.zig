//! Package rows:'s rules (reserved core names, Q9; the runners a package may use; the grant floor;
//! the later package wins), the change log, and the policy on package rows.

const std = @import("std");
const row = @import("row.zig");
const dynamic = @import("dynamic.zig");
const policy = @import("policy.zig");

const gpa = std.testing.allocator;
const Dynamic = dynamic.Dynamic;

const IMPORT =
    \\schemify 1 tools
    \\tool netlist.import2
    \\  effect read
    \\  runs plugin
    \\  field path str required "A project-relative SPICE netlist."
    \\  doc
    \\    | Import a SPICE netlist as Schemify cells,
    \\    | one per subcircuit.
    \\  example
    \\    | {"path":"n2s/opamp.sp"}
    \\
;

fn rejected(d: *Dynamic, src: []const u8) ![]const u8 {
    return switch (try d.add(gpa, 9, src, .read)) {
        .ok => error.Accepted,
        .rejected => |r| r.why,
    };
}

test "a package adds rows; texts unfold; the floor raises the effect" {
    var d: Dynamic = .empty;
    defer d.deinit(gpa);
    const a = (try d.add(gpa, 1, IMPORT, (dynamic.Grants{ .write_project = true }).floor())).ok;
    try std.testing.expectEqual(@as(u16, 1), a.rows);
    const t = d.find("netlist.import2").?;
    const doc = "Import a SPICE netlist as Schemify cells, one per subcircuit.";
    try std.testing.expectEqualStrings(doc, t.doc);
    try std.testing.expectEqual(row.Effect.writes, t.effect);
    try std.testing.expectEqual(row.Group.package, t.group);
    try std.testing.expectEqual(row.Tier.deferred, t.tier);
    try std.testing.expectEqual(@as(u32, 1), t.source.package);
    const v = policy.decide(&t, .agent, &.{}, .{});
    try std.testing.expectEqual(policy.Decision{ .verdict = .ask, .why = .package }, v);
}

test "reserved names, runners and verbs are refused; the file is refused whole" {
    var d: Dynamic = .empty;
    defer d.deinit(gpa);
    const head = "schemify 1 tools\ntool ";
    const tail = "\n  effect read\n  runs plugin\n  doc \"d\"\n  example \"{}\"\n";
    const reserved = "a core tool or command has this name";
    try std.testing.expectEqualStrings(reserved, try rejected(&d, head ++ "doc.read" ++ tail));
    try std.testing.expectEqualStrings(reserved, try rejected(&d, head ++ "edit.undo" ++ tail));
    const reads = head ++ "x.y\n  effect read\n  runs reads\n  doc \"d\"\n  example \"{}\"\n";
    const runners = "a package tool runs plugin, python or command";
    try std.testing.expectEqualStrings(runners, try rejected(&d, reads));
    const verb = "schemify 1 tools\nverb x\n  doc \"d\"\n";
    try std.testing.expectEqualStrings("a package declares no verbs", try rejected(&d, verb));
    const twice = head ++ "x.y" ++ tail ++ "tool x.y" ++ tail;
    try std.testing.expectEqualStrings("two tools of one name", try rejected(&d, twice));
    const cmd = head ++ "x.y\n  effect view\n  runs command view.zoom_full\n" ++
        "  doc \"d\"\n  example \"{}\"\n";
    try std.testing.expectEqual(@as(u16, 1), (try d.add(gpa, 2, cmd, .read)).ok.rows);
    try std.testing.expectEqual(@as(usize, 1), d.rows.len);
}

test "the later package wins a name; removal and updates log changes" {
    var d: Dynamic = .empty;
    defer d.deinit(gpa);
    _ = try d.add(gpa, 1, IMPORT, .read);
    const e1 = d.epoch;
    const second = (try d.add(gpa, 2, IMPORT, .read)).ok;
    try std.testing.expectEqual(@as(u16, 1), second.overrides);
    try std.testing.expectEqual(@as(u32, 2), d.find("netlist.import2").?.source.package);
    try std.testing.expectEqual(@as(usize, 1), d.changesSince(e1).?.len);
    _ = try d.add(gpa, 2, IMPORT, .read);
    try std.testing.expectEqual(@as(usize, 1), d.rows.len);
    try d.remove(gpa, 2);
    try std.testing.expectEqual(@as(usize, 0), d.rows.len);
    const log = d.changesSince(e1).?;
    try std.testing.expectEqual(@as(usize, 4), log.len);
    try std.testing.expectEqual(d.epoch, log[log.len - 1].epoch);
    try d.remove(gpa, 7);
    try std.testing.expectEqual(@as(usize, 0), d.changesSince(d.epoch).?.len);
}

fn provider(comptime name: []const u8, comptime cap: []const u8, comptime runs: []const u8) []const u8 {
    return "schemify 1 tools\ntool " ++ name ++ "\n  effect read\n  runs " ++ runs ++
        "\n  provides " ++ cap ++ "\n  doc \"d\"\n  example \"{}\"\n";
}

test "several packages provide one capability: the shipped one, else the first, else the chosen" {
    var d: Dynamic = .empty;
    defer d.deinit(gpa);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    try std.testing.expectEqual(null, d.provider("layout.check"));
    try std.testing.expectEqual(null, d.provider("layout.generate")); // no capability: null
    const check = "layout.check";
    _ = (try d.addOf(gpa, 5, .{ .name = "late" }, provider("late.run", check, "plugin"), .read)).ok;
    _ = (try d.addOf(gpa, 3, .{ .name = "fake" }, provider("fake.run", check, "plugin"), .read)).ok;
    try std.testing.expectEqualStrings("fake.run", d.provider(check).?.name); // the first started
    const ours: dynamic.Who = .{ .name = "checks", .shipped = true };
    _ = (try d.addOf(gpa, 9, ours, provider("checks.run", check, "plugin"), .read)).ok;
    try std.testing.expectEqualStrings("checks.run", d.provider(check).?.name); // the shipped one
    const all = try d.providers(arena.allocator(), check);
    try std.testing.expectEqualSlices(u32, &.{ 3, 5, 9 }, all);
    // The person's choice answers while it is installed, and nothing else moves.
    try std.testing.expect(d.choose(check, "fake"));
    try std.testing.expectEqualStrings("fake.run", d.provider(check).?.name);
    try std.testing.expectEqual(@as(u32, 3), d.provider(check).?.source.package);
    try std.testing.expectEqual(null, d.provider("layout.view"));
    try d.remove(gpa, 3);
    try std.testing.expectEqualStrings("checks.run", d.provider(check).?.name);
    try std.testing.expect(d.choose(check, "late"));
    try std.testing.expect(d.choose(check, ""));
    try std.testing.expectEqualStrings("checks.run", d.provider(check).?.name);
    try std.testing.expect(!d.choose("layout.generate", "late"));
    // An update of the same package replaces its own provider.
    _ = (try d.addOf(gpa, 9, ours, provider("checks.run2", check, "plugin"), .read)).ok;
    try std.testing.expectEqualStrings("checks.run2", d.provider(check).?.name);
}

test "a package that took a shipped provider's name gives it back" {
    var d: Dynamic = .empty;
    defer d.deinit(gpa);
    const rows = provider("cktimg.draw", "draw", "plugin");
    _ = (try d.addOf(gpa, 0, .{ .name = "fake" }, rows, .read)).ok;
    const ours: dynamic.Who = .{ .name = "cktimg", .shipped = true };
    _ = (try d.addOf(gpa, 1, ours, rows, .read)).ok;
    try std.testing.expectEqual(@as(u32, 1), d.provider("draw").?.source.package);
    const again = try d.addOf(gpa, 0, .{ .name = "fake" }, rows, .read);
    try std.testing.expect(again == .rejected);
}

test "a command row is at least as strict as its command; a provider keeps its name" {
    var d: Dynamic = .empty;
    defer d.deinit(gpa);
    const cmd = "schemify 1 tools\ntool x.y\n  effect read\n  runs command edit.undo\n" ++
        "  doc \"d\"\n  example \"{}\"\n";
    _ = (try d.add(gpa, 1, cmd, .read)).ok;
    const own = row.Effect.of(@import("../commands/cmd.zig").lookup("edit.undo").?.effect());
    try std.testing.expectEqual(own, d.find("x.y").?.effect);
    try std.testing.expect(own != .read);
    _ = (try d.add(gpa, 2, provider("a.draw", "draw", "plugin"), .read)).ok;
    const plain = "schemify 1 tools\ntool a.draw\n  effect read\n  runs plugin\n" ++
        "  doc \"d\"\n  example \"{}\"\n";
    try std.testing.expectEqualStrings("a.draw is the name of the tool that provides draw: " ++
        "give this tool another name", try rejected(&d, plain));
    try std.testing.expectEqual(@as(u32, 2), d.provider("draw").?.source.package);
}

test "the shipped drawing plugin's rows parse and provide draw" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const bundle = std.testing.environ.getPosix("SCHEMIFY_SPRACK") orelse return error.SkipZigTest;
    const file = try std.fs.path.join(a, &.{ bundle, "cktimg_plugin/config/tools.lua" });
    const lua = try std.Io.Dir.cwd().readFileAlloc(std.testing.io, file, a, .limited(1 << 16));
    const sheet = @import("../config/config.zig").sheet;
    const src = (try sheet.records(a, .tools, "tools.lua", lua, .{})).ok;
    var d: Dynamic = .empty;
    defer d.deinit(gpa);
    switch (try d.add(gpa, 0, src, .read)) {
        .ok => {},
        .rejected => |r| {
            std.debug.print("line {d}: {s}\n", .{ r.line, r.why });
            return error.Rejected;
        },
    }
    try std.testing.expectEqualStrings("cktimg.draw", d.provider("draw").?.name);
}

test "a capability must be the core's, a provider must run plugin, a core name stays reserved" {
    var d: Dynamic = .empty;
    defer d.deinit(gpa);
    try std.testing.expectEqualStrings("provides: not a capability of the core", try rejected(
        &d,
        provider("lr.run", "layout.drc", "plugin"),
    ));
    try std.testing.expectEqualStrings("a package tool runs plugin, python or command", try rejected(
        &d,
        provider("lr.run", "layout.check", "reads"),
    ));
    // A package cannot take a core row's name to weaken it: layout.drc and doc.read stay core.
    const reserved = "a core tool or command has this name";
    try std.testing.expectEqualStrings(reserved, try rejected(&d, provider("layout.drc", "layout.check", "plugin")));
    try std.testing.expectEqualStrings(reserved, try rejected(&d, provider("doc.read", "layout.check", "plugin")));
    const twice = "schemify 1 tools\ntool a.one\n  effect read\n  runs plugin\n  provides layout.view\n" ++
        "  doc \"d\"\n  example \"{}\"\ntool a.two\n  effect read\n  runs plugin\n" ++
        "  provides layout.view\n  doc \"d\"\n  example \"{}\"\n";
    try std.testing.expectEqualStrings("two tools of one package provide one capability", try rejected(&d, twice));
    try std.testing.expectEqual(@as(usize, 0), d.rows.len);
}

fn addUpdateRemove(al: std.mem.Allocator) !void {
    var d: Dynamic = .empty;
    defer d.deinit(al);
    _ = (try d.add(al, 1, IMPORT, .read)).ok;
    _ = (try d.add(al, 2, IMPORT, .read)).ok; // overrides package 1's row
    _ = (try d.add(al, 2, IMPORT, .read)).ok; // an update of its own
    try d.remove(al, 2);
}

test "adding, updating and removing a package survive every allocation failure" {
    try std.testing.checkAllAllocationFailures(gpa, addUpdateRemove, .{});
}

test "a package file cut anywhere is added or refused, never a crash or a leak" {
    const header = "schemify 1 tools";
    for (0..IMPORT.len + 1) |n| {
        var d: Dynamic = .empty;
        defer d.deinit(gpa);
        switch (try d.add(gpa, 1, IMPORT[0..n], .read)) {
            .ok => |a| try std.testing.expect(n >= header.len and a.rows <= 1),
            .rejected => |r| try std.testing.expect(r.why.len > 0),
        }
        if (n < header.len) try std.testing.expectEqual(@as(usize, 0), d.rows.len);
    }
}
