//! `http`: one URL (plus a JSON body for a POST) to its answer through the `curl` program, no HTTP
//! library. Nothing secret is on the command line: a POST's URL, headers and body go to curl's
//! stdin as a config (`-K -`, `config`), so `ps` shows only `curl -sSN -K -`. The status arrives as
//! curl's own last line, marked `STATUS`. A `Stream` reads the answer on a lent task, so a frame
//! never waits.
//!
//! Bounds: at most `LINES_MAX` lines of at most `LINE_MAX` bytes per answer (the rest are dropped
//! silently). A connection that sends nothing for `SILENT_S` ends: a streamed answer's server pings
//! more often than that (the gateway every 15 s). No `get` has another timeout.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const platform = @import("platform.zig");
const Context = platform.Context;
const Res = platform.Res;

/// The mark of curl's status line.
pub const STATUS = "@@schemify-status ";
/// Lines one answer may carry before the rest is dropped.
pub const LINES_MAX: u32 = 1 << 16;
/// Bytes of one line kept.
pub const LINE_MAX: u32 = 1 << 20;

/// Seconds under one byte a second after which curl gives a connection up.
const SILENT_S = "60";

/// What a request produced since the last `poll`.
pub const Got = union(enum) {
    /// One non-empty line of the answer body, without its line break.
    line: []const u8,
    /// The answer is over: the HTTP status (0: no answer, `err` says why).
    end: End,
};

pub const End = struct { status: u16, err: []const u8 };

/// The command that fetches `url`: into the file `out`, or to its output.
pub fn fetchWords(
    a: Allocator,
    url: []const u8,
    out: ?[]const u8,
) Allocator.Error![]const []const u8 {
    assert(url.len > 0);
    const head = [_][]const u8{
        "curl", "-fsSL", "--globoff", "--speed-limit", "1", "--speed-time", SILENT_S,
    };
    const into: []const []const u8 = if (out) |o| &.{ "-o", o } else &.{};
    return std.mem.concat(a, []const u8, &.{ &head, into, &.{ "--", url } });
}

/// Fetches `url` with `curl -fsSL` (no globbing): into the file `out` when given (the result
/// is then empty), else the body, in `a`. Blocks until curl exits.
pub fn get(
    ctx: *const Context,
    a: Allocator,
    url: []const u8,
    out: ?[]const u8,
) Allocator.Error!Res(
    []u8,
) {
    const words = try fetchWords(a, url, out);
    const r = std.process.run(a, ctx.io, .{ .argv = words }) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return .{
            .err = try std.fmt.allocPrint(a, "cannot run curl: {s}", .{platform.osText(e)}),
        },
    };
    if (!(r.term == .exited and r.term.exited == 0)) {
        const why = std.mem.trim(u8, r.stderr, &std.ascii.whitespace);
        return .{ .err = try std.fmt.allocPrint(a, "curl: {f}", .{std.unicode.fmtUtf8(why)}) };
    }
    assert(out == null or r.stdout.len == 0);
    return .{ .ok = r.stdout };
}

/// The curl config for one POST (one option per line; values quoted with `\\`, `\"` and the
/// control characters escaped). No `Expect: 100-continue`: the body goes at once.
pub fn config(
    a: Allocator,
    url: []const u8,
    bearer: ?[]const u8,
    body: []const u8,
) Allocator.Error![]u8 {
    assert(url.len > 0);
    var c: std.ArrayList(u8) = .empty;
    try c.appendSlice(a, "url = ");
    try quote(a, &c, url);
    try c.appendSlice(a, "\ngloboff\nrequest = \"POST\"\nconnect-timeout = 10\n" ++
        "speed-limit = 1\nspeed-time = " ++ SILENT_S ++ "\n" ++
        "header = \"Content-Type: application/json\"\nheader = \"Expect:\"\n");
    if (bearer) |token| {
        try c.appendSlice(a, "header = ");
        const h = try std.fmt.allocPrint(a, "Authorization: Bearer {s}", .{token});
        try quote(a, &c, h);
        try c.append(a, '\n');
    }
    try c.appendSlice(a, "write-out = \"\\n" ++ STATUS ++ "%{http_code}\\n\"\ndata-binary = ");
    try quote(a, &c, body);
    try c.append(a, '\n');
    assert(c.items[c.items.len - 1] == '\n');
    return c.items;
}

