//! A package's marketplace tab: the records of its page (`tab.records`, or what its module sends
//! as `contribute tab`) confined to that page and written as UI records the composer takes like
//! any other package's.
//!
//!     schemify 1 tab                       (a file's first line; a module leaves it out)
//!     style card
//!       bg @surface
//!       pad 12
//!     node box panel
//!       style card
//!     node go button
//!       parent box
//!       label "Pick it"
//!       command pick.ngspice
//!     slot ng program ngspice
//!       parent box
//!
//! What confines it:
//!   - Names are local. Every node and style name gets `ptab.<package>.` in front, and a parent
//!     must be a node of the same page, so a page cannot name a node outside itself. There is no
//!     `set` and no `remove`.
//!   - A command is the package's own: `pick.ngspice` reaches it as `pick` with `ngspice`. One that
//!     the app would resolve is refused, so a button cannot pass for the editor's.
//!   - A class is one the page declares, or one of the app's `tab-` classes (and `spacer`).
//!   - Markdown is inert (`inert.zig`): an image is one the package ships, or a note.
//!   - A slot is a panel that core fills (`Slot`); the page says only where it is.
//!
//! A body is taken whole or not at all: the refusal names the line. Pure; texts in the caller's
//! arena. Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const keymap = @import("../keymap/keymap.zig");
const run = @import("../run/run.zig");
const ui = @import("../ui/ui.zig");
const store = @import("store.zig");

const eql = std.mem.eql;

/// Line 1 of a `tab.records`.
pub const HEADER = "schemify 1 tab";
/// Line 2 of a page of the package's programs, which the app answers (`sheet.lua` makes it).
pub const PROGRAMS = "# programs";
/// Longest body, bytes.
pub const TEXT_MAX: usize = 256 << 10;
/// Most nodes of one body.
pub const NODES_MAX = 2048;
/// Most slots of one body.
pub const SLOTS_MAX = 64;
/// A tab's title: this many letters, digits and single spaces.
const TITLE_MIN = 2;
const TITLE_MAX = 24;
/// The tabs the app and its Racks have: no other package may use these titles.
pub const TITLES = [_][]const u8{ "Plugins", "Simulators", "Layout", "PDKs", "Themes" };
/// The app's node a page's own nodes are under.
pub const MOUNT = "dialog.store.page";
/// The prefix of every name a page declares (`ptab.<package>.`), of its commands too. Not `tab.`:
/// the editor's own tabs of files are `tab.0`, `tab.new`.
pub const PREFIX = "ptab.";
const ID_MAX = 64;

/// What a page may draw.
const KINDS = [_]ui.Kind{
    .panel,  .scroll,     .list,     .tree,     .label, .prose, .separator,
    .button, .text_input, .checkbox, .dropdown, .item,
};

/// The app's menu a `choose` slot may sit in, in place of the page.
pub const MENU = "menu.simulation";

/// What core draws where a page leaves room for it.
pub const Slot = struct {
    /// The panel it fills (`ptab.<package>.<name>`), or `MENU`.
    node: []const u8,
    kind: enum {
        /// One program's state, Install, path, host and check; `arg`: a program of the package.
        program,
        /// A few words: where that program is (installed, found, not here).
        state,
        /// Which program runs; `arg`: `simulator`, or `layout` (each layout check).
        choose,
        /// The form that adds one of the person's own; `arg`: `simulator` or `layout`.
        add,
    },
    arg: []const u8,
};

/// A confined body.
pub const Body = struct {
    /// UI records for the composer.
    text: []const u8,
    slots: []const Slot,
    /// The commands its nodes run, as the app names them (`ptab.<package>.pick`), each once.
    commands: []const []const u8,
    /// It lists the package's programs (`PROGRAMS`).
    programs: bool = false,
};

/// The body, or why it is refused (`line 3: ...`).
pub const Read = union(enum) { ok: Body, err: []const u8 };

/// Why `title` cannot be a tab's; null when it can. `shipped`: the app's own packages may use the
/// reserved ones.
pub fn titleRefusal(title: []const u8, shipped: bool) ?[]const u8 {
    comptime assert(TITLE_MIN < TITLE_MAX);
    if (title.len < TITLE_MIN or title.len > TITLE_MAX) {
        return "a tab's title is 2 to 24 characters";
    }
    var before: u8 = ' ';
    for (title) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != ' ') {
            return "a tab's title is letters, digits and spaces";
        }
        if (c == ' ' and before == ' ') return "a tab's title has single spaces, none at its ends";
        before = c;
    }
    if (before == ' ') return "a tab's title has single spaces, none at its ends";
    if (!shipped) for (TITLES) |t| if (std.ascii.eqlIgnoreCase(t, title)) {
        return "this tab's title is the editor's own";
    };
    return null;
}

