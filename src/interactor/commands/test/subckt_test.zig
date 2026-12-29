//! `symbol.make_schematic_and_symbol_from_selected` through the editor's frame on the `inv`
//! fixture: the second inverter of the buffer moves into `top_sub1.shcomp` with a port per cut net,
//! an instance of it replaces it, the parent's edit is one undo entry, and an empty selection is
//! refused. Run from the repository root.
// tidy: allow-file(missing-assertion) tests: expect* are the checks

const std = @import("std");
const t = std.testing;
const doc = @import("../../../entity/doc/doc.zig");
const scene = @import("../../../entity/scene/scene.zig");
const frame = @import("../frame.zig");
const sim = @import("sim_test.zig");
const net = @import("net_test.zig");
const gpa = t.allocator;

const CMD = "symbol.make_schematic_and_symbol_from_selected";

fn canonical(b: *sim.Bed) ![]u8 {
    return b.e.project.doc(b.e.active().?[0]).?.canonical(gpa);
}

test "the selected instance moves into a new cell and an instance of it replaces it" {
    var b: sim.Bed = undefined;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    try net.open(&b, arena.allocator(), null);
    defer b.deinit();
    const before = try canonical(&b);
    defer gpa.free(before);
    try net.run(&b, CMD, "");
    try t.expectEqualStrings("select the components to move into a new cell", b.e.status());
    const d = b.e.project.doc(b.e.active().?[0]).?;
    const x2 = for (0..d.instances.len) |i| {
        if (std.mem.eql(u8, d.strings.get(d.instances.items(.name)[i]), "x2")) {
            break scene.ObjKey.init(.instances, @backingInt(d.instances.items(.id)[i]));
        }
    } else unreachable;
    try b.e.setSelection(&.{x2});
    // A person is asked what the cell is called; a name no netlist takes is refused.
    try net.run(&b, CMD, "");
    try t.expect(b.e.dialogs.open.text.purpose == .new_cell);
    try t.expectEqualStrings("top_sub1", b.e.dialogs.open.text.typed);
    try net.run(&b, "dialog.enter_text.ok", "my cell");
    _ = try frame.step(&b.e, .{}, 3);
    try t.expectEqual(@as(usize, 0), b.e.saves.jobs.items.len);
    const why = "my cell: a cell's name is one word of letters, digits, _ - + and .";
    try t.expectEqualStrings(why, b.e.dialogs.open.text.note); // the dialog stays
    try net.run(&b, "dialog.close", "");
    try net.run(&b, CMD, "top_sub1");
    try t.expectEqualStrings("new cell top_sub1 with 4 port(s)", b.e.status());
    const jobs = b.e.saves.jobs.items;
    try t.expectEqual(@as(usize, 1), jobs.len);
    try t.expect(std.mem.endsWith(u8, jobs[0].path, "/top_sub1.shcomp"));
    // The new cell: a port and a pin per cut net, the instance's rank-3 neighbours not copied.
    const sub: []const u8 = jobs[0].bytes.?;
    try t.expect(std.mem.indexOf(u8, sub, "impl sch schematic") != null);
    for ([_][]const u8{ "mid", "OUT", "VDD", "VSS" }) |n| {
        const pin = try std.fmt.allocPrint(gpa, "pin {s} ", .{n});
        defer gpa.free(pin);
        try t.expect(std.mem.indexOf(u8, sub, pin) != null);
    }
    try t.expect(std.mem.indexOf(u8, sub, " ./inv\n") != null); // the moved instance
    // The parent: x2 gone, an instance of the new cell in.
    const after = try canonical(&b);
    defer gpa.free(after);
    try t.expect(std.mem.indexOf(u8, after, "name x2") == null);
    try t.expect(std.mem.indexOf(u8, after, " ./top_sub1\n") != null);
    try t.expectEqual(@as(usize, 0), b.e.selected().len);
    try net.run(&b, "edit.undo", "");
    const undone = try canonical(&b);
    defer gpa.free(undone);
    try t.expectEqualStrings(before, undone);
}
