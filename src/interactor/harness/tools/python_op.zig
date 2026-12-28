//! The operation directory of one Python run: `script.py`, `launcher.py`, `request.json`, `in/`
//! (copies of the listed project files, each through `reads.resolve`, so no kit file and nothing
//! outside the project) and `out/` (what the script writes). It starts the child with the clean
//! environment, and afterwards reads what came back: the tails of stdout and stderr (4 KiB each)
//! and the files of `out/` as kept artifacts (≤ 16 files, 8 MiB each, 32 MiB in all). The script
//! owns the directory, so every read of it is `platform.fs`'s `*Own`: a link or a FIFO it made
//! there is no file. Nothing here is merged into the project: a `python.run` call's `stage` list is
//! staged by `python_run.zig` after the run.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const json = @import("../../../entity/json/json.zig");
const platform = @import("../../platform/platform.zig");
const sandbox = platform.sandbox;
const call_mod = @import("call.zig");
const reply = @import("reply.zig");
const reads = @import("reads.zig");
const state = @import("state.zig");
const kit_text = @import("../../../entity/harness/harness.zig").kits;
const Harness = call_mod.Harness;
const Out = std.ArrayList(u8);

/// Project-relative parent of the operation directories.
const TOOLS_DIR = ".schemify/tools/python";
/// Most input files, bytes of one, bytes of all.
const INPUTS_MAX = 32;
const INPUT_BYTES = 8 << 20;
const INPUTS_TOTAL = 32 << 20;
/// Most output files (what the session keeps), bytes of one, bytes of all.
const OUTPUTS_MAX = state.ARTIFACTS_MAX;
pub const OUTPUT_BYTES = 8 << 20;
const OUTPUTS_TOTAL = 32 << 20;
/// Bytes of stdout, and of stderr, the model reads.
pub const STREAM_MAX = 4 << 10;
/// Bytes of the launcher's `result.json`.
const RESULT_MAX = 64 << 10;
/// Longest script, bytes.
pub const SCRIPT_MAX = 1 << 20;

/// One run as asked.
pub const Req = struct {
    script: []const u8,
    /// Project-relative files copied into `in/`.
    inputs: []const []const u8 = &.{},
    /// JSON text for `in/args.json` (a package tool's arguments); "" none.
    args: []const u8 = "",
    timeout_s: u32,
    /// The launcher fails the run when the OS sandbox cannot be applied.
    require_sandbox: bool,
    /// Module directories: `sys.path` and `PYTHONPATH` (the app's Python dir).
    python_path: []const []const u8,
    /// The active kit's `PDK_ROOT` (absolute): set in the environment and readable, never
    /// writable; "" none.
    pdk_root: []const u8 = "",
    /// Files of `out/` to stage into the project when the run ends.
    stage: []const Staged = &.{},
};

/// One `out/<rel>` file staged as project file `rel` (`abs`, resolved inside the project).
pub const Staged = struct { rel: []const u8, abs: []const u8 };

/// A prepared operation directory.
pub const Op = struct {
    /// Absolute.
    dir: []const u8,
    /// Project-relative.
    rel: []const u8,
    /// The text of `request.json`, which `result.json` must hash.
    request: []const u8,
};

/// `ok`, or why the directory could not be made (the model reads it).
pub const Prepared = platform.Res(Op);