/// Package `name` as its tab's names hold it: letters, digits, `_` and `-`, anything else as `-`.
pub fn keyOf(a: Allocator, name: []const u8) Allocator.Error![]const u8 {
    assert(name.len > 0);
    const key = try a.dupe(u8, name[0..@min(name.len, ID_MAX)]);
    for (key) |*c| if (!std.ascii.isAlphanumeric(c.*) and c.* != '_') {
        c.* = '-';
    };
    return key;
}

/// Confines `src` to the page of the package with key `key`. `images`: what its markdown may show,
/// each `url` the file's name in the package.
pub fn confine(
    a: Allocator,
    key: []const u8,
    src: []const u8,
    images: []const store.Media,
) Allocator.Error!Read {
    assert(key.len > 0);
    var w: Writer = .{ .a = a, .key = key, .images = images };
    // The values below borrow the text, and a module's is gone with its next page.
    const own = if (src.len <= TEXT_MAX) try a.dupe(u8, src) else src;
    w.all(own) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Refused => {
            assert(w.why.len > 0);
            return .{ .err = w.why };
        },
    };
    // The composer's own reader takes the result as it takes every package's records: what it
    // would drop is said here, by the line of the page.
    if (try composed(a, &w)) |why| return .{ .err = why };
    return .{ .ok = .{
        .text = w.out.items,
        .slots = w.slots.items,
        .commands = w.commands.items,
    } };
}

// ---- private ----

const Error = Allocator.Error || error{Refused};
const Record = enum { none, style, node, slot };

