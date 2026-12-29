//! The file-kind block of the state contribution: every composed node whose command resolves to a
//! core command that does not accept the active document's kind, or that has nothing to do now
//! (`able.zig`), gets `disabled 1` and the reason as its tooltip, so menus, toolbar buttons and
//! panels grey it out.
//!
//! The block reads only the kind, `able.State`, the command rows (their epoch), and the composed
//! nodes' id and command columns, so it is kept by a hash of those and rebuilt only when one
//! changes: an idle frame copies it. Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;
const format = @import("../../entity/format/format.zig");
const ui = @import("../../entity/ui/ui.zig");
const editor = @import("../../interactor/commands/editor.zig");
const rec = @import("records.zig");
const Editor = editor.Editor;

/// The last block and the key it was built for.
pub const Cache = struct {
    key: ?u64 = null,
    text: std.ArrayList(u8) = .empty,

    /// Frees the text.
    pub fn deinit(c: *Cache, gpa: Allocator) void {
        assert(c.key != null or c.text.items.len == 0);
        c.text.deinit(gpa);
        c.* = undefined;
    }
};

/// The composed UI the block reads.
pub const Ui = struct { tables: *const ui.UiTables, strings: *const ui.Strings };

/// Appends the block for `kind` to `w`, from `cache` when its key still holds.
pub fn write(
    w: *Writer,
    cache: *Cache,
    gpa: Allocator,
    e: *const Editor,
    u: Ui,
    kind: format.FileKind,
) (Writer.Error || Allocator.Error)!void {
    const nodes = &u.tables.nodes;
    const ids = nodes.items(.id);
    const cmds = nodes.prop(.command);
    assert(ids.len == cmds.len);
    var h: std.hash.Wyhash = .init(0);
    const bench = editor.sim_follow.bench(e) != null; // `sim_cmd.kindFor`
    h.update(&.{ @backingInt(kind), @intFromBool(bench) });
    const now: editor.able.State = .of(e);
    h.update(std.mem.asBytes(&now));
    h.update(std.mem.asBytes(&e.commands.epoch));
    h.update(std.mem.sliceAsBytes(cmds));
    h.update(std.mem.sliceAsBytes(ids));
    const key = h.final();
    if (cache.key != key) {
        cache.text.clearRetainingCapacity();
        var out: Writer.Allocating = .fromArrayList(gpa, &cache.text);
        defer cache.text = out.toArrayList();
        cache.key = null;
        try build(&out.writer, gpa, e, u, kind, now);
        cache.key = key;
    }
    try w.writeAll(cache.text.items);
    assert(cache.key == key);
}

fn build(
    w: *Writer,
    gpa: Allocator,
    e: *const Editor,
    u: Ui,
    kind: format.FileKind,
    now: editor.able.State,
) Writer.Error!void {
    const s = u.strings;
    const ids = u.tables.nodes.items(.id);
    const cmds = u.tables.nodes.prop(.command);
    assert(ids.len == cmds.len);
    var why: Writer.Allocating = .init(gpa);
    defer why.deinit();
    for (cmds, ids) |c, id| {
        if (c == .none) continue;
        const cmd = switch (e.commands.resolve(s.get(c))) {
            .core => |x| x,
            .plugin, .user, .unknown => continue,
        };
        const at = editor.sim_cmd.kindFor(e, cmd) orelse kind;
        // With a word after it (`edit.accept_staged.<id>`) it is about something else than what is
        // open.
        const bare = std.mem.eql(u8, s.get(c), cmd.name());
        const off = if (bare) now.why(cmd) else null;
        if (cmd.accepts(at) and off == null) continue;
        // A package names its nodes as it likes: quoted, no id carries a record of its own.
        for ([_][]const u8{ " disabled 1\n", " tooltip " }) |rest| {
            try w.writeAll("set ");
            try rec.word(w, s.get(id));
            try w.writeAll(rest);
        }
        why.clearRetainingCapacity();
        if (!cmd.accepts(at)) try editor.caller.kindRefusal(cmd, at, &why.writer);
        try rec.quote(w, if (why.written().len > 0) why.written() else off.?);
        try w.writeByte('\n');
    }
}