/// Makes operation `id`'s directory under the project's `.schemify` and fills it.
pub fn prepare(h: *Harness, a: Allocator, req: Req, id: []const u8) Allocator.Error!Prepared {
    assert(id.len > 0);
    assert(req.script.len <= SCRIPT_MAX);
    const io = h.ports.ctx.?.io;
    const root = Io.Dir.cwd().realPathFileAlloc(io, h.ports.root, a) catch h.ports.root;
    const rel = try std.fmt.allocPrint(a, TOOLS_DIR ++ "/{s}", .{id});
    const dir = try std.fs.path.join(a, &.{ root, rel });
    Io.Dir.cwd().createDirPath(io, try std.fs.path.join(a, &.{ dir, "out" })) catch |e|
        return .{ .err = try platform.fail(a, rel, e) };
    // The project's own directory, not where a link in the project leads: the app writes the
    // script there and the sandbox makes it writable.
    const there = Io.Dir.cwd().realPathFileAlloc(io, dir, a) catch "";
    if (!std.mem.eql(u8, there, dir)) return .{
        .err = try std.fmt.allocPrint(a, "{s} leads out of the project through a link", .{rel}),
    };
    if (try copyInputs(h, a, req.inputs, root, dir)) |why| return .{ .err = why };
    const request = try requestJson(a, req, dir);
    const files = [_][2][]const u8{
        .{ "script.py", req.script },
        .{ "launcher.py", sandbox.LAUNCHER },
        .{ "request.json", request },
        .{ "in/args.json", req.args },
    };
    for (files) |f| {
        if (f[1].len == 0) continue;
        const path = try std.fs.path.join(a, &.{ dir, f[0] });
        if (try platform.fs.writeAtomic(io, a, path, f[1])) |why| return .{ .err = why };
    }
    return .{ .ok = .{ .dir = dir, .rel = rel, .request = request } };
}

/// Copies each of `inputs` to `in/<its project path>`; why not, null when all came.
fn copyInputs(
    h: *Harness,
    a: Allocator,
    inputs: []const []const u8,
    root: []const u8,
    dir: []const u8,
) Allocator.Error!?[]const u8 {
    if (inputs.len > INPUTS_MAX) {
        return try std.fmt.allocPrint(a, "at most {d} inputs", .{INPUTS_MAX});
    }
    const io = h.ports.ctx.?.io;
    var total: usize = 0;
    for (inputs) |rel| {
        const abs = switch (try reads.resolve(h, a, rel)) {
            .ok => |p| p,
            .err => |e| return e,
        };
        const bytes = Io.Dir.cwd().readFileAlloc(io, abs, a, .limited(INPUT_BYTES)) catch |e|
            return try platform.fail(a, rel, e);
        total += bytes.len;
        if (total > INPUTS_TOTAL) {
            return try std.fmt.allocPrint(a, "inputs over {d} MiB", .{INPUTS_TOTAL >> 20});
        }
        // The path under the project's real root: no `..` can climb out of `in/`.
        const under = if (std.mem.startsWith(u8, abs, root))
            std.mem.trimStart(u8, abs[root.len..], "/")
        else
            rel;
        const dest = try std.fs.path.join(a, &.{ dir, "in", under });
        if (try platform.fs.writeAtomic(io, a, dest, bytes)) |why| return why;
    }
    return null;
}

/// `request.json` for `sandbox_launcher.py`.
fn requestJson(a: Allocator, req: Req, dir: []const u8) Allocator.Error![]const u8 {
    assert(dir.len > 0);
    const lim: sandbox.Limits = .{};
    var o: Out = .empty;
    try o.appendSlice(a, "{\"script\":\"script.py\",\"sandbox\":");
    try json.writeStr(if (req.require_sandbox) "require" else "try", a, &o);
    try o.appendSlice(a, ",\"path\":");
    try reply.writeStrs(a, &o, req.python_path);
    try o.appendSlice(a, ",\"ro\":");
    const kit: []const []const u8 = if (req.pdk_root.len > 0) &.{req.pdk_root} else &.{};
    const ro = try std.mem.concat(a, []const u8, &.{ sandbox.READ_ONLY, req.python_path, kit });
    try reply.writeStrs(a, &o, ro);
    try o.appendSlice(a, ",\"rw\":");
    try reply.writeStrs(a, &o, try std.mem.concat(a, []const u8, &.{ &.{dir}, sandbox.DEVICES }));
    try o.print(a, ",\"strict\":true,\"as\":{d},\"cpu_s\":{d},\"fsize\":{d},\"nofile\":{d}}}", .{
        lim.memory, req.timeout_s, lim.file, lim.open_files,
    });
    return o.items;
}

