//! Paged source changes in the Changes list. Reads the document diff's cached line ranges,
//! emits at most PAGE source lines and reads source bytes only for the page being drawn.

const std = @import("std");
const assert = std.debug.assert;
const Writer = std.Io.Writer;
const Allocator = std.mem.Allocator;
const DocDiff = @import("../../entity/doc/doc.zig").docdiff.DocDiff;
const View = @import("../../interactor/commands/editor.zig").visual_cmd.View;
const rec = @import("records.zig");

const PAGE = 30;
const Error = Writer.Error || Allocator.Error;

/// Writes removed and added lines with their original and proposed line numbers. Before and
/// After restrict the list to the corresponding side; Diff shows both in source order.
pub fn write(w: *Writer, a: Allocator, d: *const DocDiff, view: View, requested: usize) Error!void {
    if (d.source_hunks.len == 0) return;
    var count: usize = 0;
    for (d.source_hunks) |h| {
        if (view != .after) count += h.old[1] - h.old[0];
        if (view != .before) count += h.new[1] - h.new[0];
    }
    if (count == 0) return;
    const page = @min(requested, (count - 1) / PAGE);
    const start = page * PAGE;
    const end = @min(start + PAGE, count);
    assert(end > start);
    var position: usize = 0;
    for (d.source_hunks, 0..) |h, n| {
        var header = false;
        for ([_]bool{ true, false }) |old| {
            if ((old and view == .after) or (!old and view == .before)) continue;
            const range = if (old) h.old else h.new;
            const size = range[1] - range[0];
            const next = position + size;
            if (@max(start, position) < @min(end, next)) {
                if (!header) try block(w, a, d, h.row, n, h.whole);
                header = true;
                const record = if (old) d.old[h.row].? else d.new[h.row].?;
                for (@max(start, position)..@min(end, next)) |index| {
                    const line = range[0] + index - position;
                    const sign: u8 = if (old) '-' else '+';
                    const args = .{ sign, line + 1, record.verbatim[line] };
                    const label = try std.fmt.allocPrint(a, "{c} {d}  {s}", args);
                    const id = try std.fmt.allocPrint(a, "core.diff.src.l{d}", .{index});
                    try rec.node(w, id, "label", "core.diff.list");
                    try rec.attr(w, "style", if (old) "core.diff-del" else "core.diff-add");
                    try rec.attr(w, "label", label);
                    try rec.attr(w, "tooltip", record.verbatim[line]);
                }
            }
            position = next;
        }
        if (position >= end) break;
    }
    if (count > PAGE) try pages(w, a, start, end, count);
}

fn block(w: *Writer, a: Allocator, d: *const DocDiff, row: u32, n: usize, whole: bool) Error!void {
    assert(row < d.len());
    const id = try std.fmt.allocPrint(a, "core.diff.src.h{d}", .{n});
    try rec.node(w, id, "label", "core.diff.list");
    const suffix = if (whole) " (whole changed section)" else "";
    const label = try std.fmt.allocPrint(a, "{t} {s}{s}", .{ d.kind[row], d.key[row], suffix });
    try rec.attr(w, "label", label);
    try rec.attr(w, "style", "core.label");
}

fn pages(w: *Writer, a: Allocator, start: usize, end: usize, count: usize) Error!void {
    assert(start < end);
    assert(end <= count);
    const bar = "core.diff.src.pages";
    try rec.panel(w, bar, "core.diff.list", "core.diff-row");
    try rec.node(w, bar ++ ".range", "label", bar);
    const span = .{ start + 1, end, count };
    const label = try std.fmt.allocPrint(a, "Source changes {d}-{d} of {d}", span);
    try rec.attr(w, "label", label);
    if (start > 0) try direction(w, "prev", "Previous");
    if (end < count) try direction(w, "next", "Next");
}

fn direction(w: *Writer, comptime suffix: []const u8, label: []const u8) Writer.Error!void {
    try rec.node(w, "core.diff.src." ++ suffix, "button", "core.diff.src.pages");
    try rec.attr(w, "label", label);
    try rec.attr(w, "style", "core.button");
    try rec.attr(w, "command", "diff.list.source_" ++ suffix);
}

test "Verilog-A body review uses independent old and new line numbers and keeps interior matches" {
    const t = std.testing;
    const gpa = t.allocator;
    const Document = @import("../../entity/doc/doc.zig").Document;
    var why: std.ArrayList(u8) = .empty;
    defer why.deinit(gpa);
    const head = "schemify 1 shprim\npin p inout 0 0\npin n inout 20 0\n" ++
        "pin q inout 0 20\npin r inout 20 20\nimpl beh veriloga\n  model testcell\n" ++
        "body beh\n  | analog begin\n";
    var before = try Document.fromText(gpa, head ++
        "  |   I(p,n) <+ 1.0;\n  |   V(q) <+ 0.0;\n  |   I(r) <+ 0;\n  | end\n", 1, &why);
    defer before.deinit(gpa);
    var after = try Document.fromText(gpa, head ++
        "  |   I(p,n) <+ 2.0;\n  |   I(p,n) <+ V(q);\n  |   V(q) <+ 0.0;\n  | end\n", 1, &why);
    defer after.deinit(gpa);
    var diff = try DocDiff.of(gpa, &before, &after);
    defer diff.deinit(gpa);
    try t.expectEqual(@as(usize, 2), diff.source_hunks.len);
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    for ([_]View{ .diff, .before, .after }) |view| {
        var result: Writer.Allocating = .init(gpa);
        defer result.deinit();
        try write(&result.writer, arena.allocator(), &diff, view, 0);
        const bytes = result.written();
        const removed = std.mem.indexOf(u8, bytes, "- 2    I(p,n) <+ 1.0;");
        try t.expectEqual(view != .after, removed != null);
        try t.expectEqual(view != .after, std.mem.indexOf(u8, bytes, "- 4    I(r) <+ 0;") != null);
        const added = std.mem.indexOf(u8, bytes, "+ 3    I(p,n) <+ V(q);");
        try t.expectEqual(view != .before, added != null);
        try t.expect(std.mem.indexOf(u8, bytes, "V(q) <+ 0.0;") == null);
    }
}

test "a large added bench code block pages through every line" {
    const t = std.testing;
    const gpa = t.allocator;
    const Document = @import("../../entity/doc/doc.zig").Document;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var src: Writer.Allocating = .init(a);
    try src.writer.writeAll("schemify 1 shbench\ncode measures spice\n");
    for (0..PAGE + 1) |n| try src.writer.print("  | * measurement {d}\n", .{n});
    var why: std.ArrayList(u8) = .empty;
    var old = try Document.fromText(a, "schemify 1 shbench\n", 1, &why);
    defer old.deinit(a);
    var new = try Document.fromText(a, src.written(), 1, &why);
    defer new.deinit(a);
    var diff = try DocDiff.of(gpa, &old, &new);
    defer diff.deinit(gpa);
    var first: Writer.Allocating = .init(a);
    try write(&first.writer, a, &diff, .diff, 0);
    try t.expect(std.mem.indexOf(u8, first.written(), "diff.list.source_next") != null);
    try t.expect(std.mem.indexOf(u8, first.written(), "measurement 30") == null);
    var last: Writer.Allocating = .init(a);
    try write(&last.writer, a, &diff, .diff, 9999);
    try t.expect(std.mem.indexOf(u8, last.written(), "+ 31  * measurement 30") != null);
    try t.expect(std.mem.indexOf(u8, last.written(), "diff.list.source_prev") != null);
}
