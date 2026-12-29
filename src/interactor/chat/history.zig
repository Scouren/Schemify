//! Past conversations: each conversation with a message is one file,
//! `<root>/.schemify/tools/chat/<ms:015>.json` = `{v:1, title, rows:[{k,s,text,detail,show,t}]}`
//! (`show` what a call shows, `t` its start and end in ms, `c` cancelled; each optional), written
//! when a turn ends and at each of its steps, newest `LISTED` shown. The rows are the transcript;
//! what the conversation runs with is behind them (`picks.zig`). The agent program keeps its own
//! history, and goes on with it by its id.
//!
//! The files lie in the project, so they are input: a file that does not parse is refused
//! with a reason, and no row read back can wait for an answer (no Allow or Accept from disk).

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const json = @import("../../entity/json/json.zig");
const harness = @import("../harness/harness.zig");
const platform = @import("../platform/platform.zig");
const Chat = @import("chat.zig").Chat;

const Transcript = harness.transcript.Transcript;
const Kind = harness.transcript.Kind;
const State = harness.transcript.State;

/// Where the files are, under the project.
pub const DIR = ".schemify/tools/chat";
/// Conversations listed, the one used last first.
pub const LISTED = 50;
/// Bytes of a file read back (a longer one is refused).
pub const FILE_MAX = 16 << 20;
/// Bytes of a file the search reads (a longer one is found by its title).
const SEARCH_MAX = 512 << 10;
/// Digits of a file's name.
const DIGITS = 15;
const HEAD = "{\"v\":1,\"title\":";

/// One listed conversation: when it started (ms since the epoch, its file's name), when something
/// was last said in it, and its title.
pub const Past = struct { ms: u64, used: u64, title: []const u8 };

/// The file of conversation `ms`, in `a`.
pub fn pathOf(a: Allocator, root: []const u8, ms: u64) Allocator.Error![]const u8 {
    assert(std.fs.path.isAbsolute(root));
    return std.fmt.allocPrint(a, "{s}/" ++ DIR ++ "/{d:0>15}.json", .{ root, ms });
}

/// `t` as a file's bytes, in `a`.
pub fn encode(a: Allocator, t: *const Transcript) Allocator.Error![]const u8 {
    var e: Enc = .{};
    const text = try e.update(a, t, harness.transcript.title(t));
    return std.mem.concat(a, u8, &.{ text, END });
}

/// The file `bytes` with the title `name`, in `a`; null when they are no conversation's.
pub fn renamed(a: Allocator, bytes: []const u8, name: []const u8) Allocator.Error!?[]const u8 {
    const end = titleEnd(bytes) orelse return null;
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, HEAD);
    try json.writeStr(name, a, &out);
    try out.appendSlice(a, bytes[end..]);
    return out.items;
}

/// What ends a file, behind its rows.
pub const END = "]}\n";

