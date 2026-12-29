//! The properties form through the editor's frame: `q`, the three menu commands and a double click
//! open it on one object, with its rows read from the document, its cell and the elab state; what
//! is typed is checked as it is typed and stored by Apply or OK as one undo entry; the form follows
//! the selection, the document and the tab. Run from the repository root.
// tidy: allow-file(missing-assertion) tests: expect* are the checks
// tidy: allow-file(allocation-in-loop, missing-reserve) test setup

const std = @import("std");
const t = std.testing;
const doc = @import("../../../entity/doc/doc.zig");
const scene = @import("../../../entity/scene/scene.zig");
const router = @import("../../../router/dialog.zig");
const dispatch = @import("../dispatch.zig");
const apply = @import("../apply.zig");
const frame = @import("../frame.zig");
const sim = @import("sim_test.zig");
const gpa = t.allocator;

const Request = dispatch.Request;
const Row = router.form.Row;

const DEV =
    \\schemify 1 shprim
    \\  doc "a device"
    \\  prefix M
    \\
    \\pin d inout 0 -20
    \\pin s inout 0 20
    \\
    \\param w 1u
    \\  unit m
    \\  min 0.1u
    \\  max 10u
    \\  doc "drawn width"
    \\param nf 1
    \\  kind int
    \\  min 1
    \\  step 1
    \\param type lvt
    \\  kind choice
    \\  choices lvt svt hvt
    \\param iso false
    \\  kind bool
    \\param area 0
    \\  unit m^2
    \\  computed "w*0.5u"
    \\param model nch
    \\  kind string
    \\
    \\impl spice spice
    \\  format spice "X{name} {d} {s} dev w={w} m={model}"
    \\
;
const TWO =
    \\schemify 1 shcomp
    \\
    \\pin d inout 0 -20
    \\pin s inout 0 20
    \\
    \\param w 3u
    \\
    \\impl sch schematic
    \\
;
const TOP =
    \\schemify 1 shcomp
    \\
    \\pin out inout 0 0
    \\
    \\impl sch schematic
    \\
    \\inst a00001 ./dev
    \\  at 0 0 R0
    \\  name M1
    \\  w 2*wunit
    \\inst a00002 ./dev
    \\  at 400 0 R0
    \\  name M2
    \\  old 3
    \\
    \\wire w00001 0 -20 0 -100
    \\
    \\label b00001 0 -100 R0 out
    \\
    \\text c00001 300 300 R0 "a note"
    \\
    \\var wunit 2u
    \\
;

const Bed = struct {
    b: sim.Bed,

    fn init(x: *Bed) !void {
        return x.initTop(TOP);
    }

    fn initTop(x: *Bed, top: []const u8) !void {
        try x.b.init(&.{
            .{ "top.shcomp", top }, .{ "dev.shprim", DEV }, .{ "two.shcomp", TWO },
        }, "top.shcomp");
        try x.step(&.{});
    }

    fn deinit(x: *Bed) void {
        x.b.deinit();
    }

    fn step(x: *Bed, reqs: []const Request) !void {
        _ = try frame.step(&x.b.e, .{ .routed = reqs }, 2);
    }

    fn command(x: *Bed, name: []const u8) !void {
        return x.step(&.{.{ .command = name }});
    }

    /// Selects the first row of `table` and opens the form on it.
    fn openOn(x: *Bed, comptime table: doc.TableId, n: usize) !void {
        try x.b.e.setSelection(&.{x.key(table, n)});
        return x.command("properties.edit");
    }

    fn key(x: *Bed, comptime table: doc.TableId, n: usize) scene.ObjKey {
        const d = x.b.e.project.doc(x.b.top).?;
        return .init(table, @backingInt(d.tableConst(table).items(.id)[n]));
    }

    fn at(x: *Bed, label: []const u8) usize {
        for (x.b.e.form.rows, 0..) |r, i| if (std.mem.eql(u8, r.label, label)) return i;
        std.debug.panic("no row `{s}`", .{label});
    }

    fn row(x: *Bed, label: []const u8) *const Row {
        return &x.b.e.form.rows[x.at(label)];
    }

    fn typeIn(x: *Bed, label: []const u8, text: []const u8) !void {
        var buf: [32]u8 = undefined;
        const node = try std.fmt.bufPrint(&buf, "props.form.val.{d}", .{x.at(label)});
        return x.step(&.{.{ .command = "field.typed", .node = node, .arg = text }});
    }

    fn pick(x: *Bed, label: []const u8, word: ?usize) !void {
        var buf: [40]u8 = undefined;
        const i = x.at(label);
        const node = if (word) |w|
            try std.fmt.bufPrint(&buf, "props.form.val.{d}.{d}", .{ i, w })
        else
            try std.fmt.bufPrint(&buf, "props.form.val.{d}", .{i});
        return x.step(&.{.{ .command = "props.pick", .node = node }});
    }

    fn press(x: *Bed, button: []const u8) !void {
        var buf: [32]u8 = undefined;
        const node = try std.fmt.bufPrint(&buf, "props.form.{s}", .{button});
        return x.step(&.{.{ .command = "props.apply", .node = node }});
    }

    /// Whether the document's text has `part`.
    fn has(x: *Bed, part: []const u8) !bool {
        const text = try x.b.e.project.doc(x.b.top).?.canonical(gpa);
        defer gpa.free(text);
        return std.mem.indexOf(u8, text, part) != null;
    }

    fn history(x: *Bed) usize {
        return x.b.e.project.historyLen(x.b.top)[0];
    }
};

