//! Output records: one record chunk (as `text.chunks` cuts it) -> `Output` for the host, and the
//! `Out` builder that writes records `parse` reads back. Every parse failure is `error.Parse`. Head
//! values borrow the chunk unless they needed unescaping; bodies and unescaped values live in the
//! caller's arena.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const text = @import("text.zig");
const vocab = @import("vocab.zig");
const Kind = vocab.Kind;
const Level = vocab.Level;
const EditMode = vocab.EditMode;

/// `contribute <kind> [<scope>]` + body: replace this plugin's set (empty clears it).
pub const Contribute = struct { kind: Kind, scope: []const u8, body: []const u8 };
/// `edit <doc> <mode> <label>` + op lines (at least one).
pub const Edit = struct { doc: u32, mode: EditMode, label: []const u8, ops: []const u8 };
/// One `vary <var> <value>` override.
pub const Vary = struct { name: []const u8, value: []const u8 };
/// `run <bench> <config> <corner>` + `vary` attributes.
pub const Run = struct {
    bench: []const u8,
    config: []const u8,
    corner: []const u8,
    vary: []const Vary,
};
/// `timer <id> <ms>`.
pub const TimerRec = struct { id: u32, ms: u32 };
/// `log <level> <text>`.
pub const Log = struct { level: Level, text: []const u8 };
/// `state` + body: the plugin's projection over the session-state tables (ui records).
pub const State = struct { body: []const u8 };
/// `command <name> [<arg>]`; `arg` is empty when absent.
pub const CommandRec = struct { name: []const u8, arg: []const u8 };
/// `compare <doc> <label>` + the old file text (empty clears).
pub const Compare = struct { doc: u32, label: []const u8, old: []const u8 };
/// `text <title>` + body: a read-only text tab.
pub const TextRec = struct { title: []const u8, body: []const u8 };

/// One parsed output record.
pub const Output = union(enum) {
    contribute: Contribute,
    edit: Edit,
    run: Run,
    timer: TimerRec,
    log: Log,
    state: State,
    command: CommandRec,
    compare: Compare,
    text: TextRec,

    /// Parses one record chunk (valid UTF-8, checked by the caller).
    pub fn parse(arena: Allocator, chunk: []const u8) error{ Parse, OutOfMemory }!Output {
        assert(std.unicode.utf8ValidateSlice(chunk));
        const nl = std.mem.indexOfScalar(u8, chunk, '\n');
        var head = chunk[0 .. nl orelse chunk.len];
        const body = if (nl) |i| chunk[i + 1 ..] else "";
        if (std.mem.endsWith(u8, head, "\r")) head = head[0 .. head.len - 1];
        if (head.len > 0 and (head[0] == ' ' or head[0] == '\t')) return error.Parse;
        const split = try text.splitWord(head);
        var v = text.values(split.rest);
        const word = std.meta.stringToEnum(std.meta.Tag(Output), split.word) orelse
            return error.Parse;
        const out = try parseRecord(arena, word, &v, body);
        assert(std.meta.activeTag(out) == word);
        return out;
    }
};

fn parseRecord(
    a: Allocator,
    word: std.meta.Tag(Output),
    v: *text.Values,
    body: []const u8,
) !Output {
    assert(v.rest.len <= 1 << 30);
    assert(body.len <= 1 << 30);
    switch (word) {
        .contribute => {
            const kind = Kind.fromName(try v.needPlain()) orelse return error.Parse;
            const scope = if (kind.scoped()) (try v.need(a)).bytes else "";
            try v.end();
            const set = try verbatim(a, body);
            return .{ .contribute = .{ .kind = kind, .scope = scope, .body = set } };
        },
        .edit => {
            const doc = try v.needInt(u32);
            const mode = EditMode.fromName(try v.needPlain()) orelse return error.Parse;
            const label = (try v.need(a)).bytes;
            try v.end();
            const ops = try verbatim(a, body);
            if (text.trimRust(ops).len == 0) return error.Parse;
            return .{ .edit = .{ .doc = doc, .mode = mode, .label = label, .ops = ops } };
        },
        .run => return .{ .run = try parseRun(a, v, body) },
        .timer => {
            const id = try v.needInt(u32);
            const ms = try v.needInt(u32);
            try v.end();
            try noAttrs(body);
            return .{ .timer = .{ .id = id, .ms = ms } };
        },
        .log => {
            const level = Level.fromName(try v.needPlain()) orelse return error.Parse;
            const msg = (try v.need(a)).bytes;
            try v.end();
            try noAttrs(body);
            return .{ .log = .{ .level = level, .text = msg } };
        },
        .state => {
            try v.end();
            return .{ .state = .{ .body = try verbatim(a, body) } };
        },
        .command => {
            const name = try v.needPlain();
            if (!text.isBare(name)) return error.Parse;
            const arg = if (try v.next(a)) |value| value.bytes else "";
            try v.end();
            try noAttrs(body);
            return .{ .command = .{ .name = name, .arg = arg } };
        },
        .compare => {
            const doc = try v.needInt(u32);
            const label = (try v.need(a)).bytes;
            try v.end();
            return .{ .compare = .{ .doc = doc, .label = label, .old = try verbatim(a, body) } };
        },
        .text => {
            const title = (try v.need(a)).bytes;
            try v.end();
            if (title.len == 0) return error.Parse;
            return .{ .text = .{ .title = title, .body = try verbatim(a, body) } };
        },
    }
}

