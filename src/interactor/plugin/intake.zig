//! Output intake: one plugin's output bytes -> contribution sets, request queues and rejections.
//! Pure over its parameters, so it is property-tested without wasm. Each record is accepted or
//! rejected on its own: `accepted + rejections == chunks`. Rejection codes are only Parse, Gone,
//! Range and Space.
const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const abi = @import("../../abi/abi.zig");
const plugin = @import("plugin.zig");
const requests = @import("requests.zig");
const contributions = @import("contributions.zig");
const Contributions = contributions.Contributions;
const RequestQueues = requests.RequestQueues;
const truncate = abi.text.truncateUtf8;

/// One rejected output record; `record` (<= `reject_echo_bytes`) borrows the output.
pub const Rejection = struct { plugin: u32, code: abi.Code, record: []const u8 };

const Refused = error{ Parse, Gone, Range, Space };

/// Where an intake writes: the contribution table, the request queues and the rejections
/// (appended with the intake's `gpa`).
pub const Sinks = struct {
    contributions: *Contributions,
    queues: *RequestQueues,
    rejections: *std.ArrayList(Rejection),
};

/// What `accept` reads and writes besides the chunk.
const Ctx = struct {
    gpa: Allocator,
    scratch: Allocator,
    id: u32,
    snap: *const abi.Snapshots,
    c: *Contributions,
    q: *RequestQueues,
};

/// Takes one plugin's output in. Contributions replace the plugin's set; requests are
/// copied into `q`'s arena; rejections are appended to `rejections` (allocated with `gpa`).
/// A `command` record is queued here; its `commands` grant is checked by `deliver`.
/// Returns the number of records accepted.
// tidy: allow-fn(allocation-in-loop) rejections as records fail, count unknown
pub fn intake(
    gpa: Allocator,
    id: u32,
    output: []const u8,
    snap: *const abi.Snapshots,
    sinks: Sinks,
) Allocator.Error!u32 {
    const rejections = sinks.rejections;
    const c = sinks.contributions;
    const before = rejections.items.len;
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    var accepted: u32 = 0;
    var chunks: usize = 0;
    var it = abi.text.chunks(output);
    while (it.next()) |chunk| {
        chunks += 1;
        _ = scratch.reset(.retain_capacity);
        const ctx: Ctx = .{
            .gpa = gpa,
            .scratch = scratch.allocator(),
            .id = id,
            .snap = snap,
            .c = c,
            .q = sinks.queues,
        };
        if (accept(&ctx, chunk)) {
            accepted += 1;
        } else |err| {
            const code: abi.Code = switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Parse => .parse,
                error.Gone => .gone,
                error.Range => .range,
                error.Space => .space,
            };
            const record = chunk[0..@min(chunk.len, plugin.reject_echo_bytes)];
            try rejections.append(gpa, .{ .plugin = id, .code = code, .record = record });
        }
    }
    assert(accepted + rejections.items.len - before == chunks);
    assert(c.len() <= plugin.contributions_max);
    return accepted;
}

/// Takes one record in, or says why not (nothing changed then).
fn accept(x: *const Ctx, chunk: []const u8) (Refused || Allocator.Error)!void {
    assert(chunk.len > 0);
    const gpa = x.gpa;
    const scratch = x.scratch;
    const id = x.id;
    const snap = x.snap;
    const c = x.c;
    const q = x.q;
    if (!std.unicode.utf8ValidateSlice(chunk)) return error.Parse;
    const out = abi.Output.parse(scratch, chunk) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Parse => return error.Parse,
    };
    const a = q.allocator();
    switch (out) {
        .contribute => |r| {
            if (r.body.len > plugin.contribution_bytes_max) return error.Space;
            // An unchanged set (a stateless guest re-sending it) costs one compare.
            const stored = c.get(id, r.kind, r.scope) orelse "";
            if (std.mem.eql(u8, stored, r.body)) return;
            _ = contributions.setRecords(scratch, r.kind, r.body) catch |e| switch (e) {
                error.OutOfMemory => return error.OutOfMemory,
                error.Parse => return error.Parse,
            };
            try c.set(gpa, id, r.kind, r.scope, r.body);
        },
        .edit => |r| {
            if (!snap.hasDoc(r.doc)) return error.Gone;
            try bounded(a, requests.EditRequest, &q.edits, plugin.edits_max, .{
                .plugin = id,
                .doc = r.doc,
                .mode = r.mode,
                .label = try a.dupe(u8, r.label),
                .ops = try a.dupe(u8, r.ops),
            });
        },
        .run => |r| try run(a, id, r, q),
        .timer => |r| {
            if (r.ms > plugin.timer_ms_max) return error.Range;
            try bounded(a, requests.TimerRequest, &q.timers, plugin.timers_max, .{
                .plugin = id,
                .id = r.id,
                .ms = r.ms,
            });
        },
        .log => |r| try bounded(a, requests.LogEntry, &q.logs, plugin.logs_max, .{
            .plugin = id,
            .level = r.level,
            .text = try a.dupe(u8, truncate(r.text, plugin.log_bytes_max)),
        }),
        .state => |r| try state(a, scratch, id, r.body, q),
        .command => |r| try bounded(a, requests.CommandRequest, &q.commands, plugin.commands_max, .{
            .plugin = id,
            .name = try a.dupe(u8, r.name),
            .arg = try a.dupe(u8, truncate(r.arg, plugin.log_bytes_max)),
        }),
        .compare => |r| try compare(a, id, r, snap, q),
        .text => |r| {
            if (r.body.len > plugin.text_bytes_max) return error.Space;
            assert(r.title.len > 0);
            try bounded(a, requests.TextRequest, &q.texts, plugin.texts_max, .{
                .plugin = id,
                .title = try a.dupe(u8, r.title),
                .body = try a.dupe(u8, r.body),
            });
        },
    }
}