/// A conversation's file as it was written last, but for `END`: a step writes again only from
/// the first row that changed, so keeping a long chat at each of its steps costs the step.
pub const Enc = struct {
    text: std.ArrayList(u8) = .empty,
    /// Where each row of `text` ends.
    ends: std.ArrayList(u32) = .empty,
    /// Where the rows begin: the head before them holds the title.
    head: usize = 0,
    epoch: u32 = 0,

    /// Frees what was written.
    pub fn deinit(e: *Enc, gpa: Allocator) void {
        e.text.deinit(gpa);
        e.ends.deinit(gpa);
        e.* = undefined;
    }

    /// Another conversation: nothing of it was written.
    pub fn clear(e: *Enc) void {
        e.text.clearRetainingCapacity();
        e.ends.clearRetainingCapacity();
        e.head = 0;
        e.epoch = 0;
    }

    /// The file of `t`, titled `title`, but for `END`, until the next call.
    pub fn update(
        e: *Enc,
        gpa: Allocator,
        t: *const Transcript,
        title: []const u8,
    ) Allocator.Error![]const u8 {
        assert(t.rows.len <= harness.transcript.ROWS_MAX + 1);
        errdefer e.clear();
        var head: std.ArrayList(u8) = .empty;
        defer head.deinit(gpa);
        try head.appendSlice(gpa, HEAD);
        try json.writeStr(title, gpa, &head);
        try head.appendSlice(gpa, ",\"rows\":[");
        const same = e.head > 0 and e.head == head.items.len and t.epoch >= e.epoch and
            std.mem.eql(u8, e.text.items[0..e.head], head.items);
        if (!same) {
            e.clear();
            try e.text.appendSlice(gpa, head.items);
            e.head = head.items.len;
        }
        const kept = @min(t.changedSince(e.epoch), e.ends.items.len, t.len());
        const from: u32 = if (same) @intCast(kept) else 0;
        e.text.shrinkRetainingCapacity(if (from > 0) e.ends.items[from - 1] else e.head);
        e.ends.shrinkRetainingCapacity(from);
        for (from..t.len()) |i| {
            if (i > 0) try e.text.append(gpa, ',');
            try row(gpa, &e.text, t, @intCast(i));
            assert(e.text.items.len <= std.math.maxInt(u32));
            try e.ends.append(gpa, @intCast(e.text.items.len));
        }
        e.epoch = t.epoch;
        assert(e.ends.items.len == t.len());
        return e.text.items;
    }
};

/// Appends row `i` of `t`.
fn row(gpa: Allocator, out: *std.ArrayList(u8), t: *const Transcript, i: u32) Allocator.Error!void {
    const s = t.rows.items(.state)[i];
    try out.print(gpa, "{{\"k\":\"{t}\",\"s\":\"{t}\",\"text\":", .{ t.kindOf(i), s });
    try json.writeStr(t.textOf(i), gpa, out);
    if (t.detailOf(i).len > 0) {
        try out.appendSlice(gpa, ",\"detail\":");
        try json.writeStr(t.detailOf(i), gpa, out);
    }
    const r = t.rows.get(i);
    if (r.show.len > 0) {
        try out.appendSlice(gpa, ",\"show\":");
        try json.writeStr(t.at(r.show), gpa, out);
    }
    if (r.start_ms > 0) try out.print(gpa, ",\"t\":[{d},{d}]", .{ r.start_ms, r.end_ms });
    if (r.cancelled) try out.appendSlice(gpa, ",\"c\":true");
    try out.append(gpa, '}');
    assert(out.items.len > 0);
}

/// Reads a file's `bytes` into the empty `t`. False when they are not a conversation (then
/// `t` is empty). A row still running when it was written did not finish: it failed.
pub fn decode(gpa: Allocator, bytes: []const u8, t: *Transcript) Allocator.Error!bool {
    assert(t.len() == 0);
    var tree: json.Tree = .empty;
    defer tree.deinit(gpa);
    const top = switch (try json.parse(&tree, gpa, bytes)) {
        .ok => |n| n,
        .err => return false,
    };
    if ((tree.asNum(tree.get(top, "v") orelse return false) orelse 0) != 1) return false;
    const rows = tree.get(top, "rows") orelse return false;
    for (tree.items(rows)) |r| {
        const kind = word(Kind, &tree, r, "k") orelse continue;
        const state = word(State, &tree, r, "s") orelse .ok;
        const text = str(&tree, r, "text");
        const settled: State = if (state == .running) .failed else state;
        const i = try t.push(gpa, kind, settled, text, str(&tree, r, "detail")) orelse continue;
        const at = if (tree.get(r, "t")) |n| tree.items(n) else &.{};
        if (at.len == 2) {
            t.rows.items(.start_ms)[i] = time(&tree, at[0]);
            t.rows.items(.end_ms)[i] = time(&tree, at[1]);
        }
        if (kind != .step) continue;
        const show = str(&tree, r, "show");
        if (harness.transcript.showable(show)) try t.setShow(gpa, i, show);
        const c = if (tree.get(r, "c")) |n| tree.asBool(n) orelse false else false;
        t.rows.items(.cancelled)[i] = c and settled == .failed;
    }
    return t.len() > 0;
}

