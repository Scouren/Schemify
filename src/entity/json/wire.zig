//! The JSON-RPC 2.0 wire of the command stream: bytes to bounded `\n` frames to `Request`s, and
//! results, errors and notifications to response lines. Both servers (the headless `rpc` verb and
//! the editor's `--rpc`) frame through here. No I/O: `readFrame` reads from a caller's
//! `std.Io.Reader`.
//!
//! Reply Memory: a frame is at most `LINE_MAX` bytes whatever the input.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const tree = @import("tree.zig");
const parse_ = @import("parse.zig");
const write_ = @import("write.zig");
const Tree = tree.Tree;
const Node = tree.Node;

/// Longest request line in bytes (16 MiB); a longer one is consumed and answered with
/// `PARSE_ERROR`.
pub const LINE_MAX: usize = 16 << 20;

/// The line is not UTF-8 JSON.
pub const PARSE_ERROR: i32 = -32700;
/// The JSON is not a request object.
pub const INVALID_REQUEST: i32 = -32600;
/// No such method.
pub const METHOD_NOT_FOUND: i32 = -32601;
/// The params do not fit the method.
pub const INVALID_PARAMS: i32 = -32602;
/// The server could not run the method.
pub const INTERNAL_ERROR: i32 = -32603;
/// The connection has not sent `rpc.auth` with the listener's token.
pub const UNAUTHORIZED: i32 = -32001;
/// The method ran and the design was refused (the CLI's exit code 1).
pub const DESIGN_ERROR: i32 = 1;
/// The method could not read or write a file (the CLI's exit code 2).
pub const IO_ERROR: i32 = 2;

/// One decoded request, its nodes in the decoder's tree. `id` null is a notification
/// (nothing is answered); `"id": null` is a `null` node and is answered.
pub const Request = struct {
    id: ?Node,
    /// The method name, borrowed from the tree's bytes.
    method: []const u8,
    /// An array or an object; an empty array node when absent.
    params: Node,
};

/// A method's failure: a non-zero code and a message borrowed from the caller.
pub const MethodError = struct {
    code: i32,
    message: []const u8,

    pub fn init(code: i32, message: []const u8) MethodError {
        assert(message.len <= LINE_MAX);
        assert(code != 0);
        return .{ .code = code, .message = message };
    }
};

/// What `readFrame` read.
pub const Frame = enum {
    /// A line is in the buffer, without its `\n` or a `\r` before it.
    line,
    /// A line longer than `LINE_MAX` was consumed; the buffer is empty.
    too_long,
    /// The input ended with no partial line left.
    end,
};

/// Decodes one request line into `t`. On a refusal returns null and appends the whole reply
/// line (with its `\n`) to `reply`: `PARSE_ERROR` for bytes that are not UTF-8 JSON,
/// `INVALID_REQUEST` for JSON that is not a request object; its id is the request's when one
/// could be read, else `null`.
pub fn decode(
    t: *Tree,
    gpa: Allocator,
    line: []const u8,
    reply: *std.ArrayList(u8),
) Allocator.Error!?Request {
    assert(reply.items.len <= reply.capacity);
    assert(line.len <= LINE_MAX + 1);
    if (!std.unicode.utf8ValidateSlice(line)) {
        try failure(t, null, PARSE_ERROR, "the line is not UTF-8", gpa, reply);
        return null;
    }
    const v = switch (try parse_.parse(t, gpa, line)) {
        .ok => |n| n,
        .err => |e| {
            var buf: [80]u8 = undefined;
            const why = std.fmt.bufPrint(&buf, "{s} at byte {d}", .{ e.what.text(), e.at });
            // tidy: allow(swallowed-error) the longest text and a u32 offset fit the buffer
            try failure(t, null, PARSE_ERROR, why catch unreachable, gpa, reply);
            return null;
        },
    };
    const id = t.get(v, "id");
    const id_ok = if (id) |i| switch (t.tagOf(i)) {
        .null, .num, .str => true,
        else => false,
    } else true;
    const reply_id = if (id_ok) id else null;
    const msg: []const u8 = refuse: {
        if (t.tagOf(v) != .obj) break :refuse "a request is one JSON object (no batches)";
        const version = if (t.get(v, "jsonrpc")) |j| t.asStr(j) else null;
        if (!id_ok or version == null or !std.mem.eql(u8, version.?, "2.0")) {
            break :refuse "needs \"jsonrpc\": \"2.0\" and an id that is a number, string or null";
        }
        const method = if (t.get(v, "method")) |m| t.asStr(m) else null;
        if (method == null) break :refuse "\"method\" must be a string";
        const params = t.get(v, "params") orelse try t.arr(gpa, &.{});
        if (t.tagOf(params) != .arr and t.tagOf(params) != .obj) {
            break :refuse "\"params\" must be an array or an object";
        }
        assert(id_ok);
        return .{ .id = id, .method = method.?, .params = params };
    };
    try failure(t, reply_id, INVALID_REQUEST, msg, gpa, reply);
    return null;
}