/// A `state` projection: the `ui` record words only, queued whole.
fn state(
    a: Allocator,
    scratch: Allocator,
    id: u32,
    body: []const u8,
    q: *RequestQueues,
) (Refused || Allocator.Error)!void {
    if (body.len > plugin.contribution_bytes_max) return error.Space;
    _ = contributions.setRecords(scratch, .ui, body) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Parse => return error.Parse,
    };
    try bounded(a, requests.StateRequest, &q.states, plugin.states_max, .{
        .plugin = id,
        .body = try a.dupe(u8, body),
    });
    assert(q.states.items.len <= plugin.states_max);
}

// tidy: allow-fn(allocation-in-loop) vary dupes into the frame arena
fn run(
    a: Allocator,
    id: u32,
    r: abi.output.Run,
    q: *RequestQueues,
) (Refused || Allocator.Error)!void {
    const vary = try a.alloc(requests.Vary, r.vary.len);
    for (vary, r.vary) |*v, src| {
        v.* = .{ .name = try a.dupe(u8, src.name), .value = try a.dupe(u8, src.value) };
    }
    assert(vary.len == r.vary.len);
    try bounded(a, requests.RunRequest, &q.runs, plugin.runs_max, .{
        .plugin = id,
        .bench = try a.dupe(u8, r.bench),
        .config = try a.dupe(u8, r.config),
        .corner = try a.dupe(u8, r.corner),
        .vary = vary,
    });
}

fn compare(
    a: Allocator,
    id: u32,
    r: abi.output.Compare,
    snap: *const abi.Snapshots,
    q: *RequestQueues,
) (Refused || Allocator.Error)!void {
    if (!snap.hasDoc(r.doc)) return error.Gone;
    if (r.old.len > plugin.compare_bytes_max) {
        const text = try std.fmt.allocPrint(a, "compare {d}: old text over {d} bytes", .{
            r.doc, plugin.compare_bytes_max,
        });
        const entry: requests.LogEntry = .{ .plugin = id, .level = .warn, .text = text };
        bounded(a, requests.LogEntry, &q.logs, plugin.logs_max, entry) catch |e| switch (e) {
            error.OutOfMemory => return error.OutOfMemory,
            error.Space => {}, // the log is best effort; the record is refused either way
        };
        return error.Space;
    }
    assert(r.old.len <= plugin.compare_bytes_max);
    try bounded(a, requests.CompareRequest, &q.compares, plugin.compares_max, .{
        .plugin = id,
        .doc = r.doc,
        .label = try a.dupe(u8, truncate(r.label, plugin.log_bytes_max)),
        .old = try a.dupe(u8, r.old),
    });
}

/// Appends `item` unless `list` holds `max` already (a worker's staged rows may already sit
/// past it).
fn bounded(
    a: Allocator,
    comptime T: type,
    list: *std.ArrayList(T),
    max: usize,
    item: T,
) (error{Space} || Allocator.Error)!void {
    assert(max > 0);
    if (list.items.len >= max) return error.Space;
    try list.append(a, item);
    assert(list.items.len <= max);
}

const testing = std.testing;

