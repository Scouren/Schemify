//! One streamed POST: a `curl -sSN -K -` child, a lent task that writes the config to its stdin,
//! and a lent task that reads its stdout line by line into a mutex-guarded pending list, then
//! stderr, then posts the end. `poll` takes what arrived without blocking; `deinit` kills a request
//! still running and waits for both tasks.
//!
//! Lines: lossy UTF-8, trailing Unicode whitespace trimmed; the status line sets the status
//! (`000` or junk is 0); other non-empty lines of at most `LINE_MAX` bytes are kept, at most
//! `LINES_MAX`. ponytail: a line is buffered up to `LINE_MAX + 1` bytes and the rest skipped,
//! so a longer line whose trailing whitespace would bring it under the cap is dropped.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const platform = @import("platform.zig");
const http = @import("http.zig");
const Context = platform.Context;
const Got = http.Got;

const State = struct {
    io: Io,
    gpa: Allocator,
    child: std.process.Child,
    cfg: []u8,
    mutex: Io.Mutex = .init,
    /// Lines not yet polled, each ended by `\n` (a kept line holds no `\n`).
    pending: std.ArrayList(u8) = .empty,
    /// Set by the reader once, at the end of the answer.
    end: ?http.End = null,
    /// The end was handed to the caller (or the request was killed).
    ended: bool = false,
    feeder: Io.Future(void) = undefined,
    reader: Io.Future(void) = undefined,
};

pub const Stream = struct {
    s: *State,

    /// Starts `POST <url>` with JSON `body` (`Authorization: Bearer <bearer>` when given);
    /// returns at once. The refusal is `cannot run curl: …` (static text for no memory).
    pub fn post(
        ctx: *const Context,
        url: []const u8,
        bearer: ?[]const u8,
        body: []const u8,
    ) (Allocator.Error || Io.ConcurrentError)!platform.Res(Stream) {
        assert(body.len < std.math.maxInt(u32));
        assert(url.len > 0);
        const gpa = ctx.gpa;
        const io = ctx.io;
        const st = try gpa.create(State);
        errdefer gpa.destroy(st);
        var scratch: std.heap.ArenaAllocator = .init(gpa);
        defer scratch.deinit();
        const child = std.process.spawn(io, .{
            .argv = &.{ "curl", "-sSN", "-K", "-" },
            .stdin = .pipe,
            .stdout = .pipe,
            .stderr = .pipe,
        }) catch |e| return .{ .err = switch (e) {
            error.FileNotFound => "cannot run curl: No such file or directory",
            else => "cannot run curl: the program did not start",
        } };
        st.* = .{ .io = io, .gpa = gpa, .child = child, .cfg = undefined };
        st.cfg = try gpa.dupe(u8, try http.config(scratch.allocator(), url, bearer, body));
        const stdin = st.child.stdin.?;
        const stdout = st.child.stdout.?;
        const stderr = st.child.stderr.?;
        st.child.stdin = null;
        st.child.stdout = null;
        st.child.stderr = null;
        st.feeder = try io.concurrent(feed, .{ io, stdin, st.cfg });
        st.reader = try io.concurrent(read, .{ st, stdout, stderr });
        return .{ .ok = .{ .s = st } };
    }

    /// What arrived since the last call (lines and the end in `a`), at most `LINES_MAX`
    /// items; the last item is the end, once. Never blocks.
    pub fn poll(self: Stream, a: Allocator) Allocator.Error![]Got {
        const st = self.s;
        var out: std.ArrayList(Got) = .empty;
        st.mutex.lockUncancelable(st.io);
        defer st.mutex.unlock(st.io);
        var it = std.mem.splitScalar(u8, st.pending.items, '\n');
        var used: usize = 0;
        while (out.items.len < http.LINES_MAX) {
            const line = it.next() orelse break;
            if (it.index == null) break; // the empty tail after the last `\n`
            try out.append(a, .{ .line = try a.dupe(u8, line) });
            used = it.index.?;
        }
        std.mem.copyForwards(u8, st.pending.items, st.pending.items[used..]);
        st.pending.items.len -= used;
        if (st.pending.items.len == 0 and !st.ended and out.items.len < http.LINES_MAX) {
            if (st.end) |e| {
                st.ended = true;
                try out.append(
                    a,
                    .{ .end = .{ .status = e.status, .err = try a.dupe(u8, e.err) } },
                );
                // tidy: allow(swallowed-error) the status came on curl's own line; this reaps
                _ = st.child.wait(st.io) catch {};
            }
        }
        assert(out.items.len <= http.LINES_MAX);
        return out.items;
    }

    /// Blocks until the answer ends or `deadline` passes: its status (0: none in time, and
    /// the request is dropped). Lines that arrive meanwhile are dropped.
    pub fn wait(self: Stream, deadline: Io.Timestamp) (Allocator.Error || Io.Cancelable)!u16 {
        assert(self.s.cfg.len > 0);
        assert(self.s.child.stdin == null);
        const st = self.s;
        // Bounded by the deadline: each pass sleeps 20 ms.
        while (true) {
            var arena: std.heap.ArenaAllocator = .init(st.gpa);
            defer arena.deinit();
            for (try self.poll(arena.allocator())) |g| switch (g) {
                .end => |e| return e.status,
                .line => {},
            };
            if (st.ended or Io.Timestamp.now(st.io, .awake).compare(.gte, deadline)) {
                self.kill();
                return 0;
            }
            try st.io.sleep(.fromMilliseconds(20), .awake);
        }
    }

    /// Drops the connection; a no-op once the answer ended.
    pub fn kill(self: Stream) void {
        assert(self.s.child.stdout == null);
        const st = self.s;
        if (!st.ended) {
            if (st.child.id != null) st.child.kill(st.io);
            st.ended = true;
        }
        assert(st.ended);
    }

    /// Kills a request still running, waits for its tasks, frees it.
    pub fn deinit(self: Stream) void {
        assert(self.s.child.stdin == null);
        assert(self.s.child.stdout == null);
        const st = self.s;
        self.kill();
        st.feeder.await(st.io);
        st.reader.await(st.io);
        // tidy: allow(swallowed-error) reaping only: the answer is over
        if (st.child.id != null) _ = st.child.wait(st.io) catch {};
        if (st.end) |e| st.gpa.free(e.err);
        st.pending.deinit(st.gpa);
        st.gpa.free(st.cfg);
        st.gpa.destroy(st);
    }
};

