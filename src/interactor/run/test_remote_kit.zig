//! A remote HSPICE job with a sky130-shaped kit, through an `ssh` double that records what
//! would be uploaded and never connects: the job directory's tar must hold every model file
//! the deck's `.lib` reaches through the kit's own (climbing, nested) includes, the deck
//! must name only the copies, and the host command must be the HSPICE row's. The kit is a
//! miniature with sky130's layout (`libs.tech/combined` `.lib` sections including `corners/`
//! files that climb to `libs.ref/`); with `~/.ciel/sky130A` installed the real one runs too.
// tidy: allow-file(missing-assertion) tests: the expect* calls are the checks
// tidy: allow-file(allocation-in-loop, missing-reserve) test setup

const std = @import("std");
const platform = @import("../platform/platform.zig");
const run = @import("run.zig");
const models = @import("models.zig");
const Bed = @import("test_runner.zig").Bed;

const gpa = std.testing.allocator;
const io = std.testing.io;
const cwd = std.Io.Dir.cwd();

/// Records the ssh words and the stdin tar under `$REC`, then ends like a host with no
/// simulator output (exit 0, nothing on stdout): the job then fails after the upload.
const SSH_DOUBLE =
    \\[ ! -f "{s}/ssh.args" ] || exit 0
    \\printf '%s\n' "$@" > "{s}/ssh.args"
    \\cat > "{s}/upload.tar"
    \\exit 0
    \\
;

/// The miniature kit under `root`: files by relative path.
const MINI = [_][2][]const u8{
    .{ "libs.tech/combined/sky130.lib.spice", ".lib tt\n.include continuous/models.spice\n" ++
        ".include corners/tt.spice\n.endl tt\n.lib ff\n.include corners/ff.spice\n.endl ff\n" },
    .{ "libs.tech/combined/continuous/models.spice", ".param w=1\n.include \"../rescap/rc.spice\"\n" },
    .{ "libs.tech/combined/rescap/rc.spice", "* rc\n" },
    .{ "libs.tech/combined/corners/tt.spice", ".include ../../../libs.ref/sky130_fd_pr/spice/nfet__tt.spice\n" ++
        ".include ../all.spice\n" },
    .{ "libs.tech/combined/corners/ff.spice", ".include ../../../libs.ref/sky130_fd_pr/spice/nfet__ff.spice\n" },
    .{ "libs.tech/combined/all.spice", "* all\n" },
    .{ "libs.ref/sky130_fd_pr/spice/nfet__tt.spice", ".model nfet nmos\n.lib nfet__tt.lib.spice x\n" },
    .{ "libs.ref/sky130_fd_pr/spice/nfet__tt.lib.spice", ".include sky130_fd_pr__cap_vpp_08p6x07p8_l1m1m2_shieldpo_floatm3.model.spice\n" },
    .{ "libs.ref/sky130_fd_pr/spice/sky130_fd_pr__cap_vpp_08p6x07p8_l1m1m2_shieldpo_floatm3.model.spice", "* a name over 100 bytes in the tar\n" },
    .{ "libs.ref/sky130_fd_pr/spice/nfet__ff.spice", ".model nfetff nmos\n" },
};

/// Runs a remote HSPICE job whose deck is `.lib <kit>/<entry> tt`; the unpacked upload's
/// directory (under the bed's root) and the ssh words.
fn upload(b: *Bed, entry: []const u8) !struct { dir: []const u8, args: []const u8 } {
    const a = b.arena.allocator();
    const rec = try b.path("rec");
    try b.put("rec/.keep", "");
    var cf = try b.cfg(run.tools.builtin("hspice").?, 1);
    cf.ssh = try b.exe("fake-ssh", try std.mem.replaceOwned(u8, a, SSH_DOUBLE, "{s}", rec));
    cf.host = "lab1";
    cf.send_models = true;
    var r = run.Runner.init(&b.ctx, cf);
    defer r.deinit();
    const deck = try std.fmt.allocPrint(
        a,
        "printf '* deck\\n.lib {s} tt\\nR1 a 0 1k\\n.end\\n' > netlist.cir\n",
        .{entry},
    );
    try r.submit(&b.jobs, &b.results, 0, deck, &.{});
    try r.wait(&b.plan, &b.jobs, &b.results, &b.finished);
    cwd.access(io, try b.path("rec/upload.tar"), .{}) catch |e| {
        std.debug.print("no upload: {s}\n", .{b.message(0)});
        return e;
    };
    try b.put("dst/.keep", "");
    const tar = [_][]const u8{ "tar", "-xf", try b.path("rec/upload.tar"), "-C", try b.path("dst") };
    var out = try platform.process.spawn(&b.ctx, ".", &tar, "", &.{});
    defer out.deinit(gpa);
    try std.testing.expectEqual(0, out.status);
    return .{ .dir = try b.path("dst"), .args = try b.read("rec/ssh.args") };
}