/// Appends `s` quoted for a curl config line.
pub fn quote(a: Allocator, out: *std.ArrayList(u8), s: []const u8) Allocator.Error!void {
    assert(out.items.len <= out.capacity);
    const before = out.items.len;
    try out.append(a, '"');
    for (s) |c| switch (c) {
        '\\' => try out.appendSlice(a, "\\\\"),
        '"' => try out.appendSlice(a, "\\\""),
        '\n' => try out.appendSlice(a, "\\n"),
        '\r' => try out.appendSlice(a, "\\r"),
        '\t' => try out.appendSlice(a, "\\t"),
        else => try out.append(a, c),
    };
    try out.append(a, '"');
    assert(out.items.len >= before + s.len + 2);
}

pub const Stream = @import("http_stream.zig").Stream;

/// POST `url` with JSON `body`, blocking until the answer ends or `limit_s` seconds pass:
/// the status and the answer's non-empty lines, each followed by `\n`, in `a`.
pub fn post(
    ctx: *const Context,
    a: Allocator,
    url: []const u8,
    bearer: ?[]const u8,
    body: []const u8,
    limit_s: u32,
) (Allocator.Error || Io.ConcurrentError || Io.Cancelable)!Res(Answer) {
    assert(url.len > 0);
    assert(limit_s > 0);
    const io = ctx.io;
    const deadline = Io.Timestamp.now(io, .awake).addDuration(.fromSeconds(limit_s));
    var s = switch (try Stream.post(ctx, url, bearer, body)) {
        .ok => |s| s,
        .err => |e| return .{ .err = try a.dupe(u8, e) },
    };
    defer s.deinit();
    var answer: std.ArrayList(u8) = .empty;
    // Bounded by the deadline: each pass sleeps 20 ms.
    while (true) {
        for (try s.poll(a)) |g| switch (g) {
            .line => |l| {
                try answer.appendSlice(a, l);
                try answer.append(a, '\n');
            },
            .end => |e| {
                if (e.status == 0) return .{ .err = e.err };
                return .{ .ok = .{ .status = e.status, .body = answer.items } };
            },
        };
        if (Io.Timestamp.now(io, .awake).compare(.gte, deadline)) {
            s.kill();
            return .{ .err = try std.fmt.allocPrint(a, "no answer in {d} s", .{limit_s}) };
        }
        try io.sleep(.fromMilliseconds(20), .awake);
    }
}

/// A finished POST.
pub const Answer = struct { status: u16, body: []const u8 };

/// What `fetch` bounds: seconds the whole transfer may take, redirects followed, and the
/// bytes of the body kept (more is an error, never a silent cut).
const FETCH_SECS: u32 = 15;
const FETCH_REDIRECTS: u32 = 3;
const FETCH_BYTES: usize = 2 << 20;

/// GET `url` (https or http; a redirect must go to https) with curl, bounded by `FETCH_SECS`,
/// `FETCH_REDIRECTS` and `FETCH_BYTES`: the status and the body in `a`. Blocks until curl
/// exits. No HTTP error is an `err`: the caller reads the status. `hop` judges each redirect.
pub fn fetch(
    ctx: *const Context,
    a: Allocator,
    url: []const u8,
    hop: Hop,
) Allocator.Error!Res(Answer) {
    return fetchWithin(ctx, a, url, .{ .hop = hop });
}

/// Why a redirect from the first URL to the second is not followed; null when it is.
const Hop = *const fn (Allocator, []const u8, []const u8) Allocator.Error!?[]const u8;