test "the rows: name, cell, netlist, params with default hint, unit and value; nothing modal" {
    var x: Bed = undefined;
    try x.init();
    defer x.deinit();
    for ([_][]const u8{ "properties.edit", "properties.edit_with_editor", "properties.view" }) |c| {
        try x.b.e.setSelection(&.{x.key(.instances, 0)});
        try x.command(c);
        try t.expectEqual(.shown, x.b.e.form.state);
        try x.command("props.close");
        try t.expectEqual(.closed, x.b.e.form.state);
    }
    try x.openOn(.instances, 0);
    const f = &x.b.e.form;
    try t.expectEqualStrings("M1", f.title);
    try t.expectEqualStrings("./dev", f.sub);
    try t.expectEqualStrings("a device", f.about);
    const labels = [_][]const u8{
        "Name", "Cell", "Netlist", "w", "nf", "type", "iso", "area", "model",
    };
    try t.expectEqual(labels.len, f.rows.len);
    for (labels, f.rows) |want, r| try t.expectEqualStrings(want, r.label);
    const w = x.row("w");
    try t.expectEqualStrings("2*wunit", w.value);
    try t.expectEqualStrings("1u", w.hint);
    try t.expectEqualStrings("m", w.unit);
    try t.expectEqualStrings("= 4u", w.worth);
    try t.expectEqualStrings("drawn width", w.tip);
    try t.expectEqualStrings("", x.row("nf").value);
    try t.expectEqualStrings("", x.row("nf").worth); // a literal says it itself
    try t.expectEqual(.choice, x.row("type").control);
    try t.expectEqualStrings("lvt (default)", x.row("type").choices[0].label);
    try t.expectEqual(@as(usize, 3), x.row("type").choices.len); // lvt is there once
    try t.expectEqual(.flag, x.row("iso").control);
    try t.expectEqual(.fixed, x.row("area").control);
    try t.expectEqualStrings("2p", x.row("area").value);
    // The first parameter has the keyboard, and other commands run beside the form.
    try t.expectEqualStrings("props.form.val.3", x.b.e.dialogs.focus_next.?);
    try t.expect(!x.b.e.dialogs.modal());
    const was = x.b.e.camera().scale;
    try x.command("view.zoom_in");
    try t.expect(x.b.e.camera().scale > was);
    try t.expectEqual(.shown, f.state);
}

test "apply is one undo entry for several fields, stays open and shows what was stored" {
    var x: Bed = undefined;
    try x.init();
    defer x.deinit();
    try x.openOn(.instances, 0);
    try x.typeIn("w", "4um"); // in a field in m: the unit is not part of it
    try t.expectEqualStrings("", x.row("w").problem);
    try x.typeIn("nf", "3.4"); // off its step
    try x.pick("type", 1);
    try x.pick("iso", null);
    try t.expectEqual(@as(usize, 0), x.history());
    try x.press("apply");
    try t.expectEqual(@as(usize, 1), x.history());
    try t.expect(try x.has("name M1\n  w 4u\n  nf 3\n  type svt\n  iso true\n"));
    try t.expectEqual(.shown, x.b.e.form.state);
    try t.expectEqualStrings("3", x.row("nf").value);
    try t.expectEqualStrings("4u", x.row("w").value);
    try t.expectEqualStrings("2p", x.row("area").value);
    try t.expect(!x.b.e.form.typed());
    try x.command("edit.undo");
    try t.expect(try x.has("name M1\n  w 2*wunit\ninst a00002"));
    try t.expectEqualStrings("2*wunit", x.row("w").value);
}

test "ok closes after the edit landed; a refused edit keeps the form and the text" {
    var x: Bed = undefined;
    try x.init();
    defer x.deinit();
    try x.openOn(.instances, 0);
    try x.typeIn("w", "5u");
    const o = x.b.e.project.openRef(x.b.top).?;
    const tail = o.tail;
    o.tail = &.{}; // unsaved edits wait for recovery: the document takes no edit
    try x.press("ok");
    o.tail = tail;
    try t.expectEqual(.shown, x.b.e.form.state);
    try t.expectEqualStrings("5u", x.row("w").value);
    try t.expect(x.b.e.form.typed());
    try x.step(&.{});
    try x.press("ok");
    try t.expectEqual(.closed, x.b.e.form.state);
    try t.expect(try x.has("  w 5u\n"));
}

test "enter in a field is ok; ok with nothing typed adds no undo entry" {
    var x: Bed = undefined;
    try x.init();
    defer x.deinit();
    try x.openOn(.instances, 0);
    try x.press("ok");
    try t.expectEqual(.closed, x.b.e.form.state);
    try t.expectEqual(@as(usize, 0), x.history());
    try x.openOn(.instances, 0);
    try x.typeIn("w", "6u");
    try x.step(&.{.{ .command = "props.apply", .node = "props.form.val.3", .arg = "6u" }});
    try t.expectEqual(.closed, x.b.e.form.state);
    try t.expect(try x.has("  w 6u\n"));
    try t.expectEqual(@as(usize, 1), x.history());
}

