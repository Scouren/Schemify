//! What a tool row shows of its result: the row's `ui` lines
//! (`tools.records`, a package's too) filled from the whole scrubbed result before the row's
//! text is cut, as `<target>\n<summary>\n<Markdown>` in at most `transcript.SHOW_MAX` bytes.
//!
//! The result, and a package's names for it, are untrusted: every byte goes through
//! `show_text.zig`, so it can be no Markdown structure, hidden character or node; a picture is
//! a `.png` of the project. A member the result lacks is empty, never an error. Cost: one JSON
//! parse of at most `INPUT_MAX` bytes and the members drawn; memory is the call's arena.
//! Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const json = @import("../../entity/json/json.zig");
const toolcenter = @import("../../entity/toolcenter/toolcenter.zig");
const entity = @import("../../entity/harness/harness.zig");
const call_mod = @import("../harness/tools/call.zig");
const Conversation = @import("thread.zig").Thread;
const show_text = @import("show_text.zig");

const Out = show_text.Out;
const Node = json.Node;
const Tree = json.Tree;
const Ui = toolcenter.row.Ui;
const transcript = entity.transcript;

/// Bytes of a result that are parsed; a longer one shows its text only (4 ms of a frame).
const INPUT_MAX = 256 << 10;
/// Bytes a body is built in.
const BUILD_MAX = 5 << 10;
/// Rows of one table or list: an open call's leaves fit a frame with the rest of the window.
const ROWS_MAX = 24;
/// Columns taken from a value that the row names none for.
const AUTO_COLUMNS = 8;
/// Array and object members drawn of a value the row says nothing about.
const AUTO_PARTS = 4;
const PARTS = " · ";

comptime {
    // A head line is at most SUM_MAX bytes.
    const heads = 2 * (toolcenter.row.SUM_MAX + show_text.MARK_MAX) + 2;
    assert(BUILD_MAX + heads <= transcript.SHOW_MAX);
    assert(toolcenter.row.COLUMNS_MAX <= 16);
}

/// Projects `content`, the result of row `i`'s call (no kit text in it: `job_rows.show`), into
/// what the row shows.
pub fn row(c: *Conversation, a: Allocator, i: u32, content: []const u8) Allocator.Error!void {
    assert(c.rows.kindOf(i) == .step);
    var tree: Tree = .empty;
    // Both texts' nodes at once: the parse then allocates a handful of times, not per row.
    const args = try parsed(&tree, a, c.rows.argsOf(i));
    const tool, const given = calledOf(&tree, c.rows.textOf(i), args);
    const t = call_mod.rowOf(c.h, tool);
    var whole = try uncut(c.h, a, content);
    if (whole.len > INPUT_MAX) whole = "";
    const bytes = try project(a, if (t) |x| x.ui else .{}, &tree, given, whole);
    try c.rows.setShow(c.gpa, i, bytes);
}

/// The tool and the arguments of a call: those `tools.call` names when it is one.
fn calledOf(tree: *const Tree, text: []const u8, args: ?Node) struct { []const u8, ?Node } {
    const n = args orelse return .{ text, null };
    if (!std.mem.eql(u8, text, "tools.call")) return .{ text, n };
    const name = tree.asStr(tree.get(n, "name") orelse return .{ text, n }) orelse "";
    if (name.len == 0) return .{ text, n };
    return .{ name, tree.get(n, "args") };
}

/// A result the door cut (`call.cap`) whole again, from the artifact it kept.
fn uncut(h: *const call_mod.Harness, a: Allocator, content: []const u8) Allocator.Error![]const u8 {
    const head = "{\"truncated\":true,";
    if (!std.mem.startsWith(u8, content, head)) return content;
    var tree: Tree = .empty;
    const n = try parsed(&tree, a, content) orelse return content;
    const id = tree.asStr(tree.get(n, "artifact") orelse return "") orelse return "";
    for (h.artifacts.items) |x| if (std.mem.eql(u8, &x.id, id)) return x.bytes;
    return "";
}

fn parsed(tree: *Tree, a: Allocator, given: []const u8) Allocator.Error!?Node {
    const text = std.mem.trim(u8, given, " \n");
    if (text.len == 0 or text.len > INPUT_MAX) return null;
    if (text[0] != '{' and text[0] != '[') return null; // an error's words, a log
    try tree.rows.ensureUnusedCapacity(a, text.len / 8);
    try tree.bytes.ensureUnusedCapacity(a, text.len);
    return switch (try json.parse(tree, a, text)) {
        .ok => |n| n,
        .err => null,
    };
}

