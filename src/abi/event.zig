//! Events: `Event` <-> the bytes the host passes to `schemify_on_event`. Wire: one line
//! `event <kind> <values…>` + LF; `io_done` and `rejected` then carry one NUL and a raw payload
//! (the text never holds NUL: `pushValue` escapes controls). A parsed event borrows the buffer;
//! parse never allocates, every failure is `error.Parse`. `state_changed` goes only to plugins with
//! a `state` projection.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const text = @import("text.zig");
const Code = @import("vocab.zig").Code;

/// A command the plugin contributed was invoked; `args` is raw values text.
pub const Command = struct { name: []const u8, args: []const u8 };
/// A document event's handle.
pub const Doc = struct { doc: u32 };
/// A document changed to `epoch`.
pub const DocChanged = struct { doc: u32, epoch: u32 };
/// A netlist in a plugin-claimed dialect was requested.
pub const NetlistRequest = struct { dialect: []const u8, bench: []const u8 };
/// A job in a plugin-claimed runner language should run.
pub const RunJob = struct { job: u32, lang: []const u8 };
/// A job finished.
pub const Job = struct { job: u32 };
/// An inverted I/O or `eval` request completed; `status < 0` is a negated code.
pub const IoDone = struct { handle: u32, status: i32, bytes: []const u8 };
/// A timer the plugin requested fired.
pub const Timer = struct { id: u32 };
/// A canvas pointer event for the plugin's tool.
pub const Pointer = struct { phase: []const u8, button: []const u8, x: i32, y: i32, mods: u32 };
/// An output record of this plugin was rejected; `record` is not necessarily UTF-8.
pub const Rejected = struct { code: Code, record: []const u8 };

/// One event; tag names are the wire kinds.
pub const Event = union(enum) {
    load,
    unload,
    command: Command,
    doc_opened: Doc,
    doc_closed: Doc,
    doc_changed: DocChanged,
    selection_changed,
    netlist_request: NetlistRequest,
    run_job: RunJob,
    run_done: Job,
    io_done: IoDone,
    timer: Timer,
    saved: Doc,
    state_changed,
    pointer: Pointer,
    rejected: Rejected,

    /// The wire kind (`load`, `command`, …).
    pub fn kindName(e: Event) []const u8 {
        return @tagName(e);
    }

    /// Appends the wire form to `out`; on `error.Parse` (an identifier that is not bare, or
    /// `args` that are not one line of values) `out` is left as it was.
    pub fn encode(e: *const Event, out: *std.ArrayList(u8), gpa: Allocator) error{
        Parse,
        OutOfMemory,
    }!void {
        const start = out.items.len;
        errdefer out.shrinkRetainingCapacity(start);
        try out.appendSlice(gpa, "event ");
        try out.appendSlice(gpa, e.kindName());
        const payload = try e.encodeFields(out, gpa);
        try out.append(gpa, '\n');
        assert(std.mem.indexOfScalar(u8, out.items[start..], 0) == null);
        if (payload) |p| {
            try out.append(gpa, 0);
            try out.appendSlice(gpa, p);
        }
        if (std.debug.runtime_safety) {
            const back = parse(out.items[start..]) catch return error.Parse;
            assert(std.meta.activeTag(back) == std.meta.activeTag(e.*));
        }
    }

    fn encodeFields(e: *const Event, out: *std.ArrayList(u8), gpa: Allocator) !?[]const u8 {
        assert(out.items.len >= "event ".len + e.kindName().len);
        switch (e.*) {
            .load, .unload, .selection_changed, .state_changed => {},
            .pointer => |p| {
                try pushIdent(out, gpa, p.phase);
                try pushIdent(out, gpa, p.button);
                try out.print(gpa, " {d} {d} {d}", .{ p.x, p.y, p.mods });
            },
            .command => |c| {
                try pushIdent(out, gpa, c.name);
                if (std.mem.indexOfAny(u8, c.args, "\n\r\x00") != null) return error.Parse;
                try text.lexAll(c.args);
                const args = std.mem.trim(u8, c.args, " \t");
                if (args.len > 0) {
                    try out.append(gpa, ' ');
                    try out.appendSlice(gpa, args);
                }
            },
            .doc_opened, .doc_closed, .saved => |d| try out.print(gpa, " {d}", .{d.doc}),
            .doc_changed => |d| try out.print(gpa, " {d} {d}", .{ d.doc, d.epoch }),
            .netlist_request => |n| {
                try pushIdent(out, gpa, n.dialect);
                try pushIdent(out, gpa, n.bench);
            },
            .run_job => |r| {
                try out.print(gpa, " {d}", .{r.job});
                try pushIdent(out, gpa, r.lang);
            },
            .run_done => |j| try out.print(gpa, " {d}", .{j.job}),
            .timer => |t| try out.print(gpa, " {d}", .{t.id}),
            .io_done => |io| {
                try out.print(gpa, " {d} {d}", .{ io.handle, io.status });
                return io.bytes;
            },
            .rejected => |r| {
                try out.append(gpa, ' ');
                try out.appendSlice(gpa, r.code.wireName());
                return r.record;
            },
        }
        return null;
    }

    /// Parses the wire form `encode` writes. Borrows `buf`.
    pub fn parse(buf: []const u8) error{Parse}!Event {
        const nul = std.mem.indexOfScalar(u8, buf, 0);
        const head = buf[0 .. nul orelse buf.len];
        const payload: ?[]const u8 = if (nul) |i| buf[i + 1 ..] else null;
        if (!std.unicode.utf8ValidateSlice(head)) return error.Parse;
        const line = if (std.mem.endsWith(u8, head, "\n")) head[0 .. head.len - 1] else head;
        if (std.mem.indexOfAny(u8, line, "\n\r") != null) return error.Parse;
        const first = try text.splitWord(line);
        const second = try text.splitWord(first.rest);
        if (!std.mem.eql(u8, first.word, "event")) return error.Parse;
        const kind = std.meta.stringToEnum(std.meta.Tag(Event), second.word) orelse
            return error.Parse;
        const has_payload = kind == .io_done or kind == .rejected;
        if (has_payload != (payload != null)) return error.Parse;
        var v = text.values(second.rest);
        if (kind == .command) {
            const name = try v.needPlain();
            const args = v.restText();
            try text.lexAll(args);
            return .{ .command = .{ .name = name, .args = args } };
        }
        const e = try parseFields(kind, &v, payload);
        try v.end();
        assert(std.meta.activeTag(e) == kind);
        return e;
    }
};