const Writer = struct {
    a: Allocator,
    key: []const u8,
    images: []const store.Media,
    out: std.ArrayList(u8) = .empty,
    /// The line of the page each written line comes from.
    from: std.ArrayList(u32) = .empty,
    slots: std.ArrayList(Slot) = .empty,
    commands: std.ArrayList([]const u8) = .empty,
    /// What the body declares, read first: a child may come before its parent.
    nodes: std.StringHashMapUnmanaged(void) = .empty,
    styles: std.StringHashMapUnmanaged(void) = .empty,
    line: usize = 0,
    why: []const u8 = "",
    /// The record the indented lines belong to, its kind, and whether it has a parent.
    in: Record = .none,
    kind: ui.Kind = .panel,
    placed: bool = true,
    /// Where the last slot's lines start, and whether it is the one in the menu.
    before: [2]usize = .{ 0, 0 },
    in_menu: bool = false,

    fn refuse(w: *Writer, comptime fmt: []const u8, args: anytype) Error {
        assert(w.why.len == 0);
        w.why = try std.fmt.allocPrint(w.a, "line {d}: " ++ fmt, .{w.line} ++ args);
        return error.Refused;
    }

    fn all(w: *Writer, src: []const u8) Error!void {
        if (src.len > TEXT_MAX) return w.refuse("the page is over 256 KiB", .{});
        if (!std.unicode.utf8ValidateSlice(src)) return w.refuse("the page is not UTF-8", .{});
        try w.declared(src);
        var n: usize = 0;
        var it = std.mem.splitScalar(u8, src, '\n');
        while (it.next()) |raw| {
            n += 1;
            w.line = n;
            const l = std.mem.trimEnd(u8, raw, "\r");
            const t = std.mem.trimStart(u8, l, " \t");
            const skip = t.len == 0 or t[0] == '#' or (w.line == 1 and eql(u8, l, HEADER));
            if (!skip) {
                const v = try run.simulator.values(w.a, t) orelse
                    return w.refuse("malformed value", .{});
                if (t.len == l.len) try w.record(v) else try w.attr(v);
            }
        }
        try w.mount();
        assert(w.slots.items.len <= SLOTS_MAX);
    }

    /// Reads the names the records declare.
    fn declared(w: *Writer, src: []const u8) Error!void {
        assert(w.nodes.count() == 0);
        var n: usize = 0;
        var it = std.mem.splitScalar(u8, src, '\n');
        while (it.next()) |raw| {
            n += 1;
            w.line = n;
            const l = std.mem.trimEnd(u8, raw, "\r");
            if (l.len == 0 or std.ascii.isWhitespace(l[0]) or l[0] == '#') continue;
            const v = try run.simulator.values(w.a, l) orelse
                return w.refuse("malformed value", .{});
            if (v.len < 2) continue;
            const node = eql(u8, v[0], "node") or eql(u8, v[0], "slot");
            if (!node and !eql(u8, v[0], "style")) continue;
            const name = v[1];
            if (!validId(name)) {
                return w.refuse("a name is letters, digits, `_`, `-` and single dots", .{});
            }
            const got = try (if (node) &w.nodes else &w.styles).getOrPut(w.a, name);
            if (node and got.found_existing) return w.refuse("two nodes named `{s}`", .{name});
            if (w.nodes.count() > NODES_MAX) return w.refuse("more than 2048 nodes", .{});
        }
    }

    /// A line of column 0.
    fn record(w: *Writer, v: []const []const u8) Error!void {
        assert(v.len > 0);
        try w.mount();
        w.in_menu = false;
        w.in = std.meta.stringToEnum(Record, v[0]) orelse .none;
        switch (w.in) {
            .none => return w.refuse("`{s}` is no record of a tab (style, node, slot)", .{v[0]}),
            .style => {
                if (v.len != 2) return w.refuse("expected `style <name>`", .{});
                try w.say("style " ++ PREFIX ++ "{s}.{s}", .{ w.key, v[1] });
            },
            .node => {
                if (v.len != 3) return w.refuse("expected `node <name> <kind>`", .{});
                const kind = ui.Kind.parse(v[2]) orelse
                    return w.refuse("unknown kind `{s}`", .{v[2]});
                if (std.mem.indexOfScalar(ui.Kind, &KINDS, kind) == null) {
                    return w.refuse("a tab draws no `{s}`", .{v[2]});
                }
                w.kind = kind;
                w.placed = false;
                try w.say("node " ++ PREFIX ++ "{s}.{s} {s}", .{ w.key, v[1], v[2] });
            },
            .slot => {
                if (v.len != 4) return w.refuse("expected `slot <name> <kind> <what>`", .{});
                if (w.slots.items.len == SLOTS_MAX) return w.refuse("more than 64 slots", .{});
                const id = try std.fmt.allocPrint(w.a, PREFIX ++ "{s}.{s}", .{ w.key, v[1] });
                try w.slots.append(w.a, .{
                    .node = id,
                    .kind = std.meta.stringToEnum(@FieldType(Slot, "kind"), v[2]) orelse
                        return w.refuse("a slot is program, state, choose or add", .{}),
                    .arg = v[3],
                });
                w.kind = .panel;
                w.placed = false;
                w.before = .{ w.out.items.len, w.from.items.len };
                try w.say("node {s} panel", .{id});
            },
        }
    }

    /// An indented line.
    fn attr(w: *Writer, v: []const []const u8) Error!void {
        assert(v.len > 0);
        if (w.in == .none) return w.refuse("an attribute outside a record", .{});
        if (v.len != 2) return w.refuse("expected `<attribute> <value>`", .{});
        const word = v[0];
        if (w.in == .style) {
            if (ui.StyleProp.parse(word) == null) {
                return w.refuse("`{s}` is no style property", .{word});
            }
            return w.put(word, v[1]);
        }
        if (w.in_menu) return w.refuse("the simulator menu has a parent and nothing else", .{});
        if (eql(u8, word, "parent") and w.in == .slot and eql(u8, v[1], MENU)) {
            const s = &w.slots.items[w.slots.items.len - 1];
            if (s.kind != .choose) return w.refuse("only a choose slot may be in that menu", .{});
            // Core draws this one whole: the page has no node there.
            w.out.shrinkRetainingCapacity(w.before[0]);
            w.from.shrinkRetainingCapacity(w.before[1]);
            s.node = MENU;
            w.in_menu = true;
            w.placed = true;
            return;
        }
        if (eql(u8, word, "parent")) {
            if (!w.nodes.contains(v[1])) return w.refuse("no node `{s}` in this tab", .{v[1]});
            w.placed = true;
            return w.put(word, try std.fmt.allocPrint(w.a, PREFIX ++ "{s}.{s}", .{ w.key, v[1] }));
        }
        if (eql(u8, word, "order")) return w.put(word, v[1]);
        const prop = ui.Prop.parse(word) orelse return w.refuse("`{s}` is no attribute", .{word});
        if (w.in == .slot and prop != .style) {
            return w.refuse("a slot has a parent, an order and a style", .{});
        }
        switch (prop) {
            .accel => return w.refuse("a tab has no keys", .{}),
            .style => {
                const own = w.styles.contains(v[1]);
                if (!own and !std.mem.startsWith(u8, v[1], "tab-") and !eql(u8, v[1], "spacer")) {
                    return w.refuse("no style `{s}` in this tab", .{v[1]});
                }
                const name = if (!own) v[1] else try std.fmt.allocPrint(
                    w.a,
                    PREFIX ++ "{s}.{s}",
                    .{ w.key, v[1] },
                );
                return w.put(word, name);
            },
            .command, .input => return w.put(word, try w.command(v[1])),
            .value => {
                if (w.kind != .prose) return w.put(word, v[1]);
                const got = try store.listed(w.a, v[1], "/", w.images);
                return w.put(word, got.text);
            },
            .label, .checked, .tooltip, .disabled, .icon => return w.put(word, v[1]),
        }
    }

    /// A node with no parent of its own is the page's.
    fn mount(w: *Writer) Error!void {
        if (w.placed) return;
        w.placed = true;
        try w.say("  parent {s}", .{MOUNT});
    }

    /// Writes one line.
    fn say(w: *Writer, comptime fmt: []const u8, args: anytype) Error!void {
        try w.out.print(w.a, fmt ++ "\n", args);
        try w.from.append(w.a, @intCast(w.line));
    }

    fn put(w: *Writer, word: []const u8, value: []const u8) Error!void {
        var quoted: std.ArrayList(u8) = try .initCapacity(w.a, value.len + 16);
        for (value) |c| switch (c) {
            '"', '\\' => try quoted.appendSlice(w.a, &.{ '\\', c }),
            '\n' => try quoted.appendSlice(w.a, "\\n"),
            '\t' => try quoted.appendSlice(w.a, "\\t"),
            else => {
                if (c < 0x20 or c == 0x7f) return w.refuse("a control character", .{});
                try quoted.append(w.a, c);
            },
        };
        try w.say("  {s} \"{s}\"", .{ word, quoted.items });
    }

    /// Local command `name` as the app knows it; its first words are kept once (`commands`).
    fn command(w: *Writer, name: []const u8) Error![]const u8 {
        assert(w.in == .node);
        if (!validId(name)) {
            return w.refuse("a command is letters, digits, `_`, `-` and one dot", .{});
        }
        if (std.mem.count(u8, name, ".") > 1) {
            return w.refuse("a command is `<name>` or `<name>.<word>`", .{});
        }
        const rows: keymap.commands.Commands = .{};
        const target, _ = rows.resolveArg(name);
        if (target == .core) return w.refuse("`{s}` is the editor's own command", .{name});
        const base = name[0 .. std.mem.indexOfScalar(u8, name, '.') orelse name.len];
        const full = try std.fmt.allocPrint(w.a, PREFIX ++ "{s}.{s}", .{ w.key, base });
        const known = for (w.commands.items) |c| {
            if (eql(u8, c, full)) break true;
        } else false;
        if (!known) try w.commands.append(w.a, full);
        return std.fmt.allocPrint(w.a, PREFIX ++ "{s}.{s}", .{ w.key, name });
    }
};

