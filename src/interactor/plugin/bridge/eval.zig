//! A plugin's `eval` request: an expression evaluated in the cell scope of a document's elab state
//! (`commands/eval_text.zig`), calling plugin functions through the registry. The answer is the
//! `IoDone` status and text: `0` and the value (numbers and bools in canonical text, a string
//! quoted, a complex as `re+imi`), `-E_PARSE` and `<X0xx>: msg` for an expression error, `-E_GONE`
//! for a document that is closed or has no state. Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const abi = @import("../../../abi/abi.zig");
const elab = @import("../../../entity/elab/elab.zig");
const expr = @import("../../../entity/expr/expr.zig");
const eval_text = @import("../../commands/editor.zig").eval_text;

/// The `IoDone` status and bytes of one `eval`; the bytes live in the caller's arena.
pub const Answer = struct { status: i32, text: []const u8 };

/// The answer of a document that is gone.
pub const closed: Answer = .{
    .status = -@as(i32, @backingInt(abi.Code.gone)),
    .text = "document closed",
};

/// Evaluates `src` in the scope of `st`; text and diagnostics in `a`.
pub fn evalIn(
    gpa: Allocator,
    a: Allocator,
    st: *const elab.CellState,
    src: []const u8,
    funcs: elab.Funcs,
) Allocator.Error!Answer {
    var d = expr.Diag.init(a);
    const v = eval_text.eval(gpa, a, st, src, funcs, &d) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Expr => return .{
            .status = -@as(i32, @backingInt(abi.Code.parse)),
            .text = try std.fmt.allocPrint(a, "{s}: {s}", .{ d.code.asStr(), d.msg }),
        },
    };
    return .{ .status = 0, .text = try text(a, v) };
}

/// The value as one line-record value.
fn text(a: Allocator, v: expr.Value) Allocator.Error![]const u8 {
    if (v != .str) return eval_text.plain(a, v);
    var out: std.ArrayList(u8) = .empty;
    try out.append(a, '"');
    for (v.str) |ch| switch (ch) {
        '"', '\\' => try out.appendSlice(a, &.{ '\\', ch }),
        '\n' => try out.appendSlice(a, "\\n"),
        else => try out.append(a, ch),
    };
    try out.append(a, '"');
    assert(out.items.len >= 2);
    return out.items;
}