/// Starts `python3 -I launcher.py request.json result.json` in the directory: empty
/// environment, its own process group, stdout and stderr to files. The interpreter is
/// `python3` on the app's `PATH`.
// ponytail: no `schemify.tool("python", {path})` row yet; `python3` only.
pub fn spawn(h: *Harness, a: Allocator, op: Op, req: Req) !platform.child.Child {
    const ctx = h.ports.ctx.?;
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const python = platform.process.onPath(ctx.io, &buf, "python3", ctx.environ.get("PATH"));
    const path = try std.mem.join(a, ":", req.python_path);
    var env = try sandbox.cleanEnv(a, op.dir, path);
    defer env.deinit();
    if (req.pdk_root.len > 0) try env.put("PDK_ROOT", req.pdk_root);
    const out_path = try std.fs.path.join(a, &.{ op.dir, "stdout.txt" });
    const out = try Io.Dir.cwd().createFile(ctx.io, out_path, .{});
    const err_path = try std.fs.path.join(a, &.{ op.dir, "stderr.txt" });
    const err = Io.Dir.cwd().createFile(ctx.io, err_path, .{}) catch |e| {
        out.close(ctx.io);
        return e;
    };
    return platform.child.Child.start(ctx.io, .{
        .argv = &.{ python, "-I", "launcher.py", "request.json", "result.json" },
        .cwd = op.dir,
        .env = &env,
        .out = out,
        .err = err,
        .timeout_ms = @as(u64, req.timeout_s) * 1000,
        .group = true,
    });
}

/// What the run left: the tails of the two streams and the launcher's receipt.
pub const Left = struct {
    stdout: platform.fs.Tail,
    stderr: platform.fs.Tail,
    /// `result.json` names this run's request hash: the launcher ran to its end.
    returned: bool,
    sandboxed: bool,
};

/// Reads the streams and `result.json` of a finished run.
pub fn left(h: *Harness, a: Allocator, op: Op) Allocator.Error!Left {
    const io = h.ports.ctx.?.io;
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(op.request, &digest, .{});
    const hex = std.fmt.bytesToHex(digest, .lower);
    const res = try read(io, a, op.dir, "result.json");
    // ponytail: a substring check, not a parse: the script can write this file too, and a
    // script is untrusted anyway; the check catches `os._exit(0)`, not a forger.
    const named = std.mem.indexOf(u8, res, &hex) != null;
    return .{
        .stdout = try clean(h, a, try tail(io, a, op.dir, "stdout.txt")),
        .stderr = try clean(h, a, try tail(io, a, op.dir, "stderr.txt")),
        .returned = named,
        .sandboxed = named and std.mem.indexOf(u8, res, "\"sandboxed\": true") != null,
    };
}

fn read(io: Io, a: Allocator, dir: []const u8, name: []const u8) Allocator.Error![]const u8 {
    return switch (try platform.fs.readOwn(io, a, dir, name, RESULT_MAX)) {
        .ok => |bytes| bytes,
        .err => "",
    };
}

fn tail(io: Io, a: Allocator, dir: []const u8, name: []const u8) Allocator.Error!platform.fs.Tail {
    return switch (try platform.fs.tailOwn(io, a, dir, name, STREAM_MAX)) {
        .ok => |t| t,
        .err => .{ .bytes = &.{}, .cut = false },
    };
}

/// `t` as the agent may see it, before any text is put around it: the half line and the rest of a
/// model card that a cut start may leave are dropped, then the kit text.
fn clean(h: *Harness, a: Allocator, t: platform.fs.Tail) Allocator.Error!platform.fs.Tail {
    const from = if (t.cut) kit_text.afterCut(t.bytes) else t.bytes;
    assert(from.len <= t.bytes.len);
    const shown = if (h.kits) |*k| try k.scrub(a, from) else from;
    return .{ .bytes = try a.dupe(u8, shown), .cut = t.cut };
}