test "4q/ is refused at the field and nothing is written; 99u over max is written and said" {
    var x: Bed = undefined;
    try x.init();
    defer x.deinit();
    try x.openOn(.instances, 0);
    for ([_][]const u8{ "4q/", "2*nope", "\"a\" + 1" }) |bad| {
        try x.typeIn("w", bad);
        try t.expect(x.row("w").problem.len > 0);
        try t.expectEqual(.bad, x.row("w").tone);
        x.b.e.dialogs.focus_next = null;
        try x.press("ok");
        try t.expectEqual(.shown, x.b.e.form.state);
        try t.expectEqualStrings("props.form.val.3", x.b.e.dialogs.focus_next.?);
        try t.expectEqual(@as(usize, 0), x.history());
    }
    try x.typeIn("model", "{");
    try t.expectEqual(.bad, x.row("model").tone);
    try x.typeIn("model", "");
    try x.typeIn("w", "99u");
    try t.expectEqual(.warn, x.row("w").tone);
    try t.expect(std.mem.indexOf(u8, x.row("w").problem, "10u") != null);
    try x.press("apply");
    try t.expect(try x.has("  w 99u\n"));
    try t.expectEqual(.warn, x.row("w").tone); // what the checks report
    try t.expect(x.row("w").problem.len > 0);
}

test "an empty field and the default's own text store nothing" {
    var x: Bed = undefined;
    try x.init();
    defer x.deinit();
    try x.openOn(.instances, 0);
    try x.typeIn("nf", "1");
    try t.expect(!x.b.e.form.typed());
    try x.typeIn("w", "");
    try x.press("apply");
    try t.expect(try x.has("name M1\ninst a00002"));
    try x.command("edit.undo");
    try x.step(&.{.{ .command = "props.pick", .node = "props.form.defaults" }});
    try t.expectEqualStrings("", x.row("w").value);
    try t.expectEqualStrings("M1", x.row("Name").value);
    try t.expectEqual(@as(usize, 0), x.history()); // nothing is stored before Apply
    try x.command("props.close");
    try t.expect(try x.has("  w 2*wunit\n"));
}

test "a duplicate name, an unknown cell; a new cell moves old params to Not in the cell" {
    var x: Bed = undefined;
    try x.init();
    defer x.deinit();
    try x.openOn(.instances, 1);
    try t.expectEqual(.unknown, x.row("old").group);
    for ([_][]const u8{ "M1", "", "a b" }) |bad| {
        try x.typeIn("Name", bad);
        try t.expectEqual(.bad, x.row("Name").tone);
        try t.expect(x.row("Name").problem.len > 0);
    }
    try x.typeIn("Name", "M7");
    try t.expectEqualStrings("", x.row("Name").problem);
    try x.typeIn("Cell", "./nope");
    try t.expectEqual(.bad, x.row("Cell").tone);
    try x.typeIn("Cell", "./two");
    try x.pick("type", 2);
    try x.pick("Netlist", 2);
    try x.press("apply");
    try t.expect(try x.has("inst a00002 ./two\n"));
    try t.expect(try x.has("  name M7\n"));
    try t.expect(try x.has("  ignore open\n"));
    try t.expectEqualStrings("./two", x.b.e.form.sub);
    try t.expect(x.b.e.form.enters);
    try t.expectEqual(.unknown, x.row("type").group);
    try t.expectEqualStrings("3u", x.row("w").hint);
    try x.typeIn("old", "");
    try x.press("ok");
    try t.expect(!try x.has("  old 3\n"));
}

test "a label, a text and a wire keep their fields; what has none says so" {
    var x: Bed = undefined;
    try x.init();
    defer x.deinit();
    x.b.e.g.pointer = .{ -9000, -9000 }; // over nothing
    try x.command("properties.edit");
    try t.expectEqualStrings("select an object to edit its properties", x.b.e.status());
    try t.expectEqual(.closed, x.b.e.form.state);
    try x.openOn(.labels, 0);
    try t.expectEqualStrings("out", x.b.e.form.title);
    try x.typeIn("Net", "");
    try t.expectEqual(.bad, x.row("Net").tone);
    try x.typeIn("Net", "bus1");
    try x.press("ok");
    try t.expect(try x.has("label b00001 0 -100 R0 bus1\n"));
    try x.openOn(.texts, 0);
    try x.typeIn("Text", "another note");
    try x.press("ok");
    try t.expect(try x.has("R0 \"another note\"\n"));
    try x.openOn(.wires, 0);
    try t.expectEqual(.flag, x.row("Bus").control);
    try x.pick("Bus", null);
    try x.press("ok");
    try t.expect(try x.has("-100\n  bus true\n") or try x.has("  bus true\n"));
}

test "a symbol's pin has a name and a direction; with another row count nothing typed is kept" {
    var x: Bed = undefined;
    try x.init();
    defer x.deinit();
    try x.command("view.symbol");
    const pin: scene.ObjKey = .init(.pins, 0);
    try x.b.e.setSelection(&.{pin});
    try x.command("properties.edit");
    try t.expectEqualStrings("out", x.b.e.form.title);
    try t.expectEqualStrings("inout", x.row("Direction").value);
    try x.typeIn("Name", "vout");
    try x.pick("Direction", 1);
    try x.press("apply");
    try t.expect(try x.has("pin vout out 0 0\n"));
    // A pin is a row number: typed for one, it must not go to the pin that takes its place.
    try x.typeIn("Name", "other");
    x.b.e.form.table_len += 1;
    x.b.e.generation +%= 1;
    try x.step(&.{});
    try t.expectEqualStrings("vout", x.row("Name").value);
}

test "the agent and a plugin cannot apply" {
    var x: Bed = undefined;
    try x.init();
    defer x.deinit();
    try x.openOn(.instances, 0);
    try x.typeIn("w", "7u");
    const e = &x.b.e;
    var reqs: apply.Reqs = .empty;
    defer reqs.deinit(gpa);
    const node = "props.form.ok";
    for ([_]@import("../caller.zig").Caller{ .agent, .{ .plugin = 3 }, .stream, .config }) |who| {
        _ = try dispatch.dispatch(e, &reqs, "props.apply", "", node, who);
        try t.expectEqual(@as(usize, 0), reqs.items.len);
        try t.expect(std.mem.indexOf(u8, e.status(), "needs you") != null);
    }
    _ = try dispatch.dispatch(e, &reqs, "props.apply", "", node, .user);
    try t.expectEqual(@as(usize, 1), reqs.items.len);
}