/// Every file `text` (at `file` under `root`) includes exists under `root`, relative to
/// the including file, transitively; the number of files visited.
fn reach(a: std.mem.Allocator, root: []const u8, file: []const u8, seen: *std.StringHashMap(void)) !usize {
    const path = try std.fs.path.join(a, &.{ root, file });
    const text = try cwd.readFileAlloc(io, path, a, .limited(1 << 28));
    var n: usize = 1;
    for (try models.refs(a, text)) |ref| {
        const p = text[ref.start..ref.end];
        try std.testing.expect(!std.fs.path.isAbsolute(p));
        const dir = std.fs.path.dirname(file) orelse "";
        const joined = try std.fs.path.join(a, &.{ dir, p });
        const norm = try normalize(a, joined);
        cwd.access(io, try std.fs.path.join(a, &.{ root, norm }), .{}) catch |e| {
            std.debug.print("missing in upload: {s} (from {s})\n", .{ norm, file });
            return e;
        };
        if ((try seen.getOrPut(norm)).found_existing) continue;
        n += try reach(a, root, norm, seen);
    }
    return n;
}

fn normalize(a: std.mem.Allocator, p: []const u8) ![]const u8 {
    var parts: std.ArrayList([]const u8) = .empty;
    var it = std.mem.splitScalar(u8, p, '/');
    while (it.next()) |seg| {
        if (seg.len == 0 or std.mem.eql(u8, seg, ".")) continue;
        if (std.mem.eql(u8, seg, "..")) _ = parts.pop() else try parts.append(a, seg);
    }
    return std.mem.join(a, "/", parts.items);
}

/// The upload of kit `entry` holds the deck, only deck lines naming copies, and every file
/// reached; at least `want` model files.
fn check(b: *Bed, entry: []const u8, want: usize) !void {
    const a = b.arena.allocator();
    const up = try upload(b, entry);
    const deck = try cwd.readFileAlloc(io, try std.fs.path.join(a, &.{ up.dir, "netlist.cir" }), a, .limited(1 << 20));
    try std.testing.expect(std.mem.indexOf(u8, deck, ".lib models/0/") != null);
    try std.testing.expect(std.mem.indexOf(u8, deck, b.root) == null);
    var seen: std.StringHashMap(void) = .init(a);
    const n = try reach(a, up.dir, "netlist.cir", &seen);
    try std.testing.expect(n - 1 >= want);
    // The host runs HSPICE's own row on the host the config names.
    try std.testing.expect(std.mem.indexOf(u8, up.args, "\nlab1\n") != null);
    const path = try std.fs.path.join(a, &.{ up.dir, "job.sh" });
    const job = try cwd.readFileAlloc(io, path, a, .limited(1 << 16));
    try std.testing.expect(std.mem.indexOf(u8, job, "\"hspice\" \"-i\" \"netlist.cir\"") != null);
}

test "a remote HSPICE job uploads every file a sky130-shaped kit's lib reaches" {
    var b: Bed = undefined;
    try b.init(1);
    defer b.deinit();
    for (MINI) |f| try b.put(try std.fs.path.join(b.arena.allocator(), &.{ "kit", f[0] }), f[1]);
    try check(&b, try b.path("kit/libs.tech/combined/sky130.lib.spice"), MINI.len);
}

test "a remote HSPICE job uploads every file of the installed sky130 kit" {
    var b: Bed = undefined;
    try b.init(1);
    defer b.deinit();
    const home = b.env.get("HOME") orelse return;
    const kit = try std.fs.path.join(b.arena.allocator(), &.{ home, ".ciel/sky130A" });
    const entry = try std.fs.path.join(b.arena.allocator(), &.{ kit, "libs.tech/combined/sky130.lib.spice" });
    cwd.access(io, entry, .{}) catch {
        std.debug.print("no installed sky130 kit at {s}: skipping\n", .{kit});
        return;
    };
    try check(&b, entry, 100);
}
