//! The netlist and text-tab commands through the editor's frame: `n` queues the netlist file and
//! opens it in a text tab, a gated design writes nothing, find in the tab, Export CDL keeps the
//! dialect, the changelog, About and Help tabs, the highlight list, duplicate and overlapped
//! instances. Run from the repository root.
// tidy: allow-file(missing-assertion) tests: expect* are the checks
// tidy: allow-file(allocation-in-loop, missing-reserve) test setup

const std = @import("std");
const t = std.testing;
const doc = @import("../../../entity/doc/doc.zig");
const ed = @import("../editor.zig");
const frame = @import("../frame.zig");
const sim = @import("sim_test.zig");
const Editor = ed.Editor;
const gpa = t.allocator;

const FIXTURES = "tests/fixtures/scene/inv/";

/// A change of the top cell's text.
pub const Edit = *const fn (std.mem.Allocator, []const u8) anyerror![]const u8;

/// The `inv` fixture's files flat in one directory (`dev:nmos` becomes `./nmos`), with
/// `top.shcomp`'s text passed through `edit`.
pub fn files(a: std.mem.Allocator, edit: ?Edit) ![][2][]const u8 {
    const out = try a.alloc([2][]const u8, 4);
    const names = [_][2][]const u8{
        .{ "top.shcomp", "top.shcomp" },
        .{ "inv.shcomp", "inv.shcomp" },
        .{ "nmos.shprim", "dev/nmos.shprim" },
        .{ "pmos.shprim", "dev/pmos.shprim" },
    };
    for (out, names) |*o, n| {
        const path = try std.fmt.allocPrint(a, "{s}{s}", .{ FIXTURES, n[1] });
        var text: []const u8 = try std.Io.Dir.cwd().readFileAlloc(t.io, path, a, .limited(1 << 20));
        text = try std.mem.replaceOwned(u8, a, text, "dev:", "./");
        if (edit != null and std.mem.eql(u8, n[0], "top.shcomp")) text = try edit.?(a, text);
        o.* = .{ n[0], text };
    }
    return out;
}

/// A bed on the fixture with the top text edited by `edit`, one frame run.
pub fn open(b: *sim.Bed, a: std.mem.Allocator, edit: ?Edit) !void {
    try b.init(try files(a, edit), "top.shcomp");
    _ = try frame.step(&b.e, .{}, 1);
}

/// One frame running `name` with `arg`.
pub fn run(b: *sim.Bed, name: []const u8, arg: []const u8) !void {
    _ = try frame.step(&b.e, .{ .routed = &.{.{ .command = name, .arg = arg }} }, 2);
}

fn view(e: *const Editor) *const @import("../../../entity/session/session.zig").tabs.TextView {
    return e.session.tabs.textView() orelse @panic("no text tab");
}

fn gate(a: std.mem.Allocator, text: []const u8) ![]const u8 {
    return std.mem.replaceOwned(u8, a, text, "  wp 4", "  wp \"1 +\"");
}

fn twin(a: std.mem.Allocator, text: []const u8) ![]const u8 {
    return std.mem.replaceOwned(u8, a, text, "name x2", "name x1");
}

fn copy(a: std.mem.Allocator, text: []const u8) ![]const u8 {
    const extra = "\ninst c00001 ./inv\n  at 0 0 R0\n  name x9\n\nwire w00001";
    return std.mem.replaceOwned(u8, a, text, "\nwire w00001", extra);
}

test "n queues the netlist file and shows it in a text tab" {
    var b: sim.Bed = undefined;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    try open(&b, arena.allocator(), null);
    defer b.deinit();
    try run(&b, "sim.netlist", "");
    const plain = b.e.saves.plain.items;
    try t.expectEqual(@as(usize, 1), plain.len);
    try t.expect(std.mem.endsWith(u8, plain[0].path, "/.schemify/netlist/top.spice"));
    try t.expect(std.ascii.findIgnoreCase(plain[0].bytes, ".subckt inv") != null);
    const v = view(&b.e);
    try t.expectEqualStrings("top.spice (netlist)", v.title);
    try t.expectEqualStrings(std.mem.trimEnd(u8, plain[0].bytes, "\n"), v.body);
    try t.expect(std.mem.startsWith(u8, b.e.status(), "netlist (ngspice) written: "));
    // Editing keys do nothing on a text tab: a command that needs a canvas is refused.
    try run(&b, "edit.delete", "");
    try t.expect(std.mem.startsWith(u8, b.e.status(), "read-only text view"));
}

test "Export CDL writes another dialect and keeps the simulator's" {
    var b: sim.Bed = undefined;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    try open(&b, arena.allocator(), null);
    defer b.deinit();
    try run(&b, "file.export_cdl", "top.cdl");
    try t.expect(std.mem.endsWith(u8, b.e.saves.plain.items[0].path, "/top.cdl"));
    try t.expectEqual(@as(u8, 0), b.e.dialect);
    b.e.session.tabs.switchTab(0); // the netlist tab is read-only: back to the schematic
    try run(&b, "sim.netlist_top_only", "");
    try t.expectEqual(@as(usize, 2), b.e.saves.plain.items.len);
}