/// The screen point of world `(x, y)` (milli-units).
fn screen(b: *Bed, x: i32, y: i32) [2]f32 {
    const e = &b.b.e;
    const p = e.camera().toScreen(e.canvas, x, y);
    return .{ @floatCast(p[0]), @floatCast(p[1]) };
}

fn click(b: *Bed, at: [2]f32, now: u64) !void {
    _ = try frame.step(&b.b.e, .{ .canvas = &.{.{ .down = .{ .at = at, .button = .left } }} }, now);
    const up = [_]@import("../gesture.zig").InputEvent{.{ .up = .{ .at = at, .button = .left } }};
    _ = try frame.step(&b.b.e, .{ .canvas = &up }, now + 1);
}

test "a double click opens it; a click moves a clean form, pins a typed one, closes on nothing" {
    var x: Bed = undefined;
    try x.init();
    defer x.deinit();
    const e = &x.b.e;
    e.setCamera(.{ .cx = 200_000, .cy = 0, .scale = 0.001 });
    const m1, const m2 = .{ screen(&x, 0, 0), screen(&x, 400_000, 0) };
    const nothing = screen(&x, 200_000, 200_000);
    const f = &e.form;
    try click(&x, m1, 1000);
    try t.expectEqual(.closed, f.state); // one click selects
    try click(&x, m1, 1100);
    try t.expectEqualStrings("M1", f.title);
    e.dialogs.focus_next = null;
    try click(&x, m2, 3000);
    try t.expectEqualStrings("M2", f.title);
    try t.expect(e.dialogs.focus_next == null); // the keyboard stays on the canvas
    try x.typeIn("w", "5u");
    try click(&x, m1, 5000);
    try t.expect(f.pinned);
    try t.expectEqualStrings("M2", f.title);
    try t.expectEqualStrings("5u", x.row("w").value);
    try t.expectEqual(x.key(.instances, 0), e.selected()[0]);
    // A double click is explicit: what is typed is stored, then the form moves.
    try click(&x, m1, 7000);
    try click(&x, m1, 7100);
    try t.expectEqualStrings("M1", f.title);
    try t.expect(try x.has("name M2\n  old 3\n  w 5u\n") or try x.has("  w 5u\n"));
    try t.expectEqual(@as(usize, 1), x.history());
    // One it cannot store keeps it.
    try x.typeIn("w", "4q/");
    try click(&x, m2, 9000);
    try click(&x, m2, 9100);
    try t.expectEqualStrings("M1", f.title);
    try t.expectEqualStrings("4q/", x.row("w").value);
    try x.typeIn("w", "2*wunit");
    try t.expect(!f.typed());
    try x.step(&.{});
    try t.expectEqualStrings("M2", f.title); // nothing typed any more: it goes with the selection
    try click(&x, nothing, 11000);
    try t.expectEqual(.closed, f.state);
}

test "escape on the canvas closes the form first and unselects second" {
    var x: Bed = undefined;
    try x.init();
    defer x.deinit();
    try x.openOn(.instances, 0);
    try x.command("view.redraw"); // what Escape is bound to
    try t.expectEqual(.closed, x.b.e.form.state);
    try t.expectEqual(@as(usize, 1), x.b.e.selected().len);
    try x.command("view.redraw");
    try t.expectEqual(@as(usize, 0), x.b.e.selected().len);
}

test "undo under it refreshes untyped fields and keeps typed ones" {
    var x: Bed = undefined;
    try x.init();
    defer x.deinit();
    try x.openOn(.instances, 0);
    try x.typeIn("w", "5u");
    try x.typeIn("nf", "4");
    try x.press("apply");
    try x.typeIn("w", "8u");
    const serial = x.b.e.form.serial;
    try x.command("edit.undo");
    try t.expectEqualStrings("8u", x.row("w").value);
    try t.expectEqualStrings("2*wunit", x.row("w").original);
    try t.expectEqualStrings("", x.row("nf").value);
    try t.expect(x.b.e.form.serial != serial); // a field with the keyboard reads its row again
    try x.press("ok");
    try t.expect(try x.has("name M1\n  w 8u\ninst a00002"));
}

test "deleting the object closes it" {
    var x: Bed = undefined;
    try x.init();
    defer x.deinit();
    try x.openOn(.instances, 0);
    try x.typeIn("w", "8u");
    try x.command("edit.delete");
    try t.expectEqual(.closed, x.b.e.form.state);
    try t.expectEqualStrings("M1 is gone: properties closed", x.b.e.status());
}

test "another view or tab hides it, coming back shows it with what is typed" {
    var x: Bed = undefined;
    try x.init();
    defer x.deinit();
    const e = &x.b.e;
    try x.openOn(.instances, 0);
    try x.typeIn("w", "8u");
    try x.command("view.symbol"); // the cell's symbol: other objects
    try t.expectEqual(.hidden, e.form.state);
    try x.command("view.schematic");
    try t.expectEqual(.shown, e.form.state);
    try t.expectEqualStrings("8u", x.row("w").value);
    try x.command("file.create_new_window_tab");
    try x.step(&.{});
    try t.expectEqual(.hidden, e.form.state);
    e.session.tabs.switchTab(0);
    try x.step(&.{});
    try t.expectEqual(.shown, e.form.state);
    try t.expectEqualStrings("8u", x.row("w").value);
}