fn parseFields(kind: std.meta.Tag(Event), v: *text.Values, payload: ?[]const u8) !Event {
    assert(kind != .command);
    return switch (kind) {
        .load => .load,
        .unload => .unload,
        .selection_changed => .selection_changed,
        .state_changed => .state_changed,
        .command => unreachable,
        .pointer => .{ .pointer = .{
            .phase = try v.needPlain(),
            .button = try v.needPlain(),
            .x = try v.needInt(i32),
            .y = try v.needInt(i32),
            .mods = try v.needInt(u32),
        } },
        .doc_opened => .{ .doc_opened = .{ .doc = try v.needInt(u32) } },
        .doc_closed => .{ .doc_closed = .{ .doc = try v.needInt(u32) } },
        .saved => .{ .saved = .{ .doc = try v.needInt(u32) } },
        .doc_changed => .{ .doc_changed = .{
            .doc = try v.needInt(u32),
            .epoch = try v.needInt(u32),
        } },
        .netlist_request => .{ .netlist_request = .{
            .dialect = try v.needPlain(),
            .bench = try v.needPlain(),
        } },
        .run_job => .{ .run_job = .{ .job = try v.needInt(u32), .lang = try v.needPlain() } },
        .run_done => .{ .run_done = .{ .job = try v.needInt(u32) } },
        .timer => .{ .timer = .{ .id = try v.needInt(u32) } },
        .io_done => .{ .io_done = .{
            .handle = try v.needInt(u32),
            .status = try v.needInt(i32),
            .bytes = payload.?,
        } },
        .rejected => .{ .rejected = .{
            .code = Code.fromName(try v.needPlain()) orelse return error.Parse,
            .record = payload.?,
        } },
    };
}

/// Appends ` <ident>`; an identifier must be a bare value.
fn pushIdent(out: *std.ArrayList(u8), gpa: Allocator, ident: []const u8) !void {
    assert(out.items.len > 0);
    if (!text.isBare(ident)) return error.Parse;
    try out.append(gpa, ' ');
    try out.appendSlice(gpa, ident);
    assert(std.mem.endsWith(u8, out.items, ident));
}
