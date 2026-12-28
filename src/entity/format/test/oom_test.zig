//! Allocation-failure paths: every allocation of parse, write, merge3 and diffText fails in turn
//! (`std.testing.checkAllAllocationFailures`); each must return `error.OutOfMemory` without leaking
//! or corrupting the caller's lists.

const std = @import("std");
const format = @import("../format.zig");

const O = "schemify 1 shbench\n  doc d\n\n# c\ninst 0abc ./ota\n  at 0 0 R0\n  name X1\n" ++
    "  W 1\n\n" ++
    "wire 1abc 0 0 1 0\n\ncode c spice\n  | a\n  | b\n\n# end\n";
const A = "schemify 1 shbench\n  doc e\n\n# c\ninst 0abc ./ota\n  at 1 0 R0\n  name X1\n" ++
    "  W 1\n\n" ++
    "wire 1abc 0 0 1 0\n\ncode c spice\n  | A\n  | b\n\n# end\n";
const B = "schemify 1 shbench\n  doc d\n\n# c\ninst 0abc ./ota\n  at 0 0 R0\n  name X1\n" ++
    "  W 2\n\n" ++
    "wire 1abc 0 0 2 0\nwire 1abc 5 0 9 0\n\ncode c spice\n  | a\n  | B\n\n# x\n";

fn roundTrip(gpa: std.mem.Allocator) !void {
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    defer diags.deinit(gpa);
    var docs: [3]format.Document = undefined;
    var n: usize = 0;
    defer for (docs[0..n]) |*d| d.deinit(gpa);
    for ([_][]const u8{ O, A, B }) |t| {
        docs[n] = try format.parse(gpa, t, &diags);
        n += 1;
    }
    const w = try format.write(gpa, &docs[0]);
    defer gpa.free(w);
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try out.appendSlice(gpa, "kept");
    _ = format.merge3(gpa, &docs[0], &docs[1], &docs[2], &out) catch |e| {
        try std.testing.expectEqualStrings("kept", out.items);
        return e;
    };
    try format.diffText(gpa, &docs[0], &docs[2], &out);
    var clone = try docs[2].clone(gpa);
    clone.deinit(gpa);
    const bad = "schemify 1 shbench\nwire 0abc 0 0 0 0\n";
    if (format.parse(gpa, bad, &diags)) |_| unreachable else |e| {
        if (e == error.OutOfMemory) return e;
    }
    try std.testing.expect(format.has(diags.items, .E026));
}

test "every allocation failure is clean" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, roundTrip, .{});
}