test "a read-only document shows text and Close" {
    var x: Bed = undefined;
    const newer = try std.mem.replaceOwned(u8, gpa, TOP, "schemify 1 ", "schemify 9 ");
    defer gpa.free(newer);
    try x.initTop(newer);
    defer x.deinit();
    try x.openOn(.instances, 0);
    const f = &x.b.e.form;
    try t.expect(std.mem.indexOf(u8, f.locked, "newer") != null);
    try t.expect(x.b.e.dialogs.focus_next == null);
    try x.typeIn("w", "8u");
    try t.expectEqualStrings("2*wunit", x.row("w").value);
    try x.press("ok");
    try t.expectEqual(@as(usize, 0), x.history());
    try x.command("props.close");
    try t.expectEqual(.closed, f.state);
}

test "a file that changed on disk against an edit here is read-only until that is settled" {
    var x: Bed = undefined;
    try x.init();
    defer x.deinit();
    try x.openOn(.instances, 0);
    try x.typeIn("w", "5u");
    try x.press("apply");
    try x.typeIn("nf", "4");
    const theirs = try std.mem.replaceOwned(u8, gpa, TOP, "w 2*wunit", "w 9u");
    defer gpa.free(theirs);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    var diags: std.ArrayList(@import("../../../entity/format/format.zig").Diagnostic) = .empty;
    defer diags.deinit(gpa);
    const p = &x.b.e.project;
    const got = try doc.sync.externalChange(p, gpa, arena.allocator(), x.b.top, theirs, &diags);
    try t.expectEqual(@as(u32, 1), got.conflict);
    try x.step(&.{});
    try t.expect(std.mem.indexOf(u8, x.b.e.form.locked, "changed on disk") != null);
    try t.expectEqualStrings("4", x.row("nf").value); // kept, and shown as text
    try x.press("ok");
    try t.expectEqual(.shown, x.b.e.form.state);
    try t.expectEqual(@as(usize, 1), x.history());
}

test "the form goes to the left when the object is under its right place" {
    var x: Bed = undefined;
    try x.init();
    defer x.deinit();
    const e = &x.b.e;
    e.canvas = .{ .x0 = 0, .y0 = 0, .x1 = 1200, .y1 = 700 };
    e.setCamera(.{ .cx = 0, .cy = 0, .scale = 0.001 }); // M1 in the middle, M2 400 px right of it
    try x.openOn(.instances, 0);
    try t.expectEqual(.right, e.form.side);
    try x.openOn(.instances, 1);
    try t.expectEqual(.left, e.form.side);
    // Panning under it moves nothing.
    e.setCamera(.{ .cx = 800_000, .cy = 0, .scale = 0.001 });
    try x.step(&.{});
    try t.expectEqual(.left, e.form.side);
    e.canvas.x1 = 500; // no side clears it: the right one
    e.setCamera(.{ .cx = 400_000, .cy = 0, .scale = 0.001 });
    try x.openOn(.instances, 0);
    try x.openOn(.instances, 1);
    try t.expectEqual(.right, e.form.side);
}

const MANY =
    \\schemify 1 shcomp
    \\
    \\pin out inout 0 0
    \\
    \\impl sch schematic
    \\
    \\inst a00001 ./dev
    \\  at 0 0 R0
    \\  name M1
    \\  w 4u
    \\inst a00002 ./dev
    \\  at 400 0 R0
    \\  name M2
    \\  w 4u
    \\  iso true
    \\inst a00003 ./dev
    \\  at 800 0 R0
    \\  name M3
    \\  w 8u
    \\inst a00004 ./two
    \\  at 1200 0 R0
    \\  name X1
    \\
    \\label b00001 0 -100 R0 out
    \\
    \\var wunit 2u
    \\
;

fn select(x: *Bed, rows: []const usize) !void {
    var keys: [8]scene.ObjKey = undefined;
    for (rows, keys[0..rows.len]) |r, *k| k.* = x.key(.instances, r);
    try x.b.e.setSelection(keys[0..rows.len]);
}

test "three devices: mixed hints, only typed fields written, one undo entry" {
    var x: Bed = undefined;
    try x.initTop(MANY);
    defer x.deinit();
    try select(&x, &.{ 0, 1, 2 });
    try x.command("properties.edit");
    const f = &x.b.e.form;
    try t.expectEqual(.selected, f.scope);
    try t.expectEqualStrings("3 instances", f.title);
    try t.expectEqualStrings("M1, M2, M3", f.sub);
    for (f.rows) |r| try t.expect(!std.mem.eql(u8, r.label, "Name")); // names must differ
    try t.expectEqualStrings("./dev", x.row("Cell").value);
    const w = x.row("w");
    try t.expectEqualStrings("", w.value);
    try t.expectEqualStrings("mixed: 4u, 8u", w.mixed);
    try t.expectEqualStrings("mixed: default false, true", x.row("iso").mixed);
    try t.expectEqualStrings("mixed: 2p, 4p", x.row("area").value);
    try t.expectEqualStrings("", x.row("nf").mixed);
    try t.expect(!f.typed());
    try x.typeIn("nf", "2");
    try x.press("apply");
    try t.expectEqual(@as(usize, 1), x.history());
    try t.expect(try x.has("name M1\n  w 4u\n  nf 2\n"));
    try t.expect(try x.has("name M2\n  w 4u\n  iso true\n  nf 2\n"));
    try t.expect(try x.has("name M3\n  w 8u\n  nf 2\n"));
    try t.expectEqualStrings("2", x.row("nf").value);
    // A mixed field typed in and emptied is left alone; Defaults clears it on every one.
    try x.typeIn("w", "5u");
    try x.typeIn("w", "");
    try t.expect(!f.typed());
    try x.typeIn("w", "1u"); // the default's own text
    try x.press("apply");
    try t.expect(try x.has("name M3\n  nf 2\n"));
    try t.expectEqual(@as(usize, 2), x.history());
    try x.step(&.{.{ .command = "props.pick", .node = "props.form.defaults" }});
    try x.press("ok");
    try t.expect(try x.has("name M2\ninst a00003"));
    try t.expectEqual(@as(usize, 3), x.history());
    try t.expectEqual(.closed, f.state);
}

