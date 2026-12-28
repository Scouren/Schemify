//! The session-state rows: `task.status`, `task.list`, `task.cancel` over the harness's task table
//! (`entity.tasks`), and `artifact.read` over the results the cap cut: kept in memory
//! (`Harness.artifacts`) and as files under the project, so a conversation opened again still reads
//! them.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const json = @import("../../../entity/json/json.zig");
const platform = @import("../../platform/platform.zig");
const toolcenter = @import("../../../entity/toolcenter/toolcenter.zig");
const entity = @import("../../../entity/harness/harness.zig");
const call_mod = @import("call.zig");
const reply = @import("reply.zig");
const Harness = call_mod.Harness;
const Reply = call_mod.Reply;
const Args = toolcenter.Args;
const Digest = entity.artifacts.Digest;
const Out = std.ArrayList(u8);

/// Where cut results live, project-relative: one file each, named by the hash of its bytes.
const ARTIFACTS_DIR = ".schemify/tools/artifacts";
/// Results kept in memory for `artifact.read` (oldest dropped).
pub const ARTIFACTS_MAX = 16;
/// Results kept on disk (oldest removed).
const FILES_MAX = 64;
/// Bytes of a result kept on disk: a longer one is read in this session only.
const FILE_BYTES_MAX = 16 << 20;
/// Bytes one `artifact.read` answers at most (JSON escapes can double plain text).
const PIECE_MAX = 7 << 10;

pub fn run(h: *Harness, a: Allocator, name: []const u8, args: Args) Allocator.Error!Reply {
    assert(name.len > 0);
    if (eql(name, "task.status") or eql(name, "task.cancel")) {
        const id = args.str("task");
        const r = h.tasks.named(id) orelse return .{ .err = try std.fmt.allocPrint(a, "no " ++
            "task `{s}` (ids look like t3)", .{id}) };
        if (eql(name, "task.cancel") and r.state == .running) r.cancel = true;
        return .{ .done = try entity.tasks.status(a, r.*) };
    }
    if (eql(name, "task.list")) return taskList(h, a);
    if (eql(name, "artifact.read")) return artifactRead(h, a, args);
    return reply.notYet(a, name);
}

fn eql(x: []const u8, y: []const u8) bool {
    return std.mem.eql(u8, x, y);
}

fn taskList(h: *Harness, a: Allocator) Allocator.Error!Reply {
    var out: Out = .empty;
    try out.appendSlice(a, "{\"tasks\":[");
    for (h.tasks.rows.items, 0..) |r, i| {
        if (i > 0) try out.append(a, ',');
        try out.print(a, "{{\"task\":\"t{d}\",\"tool\":\"{s}\",\"state\":\"{s}\"}}", .{
            r.id, r.tool, @tagName(r.state),
        });
    }
    try out.appendSlice(a, "]}");
    return .{ .done = out.items };
}

/// One stored result.
pub const Artifact = struct { id: [16]u8, bytes: []u8 };

/// The id of a result: hex of the SHA-256's first 8 bytes of what is kept.
fn idOf(bytes: []const u8) [16]u8 {
    return std.fmt.bytesToHex(Digest.hash(bytes).bytes[0..8].*, .lower);
}