/// Appends row `i` of `from` to `to`, with what it shows and when it ran.
pub fn copy(gpa: Allocator, to: *Transcript, from: *const Transcript, i: u32) Allocator.Error!void {
    assert(i < from.len());
    const r = from.rows.get(i);
    const k = try to.push(gpa, r.kind, r.state, from.at(r.text), from.at(r.detail)) orelse return;
    to.rows.items(.start_ms)[k] = r.start_ms;
    to.rows.items(.end_ms)[k] = r.end_ms;
    if (r.kind != .step) return;
    try to.setShow(gpa, k, from.at(r.show));
    to.rows.items(.cancelled)[k] = r.cancelled;
    assert(to.kindOf(k) == r.kind);
}

/// The project's conversations used last, in `a`. No directory: none.
pub fn list(io: std.Io, a: Allocator, root: []const u8) Allocator.Error![]const Past {
    assert(std.fs.path.isAbsolute(root));
    const dir_path = try std.fs.path.join(a, &.{ root, DIR });
    var d = std.Io.Dir.cwd().openDir(io, dir_path, .{ .iterate = true }) catch return &.{};
    defer d.close(io);
    var all: std.ArrayList(Past) = .empty;
    var it = d.iterate();
    while (it.next(io) catch null) |f| {
        if (f.kind != .file) continue;
        const ms = msOf(f.name) orelse continue;
        try all.append(a, .{ .ms = ms, .used = lastUse(io, d, f.name) orelse ms, .title = "" });
    }
    std.mem.sort(Past, all.items, {}, struct {
        fn before(_: void, x: Past, y: Past) bool {
            return if (x.used == y.used) x.ms > y.ms else x.used > y.used;
        }
    }.before);
    var out: std.ArrayList(Past) = .empty;
    for (all.items[0..@min(all.items.len, LISTED)]) |p| {
        var name: [DIGITS + 5]u8 = undefined;
        const n = std.fmt.bufPrint(&name, "{d:0>15}.json", .{p.ms}) catch continue;
        var head: [512]u8 = undefined;
        const got = d.readFile(io, n, &head) catch continue;
        const title = try titleIn(a, got) orelse continue;
        try out.append(a, .{ .ms = p.ms, .used = p.used, .title = title });
    }
    assert(out.items.len <= LISTED);
    return out.items;
}

/// When something was last said in the conversation in file `name` of `d`: the times of its last row
/// that has them, in the file's last bytes; null when they show none. (The file's own time is a
/// rename's or a draft's too.) No text of a row looks like that: its quotes are escaped.
fn lastUse(io: std.Io, d: std.Io.Dir, name: []const u8) ?u64 {
    const f = d.openFile(io, name, .{}) catch return null;
    defer f.close(io);
    var buf: [16 << 10]u8 = undefined;
    const size = f.length(io) catch return null;
    const tail = buf[0 .. f.readPositionalAll(io, &buf, size -| buf.len) catch return null];
    const key = ",\"t\":[";
    const at = (std.mem.lastIndexOf(u8, tail, key) orelse return null) + key.len;
    var it = std.mem.splitScalar(u8, std.mem.sliceTo(tail[at..], ']'), ',');
    var last: u64 = 0;
    while (it.next()) |x| last = @max(last, std.fmt.parseInt(u64, x, 10) catch 0);
    return if (last > 0) last else null;
}

