//! A user-requested GDS comparison. Input copies live in a private per-call directory,
//! so reading a proposal never applies it. KLayout does the Boolean work off the UI frame.
const std = @import("std");
const layout = @import("../layout/layout.zig");
const ed = @import("editor.zig");
const st = @import("layout_bridge_state.zig");
const work_cmd = @import("work_cmd.zig");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const MAX = std.Io.Limit.limited(64 << 20);

fn close(e: *ed.Editor) void {
    const s = &e.layout;
    s.review_arena.promote(e.gpa).deinit();
    s.review_arena = .{};
    s.review = null;
    s.b.epoch +%= 1;
    e.flags.ui_stale = true;
}

/// Copy a pair of known bytes and ask the local provider for their geometry difference.
pub fn begin(
    e: *ed.Editor,
    name: []const u8,
    before: ?[]const u8,
    after: []const u8,
) Allocator.Error!void {
    assert(name.len > 0);
    const ctx = e.sim.ctx orelse return st.say(e, "Geometry review needs a local project");
    if (e.layout.call != null) return st.say(e, "A layout operation is running");
    const a = e.frame.allocator();
    var nonce: [16]u8 = undefined;
    ctx.io.random(&nonce);
    const rel = try std.fmt.allocPrint(a, ".schemify/reviews/{x}", .{&nonce});
    const abs = try std.fs.path.join(a, &.{ e.session.root, rel });
    writeCopies(ctx.io, e.session.root, std.fs.path.basename(rel), before, after) catch |err|
        return st.sayf(e, "Cannot prepare geometry review ({t})", .{err});
    var started = false;
    defer if (!started) clean(ctx.io, abs);
    var args: std.ArrayList(u8) = .empty;
    try args.print(a, "{{\"job\":{s}", .{try st.q(a, rel)});
    if (try st.where(e, a)) |at| try layout.setup.programsJson(a, at, &args);
    try args.append(a, '}');
    const why = try st.callStart(e, a, "layout.compare", args.items, .{
        .cap = "layout.compare",
        .ticket = 0,
        .what = "Geometry review",
        .check = null,
        .block = @constCast(abs),
        .cell = @constCast(name),
        .job_io = ctx.io,
    });
    if (why) |msg| return st.say(e, msg);
    started = true;
    close(e);
    if (work_cmd.missing(e, .layout)) |lacks| {
        return st.sayf(e, "Comparing physical geometry; {s}: open the cell to see it", .{lacks});
    }
    work_cmd.show(e, .layout);
    try st.say(e, "Comparing physical geometry…");
}

fn writeCopies(
    io: std.Io,
    root: []const u8,
    job: []const u8,
    before: ?[]const u8,
    after: []const u8,
) !void {
    assert(job.len == 32);
    var project = try Dir.cwd().openDir(io, root, .{});
    defer project.close(io);
    const safe: Dir.CreateDirPathOpenOptions = .{ .open_options = .{ .follow_symlinks = false } };
    var schemify = try project.createDirPathOpen(io, ".schemify", safe);
    defer schemify.close(io);
    var reviews = try schemify.createDirPathOpen(io, "reviews", safe);
    defer reviews.close(io);
    try reviews.createDir(io, job, .fromMode(0o700));
    errdefer reviews.deleteDir(io, job) catch |err| warn(err);
    var dir = try reviews.openDir(io, job, .{ .follow_symlinks = false });
    defer dir.close(io);
    errdefer deleteInputs(io, dir);
    if (before) |bytes| try dir.writeFile(io, .{ .sub_path = "before.gds", .data = bytes });
    try dir.writeFile(io, .{ .sub_path = "after.gds", .data = after });
}

fn warn(err: anyerror) void {
    if (err != error.FileNotFound) std.log.warn("layout review cleanup: {t}", .{err});
}

fn deleteInputs(io: std.Io, dir: Dir) void {
    for ([_][]const u8{ "before.gds", "after.gds", "geometry.json" }) |name|
        dir.deleteFile(io, name) catch |err| warn(err);
}

/// Remove only this job's two scratch copies and the comparison.
pub fn clean(io: std.Io, abs: []const u8) void {
    const opts: Dir.OpenOptions = .{ .follow_symlinks = false };
    var dir = Dir.cwd().openDir(io, abs, opts) catch |err| return warn(err);
    deleteInputs(io, dir);
    dir.close(io);
    Dir.cwd().deleteDir(io, abs) catch |err| warn(err);
}

/// Display a complete, validated geometry result from this call's directory.
pub fn finish(e: *ed.Editor, call: st.Call) Allocator.Error!void {
    const ctx = e.sim.ctx orelse return;
    const a = e.frame.allocator();
    const path = try std.fs.path.join(a, &.{ call.block, "geometry.json" });
    const raw = Dir.cwd().readFileAlloc(ctx.io, path, a, MAX) catch |err|
        return st.sayf(e, "Cannot read geometry comparison ({t})", .{err});
    close(e);
    var arena = e.layout.review_arena.promote(e.gpa);
    defer e.layout.review_arena = arena.state;
    const read = layout.geometry_review.Review.read;
    e.layout.review = read(arena.allocator(), call.cell, raw) catch |err|
        return st.sayf(e, "Invalid geometry comparison ({t})", .{err});
    try st.say(e, "Geometry review ready");
}

/// The Layout view's buttons for the current on-disk GDS and its user-captured baseline.
pub fn field(e: *ed.Editor, node: []const u8) Allocator.Error!bool {
    const s = &e.layout;
    assert(s.b.tab < layout.workspace.CHECKS.len);
    if (std.mem.eql(u8, node, "layout.review.close")) {
        close(e);
        return true;
    }
    const prefix = "layout.review.layer.";
    if (std.mem.startsWith(u8, node, prefix)) {
        const i = std.fmt.parseInt(usize, node[prefix.len..], 10) catch return false;
        if (s.review) |*r| {
            var arena = s.review_arena.promote(e.gpa);
            defer s.review_arena = arena.state;
            try r.select(arena.allocator(), i);
            s.b.epoch +%= 1;
            e.flags.ui_stale = true;
        }
        return true;
    }
    const capture = std.mem.eql(u8, node, "layout.review.capture");
    if (!capture and !std.mem.eql(u8, node, "layout.review.compare")) return false;
    const ctx = e.sim.ctx orelse return false;
    const a = e.frame.allocator();
    const rel = s.b.shown.gds;
    if (rel.len == 0) {
        try st.say(e, "Open a cell with an exported GDS first");
        return true;
    }
    const abs = try std.fs.path.join(a, &.{ e.session.root, rel });
    const bytes = Dir.cwd().readFileAlloc(ctx.io, abs, a, MAX) catch |err| {
        try st.sayf(e, "Cannot read layout ({t})", .{err});
        return true;
    };
    if (capture) {
        const copy = try e.gpa.dupe(u8, bytes);
        errdefer e.gpa.free(copy);
        const path = try e.gpa.dupe(u8, abs);
        e.gpa.free(s.baseline);
        e.gpa.free(s.baseline_path);
        s.baseline = copy;
        s.baseline_path = path;
        s.b.epoch +%= 1;
        try st.say(e, "Baseline captured. Edit and save the GDS, then compare.");
    } else if (std.mem.eql(u8, s.baseline_path, abs)) {
        try begin(e, rel, s.baseline, bytes);
    } else try st.say(e, "Capture a baseline for this layout first");
    return true;
}
