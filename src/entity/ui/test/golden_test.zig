//! Goldens (tests/fixtures/ui/PROVENANCE): every `cases/*.ui` case run through the same driver as
//! the oracle and dumped in the same text form, byte for byte; and `window`/`spacer` against
//! `spacer.golden`.
//!
//! A case file is parts headed by `%% <word> [args] [@file]`: `base`, `plugin <name>`,
//! `live <name>` (a live parse, the last plugin), `patch` (the next live text: `patchLast`,
//! recomposing when refused) and `light`. `@default` (ui + keymap records), `@ui`,
//! `@keymap`, `@modern` take the part's text from `builtin/default-ui`.

const std = @import("std");
const assert = std.debug.assert;
const t = std.testing;
const ui = @import("../ui.zig");
const common = @import("common.zig");
const dump_mod = @import("dump.zig");

const Strings = ui.Strings;
const Sym = ui.Sym;
const Contribution = ui.Contribution;
const UiTables = ui.UiTables;
const Reject = ui.Reject;
const Writer = std.Io.Writer;
const gpa = t.allocator;

const CASES = [_][]const u8{
    "default",       "modern",       "modern_light", "layered_light",    "plugins",
    "keymap_layers", "compose_edge", "light_edge",   "panes_cap",        "live_patch",
    "live_patch2",   "malformed",    "line_endings", "no_final_newline", "empty",
};

test "every case matches the goldens" {
    for (CASES) |name| {
        var path: [128]u8 = undefined;
        const ui_path = try std.fmt.bufPrint(&path, "tests/fixtures/ui/cases/{s}.ui", .{name});
        const content = try common.read(gpa, ui_path);
        defer gpa.free(content);
        var aw: Writer.Allocating = .init(gpa);
        defer aw.deinit();
        try runCase(content, &aw.writer);
        var gpath: [128]u8 = undefined;
        const dir = "tests/fixtures/ui/cases/";
        const golden_path = try std.fmt.bufPrint(&gpath, dir ++ "{s}.golden", .{name});
        const golden = try common.read(gpa, golden_path);
        defer gpa.free(golden);
        if (!std.mem.eql(u8, golden, aw.written()) and
            try std.testing.environ.contains(gpa, "SCHEMIFY_BLESS"))
        {
            const data = aw.written();
            try std.Io.Dir.cwd().writeFile(t.io, .{ .sub_path = golden_path, .data = data });
            continue;
        }
        t.expectEqualStrings(golden, aw.written()) catch |e| {
            std.debug.print("case {s} differs from main\n", .{name});
            return e;
        };
    }
}

const Case = struct {
    strings: Strings = .{},
    base: ?Contribution = null,
    plugins: std.ArrayList(Contribution) = .empty,
    names: std.ArrayList(Sym) = .empty,
    /// The text came from the app's own files (`@keymap`, `@modern`).
    from: std.ArrayList(ui.From) = .empty,
    light: bool = false,
    tables: ?UiTables = null,
    live_last: ?Contribution = null,

    fn deinit(c: *Case) void {
        if (c.tables) |*tb| tb.deinit(gpa);
        if (c.live_last) |*l| l.deinit(gpa);
        if (c.base) |*b| b.deinit(gpa);
        for (c.plugins.items) |*p| p.deinit(gpa);
        c.plugins.deinit(gpa);
        c.names.deinit(gpa);
        c.from.deinit(gpa);
        c.strings.deinit(gpa);
    }

    fn compose(c: *Case) !void {
        var list: [64]ui.Plugin = undefined;
        assert(c.plugins.items.len <= list.len);
        for (c.plugins.items, c.names.items, c.from.items, 0..) |*p, n, from, i| {
            list[i] = .{ .name = n, .contribution = p, .from = from };
        }
        const plugins = list[0..c.plugins.items.len];
        const tb = try ui.compose(gpa, &c.strings, &c.base.?, plugins, c.light);
        if (c.tables) |*old| old.deinit(gpa);
        c.tables = tb;
    }
};

fn fileText(name: []const u8) ![]u8 {
    if (std.mem.eql(u8, name, "@default")) return common.defaultUi(gpa);
    if (std.mem.eql(u8, name, "@ui")) return common.read(gpa, common.UI_RECORDS);
    if (std.mem.eql(u8, name, "@keymap")) return common.read(gpa, common.KEYMAP_RECORDS);
    if (std.mem.eql(u8, name, "@modern")) return common.read(gpa, common.MODERN_RECORDS);
    std.debug.panic("unknown file {s}", .{name});
}