/// A conversation's words for the search, in `a`: its title, and what was said if the file is
/// at most `SEARCH_MAX` bytes.
// ponytail: every listed file is read and decoded when the overlay opens (50 of them, on the
// frame); an index kept beside them when people have longer ones.
pub fn words(io: std.Io, a: Allocator, root: []const u8, p: Past) Allocator.Error![]const u8 {
    assert(p.ms > 0);
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, p.title);
    const limit: std.Io.Limit = .limited(SEARCH_MAX);
    const path = try pathOf(a, root, p.ms);
    const bytes = std.Io.Dir.cwd().readFileAlloc(io, path, a, limit) catch return out.items;
    var t: Transcript = .{};
    if (!try decode(a, bytes, &t)) return out.items;
    for (0..t.len()) |i| switch (t.kindOf(@intCast(i))) {
        .user, .text => try out.print(a, "\n{s}", .{t.textOf(@intCast(i))}),
        else => {},
    };
    return out.items;
}

/// Whether `text` holds every word of `query`, in any case and order.
pub fn matches(text: []const u8, query: []const u8) bool {
    var it = std.mem.tokenizeAny(u8, query, " \t");
    while (it.next()) |w| if (std.ascii.findIgnoreCase(text, w) == null) return false;
    return true;
}

/// Writes `t` as conversation `ms`, on the frame (the chat's own saves go through its writer);
/// null, or why it could not be.
pub fn save(
    io: std.Io,
    a: Allocator,
    root: []const u8,
    ms: u64,
    t: *const Transcript,
) Allocator.Error!?[]const u8 {
    assert(ms > 0);
    return platform.fs.writeAtomic(io, a, try pathOf(a, root, ms), try encode(a, t));
}

/// The conversation's file is queued: it is listed, as the disk will have it.
pub fn listed(c: *Chat, title: []const u8) !void {
    assert(c.file_ms > 0);
    c.key +%= 1;
    const a = c.past_arena.allocator();
    for (c.past, 0..) |p, i| if (p.ms == c.file_ms) {
        if (std.mem.eql(u8, p.title, title)) return;
        const past = try a.dupe(Past, c.past);
        past[i].title = try a.dupe(u8, title); // its first message was gone back to
        c.past = past;
        return;
    };
    const rest = c.past[0..@min(c.past.len, LISTED - 1)];
    const name = try a.dupe(u8, title);
    const head = [_]Past{.{ .ms = c.file_ms, .used = c.wallMs(), .title = name }};
    c.past = try std.mem.concat(a, Past, &.{ &head, rest });
    assert(c.past.len <= LISTED);
}

fn msOf(name: []const u8) ?u64 {
    if (name.len != DIGITS + 5 or !std.mem.endsWith(u8, name, ".json")) return null;
    for (name[0..DIGITS]) |c| if (!std.ascii.isDigit(c)) return null;
    return std.fmt.parseInt(u64, name[0..DIGITS], 10) catch null;
}

/// Where the title in a file's first bytes ends; null when they are not a conversation's.
fn titleEnd(head: []const u8) ?usize {
    if (!std.mem.startsWith(u8, head, HEAD ++ "\"")) return null;
    var end: usize = HEAD.len + 1;
    while (end < head.len and head[end] != '"') end += if (head[end] == '\\') 2 else 1;
    return if (end < head.len) end + 1 else null;
}

/// The title in a file's first bytes; null when they are not a conversation's.
pub fn titleIn(a: Allocator, head: []const u8) Allocator.Error!?[]const u8 {
    const end = titleEnd(head) orelse return null;
    var tree: json.Tree = .empty;
    return switch (try json.parse(&tree, a, head[HEAD.len..end])) {
        .ok => |n| tree.asStr(n),
        .err => null,
    };
}

fn str(tree: *const json.Tree, r: json.Node, key: []const u8) []const u8 {
    return tree.asStr(tree.get(r, key) orelse return "") orelse "";
}

/// A row's time of a file, Unix ms; 0 for what is none.
fn time(tree: *const json.Tree, n: json.Node) i64 {
    const x = tree.asNum(n) orelse return 0;
    return if (x >= 0 and x < 1e15) @intFromFloat(x) else 0;
}

