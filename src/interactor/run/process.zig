//! The run's one subprocess boundary: a child started with stdin empty and stdout/stderr going to
//! files we opened (no pipes), polled without blocking, killed past its timeout, killed and reaped
//! on `deinit`. Also the log helpers: the last line of a log and the progress tail.
//!
//! The child itself (start, poll, deadline, kill) is `platform.child.Child`; this file turns
//! its outcome into the run's texts.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;

const platform = @import("../platform/platform.zig");
const messages = @import("messages.zig");

/// How a child ended (platform's).
pub const Status = platform.child.Status;
/// A running child with its deadline (platform's).
pub const Process = platform.child.Child;

/// What `reap` reports: the status, or the timeout/wait failure text (`gpa`-owned).
pub const Outcome = union(enum) { status: Status, err: []const u8 };

/// Polls `p`: the outcome once it is gone, `timed out after {d}s` past its deadline,
/// ``cannot wait for the {what}: {errno}``, null while it runs.
pub fn reap(p: *Process, io: Io, gpa: Allocator, what: []const u8) Allocator.Error!?Outcome {
    assert(!p.done);
    assert(what.len > 0);
    const o = p.poll(io) orelse return null;
    assert(p.done);
    return switch (o) {
        .status => |s| .{ .status = s },
        .timed_out => |ms| .{ .err = try timedOut(gpa, ms) },
        .wait_failed => |e| .{
            .err = try std.fmt.allocPrint(gpa, "cannot wait for the {s}: {t}", .{ what, e }),
        },
    };
}

/// `timed out after {timeout:?}` with Rust's `Duration` Debug (`3600s`, `200ms`, `1.5s`).
pub fn timedOut(gpa: Allocator, ms: u64) Allocator.Error![]const u8 {
    assert(ms > 0);
    assert(ms < std.math.maxInt(u64) / 2);
    if (ms % 1000 == 0) return std.fmt.allocPrint(gpa, "timed out after {d}s", .{ms / 1000});
    if (ms < 1000) return std.fmt.allocPrint(gpa, "timed out after {d}ms", .{ms});
    // The shortest decimal of ms/1000 is the exact one for the day of ms that the child clamps
    // to (platform/child.zig TIMEOUT_MAX_MS); `pollDeck` passes `cfg.timeout_ms` unclamped, so
    // past that bound the text is only as exact as an f64 of ms (digits to 2^53).
    const secs = @as(f64, @floatFromInt(ms)) / 1000;
    return std.fmt.allocPrint(gpa, "timed out after {d}s", .{secs});
}

/// ``{what} `{prog}` not found on PATH (install it or set its path in {config})`` for a
/// missing program, else ``cannot start {what} `{prog}`: {e}``.
pub fn spawnError(
    gpa: Allocator,
    prog: []const u8,
    what: []const u8,
    config: []const u8,
    e: anyerror,
) Allocator.Error![]const u8 {
    assert(prog.len > 0);
    assert(what.len > 0);
    if (e == error.FileNotFound) return std.fmt.allocPrint(
        gpa,
        "{s} `{s}` not found on PATH (install it or set its path in {s})",
        .{ what, prog, config },
    );
    return std.fmt.allocPrint(gpa, "cannot start {s} `{s}`: {s}", .{ what, prog, @errorName(e) });
}

/// The last non-blank line of the log at `path`, trimmed (lossy UTF-8 bytes kept as is),
/// empty when the file does not read.
pub fn lastLine(io: Io, a: Allocator, path: []const u8) Allocator.Error![]const u8 {
    assert(std.mem.indexOfScalar(u8, path, 0) == null);
    assert(path.len > 0);
    const bytes = Io.Dir.cwd().readFileAlloc(io, path, a, .limited(64 << 20)) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return "",
    };
    var it = std.mem.splitBackwardsScalar(u8, bytes, '\n');
    while (it.next()) |l| {
        const t = std.mem.trim(u8, l, " \t\r");
        if (t.len > 0) return maskLicenceServers(a, t);
    }
    return "";
}

