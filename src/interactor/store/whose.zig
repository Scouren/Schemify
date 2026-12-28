//! The version of a program that was on this computer before the store: asked of the program
//! itself, once, when its slot shows (`ngspice --version`, as a run would start it), for the line
//! that says which one is in use. It has five seconds and one frame's look at a time; no answer, no
//! version. Only programs the app's own Racks name are started, from PATH, with the flag the Rack
//! states.
//!
//! Memory: the answers live in `arena` with the session. Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const platform = @import("../platform/platform.zig");
const store = @import("../../entity/store/store.zig");
const store_ops = @import("store_ops.zig");
const editor = @import("../commands/editor.zig");

const Offer = store.view.Offer;
const TIMEOUT_MS = 5000;

const Answer = struct { path: []const u8, version: []const u8 };

/// The session's half.
pub const Whose = struct {
    arena: std.heap.ArenaAllocator,
    known: std.ArrayList(Answer) = .empty,
    /// The question in flight: its program, its file and its child.
    asks: ?struct { path: []const u8, file: []const u8, child: platform.child.Child } = null,

    /// Nothing asked.
    pub fn init(gpa: Allocator) Whose {
        return .{ .arena = .init(gpa) };
    }

    /// Ends the question in flight.
    pub fn deinit(w: *Whose) void {
        if (w.asks) |*x| x.child.deinit();
        w.arena.deinit();
    }

    /// Puts what is known into `offers`.
    pub fn fill(w: *const Whose, a: Allocator, offers: []Offer) Allocator.Error!void {
        for (offers) |*o| {
            o.theirs_version = "";
            for (w.known.items) |k| if (std.mem.eql(u8, k.path, o.theirs)) {
                o.theirs_version = try a.dupe(u8, k.version);
            };
        }
    }

    /// One frame: the answer that came, and the question of the slot that shows. Whether one is in
    /// flight.
    pub fn frame(w: *Whose, e: *editor.Editor, ctx: *const platform.Context) Allocator.Error!bool {
        if (w.asks) |*x| {
            assert(x.path.len > 0);
            _ = x.child.poll(ctx.io) orelse return true;
            const a = w.arena.allocator();
            const said = try store_ops.shell.tail(ctx.io, a, x.file);
            // tidy: allow(swallowed-error) a leftover empty file in the data folder
            std.Io.Dir.cwd().deleteFile(ctx.io, x.file) catch {};
            try w.known.append(a, .{ .path = x.path, .version = versionOf(said) });
            w.asks = null;
            e.store.tools_epoch +%= 1; // the offers are filled again
            return false;
        }
        if (e.dialogs.open != .store) return false;
        const t = e.store.packTab() orelse return false;
        if (!t.shipped) return false;
        for (t.body.slots) |slot| if (slot.kind == .program) for (e.store.offers) |*o| {
            if (!o.shipped or !std.mem.eql(u8, o.row.id, slot.arg)) continue;
            if (o.theirs.len == 0 or o.row.probe.len == 0 or w.asked(o.theirs)) continue;
            return w.ask(ctx, o);
        };
        return false;
    }

    fn asked(w: *const Whose, path: []const u8) bool {
        for (w.known.items) |k| if (std.mem.eql(u8, k.path, path)) return true;
        return false;
    }

    fn ask(w: *Whose, ctx: *const platform.Context, o: *const Offer) Allocator.Error!bool {
        assert(w.asks == null);
        const a = w.arena.allocator();
        const path = try a.dupe(u8, o.theirs);
        const none: Answer = .{ .path = path, .version = "" };
        const tools = try platform.toolpath.root(ctx, a) orelse {
            try w.known.append(a, none);
            return false;
        };
        const file = try std.fs.path.join(a, &.{ tools, ".version.out" });
        const dir = std.Io.Dir.cwd();
        // tidy: allow(swallowed-error) the file's own error says it
        dir.createDirPath(ctx.io, tools) catch {};
        const out = dir.createFile(ctx.io, file, .{}) catch {
            try w.known.append(a, none);
            return false;
        };
        const child = platform.child.Child.start(ctx.io, .{
            .argv = &.{ path, o.row.probe },
            .cwd = tools,
            .out = out,
            .timeout_ms = TIMEOUT_MS,
            .group = true,
        }) catch {
            try w.known.append(a, none);
            return false;
        };
        w.asks = .{ .path = path, .file = file, .child = child };
        return true;
    }
};

/// The first number with its dots in `said` ("" none): `45` of `ngspice-45`, `7.10.0` of `Xyce
/// Release 7.10.0-opensource`.
fn versionOf(said: []const u8) []const u8 {
    const from = std.mem.indexOfAny(u8, said, "0123456789") orelse return "";
    var to = from;
    while (to < said.len and (std.ascii.isDigit(said[to]) or said[to] == '.')) to += 1;
    const v = std.mem.trimEnd(u8, said[from..to], ".");
    assert(v.len > 0);
    return store.term.cut(v, 24);
}

test "a program's version is the first number it prints" {
    const t = std.testing;
    try t.expectEqualStrings("45", versionOf("******\n** ngspice-45 : Circuit level\n** 2025"));
    try t.expectEqualStrings("7.10.0", versionOf("Xyce Release 7.10.0-opensource\n"));
    try t.expectEqualStrings("0.3.4", versionOf("vacask 0.3.4."));
    try t.expectEqualStrings("", versionOf("no version here"));
}
