//! The headless server's methods (rpc.md): `rpc.methods`, the CLI verbs
//! `check diff fmt netlist run` (this binary as a child, its code and both streams answered), and
//! `edit` (open -> op text -> one committed transaction -> canonical save). No state between calls,
//! no journal.
//!
//! Each call writes into the caller's JSON tree and arena (one per request). Failure is a
//! `MethodError` row; only allocation failure is a Zig error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../../entity/doc/doc.zig");
const json = @import("../../entity/json/json.zig");
const platform = @import("../../interactor/platform/platform.zig");
const spines = @import("../../interactor/spines/spines.zig");

const wire = json.wire;

/// Every method the headless server answers, sorted.
const METHODS = [_][]const u8{
    "check", "diff", "edit", "fmt", "netlist", "rpc.methods", "run",
};

/// The CLI verbs the server runs as methods (params: their argv, as strings).
const CLI_METHODS = [_][]const u8{ "check", "diff", "fmt", "netlist", "run" };

comptime {
    for (METHODS[1..], 0..) |m, i| assert(std.mem.order(u8, METHODS[i], m) == .lt);
}

/// What one call answers: a result node in the caller's tree, or the error.
pub const Answer = union(enum) { result: json.Node, err: wire.MethodError };

/// What the methods need: this binary for the CLI ones (null: they answer
/// `INTERNAL_ERROR`), the startup flags it gets, the id seed for `edit`, and the directory
/// `edit` is confined to (the server's working directory).
pub const Headless = struct {
    ctx: *const platform.Context,
    exe: ?[]const u8,
    flags: []const []const u8,
    seed: u64,
    root: []const u8,

    /// Answers `method` with `params` (a node of `t`).
    pub fn call(
        h: *const Headless,
        a: Allocator,
        t: *json.Tree,
        method: []const u8,
        params: json.Node,
    ) !Answer {
        assert(h.root.len > 0);
        if (std.mem.eql(u8, method, "rpc.methods")) {
            var names: [METHODS.len]json.Node = undefined;
            for (&names, METHODS) |*n, m| n.* = try t.str(a, m);
            return .{ .result = try t.arr(a, &names) };
        }
        if (std.mem.eql(u8, method, "edit")) return edit(h, a, t, params);
        for (CLI_METHODS) |m| if (std.mem.eql(u8, m, method)) return h.cli(a, t, method, params);
        const msg = try std.fmt.allocPrint(a, "unknown method `{s}`", .{method});
        for (METHODS) |m| assert(!std.mem.eql(u8, m, method)); // listed means routed
        return .{ .err = .init(wire.METHOD_NOT_FOUND, msg) };
    }

    /// A CLI verb as a child with empty stdin: `{"code", "stdout", "stderr"}`.
    fn cli(
        h: *const Headless,
        a: Allocator,
        t: *json.Tree,
        method: []const u8,
        params: json.Node,
    ) !Answer {
        assert(method.len > 0);
        assert(h.root.len > 0);
        const items = t.items(params);
        const bad = t.tagOf(params) != .arr or for (items) |n| {
            if (t.asStr(n) == null) break true;
        } else false;
        const why = "params: an array of argument strings";
        if (bad) return .{ .err = .init(wire.INVALID_PARAMS, why) };
        const exe = h.exe orelse
            return .{ .err = .init(wire.INTERNAL_ERROR, "no core binary to run CLI methods") };
        var argv: std.ArrayList([]const u8) = .empty;
        try argv.append(a, exe);
        try argv.appendSlice(a, h.flags);
        try argv.append(a, method);
        for (items) |n| try argv.append(a, t.asStr(n).?);
        const r = std.process.run(a, h.ctx.io, .{ .argv = argv.items }) catch |e| {
            if (e == error.OutOfMemory) return error.OutOfMemory;
            const msg = try std.fmt.allocPrint(a, "{s}: {s}", .{ method, platform.osText(e) });
            return .{ .err = .init(wire.INTERNAL_ERROR, msg) };
        };
        const code: f64 = if (r.term == .exited) @floatFromInt(r.term.exited) else -1;
        const members = [_]json.Member{
            .{ .key = "code", .value = try t.num(a, code) },
            .{ .key = "stdout", .value = try t.str(a, try lossy(a, r.stdout)) },
            .{ .key = "stderr", .value = try t.str(a, try lossy(a, r.stderr)) },
        };
        return .{ .result = try t.obj(a, &members) };
    }
};

// ---- private ----

