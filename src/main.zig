//! `schemify`, the one binary: the window by default; `--headless` as the first word, or any verb,
//! runs the headless spine. Builds the process context once (no globals), lends it to the spine,
//! flushes both streams and exits with the spine's code (0, 1 or 2).

const std = @import("std");
const assert = std.debug.assert;
const build_options = @import("build_options");
const cli = @import("view/cli/cli.zig");
const crash = @import("interactor/crash/crash.zig");
const crash_scrub = @import("entity/crash/crash.zig");
const platform = @import("interactor/platform/platform.zig");
const run_mod = @import("interactor/run/run.zig");
const app = @import("app.zig");

/// A panic leaves a scrubbed report in `<state>/crashes`, never sent, then panics as Zig does.
pub const panic = std.debug.FullPanic(onPanic);

/// What the panic hook needs, set once by `main` before any verb runs. The one process
/// global: a panic handler takes no parameters.
const Hook = struct { io: std.Io, state: ?[]const u8 = null, home: ?[]const u8 = null };
// tidy: allow(global-mutable) the panic handler's only way in; written once before any verb
var hook: ?Hook = null;

pub fn main(init: std.process.Init) u8 {
    const io = init.io;
    const a = init.arena.allocator();
    var out_buf: [64 << 10]u8 = undefined;
    var err_buf: [4 << 10]u8 = undefined;
    var out = std.Io.File.stdout().writerStreaming(io, &out_buf);
    var err = std.Io.File.stderr().writerStreaming(io, &err_buf);
    const code = run(init, a, &out.interface, &err.interface) catch |e| blk: {
        // Said where it happened, with the file and the reason.
        if (e == error.OpenFailed) break :blk cli.USAGE_ERROR;
        // tidy: allow(swallowed-error) stderr is gone: the exit code is all that is left
        err.interface.print("schemify: {s}\n", .{@errorName(e)}) catch {};
        break :blk cli.USAGE_ERROR;
    };
    // tidy: allow(swallowed-error) a closed stdout (`| head`) still exits with the code
    out.interface.flush() catch {};
    // tidy: allow(swallowed-error) as above, for stderr
    err.interface.flush() catch {};
    assert(code <= cli.USAGE_ERROR); // exit codes are 0, 1 or 2
    return code;
}

fn run(init: std.process.Init, a: std.mem.Allocator, out: *std.Io.Writer, err: *std.Io.Writer) !u8 {
    const io = init.io;
    assert(out != err);
    const raw = try init.minimal.args.toSlice(a);
    assert(raw.len < 1 << 16);
    const argv = try a.alloc([]const u8, raw.len);
    for (argv, raw) |*x, y| x.* = y;
    var words: []const []const u8 = if (argv.len > 0) argv[1..] else argv;
    // A run's keeper (`interactor/run/kept.zig`): the app starts it, no person does.
    if (words.len == 2 and std.mem.eql(u8, words[0], run_mod.kept.FLAG)) {
        // tidy: allow(global-allocator-in-library) as below: main chooses the allocator
        const own = std.heap.smp_allocator;
        const ctx: platform.Context = .{ .io = io, .gpa = own, .environ = init.environ_map };
        return run_mod.keeper.main(&ctx, words[1]);
    }
    var headless = false;
    if (words.len > 0 and std.mem.eql(u8, words[0], "--headless")) {
        headless = true;
        words = words[1..];
    }
    const boot: platform.Context = .{ .io = io, .gpa = a, .environ = init.environ_map };
    const state = try platform.env.stateDir(&boot, a);
    hook = .{
        .io = io,
        .state = if (state) |st| try std.fs.path.join(a, &.{ st, crash.DIR }) else null,
        .home = init.environ_map.get("HOME"),
    };
    var c: cli.Cli = .{
        // tidy: allow(global-allocator-in-library) main is where the process allocator is chosen
        // ponytail: smp_allocator, so a verb that ends with rows still held prints no leak report
        // into its golden stderr; the per-request arenas of `rpc` bound the server.
        .ctx = .{ .io = io, .gpa = std.heap.smp_allocator, .environ = init.environ_map },
        .a = a,
        .cwd = try std.process.currentPathAlloc(io, a),
        .out = out,
        .err = err,
        .dev = build_options.dev_cli,
        .exe = std.process.executablePathAlloc(io, a) catch null,
        .version = build_options.version,
    };
    switch (try cli.run(&c, words, !headless)) {
        .exit => |code| return code,
        .gui => |g| {
            return app.run(
                init,
                g.argv,
                c.ctx.project_override,
                if (build_options.dev_cli) .dev else .release,
            );
        },
    }
}

/// Writes the scrubbed report (`crash_scrub.report`) to the state directory (`crash.save`),
/// then hands over to Zig's panic. A report that cannot be written is dropped.
fn onPanic(msg: []const u8, first_trace_addr: ?usize) noreturn {
    @branchHint(.cold);
    if (hook) |h| if (h.state) |dir| {
        hook = null; // a panic inside the hook falls straight through
        assert(dir.len > 0);
        assert(hook == null);
        var buf: [16 << 10]u8 = undefined;
        var w: std.Io.Writer = .fixed(&buf);
        var loc: [32]u8 = undefined;
        const at = std.fmt.bufPrint(&loc, "0x{x}", .{first_trace_addr orelse 0}) catch "unknown";
        const p: crash_scrub.Panic = .{
            .app = "schemify",
            .version = build_options.version,
            .location = at,
            .message = msg,
            // ponytail: no symbolised backtrace yet; the address above names the frame.
            .backtrace = "",
            .home = h.home,
        };
        // tidy: allow(swallowed-error) a full buffer keeps what fit
        crash_scrub.report(&w, p) catch {};
        var scratch: [8 << 10]u8 = undefined;
        var fba: std.heap.FixedBufferAllocator = .init(&scratch);
        const ms = platform.env.unixMs(h.io);
        // tidy: allow(swallowed-error) a report that cannot be written is dropped
        _ = crash.save(h.io, fba.allocator(), dir, ms, w.buffered()) catch {};
    };
    std.debug.defaultPanic(msg, first_trace_addr);
}