fn parseRun(a: Allocator, v: *text.Values, body: []const u8) !Run {
    const bench = (try v.need(a)).bytes;
    const config = (try v.need(a)).bytes;
    const corner = (try v.need(a)).bytes;
    try v.end();
    var vary: std.ArrayList(Vary) = .empty;
    var it = text.lines(body);
    while (it.next()) |line| switch (try text.bodyLine(line)) {
        .blank, .comment => {},
        .verbatim => return error.Parse,
        .attr => |attr| {
            if (!std.mem.eql(u8, attr.word, "vary")) return error.Parse;
            var pair = text.values(attr.values);
            const name = (try pair.need(a)).bytes;
            const value = (try pair.need(a)).bytes;
            try pair.end();
            try vary.append(a, .{ .name = name, .value = value });
        },
    };
    assert(vary.items.len <= body.len);
    return .{ .bench = bench, .config = config, .corner = corner, .vary = vary.items };
}

fn verbatim(a: Allocator, body: []const u8) ![]const u8 {
    var out: std.ArrayList(u8) = .empty;
    try text.verbatimBody(&out, a, body);
    assert(out.items.len <= body.len);
    return out.items;
}

/// A body with no attribute or verbatim line (blank and comment lines pass).
fn noAttrs(body: []const u8) error{Parse}!void {
    var it = text.lines(body);
    var n: usize = 0;
    while (it.next()) |line| : (n += 1) switch (try text.bodyLine(line)) {
        .blank, .comment => {},
        .attr, .verbatim => return error.Parse,
    };
    assert(n <= body.len);
}