/// Runs one case file and writes its dump to `w`, as the oracle does.
fn runCase(content: []const u8, w: *Writer) !void {
    var c: Case = .{};
    defer c.deinit();
    var parts = Parts{ .content = content };
    while (parts.next()) |part| {
        var words = std.mem.splitScalar(u8, part.head, ' ');
        const word = words.first();
        const last = lastWord(part.head);
        const from_file = last[0] == '@';
        const text = if (from_file) try fileText(last) else try gpa.dupe(u8, part.text);
        defer gpa.free(text);
        try w.print("== {s}\n", .{part.head});
        if (std.mem.eql(u8, word, "light")) {
            c.light = true;
        } else if (std.mem.eql(u8, word, "patch")) {
            try patch(&c, text, w);
        } else {
            try contribution(&c, word, words.next() orelse "", text, from_file, w);
        }
    }
    if (c.tables == null) {
        try c.compose();
        try w.print("== compose light={}\n", .{c.light});
        try dump_mod.tables(w, &c.strings, &c.tables.?);
    }
}

fn contribution(
    c: *Case,
    word: []const u8,
    name: []const u8,
    text: []const u8,
    from_file: bool,
    w: *Writer,
) !void {
    const is_live = std.mem.eql(u8, word, "live");
    var con: Contribution = .{};
    errdefer con.deinit(gpa);
    var rej: std.ArrayList(Reject) = .empty;
    defer rej.deinit(gpa);
    if (is_live) {
        try ui.records.parseLive(gpa, &c.strings, text, &con, &rej);
    } else {
        try ui.records.parse(gpa, &c.strings, text, &con, &rej);
    }
    try w.print("edits {d} rejects {d}\n", .{ con.edits.items.len, rej.items.len });
    try dump_mod.rejects(w, rej.items);
    if (!from_file) for (con.edits.items) |e| try dump_mod.edit(w, &c.strings, e);
    if (std.mem.eql(u8, word, "base")) {
        c.base = con;
        return;
    }
    assert(is_live or std.mem.eql(u8, word, "plugin"));
    try c.names.append(gpa, try c.strings.intern(gpa, name));
    try c.from.append(gpa, if (from_file) .app else .package);
    if (is_live) c.live_last = .{ .edits = try con.edits.clone(gpa) };
    try c.plugins.append(gpa, con);
}

fn patch(c: *Case, text: []const u8, w: *Writer) !void {
    var new: Contribution = .{};
    errdefer new.deinit(gpa);
    var rej: std.ArrayList(Reject) = .empty;
    defer rej.deinit(gpa);
    try ui.records.parseLive(gpa, &c.strings, text, &new, &rej);
    try dump_mod.rejects(w, rej.items);
    if (c.tables == null) try c.compose();
    const ok = ui.patchLast(&c.tables.?, &c.live_last.?, &new);
    try w.print("patch {}\n", .{ok});
    const last = &c.plugins.items[c.plugins.items.len - 1];
    last.deinit(gpa);
    last.* = .{ .edits = try new.edits.clone(gpa) };
    if (!ok) try c.compose();
    try dump_mod.tables(w, &c.strings, &c.tables.?);
    c.live_last.?.deinit(gpa);
    c.live_last = new;
}

fn lastWord(head: []const u8) []const u8 {
    const i = std.mem.lastIndexOfScalar(u8, head, ' ') orelse return head;
    return head[i + 1 ..];
}

/// The parts of a case file: a header line starting `%% ` at a line start, its text up to
/// the next header.
const Parts = struct {
    content: []const u8,
    at: usize = 0,

    const Part = struct { head: []const u8, text: []const u8 };

    fn next(p: *Parts) ?Part {
        if (p.at >= p.content.len) return null;
        assert(std.mem.startsWith(u8, p.content[p.at..], "%% "));
        const nl = std.mem.indexOfScalarPos(u8, p.content, p.at, '\n') orelse p.content.len;
        const head = p.content[p.at + 3 .. nl];
        var end = p.content.len;
        var i = nl;
        while (i < p.content.len) : (i += 1) {
            if (p.content[i] == '\n' and std.mem.startsWith(u8, p.content[i + 1 ..], "%% ")) {
                end = i + 1;
                break;
            }
        }
        const text = if (nl < end) p.content[nl + 1 .. end] else "";
        p.at = end;
        return .{ .head = head, .text = text };
    }
};

