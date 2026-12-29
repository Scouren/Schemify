//! The highlight and symbol commands through the editor's frame: the net a wire is on is
//! highlighted across the hierarchy and exactly covers elab's net, a bus highlights by every bit,
//! Make symbol / schematic, pins from ports, attach labels and the labels from the highlighted
//! nets. Run from the repository root.
// tidy: allow-file(missing-assertion) tests: expect* are the checks
// tidy: allow-file(allocation-in-loop, missing-reserve) test setup

const std = @import("std");
const t = std.testing;
const doc = @import("../../../entity/doc/doc.zig");
const selection = @import("../../../entity/selection/selection.zig");
const ed = @import("../editor.zig");
const net_members = @import("../net_members.zig");
const base = @import("net_test.zig");
const sim = @import("sim_test.zig");
const waves = @import("../waves.zig");
const Editor = ed.Editor;
const ObjKey = selection.ObjKey;
const gpa = t.allocator;

fn keyOf(e: *const Editor, table: doc.TableId, id: []const u8) ObjKey {
    const d = e.project.doc(e.active().?[0]).?;
    const oid = doc.ObjId.find(id, &d.strings) orelse @panic("no such id");
    return ObjKey.init(table, @backingInt(oid));
}

fn select(b: *sim.Bed, keys: []const ObjKey) !void {
    try b.e.setSelection(keys);
}

fn text(b: *sim.Bed) ![]u8 {
    return b.e.project.doc(b.top).?.canonical(gpa);
}

test "k highlights exactly elab's net, Shift+K clears, select highlighted selects it" {
    var b: sim.Bed = undefined;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    try base.open(&b, arena.allocator(), null);
    defer b.deinit();
    try select(&b, &.{keyOf(&b.e, .wires, "w00006")}); // the VDD rail
    try base.run(&b, "highlight.highlight_selected_net_pins", "");
    try t.expectEqual(@as(usize, 1), b.e.hl.list().len);
    try t.expectEqualStrings("vdd", b.e.hl.list()[0]);
    try t.expectEqualStrings("highlighted: vdd", b.e.status());
    // The oracle is elab's membership: every wire, label and port on a component that
    // carries the clicked component's first bit, and the instance pins on it.
    const cell = b.e.elab.current(&b.e).?;
    const d = b.e.project.doc(b.top).?;
    const n = &cell.nets;
    const bit = n.bitsOf(n.wire_net.items[5])[0];
    var want: std.ArrayList(ObjKey) = .empty;
    defer want.deinit(gpa);
    const tables = [_]struct { doc.TableId, []const doc.ObjId, []const u32 }{
        .{ .wires, d.wires.items(.id), n.wire_net.items },
        .{ .labels, d.labels.items(.id), n.label_net.items },
        .{ .ports, d.ports.items(.id), n.port_net.items },
    };
    for (tables) |tb| for (tb[1], tb[2]) |id, c| {
        if (std.mem.indexOfScalar(u32, n.bitsOf(c), bit) != null) {
            try want.append(gpa, ObjKey.init(tb[0], @backingInt(id)));
        }
    };
    std.mem.sortUnstable(ObjKey, want.items, {}, ObjKey.lessThan);
    try t.expect(want.items.len >= 3);
    try base.run(&b, "highlight.select_hilight_nets_pins", "");
    try t.expectEqualSlices(ObjKey, want.items, b.e.selected());
    // The marks recolour what is highlighted: wires of the net, no other.
    try t.expect(b.e.hl.marks.rows.len > 0);
    try base.run(&b, "highlight.un_highlight_all_net_pins", "");
    try t.expectEqual(@as(usize, 0), b.e.hl.list().len);
}