test "devices of other cells share their common parameters; other objects are left out" {
    var x: Bed = undefined;
    try x.initTop(MANY);
    defer x.deinit();
    var keys = [_]scene.ObjKey{
        x.key(.instances, 0), x.key(.instances, 3), x.key(.labels, 0),
    };
    try x.b.e.setSelection(&keys);
    try x.command("properties.edit");
    const f = &x.b.e.form;
    try t.expectEqualStrings("2 instances (1 other selected)", f.title);
    try t.expectEqualStrings("mixed: ./dev, ./two", x.row("Cell").mixed);
    try t.expectEqualStrings("mixed: 4u, default 3u", x.row("w").mixed);
    for (f.rows) |r| try t.expect(!std.mem.eql(u8, r.label, "nf")); // ./two has none
    try x.typeIn("w", "3u"); // the default of one of them is an override of the other
    try x.press("ok");
    try t.expect(try x.has("name M1\n  w 3u\n"));
    try t.expect(try x.has("name X1\n  w 3u\n"));
}

test "scope alike selects and writes every instance of the cell" {
    var x: Bed = undefined;
    try x.initTop(MANY);
    defer x.deinit();
    try x.openOn(.instances, 1);
    const f = &x.b.e.form;
    try t.expectEqual(.one, f.scope);
    try t.expectEqualStrings("Only M2", f.scopes[0]);
    try t.expectEqualStrings("", f.scopes[1]); // one was selected
    try t.expectEqualStrings("All 3 ./dev in this cell", f.scopes[2]);
    try x.command("props.scope.alike");
    try t.expectEqual(@as(usize, 3), x.b.e.selected().len);
    try x.typeIn("w", "6u");
    try x.command("props.scope.one"); // stored, then only the one it was on
    try t.expectEqual(@as(usize, 1), x.history());
    try t.expect(try x.has("name M1\n  w 6u\n") and try x.has("name M3\n  w 6u\n"));
    try t.expect(try x.has("name X1\n\n"));
    try t.expectEqualStrings("M2", f.title);
    try t.expectEqual(x.key(.instances, 1), x.b.e.selected()[0]);
    // An agent may look at another scope, never store what is typed on the way.
    try x.typeIn("w", "7u");
    var reqs: apply.Reqs = .empty;
    defer reqs.deinit(gpa);
    _ = try dispatch.dispatch(&x.b.e, &reqs, "props.scope.alike", "", "", .agent);
    try t.expectEqual(@as(usize, 0), reqs.items.len);
    try t.expectEqual(.one, f.scope);
}

test "next applies, then moves, the keyboard in the same row; next with a bad value stays" {
    var x: Bed = undefined;
    try x.initTop(MANY);
    defer x.deinit();
    try select(&x, &.{ 0, 1, 2 });
    try x.command("properties.edit");
    const f = &x.b.e.form;
    try x.command("props.step.next");
    try t.expectEqualStrings("M1", f.title);
    try t.expectEqual(@as(u32, 0), f.at);
    try t.expectEqual(@as(usize, 1), x.b.e.selected().len);
    try x.typeIn("nf", "3");
    x.b.e.dialogs.focus_next = null;
    try x.command("props.step.next");
    try t.expectEqualStrings("M2", f.title);
    try t.expect(try x.has("name M1\n  w 4u\n  nf 3\n"));
    const focus = x.b.e.dialogs.focus_next.?;
    try t.expectEqual(x.at("nf"), @import("../node_id.zig").suffixIndex(focus, router.form.VAL).?);
    try x.command("props.step.next");
    try x.command("props.step.next"); // the last one: it stays
    try t.expectEqualStrings("M3", f.title);
    try x.command("props.step.prev");
    try t.expectEqualStrings("M2", f.title);
    try x.typeIn("w", "4q/");
    try x.command("props.step.next");
    try t.expectEqualStrings("M2", f.title);
    try t.expectEqualStrings("4q/", x.row("w").value);
    try x.typeIn("w", "4u");
    try x.command("props.scope.selected");
    try t.expectEqual(@as(usize, 3), f.targets.len);
}

test "a shift click adds to a clean form; one of them deleted is dropped" {
    var x: Bed = undefined;
    try x.initTop(MANY);
    defer x.deinit();
    try x.openOn(.instances, 0);
    const f = &x.b.e.form;
    try select(&x, &.{ 0, 1 });
    try x.step(&.{});
    try t.expectEqual(@as(usize, 2), f.targets.len);
    try x.typeIn("w", "9u");
    const d = x.b.e.project.doc(x.b.top).?;
    const target = try scene.edit.target(
        x.b.e.frame.allocator(),
        &try d.record(x.b.e.frame.allocator(), scene.edit.locOf(d, x.key(.instances, 0)).?),
        scene.edit.locOf(d, x.key(.instances, 0)).?,
    );
    var reqs: apply.Reqs = .empty;
    defer reqs.deinit(gpa);
    var ops = [_]doc.Op{.{ .delete = target }};
    try apply.commit(&x.b.e, &reqs, x.b.top, "delete", &ops);
    _ = try apply.applyReqs(&x.b.e, &reqs);
    try x.step(&.{});
    try t.expectEqualStrings("M2", f.title);
    try t.expectEqualStrings("9u", x.row("w").value);
}