/// `ui` filled from the call's `args` and its `result` text, in `a`; "" when nothing of it is.
pub fn project(
    a: Allocator,
    ui: Ui,
    tree: *Tree,
    args: ?Node,
    result: []const u8,
) Allocator.Error![]const u8 {
    const root = try parsed(tree, a, result) orelse return "";
    var p: Fill = .{ .t = tree, .root = root, .args = args };
    var head: [2 * (toolcenter.row.SUM_MAX + show_text.MARK_MAX) + 2]u8 = undefined;
    var target: Out = .{ .buf = head[0 .. toolcenter.row.SUM_MAX + show_text.MARK_MAX] };
    if (args) |n| if (ui.target.len > 0) p.plain(&target, tree.get(n, ui.target));
    var sum: Out = .{ .buf = head[toolcenter.row.SUM_MAX + show_text.MARK_MAX ..] };
    p.summary(&sum, ui.sum);
    const buf = try a.alloc(u8, BUILD_MAX);
    var body: Out = .{ .buf = buf };
    p.draw(&body, ui);
    if (target.len + sum.len + body.len == 0) return "";
    const text = try std.mem.concat(a, u8, &.{
        target.written(), "\n", sum.written(), "\n", std.mem.trimEnd(u8, body.written(), "\n"),
    });
    assert(transcript.showable(text));
    return text;
}