fn word(comptime E: type, tree: *const json.Tree, r: json.Node, key: []const u8) ?E {
    return std.meta.stringToEnum(E, str(tree, r, key));
}

test "a conversation reads back as it was written, and nothing read back still waits" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var r: Transcript = .{};
    defer r.deinit(t.allocator);
    _ = try r.push(t.allocator, .user, .ok, "size \"M1\"\nnow", "");
    _ = try r.push(t.allocator, .step, .failed, "doc.read", "args: {}\n\nresult: µ");
    _ = try r.push(t.allocator, .ask, .running, "allow?", "");
    const bytes = try encode(a, &r);
    var back: Transcript = .{};
    defer back.deinit(t.allocator);
    try t.expect(try decode(t.allocator, bytes, &back));
    try t.expectEqual(@as(u32, 3), back.len());
    try t.expectEqualStrings("size \"M1\"\nnow", back.textOf(0));
    try t.expectEqualStrings("args: {}\n\nresult: µ", back.detailOf(1));
    try t.expectEqual(State.failed, back.rows.items(.state)[2]);
    try t.expectEqualStrings("size \"M1\"", (try titleIn(a, bytes)).?);
    const other = (try renamed(a, bytes, "The \"tail\"")).?;
    try t.expectEqualStrings("The \"tail\"", (try titleIn(a, other)).?);
    try t.expectEqualStrings(bytes, (try renamed(a, other, "size \"M1\"")).?); // but for its name
    try t.expect(try renamed(a, "{\"v\":2}", "x") == null);
    var bad: Transcript = .{};
    defer bad.deinit(t.allocator);
    for ([_][]const u8{ "", "{", "[]", "{\"v\":2,\"rows\":[]}", "{\"v\":1,\"rows\":7}" }) |x| {
        try t.expect(!try decode(t.allocator, x, &bad));
        try t.expectEqual(@as(u32, 0), bad.len());
    }
    try t.expectEqual(@as(?u64, 12), msOf("000000000000012.json"));
    try t.expectEqual(@as(?u64, null), msOf("../../../../etc.json"));
}

test "a call keeps what it shows and its times; a file from before has none, a bad one drops it" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var r: Transcript = .{};
    defer r.deinit(t.allocator);
    _ = try r.push(t.allocator, .step, .failed, "doc.read", "args: {}\n\nresult: x");
    try r.setShow(t.allocator, 0, "a.shcomp\n2 lines\n| a |\n");
    r.rows.items(.start_ms)[0] = 1796132609123;
    r.rows.items(.end_ms)[0] = 1796132609456;
    r.rows.items(.cancelled)[0] = true;
    _ = try r.push(t.allocator, .text, .ok, "Done.", "");
    r.rows.items(.start_ms)[1] = 1796132700000;
    const bytes = try encode(a, &r);
    var back: Transcript = .{};
    defer back.deinit(t.allocator);
    try t.expect(try decode(t.allocator, bytes, &back));
    try t.expectEqual(@as(i64, 1796132700000), back.rows.items(.start_ms)[1]); // its turn's time
    try t.expectEqualStrings("2 lines", back.showOf(0).sum);
    try t.expectEqualStrings("{}", back.argsOf(0));
    try t.expectEqual(@as(i64, 1796132609456), back.rows.items(.end_ms)[0]);
    try t.expect(back.rows.items(.cancelled)[0]);
    const head = "{\"v\":1,\"title\":\"x\",\"rows\":[{\"k\":\"step\",\"s\":\"ok\"," ++
        "\"text\":\"doc.read\",\"detail\":\"args: {}\"";
    for ([_][]const u8{
        "", // as they were written before
        ",\"show\":7,\"t\":[1],\"c\":1",
        ",\"show\":\"a\",\"t\":[\"a\",-1],\"c\":true",
        ",\"show\":\"a\\nb\\n\\u202e\",\"t\":[1e300,1e300]",
    }) |more| {
        var old: Transcript = .{};
        defer old.deinit(t.allocator);
        const text = try std.mem.concat(a, u8, &.{ head, more, "}]}" });
        try t.expect(try decode(t.allocator, text, &old));
        try t.expectEqualStrings("", old.showOf(0).sum);
        try t.expectEqual(@as(i64, 0), old.rows.items(.start_ms)[0]);
        try t.expect(!old.rows.items(.cancelled)[0]);
    }
}

