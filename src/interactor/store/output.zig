//! What the running install does and what its programs print, for the program's slot: the stage,
//! the time and the end of the output file (`shell.zig`), looked at a few times a second while it
//! grows. The output stays when an install fails, and the one of a program's last install opens
//! again. It is text from outside: `store.term` makes it plain lines, and the presenter writes it
//! as one value.
//!
//! Memory: the shown text, the progress text and the reason in `Output.arena`s, each replaced
//! whole. Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const platform = @import("../platform/platform.zig");
const store_ops = @import("store_ops.zig");
const editor = @import("../commands/editor.zig");
const offers = @import("offers.zig");
const Session = @import("overlay.zig").Session;

const Editor = editor.Editor;
/// How often the running install is looked at.
const LOOK_MS = 300;

/// The session's half.
pub const Output = struct {
    /// The shown output's text and the file's size then, and that it was not read again because the
    /// person reads above its end.
    text: std.heap.ArenaAllocator,
    size: u64 = 0,
    behind: bool = false,
    /// The progress text.
    now: std.heap.ArenaAllocator,
    /// Why the last install failed.
    why: std.heap.ArenaAllocator,
    looked_ms: u64 = 0,

    /// Nothing shown.
    pub fn init(gpa: Allocator) Output {
        return .{ .text = .init(gpa), .now = .init(gpa), .why = .init(gpa) };
    }

    /// Frees the texts.
    pub fn deinit(o: *Output) void {
        o.text.deinit();
        o.now.deinit();
        o.why.deinit();
    }
};

/// One frame of the running install, and of an output the person is back at the end of.
pub fn frame(s: *Session, e: *Editor) Allocator.Error!void {
    if (s.output.behind and !e.store.output.held) try read(s, e, e.store.output.id);
    const r = &(s.running orelse return);
    assert(r.id.len > 0);
    const o = &s.output;
    const fresh = e.store.progress.id.len == 0;
    if (!fresh and e.now_ms < o.looked_ms + LOOK_MS) return;
    o.looked_ms = e.now_ms;
    if (fresh) r.since_ms = e.now_ms;
    _ = o.now.reset(.retain_capacity);
    const text = try stage(s, e, o.now.allocator());
    e.store.progress = .{ .id = r.id, .text = text };
    e.flags.ui_stale = true;
    if (std.mem.eql(u8, e.store.output.id, r.id)) try read(s, e, r.id);
}

/// `Building, 1:23`.
fn stage(s: *Session, e: *const Editor, a: Allocator) Allocator.Error![]const u8 {
    const r = &s.running.?;
    if (r.cancel.load(.monotonic)) return "Stopping…";
    const what: []const u8 = switch (r.stage.load(.monotonic)) {
        .unpack => "Unpacking",
        .build => "Building",
        .download => blk: {
            const st = std.Io.Dir.cwd().statFile(s.ctx.io, r.archive, .{}) catch null;
            if (st == null or r.bytes == 0) break :blk "Downloading";
            const part = @min(st.?.size * 100 / r.bytes, 100);
            break :blk try std.fmt.allocPrint(a, "Downloading {d} %", .{part});
        },
    };
    const secs = (e.now_ms -| r.since_ms) / 1000;
    return std.fmt.allocPrint(a, "{s}, {d}:{d:0>2}", .{ what, secs / 60, secs % 60 });
}

/// Shows what the last install of program `id` printed, or hides it (it shows).
pub fn toggle(s: *Session, e: *Editor, id: []const u8) Allocator.Error!void {
    if (std.mem.eql(u8, e.store.output.id, id)) return hide(s, e);
    try show(s, e, id);
}

/// Shows what the last install of program `id` printed; it follows while one runs.
pub fn show(s: *Session, e: *Editor, id: []const u8) Allocator.Error!void {
    assert(id.len > 0);
    hide(s, e);
    const o = offers.find(s.offers, id) orelse return;
    e.store.output.id = o.row.id;
    try read(s, e, id);
}

fn hide(s: *Session, e: *Editor) void {
    e.store.output = .{ .failed = e.store.output.failed, .why = e.store.output.why };
    s.output.size = std.math.maxInt(u64);
    s.output.behind = false;
    e.flags.ui_stale = true;
}

/// Reads the file again when it grew. While the person reads above the end the text stays as it is.
fn read(s: *Session, e: *Editor, id: []const u8) Allocator.Error!void {
    s.output.behind = e.store.output.held;
    if (s.output.behind) return;
    const o = offers.find(s.offers, id) orelse return;
    var buf: [4096]u8 = undefined;
    var fixed: std.heap.FixedBufferAllocator = .init(&buf);
    const log = (logOf(s, fixed.allocator(), o) catch return) orelse return;
    const size = if (std.Io.Dir.cwd().statFile(s.ctx.io, log, .{})) |st| st.size else |_| 0;
    if (size == s.output.size) return;
    s.output.size = size;
    _ = s.output.text.reset(.retain_capacity);
    const a = s.output.text.allocator();
    e.store.output.text = try store_ops.shell.tail(s.ctx.io, a, log);
    e.flags.ui_stale = true;
}

fn logOf(s: *Session, a: Allocator, o: anytype) Allocator.Error!?[]const u8 {
    const tools = try platform.toolpath.root(&s.ctx, a) orelse return null;
    const name = try store_ops.program.installName(a, if (o.shipped) "" else o.package, o.row.id);
    return try store_ops.program.logPath(a, tools, name);
}

/// The install of `id` ended: `why` it failed (null: it did not). Its output stays in view then,
/// and closes after one that worked.
pub fn ended(s: *Session, e: *Editor, id: []const u8, why: ?[]const u8) Allocator.Error!void {
    const o = offers.find(s.offers, id) orelse return;
    const out = &e.store.output;
    const shown = std.mem.eql(u8, out.id, id);
    if (shown) try read(s, e, id);
    _ = s.output.why.reset(.retain_capacity);
    out.failed = "";
    out.why = "";
    if (why) |text| {
        out.failed = o.row.id;
        out.why = try s.output.why.allocator().dupe(u8, text);
    } else if (shown) hide(s, e);
    e.flags.ui_stale = true;
}