/// Why the one who wrote `logs` failed: the first error about a source, with its file and line
/// (`messages.first`), else a simulator's first complaint, else the last line of the first log.
pub fn reason(
    io: Io,
    a: Allocator,
    from: messages.From,
    logs: []const []const u8,
) Allocator.Error![]const u8 {
    assert(logs.len > 0);
    for (logs) |path| {
        const max: Io.Limit = .limited(LOG_MAX);
        const log = Io.Dir.cwd().readFileAlloc(io, path, a, max) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            else => continue, // none, or longer than any compiler writes
        };
        if (try messages.first(a, log, from)) |said| return said;
        if (from == .compiler) continue;
        if (try messages.complaint(a, log)) |said| return maskLicenceServers(a, said);
    }
    return lastLine(io, a, logs[0]);
}

/// Most bytes of a compiler's log read for its first error.
const LOG_MAX = 4 << 20;

/// A log's progress cursor: the byte offset read so far and the line shown.
pub const Tail = struct { pos: u64 = 0, last: std.ArrayList(u8) = .empty };

/// Bytes `tail` reads per call.
const CHUNK = 1 << 16;

/// Reads the complete lines of `path` past `t.pos` (≤ 64 KiB per call) and keeps the newest
/// non-empty one that names no licence server in `t.last`; a line longer than a chunk is
/// skipped. An unreadable log changes nothing.
pub fn tail(io: Io, gpa: Allocator, path: []const u8, t: *Tail) Allocator.Error!void {
    assert(path.len > 0);
    var buf: [CHUNK]u8 = undefined;
    const f = Io.Dir.cwd().openFile(io, path, .{}) catch return;
    defer f.close(io);
    // The file was started again: this is another job's log, or this job's second try.
    if ((f.length(io) catch return) < t.pos) t.pos = 0;
    const n = f.readPositionalAll(io, &buf, t.pos) catch return;
    // A count that writes over itself ends each time with a carriage return.
    const end = std.mem.lastIndexOfAny(u8, buf[0..n], "\r\n") orelse {
        if (n == CHUNK) t.pos += CHUNK;
        return;
    };
    t.pos += end + 1;
    var it = std.mem.splitBackwardsAny(u8, buf[0..end], "\r\n");
    while (it.next()) |l| {
        const line = std.mem.trim(u8, l, &std.ascii.whitespace);
        if (line.len == 0 or namesLicenceServer(line)) continue;
        t.last.clearRetainingCapacity();
        try t.last.appendSlice(gpa, line);
        break;
    }
    assert(std.mem.indexOfScalar(u8, t.last.items, '\n') == null);
}

/// Whether `line` names a licence server: a `<port>@<host>` spec, a licence variable,
/// "license/licence server", or "checking out licen" with an `@` or a dotted word. Such a line is
/// never a progress line.
fn namesLicenceServer(line: []const u8) bool {
    const words = [_][]const u8{
        "lm_license_file", "cds_lic_file",   "snpslmd_license_file",
        "license server",  "licence server",
    };
    var spans: [SPANS_MAX][2]usize = undefined;
    if (serverSpans(line, &spans).len > 0) return true;
    for (words) |w| if (findFold(line, 0, w) != null) return true;
    if (findFold(line, 0, "checking out licen") == null) return false;
    if (std.mem.indexOfScalar(u8, line, '@') != null) return true;
    var it = std.mem.tokenizeAny(u8, line, &std.ascii.whitespace);
    while (it.next()) |w| {
        if (std.mem.indexOfScalar(u8, std.mem.trim(u8, w, "."), '.') != null) return true;
    }
    assert(line.len > 0);
    return false;
}

/// `line` with every licence server span replaced by `<licence server>` (in `a`); `line`
/// itself when it names none.
fn maskLicenceServers(a: Allocator, line: []const u8) Allocator.Error![]const u8 {
    var spans_buf: [SPANS_MAX][2]usize = undefined;
    const spans = serverSpans(line, &spans_buf);
    if (spans.len == 0) return line;
    var out: std.ArrayList(u8) = .empty;
    var at: usize = 0;
    for (spans) |r| {
        assert(at <= r[0]);
        try out.appendSlice(a, line[at..r[0]]);
        try out.appendSlice(a, "<licence server>");
        at = r[1];
    }
    try out.appendSlice(a, line[at..]);
    assert(out.items.len > 0);
    return out.items;
}

/// The first index ≥ `from` where `needle` (lowercase) starts in `hay`, case ignored.
fn findFold(hay: []const u8, from: usize, needle: []const u8) ?usize {
    assert(needle.len > 0);
    var i = from;
    while (i + needle.len <= hay.len) : (i += 1) {
        if (std.ascii.startsWithIgnoreCase(hay[i..], needle)) return i;
    }
    return null;
}