test "a file written from the rows that changed is the file written whole" {
    const t = std.testing;
    const gpa = t.allocator;
    var r: std.Random.DefaultPrng = .init(t.random_seed);
    const rand = r.random();
    var rows: Transcript = .{};
    defer rows.deinit(gpa);
    var e: Enc = .{};
    defer e.deinit(gpa);
    for (0..400) |_| {
        for (0..rand.uintLessThan(usize, 4)) |_| switch (rand.uintLessThan(u8, 8)) {
            0, 1, 2 => {
                const kind = rand.enumValue(Kind);
                _ = try rows.push(gpa, kind, .ok, "a \"b\"", if (kind == .step) "args: {}" else "");
            },
            3, 4 => if (rows.len() > 0) {
                const i = rand.uintLessThan(u32, rows.len());
                try rows.patch(gpa, i, .failed, "patched", null);
            },
            5 => if (rows.len() > 0) try rows.grow(gpa, rows.len() - 1, "+"),
            6 => rows.truncate(rand.uintAtMost(u32, rows.len())),
            else => if (rand.uintLessThan(u8, 10) == 0) rows.clear(),
        };
        var arena: std.heap.ArenaAllocator = .init(gpa);
        defer arena.deinit();
        const whole = try encode(arena.allocator(), &rows);
        const got = try e.update(gpa, &rows, harness.transcript.title(&rows));
        try t.expectEqualStrings(whole[0 .. whole.len - END.len], got);
    }
}

test "a search is every word, in any case and order" {
    const t = std.testing;
    try t.expect(matches("Size the Tail\nM1 at 10 uA", "m1 tail"));
    try t.expect(matches("anything", "  "));
    try t.expect(!matches("Size the tail", "tail M2"));
}

test "a file cut short is no conversation; rows of the wrong type are skipped, not trusted" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var r: Transcript = .{};
    defer r.deinit(t.allocator);
    _ = try r.push(t.allocator, .user, .ok, "size \"M1\" µ", "");
    _ = try r.push(t.allocator, .step, .failed, "doc.read", "args: {}");
    const bytes = try encode(a, &r);
    // Without its closing newline the file is whole; any shorter prefix is not JSON.
    for (0..bytes.len - 1) |n| {
        var back: Transcript = .{};
        defer back.deinit(t.allocator);
        try t.expect(!try decode(t.allocator, bytes[0..n], &back));
        try t.expectEqual(@as(u32, 0), back.len());
    }
    for ([_][]const u8{ "{\"v\":1,\"rows\":[1]}", "{\"v\":1,\"rows\":[null,[],\"x\"]}" }) |x| {
        var back: Transcript = .{};
        defer back.deinit(t.allocator);
        try t.expect(!try decode(t.allocator, x, &back));
    }
    var mixed: Transcript = .{};
    defer mixed.deinit(t.allocator);
    const text = "{\"v\":1,\"rows\":[1,{\"k\":7,\"text\":\"a\"},{\"k\":\"bogus\"}," ++
        "{\"k\":\"user\",\"s\":3,\"text\":9}]}";
    try t.expect(try decode(t.allocator, text, &mixed));
    try t.expectEqual(@as(u32, 1), mixed.len());
    try t.expectEqual(Kind.user, mixed.kindOf(0));
    try t.expectEqual(State.ok, mixed.rows.items(.state)[0]);
    try t.expectEqualStrings("", mixed.textOf(0));
}