fn feed(
    snap: *const abi.Snapshots,
    out: []const u8,
    c: *Contributions,
    q: *RequestQueues,
    rej: *std.ArrayList(Rejection),
) !u32 {
    return intake(
        testing.allocator,
        2,
        out,
        snap,
        .{ .contributions = c, .queues = q, .rejections = rej },
    );
}

test "state and command records are queued requests" {
    const gpa = testing.allocator;
    var snap = try abi.Snapshots.init(gpa);
    defer snap.deinit(gpa);
    var c: Contributions = .{};
    defer c.deinit(gpa);
    var q: RequestQueues = .init(gpa);
    defer q.deinit();
    var rej: std.ArrayList(Rejection) = .empty;
    defer rej.deinit(gpa);
    const out = "state\n  | set status.msg label \"x y\"\nstate\n  | key a b\n" ++
        "command file.save\ncommand cell.set \"a b\"\nstate\n";
    try testing.expectEqual(@as(u32, 4), try feed(&snap, out, &c, &q, &rej));
    try testing.expectEqual(@as(usize, 1), rej.items.len);
    try testing.expectEqual(abi.Code.parse, rej.items[0].code); // `key` is no ui word
    try testing.expectEqual(@as(usize, 0), c.len()); // a projection is not a contribution
    try testing.expectEqual(@as(usize, 2), q.states.items.len);
    try testing.expectEqualStrings("set status.msg label \"x y\"", q.states.items[0].body);
    try testing.expectEqualStrings("", q.states.items[1].body); // an empty one subscribes
    try testing.expectEqual(@as(usize, 2), q.commands.items.len);
    try testing.expectEqualStrings("file.save", q.commands.items[0].name);
    try testing.expectEqualStrings("", q.commands.items[0].arg);
    try testing.expectEqualStrings("cell.set", q.commands.items[1].name);
    try testing.expectEqualStrings("a b", q.commands.items[1].arg);
}

test "compare records are queued for live documents" {
    const gpa = testing.allocator;
    var snap = try abi.Snapshots.init(gpa);
    defer snap.deinit(gpa);
    try snap.fill(gpa, .docs, abi.col.docs.handle, u32, &.{4});
    var c: Contributions = .{};
    defer c.deinit(gpa);
    var q: RequestQueues = .init(gpa);
    defer q.deinit();
    var rej: std.ArrayList(Rejection) = .empty;
    defer rej.deinit(gpa);
    var o: abi.Out = .{};
    defer o.deinit(gpa);
    try o.compare(gpa, 4, "HEAD", "schemify 1 shcomp\n");
    try o.compare(gpa, 4, "HEAD", "");
    try o.compare(gpa, 9, "HEAD", "schemify 1 shcomp\n");
    try testing.expectEqual(@as(u32, 2), try feed(&snap, o.bytes(), &c, &q, &rej));
    try testing.expectEqual(abi.Code.gone, rej.items[0].code);
    try testing.expectEqualStrings("schemify 1 shcomp", q.compares.items[0].old);
    try testing.expectEqualStrings("", q.compares.items[1].old);
    for (q.compares.items) |r| {
        try testing.expectEqual(@as(u32, 4), r.doc);
        try testing.expectEqualStrings("HEAD", r.label);
    }
}

test "text records are queued within their cap" {
    const gpa = testing.allocator;
    var snap = try abi.Snapshots.init(gpa);
    defer snap.deinit(gpa);
    var c: Contributions = .{};
    defer c.deinit(gpa);
    var q: RequestQueues = .init(gpa);
    defer q.deinit();
    var rej: std.ArrayList(Rejection) = .empty;
    defer rej.deinit(gpa);
    var o: abi.Out = .{};
    defer o.deinit(gpa);
    try o.textTab(gpa, "a.lua (diff)", "-x\n+y\n");
    const big = try gpa.alloc(u8, plugin.text_bytes_max + 1);
    defer gpa.free(big);
    @memset(big, 'z');
    try o.textTab(gpa, "big", big);
    try o.buf.appendSlice(gpa, "text \"\"\n");
    try testing.expectEqual(@as(u32, 1), try feed(&snap, o.bytes(), &c, &q, &rej));
    try testing.expectEqual(@as(usize, 2), rej.items.len);
    try testing.expectEqual(abi.Code.space, rej.items[0].code);
    try testing.expectEqual(abi.Code.parse, rej.items[1].code);
    try testing.expectEqual(@as(usize, 1), q.texts.items.len);
    try testing.expectEqualStrings("a.lua (diff)", q.texts.items[0].title);
    try testing.expectEqualStrings("-x\n+y", q.texts.items[0].body);
    try testing.expectEqual(@as(usize, 0), c.len());
}