/// Output builder: appends well-formed records to one buffer (tests and native callers).
pub const Out = struct {
    buf: std.ArrayList(u8) = .empty,

    /// Frees the buffer.
    pub fn deinit(o: *Out, gpa: Allocator) void {
        o.buf.deinit(gpa);
        o.* = undefined;
    }

    /// The records written so far.
    pub fn bytes(o: *const Out) []const u8 {
        return o.buf.items;
    }

    /// Replaces this plugin's set of unscoped `kind` with `body`.
    pub fn contribute(
        o: *Out,
        gpa: Allocator,
        kind: Kind,
        body: []const u8,
    ) error{OutOfMemory}!void {
        assert(!kind.scoped());
        try o.contribution(gpa, kind, null, body);
    }

    /// Replaces this plugin's set of scoped `kind` for `scope`.
    pub fn contributeScoped(
        o: *Out,
        gpa: Allocator,
        kind: Kind,
        scope: []const u8,
        body: []const u8,
    ) error{OutOfMemory}!void {
        assert(kind.scoped());
        try o.contribution(gpa, kind, scope, body);
    }

    /// `contribute(.ui, body)`.
    pub fn contributeUi(o: *Out, gpa: Allocator, body: []const u8) error{OutOfMemory}!void {
        try o.contribute(gpa, .ui, body);
    }

    /// `contribute(.commands, body)`.
    pub fn contributeCommands(o: *Out, gpa: Allocator, body: []const u8) error{OutOfMemory}!void {
        try o.contribute(gpa, .commands, body);
    }

    /// Requests an edit of `doc`; empty `ops` writes a record the host rejects.
    pub fn edit(
        o: *Out,
        gpa: Allocator,
        doc: u32,
        mode: EditMode,
        label: []const u8,
        ops: []const u8,
    ) error{OutOfMemory}!void {
        const start = o.buf.items.len;
        try o.buf.print(gpa, "edit {d} {s} ", .{ doc, mode.wireName() });
        try text.pushValue(&o.buf, gpa, label);
        try o.buf.append(gpa, '\n');
        try text.pushVerbatim(&o.buf, gpa, ops);
        assert(o.buf.items.len > start);
    }

    /// `edit(doc, .stage, label, ops)`.
    pub fn stage(
        o: *Out,
        gpa: Allocator,
        doc: u32,
        label: []const u8,
        ops: []const u8,
    ) error{OutOfMemory}!void {
        try o.edit(gpa, doc, .stage, label, ops);
    }

    /// Requests a simulation job; `vary` overrides variables in order.
    pub fn run(
        o: *Out,
        gpa: Allocator,
        bench: []const u8,
        config: []const u8,
        corner: []const u8,
        vary: []const Vary,
    ) error{OutOfMemory}!void {
        const start = o.buf.items.len;
        try o.buf.appendSlice(gpa, "run");
        for ([_][]const u8{ bench, config, corner }) |value| {
            try o.buf.append(gpa, ' ');
            try text.pushValue(&o.buf, gpa, value);
        }
        try o.buf.append(gpa, '\n');
        for (vary) |pair| {
            try o.buf.appendSlice(gpa, "  vary ");
            try text.pushValue(&o.buf, gpa, pair.name);
            try o.buf.append(gpa, ' ');
            try text.pushValue(&o.buf, gpa, pair.value);
            try o.buf.append(gpa, '\n');
        }
        assert(o.buf.items.len > start);
    }

    /// Requests `Event.timer{id}` after `ms` milliseconds.
    pub fn timer(o: *Out, gpa: Allocator, id: u32, ms: u32) error{OutOfMemory}!void {
        const start = o.buf.items.len;
        try o.buf.print(gpa, "timer {d} {d}\n", .{ id, ms });
        assert(o.buf.items.len > start);
    }

    /// Logs `msg` at `info`.
    pub fn log(o: *Out, gpa: Allocator, msg: []const u8) error{OutOfMemory}!void {
        try o.logAt(gpa, .info, msg);
    }

    /// Logs `msg` at `level`; any string is safe.
    pub fn logAt(o: *Out, gpa: Allocator, level: Level, msg: []const u8) error{OutOfMemory}!void {
        const start = o.buf.items.len;
        try o.buf.print(gpa, "log {s} ", .{level.wireName()});
        try text.pushValue(&o.buf, gpa, msg);
        try o.buf.append(gpa, '\n');
        assert(o.buf.items.len > start);
    }

    /// Writes a `state` projection (ui records; empty still subscribes to `state_changed`).
    pub fn state(o: *Out, gpa: Allocator, body: []const u8) error{OutOfMemory}!void {
        const start = o.buf.items.len;
        try o.buf.appendSlice(gpa, "state\n");
        try text.pushVerbatim(&o.buf, gpa, body);
        assert(o.buf.items.len > start);
    }

    /// Requests command `name` with `arg` (empty: none).
    pub fn command(
        o: *Out,
        gpa: Allocator,
        name: []const u8,
        arg: []const u8,
    ) error{OutOfMemory}!void {
        const start = o.buf.items.len;
        try o.buf.appendSlice(gpa, "command ");
        try text.pushValue(&o.buf, gpa, name);
        if (arg.len > 0) {
            try o.buf.append(gpa, ' ');
            try text.pushValue(&o.buf, gpa, arg);
        }
        try o.buf.append(gpa, '\n');
        assert(o.buf.items.len > start);
    }

    /// Shows the visual diff of `old` (a whole file text) against open document `doc`.
    pub fn compare(
        o: *Out,
        gpa: Allocator,
        doc: u32,
        label: []const u8,
        old: []const u8,
    ) error{OutOfMemory}!void {
        const start = o.buf.items.len;
        try o.buf.print(gpa, "compare {d} ", .{doc});
        try text.pushValue(&o.buf, gpa, label);
        try o.buf.append(gpa, '\n');
        try text.pushVerbatim(&o.buf, gpa, old);
        assert(o.buf.items.len > start);
    }

    /// Opens (or replaces) this plugin's read-only text tab `title`.
    pub fn textTab(
        o: *Out,
        gpa: Allocator,
        title: []const u8,
        body: []const u8,
    ) error{OutOfMemory}!void {
        const start = o.buf.items.len;
        try o.buf.appendSlice(gpa, "text ");
        try text.pushValue(&o.buf, gpa, title);
        try o.buf.append(gpa, '\n');
        try text.pushVerbatim(&o.buf, gpa, body);
        assert(o.buf.items.len > start);
    }

    fn contribution(
        o: *Out,
        gpa: Allocator,
        kind: Kind,
        scope: ?[]const u8,
        body: []const u8,
    ) !void {
        assert(kind.scoped() == (scope != null));
        const start = o.buf.items.len;
        try o.buf.print(gpa, "contribute {s}", .{kind.wireName()});
        if (scope) |s| {
            try o.buf.append(gpa, ' ');
            try text.pushValue(&o.buf, gpa, s);
        }
        try o.buf.append(gpa, '\n');
        try text.pushVerbatim(&o.buf, gpa, body);
        assert(o.buf.items.len > start);
    }
};