const RAW = "Title: t\nDate: d\nPlotname: Transient Analysis\nFlags: real\n" ++
    "No. Variables: 3\nNo. Points: 2\nVariables:\n\t0\ttime\ttime\n\t1\tv(vdd)\tvoltage\n" ++
    "\t2\tv(q)\tvoltage\nValues:\n 0\t0.0\n\t1.0\n\t0.0\n 1\t1.0\n\t1.0\n\t1.0\n";

test "a highlight is its design's; the selected net is plotted, highlighted or not" {
    var b: sim.Bed = undefined;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    try base.open(&b, arena.allocator(), null);
    defer b.deinit();
    const plot = "highlight.send_selected_net_pins_to_viewer";
    try base.run(&b, plot, "");
    try t.expectEqualStrings("select a net to plot", b.e.status());
    try select(&b, &.{keyOf(&b.e, .wires, "w00006")}); // the VDD rail
    try base.run(&b, "highlight.highlight_selected_net_pins", "");
    // Another cell in front has none, and this one has its own again.
    const inv = b.e.project.openHandle(try b.e.project.resolve(b.top, "./inv")).?;
    try b.e.session.tabs.openTab(gpa, &b.e.sel, inv, .schematic, false);
    try base.run(&b, "highlight.highlight_selected_net_pins", ""); // nothing is there
    try t.expectEqual(0, b.e.hl.list().len);
    b.e.session.tabs.active = 0;
    try base.run(&b, "options.half_snap_threshold", "");
    try t.expectEqual(1, b.e.hl.list().len);
    try waves.show(&b.e, "a.raw", RAW);
    try base.run(&b, "highlight.un_highlight_all_net_pins", "");
    try select(&b, &.{keyOf(&b.e, .wires, "w00006")});
    try base.run(&b, plot, "");
    try t.expectEqualStrings("plotted VDD", b.e.status());
    try t.expect(std.mem.indexOfScalar(u32, b.e.sim.shown.items, 1) != null);
}

test "un-highlight selected removes only the selected nets" {
    var b: sim.Bed = undefined;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    try base.open(&b, arena.allocator(), null);
    defer b.deinit();
    try select(&b, &.{ keyOf(&b.e, .wires, "w00006"), keyOf(&b.e, .wires, "w00009") });
    try base.run(&b, "highlight.highlight_selected_net_pins", "");
    try t.expectEqual(@as(usize, 2), b.e.hl.list().len);
    try select(&b, &.{keyOf(&b.e, .wires, "w00009")});
    try base.run(&b, "highlight.un_highlight_selected_net_pins", "");
    try t.expectEqual(@as(usize, 1), b.e.hl.list().len);
    try t.expectEqualStrings("vdd", b.e.hl.list()[0]);
}

test "no selection and nothing under the pointer says so" {
    var b: sim.Bed = undefined;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    try base.open(&b, arena.allocator(), null);
    defer b.deinit();
    try base.run(&b, "highlight.highlight_selected_net_pins", "");
    try t.expect(std.mem.indexOf(u8, b.e.status(), "no net under the pointer") != null);
}

test "inside x1 the child's VDD is the same highlighted net" {
    var b: sim.Bed = undefined;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    try base.open(&b, arena.allocator(), null);
    defer b.deinit();
    try select(&b, &.{keyOf(&b.e, .wires, "w00006")});
    try base.run(&b, "highlight.highlight_selected_net_pins", "");
    // Descend into x1: its VDD label is on the net the top highlighted.
    const row = try b.e.project.resolve(b.top, "./inv");
    const child = b.e.project.openHandle(row).?;
    try b.e.session.tabs.pushLevel(gpa, &b.e.sel, child, .schematic, "x1");
    _ = try @import("../frame.zig").step(&b.e, .{}, 3);
    const cell = b.e.elab.current(&b.e).?;
    const cd = b.e.project.doc(child).?;
    const vdd = cell.nets.label_net.items[0]; // label n00001 VDD
    try t.expectEqualStrings("VDD", net_members.netName(cell, vdd));
    try base.run(&b, "highlight.select_hilight_nets_pins", "");
    const key = ObjKey.init(.labels, @backingInt(cd.labels.items(.id)[0]));
    try t.expect(std.mem.indexOfScalar(ObjKey, b.e.selected(), key) != null);
}