test "1025 objects are refused" {
    var x: Bed = undefined;
    var top: std.Io.Writer.Allocating = .init(gpa);
    defer top.deinit();
    try top.writer.writeAll("schemify 1 shcomp\n\nimpl sch schematic\n");
    const digits = "0123456789abcdefghjkmnpqrstvwxyz";
    for (0..1025) |i| try top.writer.print("\ninst a{c}{c}{c} ./dev\n  at {d} 0 R0\n  name M{d}", .{
        digits[i >> 10], digits[(i >> 5) & 31], digits[i & 31], i * 100, i,
    });
    try top.writer.writeByte('\n');
    try x.initTop(top.written());
    defer x.deinit();
    const keys = try gpa.alloc(scene.ObjKey, 1025);
    defer gpa.free(keys);
    for (keys, 0..) |*k, i| k.* = x.key(.instances, i);
    try x.b.e.setSelection(keys);
    try x.command("properties.edit");
    try t.expectEqual(.closed, x.b.e.form.state);
    const said = "1025 objects: select 1024 or fewer to edit them together";
    try t.expectEqualStrings(said, x.b.e.status());
    try x.b.e.setSelection(keys[0..1024]);
    try x.command("properties.edit");
    try t.expectEqual(@as(usize, 1024), x.b.e.form.targets.len);
}

const DRAWN =
    \\schemify 1 shcomp
    \\
    \\pin out inout 0 0
    \\  domain digital
    \\
    \\impl sch schematic
    \\
    \\line 0 0 10 0
    \\  width 2
    \\rect 0 0 10 10
    \\
    \\stext 0 0 R0 {name}
    \\  size 0.2
    \\
    \\wire w00001 0 -20 0 -100
    \\
    \\label b00001 0 -100 R0 tail
    \\label b00002 400 -100 R0 tail
    \\label b00003 800 -100 R0 out
    \\
    \\port p00001 0 200 R0 out
    \\
    \\text c00001 300 300 R0 "a note"
    \\  size 1.5
    \\
    \\shape d00001 rect 0 0 100 100
    \\  layer 5
    \\  fill true
    \\shape d00002 line 0 0 100 100
    \\
;

fn labelsAre(f: *const router.form.Form, want: []const []const u8) !void {
    try t.expectEqual(want.len, f.rows.len);
    for (want, f.rows) |w, r| try t.expectEqualStrings(w, r.label);
}

test "label, port, wire, text, pin, line, rect and stext rows come from the schema" {
    var x: Bed = undefined;
    try x.initTop(DRAWN);
    defer x.deinit();
    const f = &x.b.e.form;
    try x.openOn(.labels, 0);
    try labelsAre(f, &.{"Net"});
    try t.expectEqualStrings("tail", f.title);
    try x.openOn(.ports, 0);
    try labelsAre(f, &.{ "Net", "Direction" });
    try t.expectEqualStrings("inout", x.row("Direction").value); // its pin's, however it is turned
    try x.openOn(.wires, 0);
    try labelsAre(f, &.{"Bus"});
    try x.openOn(.texts, 0);
    try labelsAre(f, &.{ "Text", "Size" });
    try t.expectEqualStrings("1.5", x.row("Size").value);
    try x.openOn(.shapes, 0);
    try t.expectEqualStrings("Rectangle", f.title);
    try labelsAre(f, &.{ "Layer", "Fill", "Dash", "Width" });
    try t.expectEqualStrings("5", x.row("Layer").value);
    try t.expect(x.row("Fill").on());
    try t.expectEqualStrings("1", x.row("Width").hint);
    try x.typeIn("Width", "3");
    try x.pick("Fill", null);
    try x.press("ok");
    try t.expect(try x.has("shape d00001 rect 0 0 100 100\n  layer 5\n  width 3\n"));
    try x.openOn(.shapes, 1);
    try labelsAre(f, &.{ "Layer", "Dash", "Width" }); // a line is never filled
    try x.command("view.symbol");
    for ([_]struct { doc.TableId, u32, []const []const u8 }{
        .{ .pins, 0, &.{ "Name", "Direction", "Domain", "Inherit", "Number" } },
        .{ .graphics, 0, &.{ "Layer", "Dash", "Width" } },
        .{ .graphics, 1, &.{ "Layer", "Fill", "Dash", "Width" } },
        .{ .graphics, 2, &.{ "Text", "Size", "Layer" } },
    }) |c| {
        try x.b.e.setSelection(&.{.init(c[0], c[1])});
        try x.command("properties.edit");
        try labelsAre(f, c[2]);
    }
    try t.expectEqualStrings("0.2", x.row("Size").value);
    try t.expectEqualStrings("3", x.row("Layer").hint);
    try x.typeIn("Layer", "7");
    try x.press("ok");
    try t.expect(try x.has("stext 0 0 R0 {name}\n  size 0.2\n  layer 7\n"));
}

test "the direction of a port is its pin's when the symbol has one, else its own" {
    var x: Bed = undefined;
    try x.initTop(DRAWN);
    defer x.deinit();
    try x.openOn(.ports, 0);
    try x.pick("Direction", 1);
    try x.press("ok");
    try t.expect(try x.has("pin out out 0 0\n") and try x.has("port p00001 0 200 R0 out\n"));
    try x.command("edit.undo");
    try x.command("view.symbol");
    try x.b.e.setSelection(&.{.init(.pins, 0)});
    try x.command("edit.delete");
    try x.command("view.schematic");
    try x.openOn(.ports, 0);
    try t.expectEqualStrings("in", x.row("Direction").value); // unturned: an input
    try x.pick("Direction", 1);
    try x.press("ok");
    try t.expect(try x.has("port p00001 0 200 R0 out\n  dir out\n"));
}