/// The bounds of one `fetch`: each hop's `--max-time`, the wait for all of them (which holds
/// if curl hangs and kills it), and who judges a redirect (null: any https url is followed).
const Within = struct {
    curl_s: u32 = FETCH_SECS,
    run_s: u32 = FETCH_SECS + 5,
    hop: ?Hop = null,
};

/// `fetch` under `within` (tests shorten both).
pub fn fetchWithin(
    ctx: *const Context,
    a: Allocator,
    url: []const u8,
    within: Within,
) Allocator.Error!Res(Answer) {
    assert(within.curl_s > 0 and within.run_s > 0);
    const deadline = Io.Timestamp.now(ctx.io, .awake).addDuration(.fromSeconds(within.run_s));
    var at = url;
    // curl never follows a redirect itself: each hop is judged here first.
    for (0..FETCH_REDIRECTS + 1) |_| {
        const left = Io.Timestamp.now(ctx.io, .awake).durationTo(deadline).toMilliseconds();
        if (left <= 0) return .{ .err = "no answer in time" };
        const got = switch (try once(ctx, a, at, within.curl_s, left)) {
            .ok => |o| o,
            .err => |e| return .{ .err = e },
        };
        if (got.next.len == 0) return .{ .ok = got.answer };
        if (!std.ascii.startsWithIgnoreCase(got.next, "https://")) {
            return .{ .err = "the server redirects to a url that is not https" };
        }
        if (within.hop) |judge| if (try judge(a, at, got.next)) |why| return .{ .err = why };
        at = got.next;
    }
    return .{ .err = "the server redirects more than 3 times" };
}

/// One transfer: the answer, and where it redirects to ("" nowhere).
const Once = struct { answer: Answer, next: []const u8 };

fn once(
    ctx: *const Context,
    a: Allocator,
    url: []const u8,
    curl_s: u32,
    left_ms: i64,
) Allocator.Error!Res(Once) {
    assert(url.len > 0);
    assert(std.mem.indexOfScalar(u8, url, 0) == null);
    var secs: [12]u8 = undefined;
    const max_time = std.fmt.bufPrint(&secs, "{d}", .{curl_s}) catch unreachable;
    const argv = [_][]const u8{
        "curl",                                             "-sS",
        "--max-time",                                       max_time,
        "--connect-timeout",                                "5",
        "--max-filesize",                                   "2097152",
        "--globoff",                                        "--proto",
        "=https,http",                                      "-A",
        "Schemify",                                         "-w",
        "\n" ++ STATUS ++ "%{http_code} %{redirect_url}\n", "--",
        url,
    };
    const r = std.process.run(a, ctx.io, .{
        .argv = &argv,
        .stdout_limit = .limited(FETCH_BYTES + 256),
        // curl's own --max-time is the first bound; this one holds if curl itself hangs.
        .timeout = .{ .duration = .{ .raw = .fromMilliseconds(left_ms), .clock = .awake } },
    }) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.StreamTooLong => return .{ .err = "the page is over 2 MiB" },
        error.Timeout => return .{ .err = "no answer in time" },
        else => return .{
            .err = try std.fmt.allocPrint(a, "cannot run curl: {s}", .{platform.osText(e)}),
        },
    };
    if (!(r.term == .exited and r.term.exited == 0)) {
        const why = std.mem.trim(u8, r.stderr, &std.ascii.whitespace);
        return .{ .err = try std.fmt.allocPrint(a, "curl: {f}", .{std.unicode.fmtUtf8(why)}) };
    }
    const at = std.mem.lastIndexOf(u8, r.stdout, "\n" ++ STATUS) orelse
        return .{ .err = "curl: no status" };
    const line = std.mem.trim(u8, r.stdout[at + 1 + STATUS.len ..], &std.ascii.whitespace);
    const code, const next = std.mem.cut(u8, line, " ") orelse .{ line, "" };
    const status = std.fmt.parseInt(u16, code, 10) catch return .{ .err = "curl: no status" };
    return .{ .ok = .{
        .answer = .{ .status = status, .body = r.stdout[0..at] },
        .next = next,
    } };
}
