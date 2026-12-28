//! The properties form's records over the composed default UI (run from the repository root):
//! every control, a problem, a notice and a read-only document parse with no rejected line and
//! every class is the default UI's; typing changes values alone, never the tree.
// tidy: allow-file(missing-assertion) tests: expect* are the checks

const std = @import("std");
const t = std.testing;
const ui = @import("../../../entity/ui/ui.zig");
const router = @import("../../../router/dialog.zig");
const pt = @import("present_test.zig");
const root = @import("../contribution.zig");
const gpa = t.allocator;
const Row = router.form.Row;

const TYPES = [_]router.form.Choice{
    .{ .value = "", .label = "lvt (default)" }, .{ .value = "svt", .label = "svt" },
};

fn rows() [6]Row {
    return .{
        .{
            .group = .object,
            .to = .{ .attr = "name" },
            .label = "Name",
            .original = "M1",
            .value = "M1",
        },
        .{
            .group = .params,
            .syntax = .expr,
            .to = .{ .attr = "W" },
            .label = "W",
            .unit = "m",
            .tip = "drawn width",
            .hint = "1u",
            .default = "1u",
            .original = "2*k",
            .value = "2*k",
            .worth = "= 4u",
        },
        .{
            .group = .params,
            .control = .choice,
            .to = .{ .attr = "type" },
            .label = "type",
            .default = "lvt",
            .choices = &TYPES,
        },
        .{
            .group = .params,
            .control = .flag,
            .to = .{ .attr = "iso" },
            .label = "iso",
            .default = "false",
        },
        .{
            .group = .params,
            .control = .fixed,
            .to = .{ .attr = "area" },
            .label = "area",
            .unit = "m^2",
            .value = "2p",
        },
        .{
            .group = .unknown,
            .to = .{ .attr = "old" },
            .label = "old",
            .original = "3",
            .value = "3",
        },
    };
}

const Rig = struct {
    shell: pt.Shell = .{},
    e: pt.Editor,
    m: root.Model,

    fn init(r: *Rig) !void {
        r.shell = .{};
        try r.shell.init();
        r.e = try pt.open(&r.shell, "ota5t.shcomp");
        r.m = .init(gpa);
    }

    fn deinit(r: *Rig) void {
        r.m.deinit();
        r.e.deinit();
        r.shell.deinit();
    }

    /// The tree and value records of the form alone, each class known to the default UI.
    fn form(r: *Rig, out: *[2][]const u8) !void {
        _ = try pt.present(&r.shell, &r.e, &r.m);
        const parts = try r.m.split();
        for (out, [_][]const u8{ parts.tree, parts.data }) |*o, p| o.* = try gpa.dupe(u8, p);
        var it = std.mem.tokenizeScalar(u8, out[0], '\n');
        while (it.next()) |l| {
            const at = std.mem.indexOf(u8, l, "  style \"props-") orelse continue;
            const class = std.mem.trim(u8, l[at + 8 ..], "\"");
            const sym = r.shell.strings.find(class) orelse return error.NoStyle;
            if (r.shell.tables.styles.row(sym) == ui.NO_STYLE) return error.NoStyle;
        }
    }
};

fn free(x: [2][]const u8) void {
    for (x) |s| gpa.free(s);
}

