//! Every allocation fails once (`std.testing.checkAllAllocationFailures`): load, apply
//! (commit, stage), undo and redo return `error.OutOfMemory` and leak nothing.

const std = @import("std");
const format = @import("../../format/format.zig");
const doc = @import("../doc.zig");
const common = @import("common.zig");
const Allocator = std.mem.Allocator;

fn load(a: Allocator, text: []const u8) !void {
    var why: std.ArrayList(u8) = .empty;
    defer why.deinit(a);
    var d = try doc.Document.fromText(a, text, 1, &why);
    defer d.deinit(a);
    const c = try d.canonical(a);
    a.free(c);
}

fn session(a: Allocator, text: []const u8) !void {
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    defer diags.deinit(a);
    var p = try doc.project.Project.init(a, null, null, 7, &diags);
    defer p.deinit(a);
    const o = try p.open(a, "", "ota5t.shcomp", text, null, &diags);
    a.free(o.diags);
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const ar = arena.allocator();
    const ops = (try doc.optext.opsFromText(
        ar,

        \\set_attr inst 0gsrp0 W 3
        \\insert wire - 0 0 10 0
        \\delete inst 9vdm2q
        \\set_attr schemify 0 doc x
        \\
    ,
        .shcomp,
    )).ok;
    var out: std.ArrayList(doc.requests.Outcome) = .empty;
    defer out.deinit(a);
    const stage_ops = try doc.ops.cloneOps(ar, ops);
    const reqs = [_]doc.requests.EditRequest{
        .{ .doc = o.handle, .edit = .{ .tx = .{ .label = "t", .ops = ops } } },
        .{ .doc = o.handle, .edit = .undo },
        .{ .doc = o.handle, .edit = .redo },
        .{
            .doc = o.handle,
            .edit = .{ .tx = .{ .label = "s", .mode = .stage, .ops = stage_ops } },
        },
    };
    try p.applyEdits(a, ar, &reqs, &out);
    std.debug.assert(out.items[0] == .committed);
    if (try p.takeJournal(a, o.handle)) |w| a.free(w.text);
}

test "every allocation failure in load is returned and leaks nothing" {
    const ota = try common.fixture("ota5t.shcomp");
    defer common.gpa.free(ota);
    try std.testing.checkAllAllocationFailures(common.gpa, load, .{ota});
}

test "every allocation failure in apply, undo and redo is returned and leaks nothing" {
    const ota = try common.fixture("ota5t.shcomp");
    defer common.gpa.free(ota);
    try std.testing.checkAllAllocationFailures(common.gpa, session, .{ota});
}
