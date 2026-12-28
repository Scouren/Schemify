//! The cell settings panel over a real editor and the composed default UI (run from the
//! repository root): the panel lists the header, pins, params and impls as fields whose ids
//! name their target, each submitted field commits one undo entry (a refused value says
//! why), added, moved and deleted rows, and the pending port sync shows its diff before it
//! applies.

const std = @import("std");
const t = std.testing;
const editor = @import("../../../interactor/commands/editor.zig");
const pt = @import("present_test.zig");
const root = @import("../contribution.zig");
const gpa = t.allocator;

fn runNode(e: *editor.Editor, name: []const u8, arg: []const u8, node: []const u8) !void {
    var reqs: editor.apply.Reqs = .empty;
    defer reqs.deinit(gpa);
    _ = try editor.dispatch.dispatch(e, &reqs, name, arg, node, .user);
    _ = try editor.apply.applyReqs(e, &reqs);
}

fn frames(e: *editor.Editor) !void {
    _ = try editor.frame.step(e, .{}, 0);
    _ = try editor.frame.step(e, .{}, 1);
}

test "the panel lists the header, pins, params and impls by their ids" {
    var shell: pt.Shell = .{};
    try shell.init();
    defer shell.deinit();
    var e = try pt.open(&shell, "ota5t.shcomp");
    defer e.deinit();
    var m: root.Model = .init(gpa);
    defer m.deinit();
    try t.expect(pt.has(try pt.present(&shell, &e, &m), "remove cell.pane\n"));
    try pt.run(&e, "view.cell", "");
    try frames(&e);
    const a = try gpa.dupe(u8, try pt.present(&shell, &e, &m));
    defer gpa.free(a);
    try t.expect(!pt.has(a, "remove cell.pane"));
    try t.expect(pt.has(a, "node cell.s.hdr label\n  parent cell.page\n"));
    try t.expect(pt.has(a, "node cell.hdr.doc text_input\n  parent cell.hdr.doc.row\n"));
    try t.expect(pt.has(a, "  value \"5-transistor OTA, NMOS input pair\"\n"));
    try t.expect(pt.has(a, "node cell.pin.0.name text_input\n"));
    try t.expect(pt.has(a, "node cell.pin.0.dir=out item\n  parent cell.pin.0.dir\n"));
    try t.expect(pt.has(a, "node cell.param.0.unit text_input\n"));
    try t.expect(pt.has(a, "node cell.add_param button\n"));
    try t.expect(pt.has(a, "node cell.impl.0.title label\n"));
    try t.expect(pt.has(a, "node cell.add_impl.spice button\n"));
    try t.expect(!pt.has(a, "cell.add_impl.schematic")); // a component has exactly one
}

test "fields commit one transaction each and a refusal says why" {
    var shell: pt.Shell = .{};
    try shell.init();
    defer shell.deinit();
    var e = try pt.open(&shell, "ota5t.shcomp");
    defer e.deinit();
    try pt.run(&e, "view.cell", "");
    try frames(&e);
    const h, _ = e.active().?;
    const d = struct {
        fn of(ed: *const editor.Editor, hh: anytype) @TypeOf(ed.project.doc(hh).?) {
            return ed.project.doc(hh).?;
        }
    }.of;
    try runNode(&e, "cell.set", "new doc", "cell.hdr.doc");
    try t.expectEqualStrings("new doc", d(&e, h).headerValue("doc").?);
    try runNode(&e, "cell.set", "", "cell.pin.0.dir=out");
    try t.expectEqual(@import("../../../entity/doc/doc.zig").PinDir.out, d(&e, h).pins.items(.dir)[0]);
    try runNode(&e, "cell.set", "sideways", "cell.pin.0.dir");
    try t.expectEqualStrings("dir must be one of in, out, inout", e.status());
    try runNode(&e, "cell.set", "two words", "cell.pin.0.name");
    try t.expectEqualStrings("a pin name must be one word", e.status());
    // A script names the field in the argument.
    try runNode(&e, "cell.set", "cell.param.0.unit mm", "");
    try runNode(&e, "cell.add_param", "", "cell.add_param");
    try t.expectEqual(@as(usize, 3), d(&e, h).params.len);
    try runNode(&e, "cell.delete", "", "cell.param.2.del");
    try t.expectEqual(@as(usize, 2), d(&e, h).params.len);
    try runNode(&e, "cell.pin_down", "", "cell.pin.0.down");
    try t.expectEqualStrings("INN", d(&e, h).strings.get(d(&e, h).pins.items(.name)[0]));
    try runNode(&e, "edit.undo", "", "");
    try t.expectEqualStrings("INP", d(&e, h).strings.get(d(&e, h).pins.items(.name)[0]));
    // User input never asserts: an empty or unknown language is a status line.
    try runNode(&e, "cell.add_impl", "", "cell.add_impl");
    try t.expectEqualStrings("cell.add_impl: needs a language", e.status());
    try runNode(&e, "cell.add_impl", "cobol", "");
    try t.expectEqualStrings("unknown impl language cobol", e.status());
    try t.expectEqual(@as(usize, 1), d(&e, h).impls.len);
    try runNode(&e, "cell.add_impl", "", "cell.add_impl.spice");
    try t.expectEqual(@as(usize, 2), d(&e, h).impls.len);
    try t.expectEqualStrings("sch", d(&e, h).headerValue("default").?);
}

