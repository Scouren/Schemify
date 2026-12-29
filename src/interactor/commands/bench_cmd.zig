//! `sim.new_bench` (D11b): a `.shbench` next to the active cell that instantiates it, with a label
//! on every pin and an `.op` code block, written as a new file (`<cell>_tb.shbench`, `<cell>_tb2…`;
//! a name taken by the project index or by a queued new file is skipped) and opened in a tab when
//! it lands. The editor does no I/O: the file leaves as a `saving.newFile` job. Allocation failure
//! is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const abi = @import("../../abi/abi.zig");
const doc = @import("../../entity/doc/doc.zig");
const format = @import("../../entity/format/format.zig");
const scene = @import("../../entity/scene/scene.zig");
const bench_ops = @import("bench_ops.zig");
const ed = @import("editor.zig");
const saving = @import("saving.zig");
const Editor = ed.Editor;
const DocHandle = doc.open.DocHandle;

/// Names tried at most (`<cell>_tb`, `<cell>_tb2` … `<cell>_tb100`).
pub const NAMES_MAX: u32 = 100;

/// Whether file `stem` + `kind` next to `h`'s file is taken: the index lists it, or a queued
/// new file will write `path`.
pub fn nameTaken(
    e: *const Editor,
    h: DocHandle,
    stem: []const u8,
    path: []const u8,
    kind: format.FileKind,
) bool {
    assert(stem.len > 0);
    if (saving.nameQueued(e, path)) return true;
    const o = e.project.openRef(h) orelse return false;
    const sym = e.project.strings.find(stem) orelse return false;
    return e.project.cells.find(o.lib, o.dir, sym, kind) != null;
}

/// New bench from the active cell. Returns true (the status or a queued file changed).
pub fn run(e: *Editor, h: DocHandle) Allocator.Error!bool {
    const d = e.project.doc(h) orelse return false;
    assert(d.kind != .shbench); // `Cmd.accepts` refuses a bench before the arm runs
    const path = e.session.docs.pathOf(h) orelse return false;
    if (!std.fs.path.isAbsolute(path)) { // a built-in library's cell: no folder to write in
        try e.sayf("{s}: a built-in cell; save a copy of it in the project first", .{path});
        return true;
    }
    const stem = std.fs.path.stem(path);
    const dir = std.fs.path.dirname(path) orelse "";
    const a = e.frame.allocator();
    var file: ?[]const u8 = null;
    for (0..NAMES_MAX) |k| {
        const name = if (k == 0)
            try std.fmt.allocPrint(a, "{s}_tb", .{stem})
        else
            try std.fmt.allocPrint(a, "{s}_tb{d}", .{ stem, k + 1 });
        const full = try std.fmt.allocPrint(a, "{s}/{s}.shbench", .{ dir, name });
        if (!nameTaken(e, h, name, full, .shbench)) {
            file = full;
            break;
        }
    }
    const target = file orelse {
        try e.sayf("{s}_tb*.shbench: no free name", .{stem});
        return true;
    };
    const text = try benchText(e, a, d, stem);
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    var parsed = format.parse(a, text, &diags) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Invalid => {
            const why = if (diags.items.len > 0) diags.items[0].detail else "invalid";
            try e.sayf("new bench: {s}", .{why});
            return true;
        },
    };
    defer parsed.deinit(a);
    const bytes = try format.write(e.gpa, &parsed);
    try saving.newFile(e, .bench, h, target, bytes);
    return true;
}

/// The bench's text before it is parsed and written canonical: the cell as `X1`, a label on
/// each of its pins, the kit's typical corner, an `.op` block.
fn benchText(
    e: *Editor,
    a: Allocator,
    d: *const doc.Document,
    stem: []const u8,
) Allocator.Error![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    var scratch = doc.Document.init(.shbench, 1);
    var ids: scene.edit.Ids = .{ .rng = &e.rng, .a = a };
    const prefix = d.headerValue("prefix") orelse "X";
    const inst = try std.fmt.allocPrint(a, "{s}1", .{prefix});
    // Its transistors want the kit's models: the typical corner, as the bench's own.
    const kit = try bench_ops.kitCorners(a, &e.project);
    try out.appendSlice(a, "schemify 1 shbench\n");
    if (kit.len > 0) try out.print(a, "  corner {s}\n", .{kit[0]});
    try out.print(a, "\ninst {s} ./{s}\n  at 0 0 R0\n  name ", .{
        (try ids.draw(&scratch)).text,
        stem,
    });
    try abi.text.pushValue(&out, a, inst);
    try out.appendSlice(a, "\n\n");
    const pins = d.pins.slice();
    for (pins.items(.name), pins.items(.x), pins.items(.y)) |n, x, y| {
        try out.print(a, "label {s} ", .{(try ids.draw(&scratch)).text});
        try format.appendCoord(a, x, &out);
        try out.append(a, ' ');
        try format.appendCoord(a, y, &out);
        try out.appendSlice(a, " R0 ");
        try abi.text.pushValue(&out, a, d.strings.get(n));
        try out.append(a, '\n');
    }
    if (kit.len > 0) try out.print(a, "\ncorner {s}\n  lib ${{PDK_MODELS}} {s}\n", .{
        kit[0], kit[0],
    });
    try out.appendSlice(a, "\ncode op spice\n  | .op\n");
    assert(out.items.len > 0);
    return out.items;
}