const BUS =
    "schemify 1 shbench\n\nwire 0w0001 0 0 100 0\n  bus true\nwire 0w0002 0 100 100 100\n" ++
    "wire 0w0003 0 200 100 200\n\nlabel 0n0001 0 0 R0 d[1:0]\nlabel 0n0002 0 100 R0 d[0]\n" ++
    "label 0n0003 0 200 R0 d[1]\n";

test "a bus highlights by every bit" {
    var b: sim.Bed = undefined;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    try b.init(&.{.{ "bus.shbench", BUS }}, "bus.shbench");
    defer b.deinit();
    _ = try @import("../frame.zig").step(&b.e, .{}, 1);
    const d = b.e.project.doc(b.top).?;
    const w = d.wires.items(.id);
    // The single-bit wire d[0] lights the bus that carries it: wires 0 and 1, not d[1]'s.
    try select(&b, &.{ObjKey.init(.wires, @backingInt(w[1]))});
    try base.run(&b, "highlight.highlight_selected_net_pins", "");
    try base.run(&b, "highlight.select_hilight_nets_pins", "");
    var rows: [2]bool = .{ false, false };
    for (b.e.selected()) |k| {
        if (k.table() != .wires) continue;
        for (w, 0..) |id, i| if (@backingInt(id) == k.key() and i < 2) {
            rows[i] = true;
        };
        try t.expect(k.key() != @backingInt(w[2]));
    }
    try t.expect(rows[0] and rows[1]);
    // The bus itself lights every bit: two keys.
    try base.run(&b, "highlight.un_highlight_all_net_pins", "");
    try select(&b, &.{ObjKey.init(.wires, @backingInt(w[0]))});
    try base.run(&b, "highlight.highlight_selected_net_pins", "");
    try t.expectEqual(@as(usize, 2), b.e.hl.list().len);
}

test "make symbol puts the ports on the box and replaces the pins" {
    var b: sim.Bed = undefined;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    try base.open(&b, arena.allocator(), null);
    defer b.deinit();
    // The cell has a symbol: the window asks before it is replaced.
    try base.run(&b, "symbol.make_symbol_from_schematic", "");
    try t.expect(b.e.dialogs.open.ask.what == .symbol);
    try base.run(&b, "dialog.ask.yes", "");
    _ = try ed.frame.step(&b.e, .{}, 3); // the answer runs the command again
    const s = try text(&b);
    defer gpa.free(s);
    try t.expect(std.mem.indexOf(u8, s, "pin IN in -80 ") != null);
    try t.expect(std.mem.indexOf(u8, s, "pin OUT out 80 ") != null);
    try t.expectEqual(@as(usize, 1), std.mem.count(u8, s, "\nrect "));
    try t.expect(std.mem.indexOf(u8, s, "{name}") != null);
    try base.run(&b, "symbol.make_symbol_from_schematic", "");
    try t.expect(!b.e.dialogs.modal()); // it is what the ports make: nothing to ask
    try base.run(&b, "edit.undo", "");
    const back = try text(&b);
    defer gpa.free(back);
    try t.expect(std.mem.indexOf(u8, back, "pin IN in -40 0") != null);
}