/// Whether `id` can be a local name: parts of letters, digits, `_` and `-` between single dots.
fn validId(id: []const u8) bool {
    if (id.len == 0 or id.len > ID_MAX) return false;
    var it = std.mem.splitScalar(u8, id, '.');
    while (it.next()) |part| {
        if (part.len == 0) return false;
        for (part) |c| if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-') return false;
    }
    return true;
}

/// What the UI reader rejects of the written records, or its guard refuses; null when nothing.
fn composed(a: Allocator, w: *const Writer) Allocator.Error!?[]const u8 {
    assert(w.from.items.len == std.mem.count(u8, w.out.items, "\n"));
    var strings: ui.Strings = .{};
    defer strings.deinit(a);
    var c: ui.Contribution = .{};
    defer c.deinit(a);
    var rejects: std.ArrayList(ui.Reject) = .empty;
    ui.records.parse(a, &strings, w.out.items, &c, &rejects) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.CapacityExceeded => return "the page is too large",
    };
    if (rejects.items.len > 0) {
        const r = rejects.items[0];
        const why = if (r.reason == .bad_value) "not a value of its property" else "not a record";
        return try std.fmt.allocPrint(a, "line {d}: {s}", .{ w.from.items[r.line - 1], why });
    }
    for (c.edits.items) |edit| if (ui.refusal(&strings, edit)) |r| {
        return r.text(&strings, try a.create([512]u8));
    };
    return null;
}