test "window and spacer match the golden" {
    const golden = try common.read(gpa, "tests/fixtures/ui/spacer.golden");
    defer gpa.free(golden);
    var at: usize = 0;
    var windows: usize = 0;
    var spacers: usize = 0;
    while (at < golden.len) {
        const nl = std.mem.indexOfScalarPos(u8, golden, at, '\n').?;
        const line = golden[at..nl];
        at = nl + 1;
        var it = std.mem.tokenizeScalar(u8, line, ' ');
        const word = it.next().?;
        if (std.mem.eql(u8, word, "window")) {
            const off = try std.fmt.parseFloat(f32, it.next().?);
            const pitch = try std.fmt.parseFloat(f32, it.next().?);
            const rows = try std.fmt.parseInt(u32, it.next().?, 10);
            const len = try std.fmt.parseInt(u32, it.next().?, 10);
            _ = it.next(); // ->
            const want = [2]u32{
                try std.fmt.parseInt(u32, it.next().?, 10),
                try std.fmt.parseInt(u32, it.next().?, 10),
            };
            try t.expectEqual(want, ui.records.window(off, pitch, rows, len));
            windows += 1;
        } else if (std.mem.eql(u8, word, "spacer")) {
            const px = try std.fmt.parseInt(u32, it.next().?, 10);
            const gap = try std.fmt.parseInt(u32, it.next().?, 10);
            const n = try std.fmt.parseInt(usize, it.next().?, 10);
            var text: std.ArrayList(u8) = .empty;
            defer text.deinit(gpa);
            try ui.records.spacer(gpa, &text, "list", "list.gap", px, gap);
            try t.expectEqualStrings(golden[at .. at + n], text.items);
            at += n;
            spacers += 1;
        } else return error.BadGolden;
    }
    try t.expectEqual(9, windows);
    try t.expectEqual(7, spacers);
}

test "composeSets is compose of the parsed sets, with each menu item's key" {
    const ui_text = try common.read(gpa, common.UI_RECORDS);
    defer gpa.free(ui_text);
    const keys = try common.read(gpa, common.KEYMAP_RECORDS);
    defer gpa.free(keys);
    const modern = try common.read(gpa, common.MODERN_RECORDS);
    defer gpa.free(modern);
    var s: Strings = .{};
    defer s.deinit(gpa);
    var rej: [3]std.ArrayList(Reject) = @splat(.empty);
    defer for (&rej) |*r| r.deinit(gpa);
    const sets = [_]ui.Set{
        .{ .name = "keymap", .body = keys, .from = .app },
        .{ .name = "modern", .body = modern, .from = .app },
    };
    const layers: ui.Layers = .{ .base = ui_text, .sets = &sets, .light = true };
    var tb = try ui.composeSets(gpa, &s, layers, &rej);
    defer tb.deinit(gpa);
    for (rej) |r| try t.expectEqual(0, r.items.len);
    const save = tb.nodes.find(s.find("file.save").?).?;
    try t.expectEqualStrings("Ctrl+S", s.get(tb.nodes.items(.accel)[save]));
    for (tb.nodes.items(.kind), tb.nodes.items(.accel)) |k, *key| {
        const mouse = std.mem.endsWith(u8, s.get(key.*), "click"); // no key: the records say it
        if ((k == .item or k == .button) and !mouse) key.* = .none;
    }
    var aw: Writer.Allocating = .init(gpa);
    defer aw.deinit();
    try aw.writer.writeAll("== compose light=true\n");
    try dump_mod.tables(&aw.writer, &s, &tb);
    const golden = try common.read(gpa, "tests/fixtures/ui/cases/layered_light.golden");
    defer gpa.free(golden);
    // From the owners on: the count of strings before them holds the keys' texts.
    const at = std.mem.indexOf(u8, golden, "== compose light=true\n").?;
    const from = std.mem.indexOfPos(u8, golden, at, "\nowners ").?;
    const mine = std.mem.indexOf(u8, aw.written(), "\nowners ").?;
    try t.expectEqualStrings(golden[from..], aw.written()[mine..]);
}

test "composeSets reports rejects per set and fails cleanly on allocation failure" {
    try t.checkAllAllocationFailures(gpa, struct {
        fn run(a: std.mem.Allocator) !void {
            var s: Strings = .{};
            defer s.deinit(a);
            var rej: [2]std.ArrayList(Reject) = @splat(.empty);
            defer for (&rej) |*r| r.deinit(a);
            const sets = [_]ui.Set{.{ .name = "p", .body = "node b item\n  parent w\nfrob\n" }};
            const layers: ui.Layers = .{ .base = "node w window\n", .sets = &sets };
            var tb = try ui.composeSets(a, &s, layers, &rej);
            defer tb.deinit(a);
            try t.expectEqual(0, rej[0].items.len);
            try t.expectEqual(3, rej[1].items[0].line);
            try t.expectEqual(2, tb.nodes.len());
        }
    }.run, .{});
}