test "an expression error blocks the netlist and writes nothing" {
    var b: sim.Bed = undefined;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    try open(&b, arena.allocator(), gate);
    defer b.deinit();
    try run(&b, "sim.netlist", "");
    try t.expect(std.mem.indexOf(u8, b.e.status(), "blocked") != null);
    try t.expectEqual(@as(usize, 0), b.e.saves.plain.items.len);
    try t.expect(b.e.session.tabs.textView() == null);
}

test "the errors of a cell below are listed when they block the netlist, and a click opens it" {
    var b: sim.Bed = undefined;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const all = try files(a, null);
    all[1][1] = try std.mem.replaceOwned(u8, a, all[1][1], "./pmos", "./gone");
    try b.init(all, "top.shcomp");
    defer b.deinit();
    _ = try frame.step(&b.e, .{}, 1);
    const c = &b.e.elab.checks;
    try t.expectEqual(0, c.count(.err));
    try run(&b, "sim.netlist", "");
    try t.expect(std.mem.indexOf(u8, b.e.status(), "blocked") != null);
    try t.expect(c.count(.err) > 0);
    const i = for (c.code.items, 0..) |code, i| {
        if (code.severity() == .err) break i;
    } else unreachable;
    try t.expectEqualStrings("inv", c.cell.items[i]);
    const node = try std.fmt.allocPrint(a, "checks.row.{d}", .{i});
    _ = try frame.step(&b.e, .{ .routed = &.{.{ .command = "checks.pick", .node = node }} }, 3);
    const h, _ = b.e.active().?;
    try t.expect(std.mem.endsWith(u8, b.e.session.docs.pathOf(h).?, "/inv.shcomp"));
}

test "find in the netlist tab lists the numbered lines containing the text" {
    var b: sim.Bed = undefined;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    try open(&b, arena.allocator(), null);
    defer b.deinit();
    try run(&b, "sim.netlist", "");
    try run(&b, "text.find", "SUBCKT");
    const v = view(&b.e);
    var want: usize = 0;
    var lines = std.mem.splitScalar(u8, v.body, '\n');
    while (lines.next()) |l| want += @intFromBool(std.ascii.findIgnoreCase(l, "subckt") != null);
    try t.expect(want > 0);
    try t.expectEqual(@as(u32, @intCast(want)), v.found.?.count);
    try t.expect(std.mem.indexOf(u8, v.found.?.lines, ": ") != null);
    try run(&b, "text.find", "no such text anywhere");
    try t.expectEqual(@as(u32, 0), view(&b.e).found.?.count);
    try run(&b, "text.find", "");
    try t.expect(view(&b.e).found == null);
}

test "edit netlist, changelog, processes, About and Help open their tabs" {
    var b: sim.Bed = undefined;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    try open(&b, arena.allocator(), null);
    defer b.deinit();
    try run(&b, "simulation.edit_netlist", "");
    // The program of this computer opens the file, which is there by then.
    try t.expectEqual(@as(usize, 1), b.e.out.urls.items.len);
    const url = b.e.out.urls.items[0];
    try t.expect(std.mem.endsWith(u8, url, "/.schemify/netlist/top.spice"));
    try std.Io.Dir.cwd().access(t.io, url["file://".len..], .{});
    try run(&b, "simulation.changelog_from_current_hierarchy", "");
    try t.expect(std.mem.indexOf(u8, view(&b.e).body, " top.shcomp") != null);
    // Once, however many instances there are, and when it changed in the person's own time.
    try t.expectEqual(1, std.mem.count(u8, view(&b.e).body, " inv.shcomp"));
    try t.expect(std.mem.indexOf(u8, view(&b.e).body, "\n20") != null);
    try run(&b, "simulation.list_running_sub_processes", "");
    try t.expectEqualStrings("nothing is running", b.e.status());
    try run(&b, "help.about", "");
    try t.expect(std.mem.startsWith(u8, view(&b.e).body, "# Schemify 0."));
    try run(&b, "help.help", "");
    try t.expectEqualStrings("Help", view(&b.e).title);
    try run(&b, "simulation.view_last_job_data", "");
    try t.expectEqualStrings("nothing simulated yet", b.e.status());
}

test "duplicate names select every holder, rename keeps the first, overlapped finds the copy" {
    var b: sim.Bed = undefined;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    try open(&b, arena.allocator(), twin);
    defer b.deinit();
    try run(&b, "highlight.highlight_duplicate_instance_names", "");
    try t.expectEqual(@as(usize, 2), b.e.selected().len);
    try run(&b, "highlight.rename_duplicate_instance_names", "");
    const text = try b.e.project.doc(b.top).?.canonical(gpa);
    defer gpa.free(text);
    try t.expect(std.mem.indexOf(u8, text, "name x1\n") != null);
    try t.expect(std.mem.indexOf(u8, text, "name x2\n") != null);
    try run(&b, "highlight.rename_duplicate_instance_names", "");
    try t.expect(std.mem.indexOf(u8, b.e.status(), "no duplicate") != null);
}

test "select overlapped finds the copy placed on an instance" {
    var b: sim.Bed = undefined;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    try open(&b, arena.allocator(), copy);
    defer b.deinit();
    try run(&b, "highlight.select_overlapped_instances", "");
    try t.expectEqual(@as(usize, 1), b.e.selected().len);
    try t.expectEqual(doc.TableId.instances, b.e.selected()[0].table());
    try t.expect(std.mem.startsWith(u8, b.e.status(), "1 overlapped"));
}