test "make schematic adds a port for a pin without one, pins from ports the reverse" {
    var b: sim.Bed = undefined;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    try base.open(&b, arena.allocator(), null);
    defer b.deinit();
    try select(&b, &.{keyOf(&b.e, .ports, "p00002")});
    try base.run(&b, "edit.delete", "");
    try base.run(&b, "symbol.make_schematic_from_symbol", "");
    var s = try text(&b);
    try t.expect(std.mem.indexOf(u8, s, " R180 OUT") != null);
    gpa.free(s);
    // Every pin has a port now: nothing more to add.
    try base.run(&b, "symbol.make_schematic_from_symbol", "");
    try t.expect(std.mem.indexOf(u8, b.e.status(), "already has a port") != null);
    // Every port has a pin: the command says so.
    try select(&b, &.{keyOf(&b.e, .ports, "p00001")});
    try base.run(&b, "symbol.create_symbol_pins_from_selected_schemat", "");
    try t.expect(std.mem.indexOf(u8, b.e.status(), "without a pin") != null);
    s = try text(&b);
    gpa.free(s);
}

fn noPin(a: std.mem.Allocator, src: []const u8) ![]const u8 {
    return std.mem.replaceOwned(u8, a, src, "pin OUT out 40 0\n", "");
}

test "pins from ports makes a pin for a selected port that has none" {
    var b: sim.Bed = undefined;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    try base.open(&b, arena.allocator(), noPin);
    defer b.deinit();
    try select(&b, &.{keyOf(&b.e, .ports, "p00002")});
    try base.run(&b, "symbol.create_symbol_pins_from_selected_schemat", "");
    const s = try text(&b);
    defer gpa.free(s);
    try t.expect(std.mem.indexOf(u8, s, "pin OUT out 240 0") != null);
}

fn bare(a: std.mem.Allocator, src: []const u8) ![]const u8 {
    const end = std.mem.indexOf(u8, src, "\nwire w00001") orelse return error.NoWires;
    const tail = std.mem.indexOf(u8, src, "\nlabel n00001") orelse return error.NoLabels;
    _ = tail;
    return std.mem.concat(a, u8, &.{ src[0..end], "\n" });
}

test "attach labels names every free pin of the selected instances, once" {
    var b: sim.Bed = undefined;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    try base.open(&b, arena.allocator(), bare);
    defer b.deinit();
    try select(&b, &.{keyOf(&b.e, .instances, "x00001")});
    try base.run(&b, "symbol.attach_net_labels_to_component_instance", "");
    const s = try text(&b);
    defer gpa.free(s);
    // Each name on the side away from the part.
    for ([_][]const u8{ " R180 A\n", " R0 Y\n", " R270 VDD\n", " R90 VSS\n" }) |want| {
        try t.expect(std.mem.indexOf(u8, s, want) != null);
    }
    // A second time every pin touches its label already.
    const before = b.e.project.doc(b.top).?.labels.len;
    try base.run(&b, "symbol.attach_net_labels_to_component_instance", "");
    try t.expectEqual(before, b.e.project.doc(b.top).?.labels.len);
    try t.expect(std.mem.indexOf(u8, b.e.status(), "no unconnected pins") != null);
}

test "list of nets shows the highlight, labels from it attach to the pointer" {
    var b: sim.Bed = undefined;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    try base.open(&b, arena.allocator(), null);
    defer b.deinit();
    try base.run(&b, "symbol.list_of_nets.create_labels_from_highlight_nets", "");
    try t.expect(std.mem.indexOf(u8, b.e.status(), "no highlighted nets") != null);
    try select(&b, &.{keyOf(&b.e, .wires, "w00006")});
    try base.run(&b, "highlight.highlight_selected_net_pins", "");
    try base.run(&b, "symbol.list_of_nets.print_list_of_highlight_nets", "");
    const v = b.e.session.tabs.textView().?;
    try t.expect(std.mem.indexOf(u8, v.body, "vdd") != null);
    _ = b.e.session.tabs.closeActive(gpa); // back to the schematic tab
    try base.run(&b, "symbol.list_of_nets.create_labels_from_highlight_nets_with_i", "");
    const place = switch (b.e.g.tool) {
        .place => |p| p,
        else => return error.NoPlaceTool,
    };
    try t.expectEqual(@as(usize, 1), place.what.paste.len);
    try t.expectEqualStrings("iVDD", place.what.paste[0].fields[4]);
}