/// Keeps `bytes` for `artifact.read` with the kit text scrubbed out whole (a slice of it may
/// start mid-line); its id.
pub fn keep(h: *Harness, bytes: []const u8) Allocator.Error![16]u8 {
    var arena: std.heap.ArenaAllocator = .init(h.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var kept = bytes;
    if (h.kits) |*k| {
        // A JSON text's strings hold lines of their own.
        const doc = bytes.len > 0 and (bytes[0] == '{' or bytes[0] == '[');
        if (doc) kept = try k.scrubJson(a, kept);
        kept = try k.scrub(a, kept);
    }
    const id = idOf(kept);
    for (h.artifacts.items) |x| if (eql(&x.id, &id)) return id;
    try hold(h, id, kept);
    try store(h, a, &id, kept);
    return id;
}

fn hold(h: *Harness, id: [16]u8, bytes: []const u8) Allocator.Error!void {
    if (h.artifacts.items.len == ARTIFACTS_MAX) h.gpa.free(h.artifacts.orderedRemove(0).bytes);
    const own = try h.gpa.dupe(u8, bytes);
    errdefer h.gpa.free(own);
    try h.artifacts.append(h.gpa, .{ .id = id, .bytes = own });
    assert(h.artifacts.items.len <= ARTIFACTS_MAX);
}

/// Writes the result beside the others, the oldest past `FILES_MAX` removed. One that cannot be
/// written is still read in this session.
fn store(h: *Harness, a: Allocator, id: []const u8, bytes: []const u8) Allocator.Error!void {
    const ctx = h.ports.ctx orelse return;
    if (bytes.len > FILE_BYTES_MAX) return;
    assert(id.len == 16);
    const dir_path = try std.fs.path.join(a, &.{ h.ports.root, ARTIFACTS_DIR });
    const path = try std.fs.path.join(a, &.{ dir_path, id });
    if (try platform.fs.writeAtomic(ctx.io, a, path, bytes)) |why| {
        return std.log.warn("artifact: {s}", .{why});
    }
    var d = Io.Dir.cwd().openDir(ctx.io, dir_path, .{ .iterate = true }) catch return;
    defer d.close(ctx.io);
    var names: std.ArrayList(struct { name: []const u8, at: i96 }) = .empty;
    var it = d.iterate();
    // Bounded by the directory, which this keeps at `FILES_MAX` files.
    while (it.next(ctx.io) catch null) |f| {
        if (f.kind != .file or !isId(f.name) or eql(f.name, id)) continue;
        const st = d.statFile(ctx.io, f.name, .{}) catch continue;
        try names.append(a, .{ .name = try a.dupe(u8, f.name), .at = st.mtime.nanoseconds });
    }
    while (names.items.len >= FILES_MAX) {
        var old: usize = 0;
        for (names.items, 0..) |n, i| if (n.at < names.items[old].at) {
            old = i;
        };
        // tidy: allow(swallowed-error) a file that stays is only one too many
        d.deleteFile(ctx.io, names.items[old].name) catch {};
        _ = names.swapRemove(old);
    }
}

fn isId(name: []const u8) bool {
    if (name.len != 16) return false;
    for (name) |c| if (!std.ascii.isHex(c)) return false;
    return true;
}

/// The result `id`: this session's, else its file, if it is still what was written (the file
/// lies in the project: it is input).
fn artifact(h: *Harness, a: Allocator, id: []const u8) Allocator.Error!?[]const u8 {
    for (h.artifacts.items) |x| if (eql(&x.id, id)) return x.bytes;
    const ctx = h.ports.ctx orelse return null;
    if (!isId(id)) return null;
    const path = try std.fs.path.join(a, &.{ h.ports.root, ARTIFACTS_DIR, id });
    const limit: Io.Limit = .limited(FILE_BYTES_MAX + 1);
    const bytes = Io.Dir.cwd().readFileAlloc(ctx.io, path, a, limit) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (!eql(&idOf(bytes), id) or !std.unicode.utf8ValidateSlice(bytes)) return null;
    try hold(h, id[0..16].*, bytes);
    return bytes;
}

fn artifactRead(h: *Harness, a: Allocator, args: Args) Allocator.Error!Reply {
    assert(h.artifacts.items.len <= ARTIFACTS_MAX);
    const id = args.str("id");
    const none = "no artifact `{s}`: a truncated result names its id, and the newest {d} are kept";
    const bytes = try artifact(h, a, id) orelse
        return .{ .err = try std.fmt.allocPrint(a, none, .{ id, FILES_MAX }) };
    const off: usize = @min(bytes.len, @as(usize, @intCast(args.int("offset", 0))));
    // The answer itself must fit the cap: the JSON around the text takes the rest.
    const lim: usize = @min(@as(usize, @intCast(args.int("limit", 16384))), PIECE_MAX);
    var end = @min(bytes.len, off + lim);
    while (end > off and end < bytes.len and (bytes[end] & 0xC0) == 0x80) end -= 1;
    // A limit inside the first character: that character whole, so the next offset moves on.
    if (end == off) {
        end = @min(bytes.len, off + 1);
        while (end < @min(bytes.len, off + 4) and (bytes[end] & 0xC0) == 0x80) end += 1;
    }
    var out: Out = .empty;
    try out.print(a, "{{\"id\":\"{s}\",\"bytes\":{d},\"offset\":{d},\"text\":", .{
        id, bytes.len, off,
    });
    try json.writeStr(bytes[off..end], a, &out);
    if (end < bytes.len) try out.print(a, ",\"more\":\"offset {d}\"", .{end});
    try out.append(a, '}');
    return .{ .done = out.items };
}