test "a port sync shows its diff, applies once and is dropped by an edit" {
    var shell: pt.Shell = .{};
    try shell.init();
    defer shell.deinit();
    var e = try pt.open(&shell, "ota5t.shcomp");
    defer e.deinit();
    var m: root.Model = .init(gpa);
    defer m.deinit();
    try pt.run(&e, "view.cell", "");
    try frames(&e);
    const h, _ = e.active().?;
    try runNode(&e, "cell.add_impl", "", "cell.add_impl.spice");
    try runNode(&e, "cell.set", ".subckt ota INP OUT NEW\n.ends", "cell.impl.1.body");
    try frames(&e);
    try runNode(&e, "cell.sync_ports", "", "cell.impl.1.sync");
    try frames(&e);
    const a = try gpa.dupe(u8, try pt.present(&shell, &e, &m));
    defer gpa.free(a);
    try t.expect(pt.has(a, "+ pin NEW inout"));
    try t.expect(pt.has(a, "- pin INN"));
    try t.expect(pt.has(a, "node cell.sync.apply button\n"));
    try runNode(&e, "cell.sync_apply", "", "cell.sync.apply");
    const d = e.project.doc(h).?;
    try t.expectEqual(@as(usize, 3), d.pins.len);
    try t.expectEqualStrings("NEW", d.strings.get(d.pins.items(.name)[2]));
    try t.expect(e.cell.sync == null);
    // A pending sync is for one edit epoch: any edit drops it.
    try runNode(&e, "cell.sync_ports", "", "cell.impl.1.sync");
    try runNode(&e, "cell.set", "x", "cell.hdr.category");
    try t.expect(e.cell.pending(&e, h) == null);
    try runNode(&e, "cell.sync_apply", "", "cell.sync.apply");
    try t.expectEqualStrings("sync pins: nothing pending", e.status());
}

test "field ids decode" {
    const ops = editor.cell_ops;
    try t.expectEqualStrings("prefix", ops.parseField("cell.hdr.prefix").?.field.header);
    const pin = ops.parseField("cell.pin.3.dir=out").?;
    try t.expectEqual(@as(u32, 3), pin.field.pin[0]);
    try t.expectEqualStrings("out", pin.choice.?);
    const fmt = ops.parseField("cell.impl.1.format.spectre").?;
    try t.expectEqualStrings("spectre", fmt.field.format[1]);
    try t.expectEqual(@as(u32, 2), ops.parseField("cell.impl.2.body").?.field.body);
    const not_fields = [_][]const u8{
        "docs.b.1", "cell.pin.x.dir", "cell.hdr.", "cell.hdr.a.b", "cell.foo.1.x", "cell.pin.1",
    };
    for (not_fields) |bad| try t.expect(ops.parseField(bad) == null);
    try t.expectEqual(@as(?u32, 4), ops.buttonRow("cell.pin.4.up", "pin", "up"));
    try t.expectEqual(@as(?u32, null), ops.buttonRow("cell.pin.4.up", "pin", "down"));
}

test "a bench's sources and analyses are its own rows: added, changed, deleted" {
    var shell: pt.Shell = .{};
    try shell.init();
    defer shell.deinit();
    var e = try pt.open(&shell, "ota_ac.shbench");
    defer e.deinit();
    try pt.run(&e, "view.cell", "");
    try frames(&e);
    const h, _ = e.active().?;
    const had = e.project.doc(h).?.codes.len;
    try runNode(&e, "cell.add_bench", "", "cell.add.code.noise");
    try t.expectEqual(had + 1, e.project.doc(h).?.codes.len);
    const text = try std.fmt.allocPrint(gpa, "cell.code.{d}.text", .{had});
    defer gpa.free(text);
    try runNode(&e, "cell.set", "Vin in 0 0.9\n.noise v(out) Vin dec 5 1 1Meg\n", text);
    const row = try e.project.doc(h).?.record(e.frame.allocator(), .at(.codes, @intCast(had)));
    try t.expectEqualStrings("noise", row.fields[0]);
    try t.expectEqual(@as(usize, 2), row.verbatim.len);
    try t.expectEqualStrings(".noise v(out) Vin dec 5 1 1Meg", row.verbatim[1]);
    const del = try std.fmt.allocPrint(gpa, "cell.code.{d}.del", .{had});
    defer gpa.free(del);
    try runNode(&e, "cell.delete", "", del);
    try t.expectEqual(had, e.project.doc(h).?.codes.len);
    try runNode(&e, "cell.add_bench", "", "cell.add.code.fft");
    try t.expectEqualStrings("a bench has no block `fft` to add", e.status());
}