fn feed(io: Io, pipe: Io.File, bytes: []const u8) void {
    assert(bytes.len > 0);
    assert(std.mem.endsWith(u8, bytes, "\n"));
    defer pipe.close(io);
    // tidy: allow(swallowed-error) a child that exits without reading its input is no error
    pipe.writeStreamingAll(io, bytes) catch {};
}

/// The reader task: stdout's lines, then stderr, then the end. Out of memory ends the
/// request without an answer.
fn read(st: *State, stdout: Io.File, stderr: Io.File) void {
    assert(st.end == null);
    assert(st.child.stdout == null);
    defer stdout.close(st.io);
    defer stderr.close(st.io);
    const status = lines(st, stdout) catch 0;
    var buf: [4096]u8 = undefined;
    var r = stderr.readerStreaming(st.io, &buf);
    const raw: []const u8 = r.interface.allocRemaining(st.gpa, .limited(1 << 20)) catch "";
    defer st.gpa.free(raw);
    const why = std.fmt.allocPrint(st.gpa, "{f}", .{
        std.unicode.fmtUtf8(std.mem.trim(u8, raw, &std.ascii.whitespace)),
    }) catch "";
    st.mutex.lockUncancelable(st.io);
    defer st.mutex.unlock(st.io);
    st.end = .{ .status = status, .err = why };
}

/// Reads stdout to its end, keeping lines; returns the status (0 when none came).
fn lines(st: *State, stdout: Io.File) !u16 {
    assert(st.pending.items.len == 0);
    var buf: [1 << 16]u8 = undefined;
    var fr = stdout.readerStreaming(st.io, &buf);
    const r = &fr.interface;
    var line: std.ArrayList(u8) = .empty;
    defer line.deinit(st.gpa);
    var status: u16 = 0;
    var kept: u32 = 0;
    var tmp: std.heap.ArenaAllocator = .init(st.gpa); // one line's lossy text, reused
    defer tmp.deinit();
    // Each pass consumes one line or ends: bounded by the answer.
    while (true) {
        line.clearRetainingCapacity();
        _ = tmp.reset(.retain_capacity);
        const more = try takeLine(st.gpa, r, &line);
        if (!more and line.items.len == 0) break;
        const text = trimEnd(
            try std.fmt.allocPrint(tmp.allocator(), "{f}", .{std.unicode.fmtUtf8(line.items)}),
        );
        if (std.mem.startsWith(u8, text, http.STATUS)) {
            const code = std.mem.trim(u8, text[http.STATUS.len..], &std.ascii.whitespace);
            status = std.fmt.parseInt(u16, code, 10) catch 0;
        } else if (text.len > 0 and text.len <= http.LINE_MAX and kept < http.LINES_MAX) {
            kept += 1;
            st.mutex.lockUncancelable(st.io);
            defer st.mutex.unlock(st.io);
            try st.pending.ensureUnusedCapacity(st.gpa, text.len + 1);
            st.pending.appendSliceAssumeCapacity(text);
            st.pending.appendAssumeCapacity('\n');
        }
        if (!more) break;
    }
    assert(kept <= http.LINES_MAX);
    return status;
}

/// One line (with its `\n`) into `line`, at most `LINE_MAX + 1` bytes kept; false at the
/// end of the input.
fn takeLine(gpa: Allocator, r: *Io.Reader, line: *std.ArrayList(u8)) !bool {
    assert(line.items.len == 0);
    assert(r.buffer.len > 0);
    // Bounded by the input: each pass consumes a non-empty chunk or ends.
    while (true) {
        const chunk = r.peekGreedy(1) catch |e| switch (e) {
            error.EndOfStream => return false,
            error.ReadFailed => return false,
        };
        const nl = std.mem.indexOfScalar(u8, chunk, '\n');
        const take = if (nl) |i| i + 1 else chunk.len;
        const room = (http.LINE_MAX + 2) -| line.items.len;
        try line.appendSlice(gpa, chunk[0..@min(take, room)]);
        r.toss(take);
        if (nl != null) return true;
    }
}

/// `s` without trailing Unicode whitespace (Rust's `trim_end`).
fn trimEnd(s: []const u8) []const u8 {
    assert(s.len <= std.math.maxInt(u32));
    var end = s.len;
    // Each pass drops one code point or stops.
    while (end > 0) {
        var start = end - 1;
        while (start > 0 and s[start] & 0xc0 == 0x80) start -= 1;
        const cp = std.unicode.utf8Decode(s[start..end]) catch break;
        if (!isSpace(cp)) break;
        end = start;
    }
    assert(end <= s.len);
    return s[0..end];
}

fn isSpace(cp: u21) bool {
    assert(cp <= 0x10ffff);
    assert(cp != 0xfffe);
    return switch (cp) {
        0x09...0x0d, 0x20, 0x85, 0xa0, 0x1680, 0x2000...0x200a => true,
        0x2028, 0x2029, 0x202f, 0x205f, 0x3000 => true,
        else => false,
    };
}