/// Most server spans one line reports (the rest stay unmasked).
const SPANS_MAX = 64;

/// The licence-server byte ranges of `line` (case ignored), sorted and merged: the value
/// after a licence variable's `=` up to whitespace, and each host of a `<1..5 digits>@<host>`
/// spec whose digits start a word.
fn serverSpans(line: []const u8, buf: *[SPANS_MAX][2]usize) []const [2]usize {
    const vars = [_][]const u8{ "lm_license_file=", "cds_lic_file=", "snpslmd_license_file=" };
    var n: usize = 0;
    for (vars) |v| {
        var from: usize = 0;
        while (findFold(line, from, v)) |i| : (from = i + 1) {
            const s = i + v.len;
            var e = s;
            while (e < line.len and !std.ascii.isWhitespace(line[e])) e += 1;
            if (e > s and n < SPANS_MAX) {
                buf[n] = .{ s, e };
                n += 1;
            }
        }
    }
    for (line, 0..) |c, i| {
        if (c != '@' or i + 1 >= line.len or !std.ascii.isAlphanumeric(line[i + 1])) continue;
        var first = i;
        while (first > 0 and std.ascii.isDigit(line[first - 1])) first -= 1;
        const digits = i - first;
        if (digits < 1 or digits > 5) continue;
        if (first > 0 and std.ascii.isAlphanumeric(line[first - 1])) continue;
        var e = i + 1;
        while (e < line.len and (std.ascii.isAlphanumeric(line[e]) or
            std.mem.indexOfScalar(u8, ".-_", line[e]) != null)) e += 1;
        if (n < SPANS_MAX) {
            buf[n] = .{ i + 1, e };
            n += 1;
        }
    }
    std.sort.insertion([2]usize, buf[0..n], {}, struct {
        fn lt(_: void, x: [2]usize, y: [2]usize) bool {
            return x[0] < y[0] or (x[0] == y[0] and x[1] > y[1]);
        }
    }.lt);
    var m: usize = 0;
    for (buf[0..n]) |r| {
        if (m > 0 and r[0] < buf[m - 1][1]) {
            buf[m - 1][1] = @max(buf[m - 1][1], r[1]);
        } else {
            buf[m] = r;
            m += 1;
        }
    }
    assert(m <= n);
    return buf[0..m];
}

test "rust duration debug in the timeout text" {
    const gpa = std.testing.allocator;
    for ([_]struct { u64, []const u8 }{
        .{ 3_600_000, "timed out after 3600s" },
        .{ 200, "timed out after 200ms" },
        .{ 1500, "timed out after 1.5s" },
    }) |c| {
        const t = try timedOut(gpa, c[0]);
        defer gpa.free(t);
        try std.testing.expectEqualStrings(c[1], t);
    }
}

/// The digit-by-digit spelling `timedOut` replaced: whole seconds, or three decimals with the
/// trailing zeros cut.
fn timedOutByDigits(gpa: Allocator, ms: u64) Allocator.Error![]const u8 {
    if (ms % 1000 == 0) return std.fmt.allocPrint(gpa, "timed out after {d}s", .{ms / 1000});
    if (ms < 1000) return std.fmt.allocPrint(gpa, "timed out after {d}ms", .{ms});
    var f = ms % 1000;
    var n: usize = 3;
    while (f % 10 == 0) : (f /= 10) n -= 1;
    const frac: [3]u8 = .{
        '0' + @as(u8, @intCast((ms % 1000) / 100)),
        '0' + @as(u8, @intCast((ms % 100) / 10)),
        '0' + @as(u8, @intCast(ms % 10)),
    };
    return std.fmt.allocPrint(gpa, "timed out after {d}.{s}s", .{ ms / 1000, frac[0..n] });
}

test "the timeout text equals the digit-by-digit spelling for every ms up to the day" {
    // A fixed buffer, reset per call: thousands of calls without the testing allocator's cost.
    var buf: [256]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&buf);
    const day_ms: u64 = 24 * 3600 * 1000;
    var ms: u64 = 1;
    while (ms <= 5000) : (ms += 1) try sameTimedOut(&fba, ms);
    // Past the first seconds: sparse, but with every residue class of the last digits.
    ms = 5001;
    while (ms <= day_ms) : (ms += 99_991) try sameTimedOut(&fba, ms);
    try sameTimedOut(&fba, day_ms);
    try sameTimedOut(&fba, day_ms - 1);
}