/// Appends the response line (with its `\n`) for a successful call.
pub fn result(
    t: *const Tree,
    id: ?Node,
    value: Node,
    gpa: Allocator,
    out: *std.ArrayList(u8),
) Allocator.Error!void {
    assert(id == null or id.? < t.len());
    assert(value < t.len());
    const before = out.items.len;
    try head(t, "id", id, gpa, out);
    try out.appendSlice(gpa, ",\"result\":");
    try write_.write(t, value, gpa, out);
    try out.appendSlice(gpa, "}\n");
    assert(std.mem.count(u8, out.items[before..], "\n") == 1);
}

/// Appends the response line (with its `\n`) for a failed call; `id` null writes `null`.
pub fn failure(
    t: *const Tree,
    id: ?Node,
    code: i32,
    message: []const u8,
    gpa: Allocator,
    out: *std.ArrayList(u8),
) Allocator.Error!void {
    assert(code != 0);
    const before = out.items.len;
    try head(t, "id", id, gpa, out);
    var buf: [write_.number_max]u8 = undefined;
    try out.appendSlice(gpa, ",\"error\":{\"code\":");
    try out.appendSlice(gpa, write_.number(&buf, @floatFromInt(code)));
    try out.appendSlice(gpa, ",\"message\":");
    try write_.writeStr(message, gpa, out);
    try out.appendSlice(gpa, "}}\n");
    assert(std.mem.count(u8, out.items[before..], "\n") == 1);
}

/// Appends a server notification line (with its `\n`): `method` with `params`, no id.
pub fn notification(
    t: *const Tree,
    method: []const u8,
    params: Node,
    gpa: Allocator,
    out: *std.ArrayList(u8),
) Allocator.Error!void {
    assert(method.len > 0);
    const before = out.items.len;
    try out.appendSlice(gpa, "{\"jsonrpc\":\"2.0\",\"method\":");
    try write_.writeStr(method, gpa, out);
    try out.appendSlice(gpa, ",\"params\":");
    try write_.write(t, params, gpa, out);
    try out.appendSlice(gpa, "}\n");
    assert(std.mem.count(u8, out.items[before..], "\n") == 1);
}

/// `{"jsonrpc":"2.0","<k>":<v>`; a null `v` is written as `null`.
fn head(t: *const Tree, k: []const u8, v: ?Node, gpa: Allocator, out: *std.ArrayList(u8)) !void {
    assert(v == null or v.? < t.len());
    assert(k.len > 0);
    try out.appendSlice(gpa, "{\"jsonrpc\":\"2.0\",");
    try write_.writeStr(k, gpa, out);
    try out.append(gpa, ':');
    if (v) |n| try write_.write(t, n, gpa, out) else try out.appendSlice(gpa, "null");
}

/// Reads the next `\n`-terminated line into `buf` (cleared first). A final line without
/// `\n` counts. `buf` never holds more than `LINE_MAX + 1` bytes.
pub fn readFrame(r: *std.Io.Reader, gpa: Allocator, buf: *std.ArrayList(u8)) !Frame {
    buf.clearRetainingCapacity();
    var any = false;
    var too_long = false;
    // Each pass consumes a non-empty chunk or ends: bounded by the input.
    while (true) {
        const chunk = r.peekGreedy(1) catch |e| switch (e) {
            error.EndOfStream => break,
            error.ReadFailed => return error.ReadFailed,
        };
        assert(chunk.len > 0);
        any = true;
        const nl = std.mem.indexOfScalar(u8, chunk, '\n');
        const take = if (nl) |i| i + 1 else chunk.len;
        if (!too_long and buf.items.len + take > LINE_MAX + 1) {
            too_long = true;
            buf.clearRetainingCapacity();
        }
        if (!too_long) try buf.appendSlice(gpa, chunk[0..take]);
        r.toss(take);
        if (nl != null) break;
    }
    if (too_long) {
        buf.clearRetainingCapacity();
        return .too_long;
    }
    if (!any) return .end;
    if (buf.items.len > 0 and buf.items[buf.items.len - 1] == '\n') buf.items.len -= 1;
    // The chunk test allows one byte for the `\n`; an unterminated last line can use it.
    if (buf.items.len > LINE_MAX) {
        buf.clearRetainingCapacity();
        return .too_long;
    }
    if (buf.items.len > 0 and buf.items[buf.items.len - 1] == '\r') buf.items.len -= 1;
    assert(buf.items.len <= LINE_MAX);
    assert(std.mem.indexOfScalar(u8, buf.items, '\n') == null);
    return .line;
}