/// `edit {file, ops, label?}`: `{"changed": bool}` (false when the ops left the file as it was).
fn edit(h: *const Headless, a: Allocator, t: *json.Tree, params: json.Node) !Answer {
    const file = if (t.get(params, "file")) |n| t.asStr(n) else null;
    const ops = if (t.get(params, "ops")) |n| t.asStr(n) else null;
    if (file == null or ops == null) {
        return .{ .err = .init(wire.INVALID_PARAMS, "params: {\"file\", \"ops\", \"label\"?}") };
    }
    const label = if (t.get(params, "label")) |n| t.asStr(n) orelse "rpc" else "rpc";
    const real = switch (try confine(h, a, file.?)) {
        .ok => |p| p,
        .err => |e| return .{ .err = e },
    };
    var o = switch (try spines.open.openFile(h.ctx, a, h.root, real, h.seed)) {
        .ok => |o| o,
        .io => |m| return failf(a, wire.IO_ERROR, "{s}: {s}", .{ file.?, m }),
        .design => |m| return failf(a, wire.DESIGN_ERROR, "{s}: {s}", .{ file.?, m }),
    };
    defer o.deinit();
    const kind = o.project.doc(o.top).?.kind; // openFile opened it
    const decoded = try doc.optext.opsFromText(a, ops.?, kind);
    const list = switch (decoded) {
        .ok => |l| l,
        .err => |errs| return failf(a, wire.DESIGN_ERROR, "ops: {any}", .{errs}),
    };
    const req: doc.requests.EditRequest = .{
        .doc = o.top,
        .edit = .{ .tx = .{ .label = label, .mode = .commit, .ops = list } },
        .unix_ms = platform.env.unixMs(h.ctx.io),
    };
    var outcomes: std.ArrayList(doc.requests.Outcome) = .empty;
    try doc.requests.applyEdits(&o.project, o.gpa, a, &.{req}, &outcomes);
    assert(outcomes.items.len == 1); // one outcome per request
    const got = outcomes.items[0];
    if (got != .committed) return failf(a, wire.DESIGN_ERROR, "{any}", .{got});
    const saved = doc.sync.save(&o.project, o.gpa, o.top) catch |e| {
        if (e == error.OutOfMemory) return error.OutOfMemory;
        return failf(a, wire.DESIGN_ERROR, "save: {s}", .{@errorName(e)});
    };
    if (saved) |bytes| {
        defer o.gpa.free(bytes);
        assert(bytes.len > 0); // a saved document has a header
        if (try platform.fs.writeAtomic(h.ctx.io, a, real, bytes)) |e| {
            return .{ .err = .init(wire.IO_ERROR, e) };
        }
    }
    const member = [_]json.Member{.{ .key = "changed", .value = try t.boolean(a, saved != null) }};
    return .{ .result = try t.obj(a, &member) };
}

const Confined = union(enum) { ok: []const u8, err: wire.MethodError };

/// The real path of `file` (relative to the root) when it is inside the root's real path:
/// links are resolved first, so a link inside the project that points out is refused.
fn confine(h: *const Headless, a: Allocator, file: []const u8) !Confined {
    const io = h.ctx.io;
    const cwd = std.Io.Dir.cwd();
    const root = cwd.realPathFileAlloc(io, h.root, a) catch |e| {
        if (e == error.OutOfMemory) return error.OutOfMemory;
        const m = try std.fmt.allocPrint(a, "{s}: {s}", .{ h.root, platform.osText(e) });
        return .{ .err = .init(wire.IO_ERROR, m) };
    };
    const joined = try platform.paths.absolute(a, root, file);
    const real = cwd.realPathFileAlloc(io, joined, a) catch |e| {
        if (e == error.OutOfMemory) return error.OutOfMemory;
        const m = try std.fmt.allocPrint(a, "{s}: {s}", .{ file, platform.osText(e) });
        return .{ .err = .init(wire.IO_ERROR, m) };
    };
    const inside = std.mem.startsWith(u8, real, root) and
        (real.len == root.len or real[root.len] == '/' or std.mem.eql(u8, root, "/"));
    if (!inside) {
        const m = try std.fmt.allocPrint(a, "{s}: outside the project root", .{file});
        return .{ .err = .init(wire.INVALID_PARAMS, m) };
    }
    assert(real[0] == '/'); // canonical paths are absolute
    return .{ .ok = real };
}

fn failf(a: Allocator, code: i32, comptime fmt: []const u8, args: anytype) !Answer {
    return .{ .err = .init(code, try std.fmt.allocPrint(a, fmt, args)) };
}

/// Rust's `String::from_utf8_lossy`: each invalid sequence becomes U+FFFD.
fn lossy(a: Allocator, bytes: []const u8) ![]const u8 {
    if (std.unicode.utf8ValidateSlice(bytes)) return bytes;
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    // Bounded by `bytes`: every pass consumes at least one byte.
    while (i < bytes.len) {
        const n = std.unicode.utf8ByteSequenceLength(bytes[i]) catch 0;
        if (n > 0 and i + n <= bytes.len and std.unicode.utf8ValidateSlice(bytes[i..][0..n])) {
            try out.appendSlice(a, bytes[i..][0..n]);
            i += n;
        } else {
            try out.appendSlice(a, "\u{FFFD}");
            i += 1;
        }
    }
    assert(out.items.len >= bytes.len);
    return out.items;
}