/// One call's value and arguments, drawn.
const Fill = struct {
    t: *const Tree,
    root: Node,
    args: ?Node,

    /// The value at `path`; null when there is none (a JSON null is none).
    fn at(p: *const Fill, path: []const u8) ?Node {
        if (std.mem.eql(u8, path, ".")) return p.root;
        const given = "args.";
        if (!std.mem.startsWith(u8, path, given)) return p.under(p.root, path);
        return p.under(p.args orelse return null, path[given.len..]);
    }

    fn under(p: *const Fill, from: Node, path: []const u8) ?Node {
        var n = from;
        // A member's own name may hold dots (`layout.check`): the whole first.
        if (p.t.get(n, path)) |x| return if (p.t.tagOf(x) == .null) null else x;
        var it = std.mem.splitScalar(u8, path, '.');
        while (it.next()) |name| n = p.member(n, name) orelse return null;
        return if (p.t.tagOf(n) == .null) null else n;
    }

    /// Member `name` of `n`; of an array its item of that number.
    fn member(p: *const Fill, n: Node, name: []const u8) ?Node {
        if (p.t.tagOf(n) != .arr) return p.t.get(n, name);
        const items = p.t.items(n);
        const i = std.fmt.parseInt(u32, name, 10) catch return null;
        return if (i < items.len) items[i] else null;
    }

    /// How many things `n` is, for `{f}` and `(s)`; null when it is no count.
    fn count(p: *const Fill, n: Node) ?usize {
        return switch (p.t.tagOf(n)) {
            .arr => p.t.items(n).len,
            .obj => p.t.pairs(n).len / 2,
            else => null,
        };
    }

    /// Whether `n` is something: true, not zero, not empty.
    fn some(p: *const Fill, n: Node) bool {
        return switch (p.t.tagOf(n)) {
            .null => false,
            .boolean => p.t.asBool(n).?,
            .num => p.t.asNum(n).? != 0,
            .str => p.t.asStr(n).?.len > 0,
            .arr, .obj => p.count(n).? > 0,
        };
    }

    fn plain(p: *const Fill, out: *Out, node: ?Node) void {
        const n = node orelse return;
        const s = p.t.asStr(n) orelse return p.cell(out, n, .label);
        out.text(s, .label, toolcenter.row.SUM_MAX);
    }

    /// The template's parts whose fields are there, joined.
    fn summary(p: *const Fill, out: *Out, template: []const u8) void {
        var it = std.mem.splitSequence(u8, template, PARTS);
        while (it.next()) |part| {
            const mark = out.mark();
            if (out.len > 0) out.put(PARTS);
            const from = out.len;
            if (!p.filled(out, part) or out.len == from) out.rewind(mark);
        }
        assert(std.mem.indexOfScalar(u8, out.written(), '\n') == null);
    }

    /// Writes one part; false when a field of it is missing or it does not hold.
    fn filled(p: *const Fill, out: *Out, part: []const u8) bool {
        assert(part.len <= toolcenter.row.SUM_MAX); // `records.zig` refuses a longer one
        var one = false;
        var rest = part;
        while (std.mem.indexOfScalar(u8, rest, '{')) |open| {
            p.words(out, rest[0..open], one);
            const end = std.mem.indexOfScalarPos(u8, rest, open, '}') orelse return false;
            const f = rest[open + 1 .. end];
            rest = rest[end + 1 ..];
            const k = std.mem.indexOfAny(u8, f, "?!") orelse f.len;
            const n = p.at(f[0..k]) orelse return false;
            if (k < f.len) {
                if (p.some(n) != (f[k] == '?')) return false;
                if (k + 1 < f.len) {
                    out.text(f[k + 1 ..], .label, out.buf.len);
                    continue;
                }
            }
            const before = out.len;
            if (p.count(n)) |c| out.number(@floatFromInt(c)) else p.plain(out, n);
            if (out.len == before) return false;
            one = std.mem.eql(u8, out.buf[before..out.len], "1");
        }
        p.words(out, rest, one);
        return !out.full;
    }

    /// A template's own words; `(s)` is a plural's.
    fn words(p: *const Fill, out: *Out, s: []const u8, one: bool) void {
        assert(p.root < p.t.rows.len);
        const cut = std.mem.cut(u8, s, "(s)") orelse return out.text(s, .label, out.buf.len);
        out.text(cut[0], .label, out.buf.len);
        if (!one) out.put("s");
        out.text(cut[1], .label, out.buf.len);
    }

    /// The Markdown of `ui.show`; what the value is, when the row says nothing or its path is
    /// empty.
    fn draw(p: *const Fill, out: *Out, ui: Ui) void {
        if (ui.show == .sum) return;
        if (ui.show != .none) if (p.at(ui.path)) |n| switch (ui.show) {
            .none, .sum => unreachable,
            .table => p.table(out, n, ui.columns),
            .kv => if (ui.columns.len > 0) p.members(out, n, ui.columns) else p.auto(out, n),
            .list => p.list(out, n, ui.columns),
            .code => p.code(out, n, "~~~\n"),
            .diff => p.code(out, n, "~~~diff\n"),
            .image => p.image(out, n),
            .progress => p.progress(out, n, ui.columns),
        };
        if (out.len == 0) p.auto(out, p.root);
    }

    /// `n` by its shape: its plain members, then its first lists, tables and groups.
    fn auto(p: *const Fill, out: *Out, n: Node) void {
        assert(out.len == 0);
        if (p.t.tagOf(n) != .obj) return if (p.count(n) != null) p.table(out, n, "");
        p.members(out, n, "");
        const pairs = p.t.pairs(n);
        var parts: usize = 0;
        var i: usize = 0;
        while (i < pairs.len and parts < AUTO_PARTS) : (i += 2) {
            if ((p.count(pairs[i + 1]) orelse 0) == 0) continue;
            const mark = out.mark();
            p.heading(out, p.t.asStr(pairs[i]).?);
            const before = out.len;
            if (p.t.tagOf(pairs[i + 1]) == .obj) {
                p.members(out, pairs[i + 1], "");
            } else p.table(out, pairs[i + 1], "");
            if (out.len == before) out.rewind(mark) else parts += 1;
        }
    }

    fn heading(p: *const Fill, out: *Out, name: []const u8) void {
        assert(p.root < p.t.rows.len);
        if (out.len > 0) out.put("\n");
        out.put("**");
        out.text(name, .name, show_text.NAME_MAX);
        out.put("**\n\n");
    }

    /// Two columns, a member a row: the `columns` that are there, else the plain members.
    fn members(p: *const Fill, out: *Out, n: Node, columns: []const u8) void {
        const pairs = p.t.pairs(n);
        assert(pairs.len % 2 == 0);
        var it = std.mem.tokenizeScalar(u8, columns, ' ');
        var k: usize = 0;
        for (0..ROWS_MAX) |_| {
            var name: []const u8 = undefined;
            var value: ?Node = null;
            if (columns.len > 0) {
                name = it.next() orelse break;
                value = p.under(n, name);
            } else {
                if (k >= pairs.len) break;
                name = p.t.asStr(pairs[k]).?;
                if (p.count(pairs[k + 1]) == null) value = pairs[k + 1];
                k += 2;
            }
            const v = value orelse continue;
            const mark = out.mark();
            out.put("| ");
            out.text(name, .name, show_text.NAME_MAX);
            out.put(" | ");
            const before = out.len;
            p.cell(out, v, .cell);
            const empty = out.len == before;
            out.put(" |\n");
            if (empty or out.full) out.rewind(mark);
        }
    }

    /// A table of array `n`, a row an item; an array of plain values is a list, an object its
    /// members. A column empty in every row drawn is left out.
    fn table(p: *const Fill, out: *Out, n: Node, columns: []const u8) void {
        if (p.t.tagOf(n) == .obj) return p.members(out, n, columns);
        const items = p.t.items(n);
        if (items.len == 0) return;
        if (p.t.tagOf(items[0]) != .obj) return p.list(out, n, columns);
        const rows = items[0..@min(items.len, ROWS_MAX)];
        var names: [toolcenter.row.COLUMNS_MAX][]const u8 = undefined;
        const cols = p.filledColumns(rows, columns, &names);
        if (cols.len == 0) return;
        assert(cols.len <= toolcenter.row.COLUMNS_MAX);
        for (cols) |c| {
            out.put("| ");
            out.text(c, .name, show_text.NAME_MAX);
            out.put(" ");
        }
        out.put("|\n");
        for (cols) |_| out.put("|---");
        out.put("|\n");
        for (rows, 0..) |r, k| {
            const mark = out.mark();
            for (cols) |c| {
                out.put("| ");
                if (p.under(r, c)) |v| p.cell(out, v, .cell);
                out.put(" ");
            }
            out.put("|\n");
            if (!out.full) continue;
            out.rewind(mark);
            return out.more(items.len - k);
        }
        if (items.len > rows.len) out.more(items.len - rows.len);
    }

    /// The columns of `rows` with something in them: those `columns` names, else the members of
    /// the first row.
    fn filledColumns(
        p: *const Fill,
        rows: []const Node,
        columns: []const u8,
        names: *[toolcenter.row.COLUMNS_MAX][]const u8,
    ) []const []const u8 {
        assert(rows.len > 0);
        var n: usize = 0;
        var it = std.mem.tokenizeScalar(u8, columns, ' ');
        while (it.next()) |c| : (n += 1) names[n] = c;
        if (columns.len == 0) {
            const pairs = p.t.pairs(rows[0]);
            while (n < AUTO_COLUMNS and 2 * n < pairs.len) : (n += 1) {
                names[n] = p.t.asStr(pairs[2 * n]).?;
            }
        }
        var kept: usize = 0;
        for (names[0..n]) |c| {
            names[kept] = c;
            for (rows) |r| {
                const v = p.under(r, c) orelse continue;
                if (p.t.tagOf(v) == .str and p.t.asStr(v).?.len == 0) continue;
                if (p.count(v)) |k| if (k == 0) continue;
                kept += 1;
                break;
            }
        }
        assert(kept <= n);
        return names[0..kept];
    }

    /// An item a line. An object's `columns` are lists of their own, each under its name.
    fn list(p: *const Fill, out: *Out, n: Node, columns: []const u8) void {
        if (p.t.tagOf(n) != .obj) return p.lines(out, p.t.items(n), columns);
        var it = std.mem.tokenizeScalar(u8, columns, ' ');
        while (it.next()) |c| {
            const v = p.under(n, c) orelse continue;
            if (!p.some(v)) continue;
            const mark = out.mark();
            p.heading(out, c);
            const before = out.len;
            if (p.t.tagOf(v) == .arr) p.lines(out, p.t.items(v), "") else p.lines(out, &.{v}, "");
            if (out.len == before) out.rewind(mark);
        }
    }

    fn lines(p: *const Fill, out: *Out, items: []const Node, columns: []const u8) void {
        assert(out.len <= out.buf.len);
        for (items, 0..) |item, k| {
            if (k == ROWS_MAX) return out.more(items.len - k);
            const mark = out.mark();
            out.put("- ");
            const from = out.len;
            if (p.t.tagOf(item) == .obj and columns.len > 0) {
                var it = std.mem.tokenizeScalar(u8, columns, ' ');
                while (it.next()) |c| {
                    const v = p.under(item, c) orelse continue;
                    const part = out.mark();
                    if (out.len > from) out.put(PARTS);
                    const before = out.len;
                    p.cell(out, v, .cell);
                    if (out.len == before) out.rewind(part);
                }
            } else p.cell(out, item, .cell);
            const empty = out.len == from;
            out.put("\n");
            if (!empty and !out.full) continue;
            const full = out.full;
            out.rewind(mark);
            if (full) return out.more(items.len - k);
        }
    }

    /// Text as it is, in a fence; an array of texts a line each.
    fn code(p: *const Fill, out: *Out, n: Node, comptime open: []const u8) void {
        const items = if (p.t.tagOf(n) == .arr) p.t.items(n) else &[_]Node{n};
        const mark = out.mark();
        out.put(open);
        const from = out.len;
        for (items) |item| {
            const s = p.t.asStr(item) orelse continue;
            if (s.len == 0 or out.full) continue;
            out.code(s);
        }
        if (out.len == from) return out.rewind(mark);
        out.fence();
    }

    /// A picture of the project, by its path; another path is shown as text.
    fn image(p: *const Fill, out: *Out, n: Node) void {
        const path = p.t.asStr(n) orelse return;
        if (!show_text.picture(path)) return p.lines(out, &.{n}, "");
        const mark = out.mark();
        for ([_][]const u8{ "![picture](", path, ")\n" }) |s| out.put(s);
        if (out.full) out.rewind(mark);
    }

    /// A bar of the first column over the second, then the rest of them.
    fn progress(p: *const Fill, out: *Out, n: Node, columns: []const u8) void {
        var it = std.mem.tokenizeScalar(u8, columns, ' ');
        const done = p.numberAt(n, it.next().?) orelse return;
        const total = p.numberAt(n, it.next().?) orelse return;
        const part = if (total > 0) std.math.clamp(done / total, 0, 1) else 0;
        const full: usize = @intFromFloat(@floor(part * 20));
        assert(full <= 20);
        out.put("`[");
        for (0..20) |k| out.put(if (k < full) "#" else "-");
        out.put("]` ");
        out.number(done);
        out.put("/");
        out.number(total);
        while (it.next()) |c| {
            const x = p.numberAt(n, c) orelse continue;
            if (x == 0) continue;
            out.put(PARTS);
            out.number(x);
            out.put(" ");
            out.text(c, .name, show_text.NAME_MAX);
        }
        out.put("\n");
    }

    fn numberAt(p: *const Fill, n: Node, path: []const u8) ?f64 {
        const x = p.t.asNum(p.under(n, path) orelse return null) orelse return null;
        return if (std.math.isFinite(x)) x else null;
    }

    /// One value on one line: a container's plain members and those of its items, one level.
    fn cell(p: *const Fill, out: *Out, n: Node, mode: show_text.Mode) void {
        const from = out.len;
        if (p.count(n) == null) return p.scalar(out, n, mode);
        if (p.t.tagOf(n) == .obj) return p.joined(out, n, mode, true);
        for (p.t.items(n)) |item| {
            if (out.len - from > show_text.CELL_MAX) return out.put("…");
            const mark = out.mark();
            if (out.len > from) out.put(", ");
            const before = out.len;
            if (p.count(item) == null) {
                p.scalar(out, item, mode);
            } else p.joined(out, item, mode, false);
            if (out.len == before) out.rewind(mark);
        }
    }

    /// The plain values of container `n`, a space between; `named`: each with its name.
    fn joined(p: *const Fill, out: *Out, n: Node, mode: show_text.Mode, named: bool) void {
        assert(p.count(n) != null);
        const obj = p.t.tagOf(n) == .obj;
        const kids = if (obj) p.t.pairs(n) else p.t.items(n);
        const from = out.len;
        var i: usize = 0;
        while (i < kids.len) : (i += if (obj) 2 else 1) {
            const v = kids[if (obj) i + 1 else i];
            if (p.count(v) != null or out.len - from > show_text.CELL_MAX) continue;
            const mark = out.mark();
            if (out.len > from) out.put(" ");
            if (obj and named) {
                out.text(p.t.asStr(kids[i]).?, mode, show_text.NAME_MAX);
                out.put("=");
            }
            const before = out.len;
            p.scalar(out, v, mode);
            if (out.len == before) out.rewind(mark);
        }
    }

    fn scalar(p: *const Fill, out: *Out, n: Node, mode: show_text.Mode) void {
        switch (p.t.tagOf(n)) {
            .num => out.number(p.t.asNum(n).?),
            .boolean => out.put(if (p.t.asBool(n).?) "yes" else "no"),
            .str => out.text(p.t.asStr(n).?, mode, show_text.CELL_MAX),
            .null, .arr, .obj => {},
        }
    }
};