fn sameTimedOut(fba: *std.heap.FixedBufferAllocator, ms: u64) !void {
    fba.reset();
    const got = try timedOut(fba.allocator(), ms);
    const want = try timedOutByDigits(fba.allocator(), ms);
    try std.testing.expectEqualStrings(want, got);
}

test "licence server lines are recognised and ordinary ones kept" {
    for ([_][]const u8{
        "27000@lic1.example.test:27001@lic2",
        "  using 1717@licbox for the run",
        "LM_LICENSE_FILE=/opt/lic/key.dat",
        "env: cds_lic_file is set",
        "SNPSLMD_LICENSE_FILE unset, trying defaults",
        "Contacting license server ...",
        "no licence server answered",
        "Checking out license from lichost.example.test",
        "checking out licence via @lichost",
    }) |l| try std.testing.expect(namesLicenceServer(l));
    for ([_][]const u8{
        "tran: time = 1.5e-3 (30 %)",    "mail me@site.org when done",
        ".save @m1[gm] @m.x1.mm2[id]",   "net x@y renamed",
        "v1@5ns reached",                "abc123@host is a name, not a port",
        "Checking out license ... done", "",
    }) |l| try std.testing.expect(!namesLicenceServer(l));
}

test "a licence server line never becomes the progress line" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var buf: [256]u8 = undefined;
    const log = try std.fmt.bufPrint(&buf, ".zig-cache/tmp/{s}/stderr.log", .{tmp.sub_path});
    var t: Tail = .{};
    defer t.last.deinit(gpa);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = log, .data = "starting\nstep 1 of 3\n" });
    try tail(io, gpa, log, &t);
    try std.testing.expectEqualStrings("step 1 of 3", t.last.items);
    const more = "step 1 of 3\nstep 2 of 3\n27000@lic1.example.test:27001@lic2\n";
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = log, .data = "starting\n" ++ more });
    try tail(io, gpa, log, &t);
    try std.testing.expectEqualStrings("step 2 of 3", t.last.items);
    const all = "starting\n" ++ more ++ "Contacting license server\n";
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = log, .data = all });
    try tail(io, gpa, log, &t);
    try std.testing.expectEqualStrings("step 2 of 3", t.last.items);
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = log, .data = "again\n" }); // started over
    try tail(io, gpa, log, &t);
    try std.testing.expectEqualStrings("again", t.last.items);
}

test "licence servers are masked in failure messages" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][2][]const u8{
        .{
            "ERROR: checkout failed: 27000@lic1.example.test",
            "ERROR: checkout failed: 27000@<licence server>",
        },
        .{
            "27000@lic1.example.test:27001@lic2-b.example.test denied",
            "27000@<licence server>:27001@<licence server> denied",
        },
        .{
            "LM_LICENSE_FILE=27000@lic.example.test:/opt/k.dat not usable",
            "LM_LICENSE_FILE=<licence server> not usable",
        },
        .{ "cds_lic_file=5280@cds.example.test", "cds_lic_file=<licence server>" },
        .{
            "SNPSLMD_LICENSE_FILE=27020@snps.example.test; retry",
            "SNPSLMD_LICENSE_FILE=<licence server> retry",
        },
        .{ "simulator exited: mail me@site.org", "simulator exited: mail me@site.org" },
        .{ ".save @m1[gm] failed", ".save @m1[gm] failed" },
        .{ "Error: v1@5ns out of range", "Error: v1@5ns out of range" },
    }) |c| try std.testing.expectEqualStrings(c[1], try maskLicenceServers(a, c[0]));
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const log = try std.fmt.allocPrint(a, ".zig-cache/tmp/{s}/stderr.log", .{tmp.sub_path});
    const text = "starting\nlicence checkout failed: 27000@lic1.example.test\n";
    try Io.Dir.cwd().writeFile(std.testing.io, .{ .sub_path = log, .data = text });
    try std.testing.expectEqualStrings(
        "licence checkout failed: 27000@<licence server>",
        try lastLine(std.testing.io, a, log),
    );
}