/// `t` as text the model and the JSON writer can take: the rest of a character its cut start
/// split is dropped, and any byte of a stream that is not UTF-8 becomes `?`.
// ponytail: ASCII-only fallback for a stream that is not UTF-8.
pub fn text(a: Allocator, t: platform.fs.Tail) Allocator.Error![]const u8 {
    var bytes: []const u8 = t.bytes;
    for (0..3) |_| if (t.cut and bytes.len > 0 and bytes[0] & 0xC0 == 0x80) {
        bytes = bytes[1..];
    };
    if (std.unicode.utf8ValidateSlice(bytes)) return bytes;
    const out = try a.dupe(u8, bytes);
    for (out) |*c| if (c.* >= 0x80) {
        c.* = '?';
    };
    return out;
}

/// The result JSON of a run that exited 0: the kept output files and `extra` (members, each
/// after a comma; "" none), the receipt, then the streams (a long answer is cut at its end).
pub fn resultJson(
    h: *Harness,
    a: Allocator,
    op: Op,
    l: Left,
    extra: []const u8,
) Allocator.Error![]const u8 {
    var o: Out = .empty;
    try o.appendSlice(a, "{\"exit\":0,\"artifacts\":");
    try o.appendSlice(a, try artifacts(h, a, op));
    try o.appendSlice(a, extra);
    try o.appendSlice(a, ",\"dir\":");
    try json.writeStr(op.rel, a, &o);
    try o.print(a, ",\"sandboxed\":{},\"stdout\":", .{l.sandboxed});
    try json.writeStr(try text(a, l.stdout), a, &o);
    try o.print(a, ",\"stdout_cut\":{},\"stderr\":", .{l.stdout.cut});
    try json.writeStr(try text(a, l.stderr), a, &o);
    try o.print(a, ",\"stderr_cut\":{}}}", .{l.stderr.cut});
    return o.items;
}

/// `[{file, bytes, artifact}]` of `out/`: each file kept for `artifact.read`; one over the
/// per-file or total cap is listed as skipped, and the files past `OUTPUTS_MAX` are counted.
pub fn artifacts(h: *Harness, a: Allocator, op: Op) Allocator.Error![]const u8 {
    var o: Out = .empty;
    const io = h.ports.ctx.?.io;
    var files: std.ArrayList([]const u8) = .empty;
    try platform.fs.listOwn(io, a, try std.fs.path.join(a, &.{ op.dir, "out" }), &files);
    try o.append(a, '[');
    var total: usize = 0;
    for (files.items[0..@min(files.items.len, OUTPUTS_MAX)], 0..) |path, i| {
        if (i > 0) try o.append(a, ',');
        const name = path[op.dir.len + 1 ..];
        try o.appendSlice(a, "{\"file\":");
        try json.writeStr(name, a, &o);
        const got: platform.Res([]u8) = if (total < OUTPUTS_TOTAL)
            try platform.fs.readOwn(io, a, op.dir, name, OUTPUT_BYTES)
        else
            .{ .err = "" };
        const b = if (got == .ok) got.ok else {
            try o.appendSlice(a, ",\"skipped\":\"unreadable, or over 8 MiB each, 32 MiB in all\"}");
            continue;
        };
        total += b.len;
        const id = try state.keep(h, b);
        try o.print(a, ",\"bytes\":{d},\"artifact\":\"{s}\"}}", .{ b.len, &id });
    }
    if (files.items.len > OUTPUTS_MAX) {
        try o.print(a, ",{{\"skipped\":\"{d} more files: write at most {d}\"}}", .{
            files.items.len - OUTPUTS_MAX, OUTPUTS_MAX,
        });
    }
    try o.append(a, ']');
    return o.items;
}