test "a layer, width, dash or size that is not drawn is refused, and says what is" {
    var x: Bed = undefined;
    try x.initTop(DRAWN);
    defer x.deinit();
    try x.openOn(.shapes, 0);
    try x.typeIn("Layer", "red");
    try t.expectEqual(.bad, x.row("Layer").tone);
    try t.expectEqualStrings("Type a whole number from 0 to 21", x.row("Layer").problem);
    for ([_][2][]const u8{ .{ "Layer", "99" }, .{ "Width", "9" }, .{ "Dash", "1.5" } }) |c| {
        try x.typeIn(c[0], c[1]);
        try t.expectEqual(.bad, x.row(c[0]).tone);
        try x.typeIn(c[0], "");
    }
    try x.typeIn("Width", "0");
    try x.press("ok");
    try t.expectEqual(@as(usize, 0), x.history());
}

test "renaming all labels of a name is one undo entry" {
    var x: Bed = undefined;
    try x.initTop(DRAWN);
    defer x.deinit();
    try x.openOn(.labels, 0);
    try t.expectEqualStrings("All 2 named tail", x.b.e.form.scopes[2]);
    try x.command("props.scope.alike");
    try t.expectEqualStrings("2 labels", x.b.e.form.title);
    try x.typeIn("Net", "vtail");
    try x.press("ok");
    try t.expect(try x.has("b00001 0 -100 R0 vtail") and try x.has("b00002 400 -100 R0 vtail"));
    try t.expect(try x.has("b00003 800 -100 R0 out"));
    try t.expectEqual(@as(usize, 1), x.history());
}

const WIRED =
    \\schemify 1 shcomp
    \\
    \\pin out inout 0 0
    \\
    \\impl sch schematic
    \\
    \\inst a00001 ./bulk
    \\  at 0 0 R0
    \\  name X1
    \\inst a00002 ./bulk
    \\  at 400 0 R0
    \\  name X2
    \\  inherit b vbody
    \\inst a00003 ./bulk
    \\  at 800 0 R0
    \\  name X2
    \\
    \\wire w00001 0 -20 400 -20
    \\wire w00002 0 -20 0 -100
    \\
    \\label b00001 0 -100 R0 tail
    \\
;
const BULK =
    \\schemify 1 shprim
    \\
    \\pin d inout 0 -20
    \\pin b inout 20 0
    \\  inherit VSS
    \\pin s inout 0 20
    \\
    \\impl spice spice
    \\  format spice "X{name} {d} {b} {s} bulk"
    \\
;

test "the pins of X1 with their nets, an inherited pin marked; a wire's net and what is on it" {
    var x: Bed = undefined;
    try x.b.init(&.{ .{ "top.shcomp", WIRED }, .{ "bulk.shprim", BULK } }, "top.shcomp");
    defer x.deinit();
    try x.step(&.{});
    const f = &x.b.e.form;
    for ([_][4][]const u8{
        .{ "d", "tail", "b", "VSS" }, .{ "d", "tail", "b", "vbody" },
    }, 0..) |want, i| {
        try x.openOn(.instances, i);
        try t.expectEqual(@as(usize, 3), f.nets.len);
        try t.expectEqualStrings(want[0], f.nets[0].name);
        try t.expectEqualStrings(want[1], f.nets[0].value);
        try t.expectEqualStrings(want[2], f.nets[1].name);
        try t.expectEqualStrings(want[3], f.nets[1].value);
        try t.expectEqualStrings("inherited", f.nets[1].extra);
        try t.expectEqualStrings("s", f.nets[2].name);
        try t.expectEqualStrings("not connected", f.nets[2].value);
    }
    try x.openOn(.instances, 2); // the second X2: the checks' word at the field
    try t.expectEqual(.bad, x.row("Name").tone);
    try t.expect(x.row("Name").problem.len > 0);
    try x.openOn(.wires, 0);
    try t.expectEqualStrings("tail", f.nets[0].value);
    try t.expectEqualStrings("X1.d, X2.d", f.nets[1].value);
    try x.openOn(.labels, 0);
    try t.expectEqualStrings("X1.d, X2.d", f.nets[1].value);
    try select(&x, &.{ 0, 1 });
    try x.command("properties.edit");
    try t.expectEqual(@as(usize, 0), f.nets.len); // of one object only
}

test "a net names eight pins, then says there are more" {
    var x: Bed = undefined;
    var top: std.Io.Writer.Allocating = .init(gpa);
    defer top.deinit();
    try top.writer.writeAll("schemify 1 shcomp\n\nimpl sch schematic\n");
    for (0..10) |i| try top.writer.print("\ninst a0000{d} ./bulk\n  at {d} 0 R0\n  name X{d}", .{
        i, i * 100, i,
    });
    try top.writer.writeAll("\n\nwire w00001 0 -20 900 -20\n");
    const files = .{ .{ "top.shcomp", top.written() }, .{ "bulk.shprim", BULK } };
    try x.b.init(&files, "top.shcomp");
    defer x.deinit();
    try x.step(&.{});
    try x.openOn(.wires, 0);
    const want = "X0.d, X1.d, X2.d, X3.d, X4.d, X5.d, X6.d, X7.d, ...";
    try t.expectEqualStrings(want, x.b.e.form.nets[1].value);
}