test "the form's records parse with no reject: text, choice, flag, fixed, a problem, locked" {
    var r: Rig = undefined;
    try r.init();
    defer r.deinit();
    try t.expect(!pt.has(try pt.present(&r.shell, &r.e, &r.m), "props.form"));
    var list = rows();
    const f = &r.e.form;
    f.state = .shown;
    f.title = "M1";
    f.sub = "dev:nfet";
    f.heading = "INSTANCE";
    f.rows = &list;
    defer f.rows = &.{};
    var clean: [2][]const u8 = undefined;
    try r.form(&clean);
    defer free(clean);
    const tree, const data = clean;
    try t.expect(pt.has(tree, "node props.form panel\n  parent canvas\n  value \"right\"\n"));
    try t.expect(pt.has(tree, "node props.form.val.1 text_input\n  parent props.form.row.1\n"));
    try t.expect(pt.has(tree, "  command props.apply\n  input field.typed\n"));
    try t.expect(pt.has(tree, "node props.form.val.2 dropdown\n"));
    try t.expect(pt.has(tree, "node props.form.val.2.1 item\n  parent props.form.val.2\n"));
    try t.expect(pt.has(tree, "node props.form.val.3 checkbox\n"));
    try t.expect(pt.has(tree, "node props.form.val.4 label\n"));
    try t.expect(pt.has(data, "set props.form.val.1 value \"2*k\"\n"));
    try t.expect(pt.has(data, "set props.form.worth.1 label \"= 4u\"\n"));
    try t.expect(pt.has(data, "set props.form.val.2 label \"lvt (default)\"\n"));
    try t.expect(pt.has(data, "set props.form.flag.3 label \"off (default)\"\n"));
    try t.expect(pt.has(data, "set props.form.apply disabled 1\n"));
    for ([_][]const u8{ "INSTANCE", "PARAMETERS", "NOT IN THE CELL" }) |s| {
        try t.expect(pt.has(tree, s));
    }
    // Typing: the same tree, other values.
    list[1].value = "3*k";
    list[1].worth = "= 6u";
    var typed: [2][]const u8 = undefined;
    try r.form(&typed);
    defer free(typed);
    try t.expectEqualStrings(tree, typed[0]);
    try t.expect(pt.has(typed[1], "set props.form.worth.1 label \"= 6u\"\n"));
    try t.expect(pt.has(typed[1], "set props.form.apply disabled 0\n"));
    // An override of the cell's default: the name in bold.
    list[3].value = "true";
    var set: [2][]const u8 = undefined;
    try r.form(&set);
    defer free(set);
    try t.expect(pt.has(set[0], "label \"iso\"\n  style \"props-key-on\"\n"));
    try t.expect(pt.has(set[1], "set props.form.flag.3 label \"on\"\n"));
    // A problem is a line of its own under the field, as many as its words need.
    list[1].problem = "X004: unknown name `k`: this cell has no parameter and no variable of it";
    list[1].tone = .bad;
    f.pinned = true;
    var bad: [2][]const u8 = undefined;
    try r.form(&bad);
    defer free(bad);
    try t.expect(pt.has(bad[0], "node props.form.bad.1 panel\n  parent props.form.body\n"));
    try t.expect(pt.has(bad[0], "node props.form.bad.1.1 label\n"));
    try t.expect(pt.has(bad[0], "M1 has changes: Apply or Cancel"));
    // A document nobody may edit: text, why, and Close alone.
    f.locked = "Read-only";
    var locked: [2][]const u8 = undefined;
    try r.form(&locked);
    defer free(locked);
    try t.expect(pt.has(locked[0], "Read-only") and pt.has(locked[0], "label \"Close\""));
    for ([_][]const u8{ "text_input", "props.form.val.3 checkbox", "props.apply", "val.2.1" }) |s| {
        const at = std.mem.indexOf(u8, locked[0], "node props.form ").?;
        try t.expect(!pt.has(locked[0][at..], s));
    }
    // Several objects: the scopes to choose from, what they differ in, and the way through them.
    f.locked = "";
    f.pinned = false;
    list[1] = .{
        .group = .params,
        .to = .{ .attr = "W" },
        .label = "W",
        .hint = "1u",
        .default = "1u",
        .mixed = "mixed: 4u, 8u",
    };
    list[2].mixed = "mixed: default lvt, svt";
    var keys: [3]std.meta.Elem(@TypeOf(f.targets)) = undefined;
    for (&keys, 0..) |*k, i| k.* = .init(.instances, @intCast(i));
    f.targets = &keys;
    f.objs = &keys;
    f.scope = .selected;
    f.scopes = .{ "Only M1", "All 3 selected", "" };
    var many: [2][]const u8 = undefined;
    try r.form(&many);
    defer free(many);
    try t.expect(pt.has(many[0], "  label \"All 3 selected\"\n"));
    try t.expect(pt.has(many[0], "node props.form.scope.one item\n"));
    try t.expect(!pt.has(many[0], "props.form.scope.alike"));
    try t.expect(pt.has(many[0], "  label \"mixed: 4u, 8u\"\n"));
    try t.expect(pt.has(many[0], "node props.form.where label\n"));
    try t.expect(pt.has(many[0], "label \"all 3\"\n"));
    try t.expect(pt.has(many[1], "set props.form.val.2 label \"mixed\"\n"));
    try t.expect(pt.has(many[1], "set props.form.val.2.0 checked 0\n"));
    f.scope = .one;
    var one: [2][]const u8 = undefined;
    try r.form(&one);
    defer free(one);
    try t.expect(pt.has(one[0], "label \"1 of 3\"\n"));
    try t.expect(pt.has(one[0], "command \"props.step.prev\"\n  style \"props-step\"\n"));
    f.targets = &.{};
    f.objs = &.{};
    // What nobody types: folded by a click, long lines wrapped, the unconnected pin marked.
    f.nets = &.{
        .{ .name = "d", .value = "tail" },
        .{ .name = "b", .value = "VSS", .extra = "inherited" },
        .{ .name = "s", .value = "not connected", .tone = .warn },
        .{ .name = "On it", .value = "X0.d, X1.d, X2.d, X3.d, X4.d, X5.d, X6.d, X7.d, X8.d" },
    };
    var nets: [2][]const u8 = undefined;
    try r.form(&nets);
    defer free(nets);
    try t.expect(pt.has(nets[0], "node props.form.nets tree\n  parent props.form.body\n"));
    try t.expect(pt.has(nets[0], "label \"inherited\"\n  style \"props-dim\"\n"));
    try t.expect(pt.has(nets[0], "label \"not connected\"\n  style \"props-said-warn\"\n"));
    try t.expect(pt.has(nets[0], "node props.form.net.3.1 panel\n"));
    f.nets = &.{};
    f.op_head = "X1/M1, tt, job 0";
    f.op_note = "Before the last edit";
    f.op = &.{
        .{ .name = "id", .value = "20uA" },
        .{ .name = "gm", .value = "400uS" },
        .{ .name = "gm/id", .value = "20" },
        .{ .name = "margin", .value = "-100mV", .tone = .warn },
    };
    var op: [2][]const u8 = undefined;
    try r.form(&op);
    defer free(op);
    try t.expect(pt.has(op[0], "label \"X1/M1, tt, job 0\"\n"));
    try t.expect(pt.has(op[0], "label \"Before the last edit\"\n"));
    try t.expect(pt.has(op[0], "node props.form.op.2.value label\n  parent props.form.opline.0\n"));
    try t.expect(pt.has(op[0], "node props.form.op.3.value label\n  parent props.form.opline.1\n"));
    f.op = &.{};
    f.state = .hidden; // another tab
    try t.expect(!pt.has(try pt.present(&r.shell, &r.e, &r.m), "props.form"));
}
