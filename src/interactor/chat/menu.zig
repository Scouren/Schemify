//! The composer's `@` and `/` menu: what the word at the caret could name, as the person types. `@`
//! lists the project's files and folders, `/` the chat's commands, the loaded plugins and skills,
//! and what the agent program itself has (its skills and actions). Picking one writes it into the
//! draft; what a name means when it is sent is the harness's (`compose.zig`, `attach.zig`) and the
//! conversation's (`agent/thread.zig`). A draft that begins with `/skills ` lists the skills
//! themselves (`skills_menu.zig`).
//!
//! The view sends the draft's text, not its caret: the caret is where the draft just changed
//! (`caretOf`). Allocation failure is the only error; a directory that does not open is empty.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const harness = @import("../harness/harness.zig");
const editor = @import("../commands/editor.zig");
const presenter = @import("../../presenter/chat/chat.zig");
const Chat = @import("chat.zig").Chat;
const Editor = editor.Editor;

const skills_menu = @import("skills_menu.zig");
const models_menu = @import("models_menu.zig");
const offers = @import("offers.zig");
const agents = @import("../../entity/agent/agents.zig");
const compose = harness.compose;
pub const Choice = presenter.Choice;

/// Rows listed; the menu says how many more there are.
pub const SHOWN = 100;
/// Files and folders listed.
pub const FILES_MAX = 4096;
/// Folders deep they are looked for.
pub const DEPTH_MAX = 12;
/// Bytes of a plugin's line shown (a pane is about 60 characters wide).
pub const NOTE_MAX = 36;

/// The chat's own commands; they mean something only as a message's first word.
const COMMANDS = [_]Choice{
    .{ .label = "clear", .note = "New chat" },
    .{ .label = "compact", .note = "Summarize to make room" },
    .{ .label = "model", .note = "Pick the model by name" },
    .{ .label = "skills", .note = "Yours: on, off, new" },
    .{ .label = "help", .note = "What you can type" },
};

/// The menu's state: one row per chat.
pub const Menu = struct {
    /// Holds `files` and `words` of the open word.
    arena: std.heap.ArenaAllocator,
    open: bool = false,
    sort: compose.Sort = .file,
    /// The word's bytes in the draft, up to the caret.
    start: u32 = 0,
    end: u32 = 0,
    /// The word's start where Escape shut the menu: it stays shut while that word is typed.
    shut: ?u32 = null,
    hl: u32 = 0,
    n: u32 = 0,
    /// Names that fit the word and are not listed.
    more: u32 = 0,
    shown: [SHOWN]Choice = undefined,
    all: []const Choice = &.{},
    /// What it lists: what the word could name, the skills themselves, or the models.
    of: enum { words, skills, models } = .words,
    /// The models the agent program offers, lent.
    models: []const agents.Model = &.{},
    /// The program's own commands, lent.
    commands: []const agents.Command = &.{},

    /// A shut menu.
    pub fn init(gpa: Allocator) Menu {
        return .{ .arena = .init(gpa) };
    }

    /// Frees the listed names.
    pub fn deinit(m: *Menu) void {
        assert(m.n <= SHOWN);
        m.arena.deinit();
        m.* = undefined;
    }

    /// The rows to show.
    pub fn rows(m: *const Menu) []const Choice {
        assert(m.n <= SHOWN);
        assert(!m.open or m.hl < m.n);
        return if (m.open) m.shown[0..m.n] else &.{};
    }

    /// Shut: the next word opens it.
    pub fn close(m: *Menu) void {
        m.open = false;
        m.shut = null;
    }

    /// The person typed `text`, the caret at `caret`. Returns whether the rows changed.
    pub fn typed(m: *Menu, h: *const harness.Harness, text: []const u8, caret: usize) !bool {
        assert(caret <= text.len);
        const was = m.open and m.of == .words;
        if (skills_menu.wordOf(text, caret)) |word| return skills_menu.typed(m, h, word, caret);
        if (models_menu.wordOf(text, caret)) |word| return models_menu.typed(m, word, caret);
        m.of = .words;
        const t = compose.tokenAt(text, caret) orelse {
            defer m.close();
            return m.open;
        };
        if (m.shut) |s| if (s == t.start) return false;
        m.shut = null;
        if (!was or m.sort != t.sort or m.start != t.start) {
            _ = m.arena.reset(.retain_capacity);
            m.all = &.{};
            m.all = switch (t.sort) {
                .file => try files(h, m.arena.allocator()),
                .slash => try words(h, m.arena.allocator(), t.start == 0, m.commands),
            };
        }
        m.sort = t.sort;
        m.start = t.start;
        m.end = @intCast(caret);
        m.hl = 0;
        m.n, m.more = best(m.all, t.word, &m.shown);
        m.open = m.n > 0;
        return true;
    }

    /// The next or previous row, round the ends.
    pub fn step(m: *Menu, down: bool) void {
        if (!m.open) return;
        assert(m.n > 0);
        m.hl = (m.hl + @as(u32, if (down) 1 else m.n - 1)) % m.n;
    }

    /// Shut until another word is typed.
    pub fn dismiss(m: *Menu) void {
        if (m.open) m.shut = m.start;
        m.open = false;
    }

    /// `draft` with row `k` written over its word, in `a`; null when there is no such row.
    pub fn write(m: *const Menu, a: Allocator, text: []const u8, k: u32) !?[]const u8 {
        if (!m.open or k >= m.n or m.end > text.len) return null;
        assert(m.start < m.end);
        const name = m.shown[k].label;
        const mark: []const u8 = if (m.sort == .file) "@" else "/";
        const quote: []const u8 = if (m.sort == .file and
            std.mem.indexOfScalar(u8, name, ' ') != null) "\"" else "";
        const tail = text[m.end..];
        // One blank after the name: the draft's own, if it goes on with one.
        const blank: []const u8 = if (tail.len > 0 and std.ascii.isWhitespace(tail[0])) "" else " ";
        const head = text[0..m.start];
        return try std.mem.concat(a, u8, &.{ head, mark, quote, name, quote, blank, tail });
    }
};

/// The person typed: `text` is the draft now. The round button is another one once there is
/// something to send, and once there is nothing: only then is the pane presented again.
pub fn draft(c: *Chat, text: []const u8) !void {
    assert(text.len < 1 << 24);
    const caret = caretOf(c.pane.draft.items, text);
    const was = nothing(c.pane.draft.items);
    try c.pane.setDraft(c.gpa, text);
    c.menu.models = offers.of(c, c.conv.cfg.which);
    c.menu.commands = offers.commandsOf(c, c.conv.cfg.which);
    const other = try c.menu.typed(&c.h, c.pane.draft.items, caret);
    if (other or was != nothing(text)) c.key +%= 1;
    if (nothing(text)) c.conv.queue.place = 0; // a message taken out to be edited is given up
    assert(c.pane.draft.items.len == text.len);
}

fn nothing(text: []const u8) bool {
    return std.mem.trim(u8, text, " \t\r\n").len == 0;
}

/// `text` in the box, as the person types it, with the menu it opens.
pub fn write(c: *Chat, e: *Editor, text: []const u8) !void {
    try c.pane.setDraft(c.gpa, text);
    c.pane.sent +%= 1; // a new field, its caret at the end
    c.menu.close();
    c.menu.models = offers.of(c, c.conv.cfg.which);
    c.menu.commands = offers.commandsOf(c, c.conv.cfg.which);
    _ = try c.menu.typed(&c.h, text, text.len);
    try c.focusInput(e);
}

/// The composer's Add context (`agent.edit.at` a file or folder, `agent.edit.slash` an action):
/// `mark` after the draft, as the person types it, with the menu it opens.
pub fn begin(c: *Chat, e: *Editor, mark: u8) !void {
    assert(mark == '@' or mark == '/');
    const old = c.pane.draft.items;
    const gap = old.len > 0 and !std.ascii.isWhitespace(old[old.len - 1]);
    const text = try std.mem.concat(e.frame.allocator(), u8, &.{
        old, if (gap) " " else "", &.{mark},
    });
    return write(c, e, text);
}

/// The menu's rows and keys (`agent.pick.<m<k>|prev|next|pick|close>`). A row written into
/// the draft makes a new field, as a suggestion does; a chat command is sent at once.
pub fn pick(c: *Chat, e: *Editor, arg: []const u8) !void {
    assert(arg.len < 1 << 24);
    const m = &c.menu;
    c.key +%= 1;
    if (std.mem.eql(u8, arg, "prev") or std.mem.eql(u8, arg, "next")) {
        return m.step(arg[0] == 'n');
    }
    if (std.mem.eql(u8, arg, "close")) {
        m.dismiss();
        return c.focusInput(e);
    }
    const row = std.mem.startsWith(u8, arg, "m");
    if (!row and !std.mem.eql(u8, arg, "pick")) return;
    const k = if (row) std.fmt.parseInt(u32, arg[1..], 10) catch return else m.hl;
    switch (m.of) {
        .words => {},
        .skills => return skills_menu.pick(c, e, k),
        .models => return models_menu.pick(c, e, k),
    }
    const text = try m.write(e.frame.allocator(), c.pane.draft.items, k) orelse return;
    m.close();
    const word = std.mem.trim(u8, text, " ");
    const alone = std.mem.indexOfScalar(u8, word, ' ') == null;
    const lists = [_][]const u8{ "/skills", "/model" };
    const opens = for (lists) |x| {
        if (std.mem.eql(u8, word, x)) break true;
    } else false;
    if (alone and !opens and compose.parse(word) != .plain) return c.send(e, word);
    if (opens) return write(c, e, text);
    try c.pane.setDraft(c.gpa, text);
    c.pane.sent +%= 1;
    try c.focusInput(e);
    assert(m.rows().len == 0);
}

/// Where the caret is after an edit that made `new` of `old`: the end of what changed.
// ponytail: a repeated character beside the caret ("a|a" + "a") reads as typed at the run's
// end, and a caret moved without typing is not seen; the view's caret in `agent.draft` fixes both.
pub fn caretOf(old: []const u8, new: []const u8) usize {
    const least = @min(old.len, new.len);
    const head = std.mem.indexOfDiff(u8, old[0..least], new[0..least]) orelse least;
    var tail: usize = 0;
    while (tail < least - head and old[old.len - 1 - tail] == new[new.len - 1 - tail]) tail += 1;
    assert(head + tail <= new.len);
    return new.len - tail;
}

/// The chat's commands (`first`: the message's first word), the skills the person may call and
/// those that are none, with why, the loaded plugins, and (`first`) those of `theirs`, the
/// program's own, whose name none of these has.
fn words(
    h: *const harness.Harness,
    a: Allocator,
    first: bool,
    theirs: []const agents.Command,
) Allocator.Error![]const Choice {
    var out: std.ArrayList(Choice) = .empty;
    if (first) try out.appendSlice(a, &COMMANDS);
    const plugins = if (h.ports.plugins) |p| try p.list(p.ctx, a) else &.{};
    for (try harness.skills.list(h, a)) |s| {
        // A plugin of that name is what `/name` means (`attach.chips`).
        const hidden = for (plugins) |x| {
            if (std.mem.eql(u8, x.name, s.name)) break true;
        } else false;
        if (hidden or (s.bad.len == 0 and !s.called())) continue;
        assert(s.name.len > 0);
        const gap = if (s.hint.len > 0 and s.about.len > 0) " · " else "";
        // tidy: allow(allocation-in-loop) one note a skill, in the menu's arena
        const about = try std.mem.concat(a, u8, &.{ s.hint, gap, s.about });
        const whole = if (s.bad.len > 0) s.bad else about;
        const short = if (whole.len == 0) "Skill" else try noteOf(a, whole);
        const said = if (s.bad.len == 0 and !s.trusted) harness.skills.UNTRUSTED else short;
        try out.append(a, .{ .label = s.name, .note = said });
    }
    for (plugins) |x| {
        if (x.name.len == 0 or x.name.len > 64) continue;
        const line = std.mem.sliceTo(x.skill, '\n');
        // tidy: allow(allocation-in-loop) the names outlive the host's next load
        const said = try noteOf(a, if (line.len == 0) "Plugin" else line);
        try out.append(a, .{ .label = try a.dupe(u8, x.name), .note = said });
    }
    if (!first) return out.items;
    const ours = out.items.len;
    for (theirs) |x| {
        const had = for (out.items[0..ours]) |o| {
            if (std.mem.eql(u8, o.label, x.name)) break true;
        } else false;
        if (had or x.name.len == 0) continue;
        // tidy: allow(allocation-in-loop) a few dozen names, when the menu opens
        const said = try noteOf(a, std.mem.sliceTo(x.note, '\n'));
        // tidy: allow(allocation-in-loop) as above
        try out.append(a, .{ .label = try a.dupe(u8, x.name), .note = said });
    }
    return out.items;
}

/// `text` as a row's note, cut at a character.
pub fn noteOf(a: Allocator, text: []const u8) Allocator.Error![]const u8 {
    const note = harness.skills.clip(text, NOTE_MAX);
    return std.mem.concat(a, u8, &.{ note, if (note.len < text.len) "…" else "" });
}

/// The project's files and folders, project-relative, folders ending in `/`. Hidden ones are
/// left out (as `file.list` does), links are not followed, and a kit's are left out.
// ponytail: walked on the frame that types the `@`, up to FILES_MAX entries; a lent task, or
// the Explorer's index, when a project is larger.
fn files(h: *const harness.Harness, a: Allocator) Allocator.Error![]const Choice {
    const ctx = h.ports.ctx orelse return &.{};
    assert(std.fs.path.isAbsolute(h.ports.root));
    var out: std.ArrayList(Choice) = .empty;
    const Dir = struct { rel: []const u8, depth: u8 };
    var dirs: std.ArrayList(Dir) = .empty;
    try dirs.append(a, .{ .rel = "", .depth = 0 });
    // Breadth first: at the cap, what is near the root is what is listed.
    var next: usize = 0;
    while (next < dirs.items.len and out.items.len < FILES_MAX) : (next += 1) {
        const d = dirs.items[next];
        const path = try std.fs.path.join(a, &.{ h.ports.root, d.rel });
        var dir = std.Io.Dir.cwd().openDir(ctx.io, path, .{ .iterate = true }) catch continue;
        defer dir.close(ctx.io);
        var it = dir.iterate();
        while (it.next(ctx.io) catch null) |e| {
            if (out.items.len == FILES_MAX) break;
            const folder = e.kind == .directory;
            if (e.name[0] == '.' or (!folder and e.kind != .file) or !plain(e.name)) continue;
            // tidy: allow(allocation-in-loop) one path an entry, in the menu's arena
            const rel = try std.mem.concat(a, u8, &.{ d.rel, e.name, if (folder) "/" else "" });
            if (folder and d.depth < DEPTH_MAX and !try refused(h, a, rel)) {
                try dirs.append(a, .{ .rel = rel, .depth = d.depth + 1 });
            } else if (folder) continue;
            try out.append(a, .{ .label = rel, .note = if (folder) "folder" else "" });
        }
    }
    assert(out.items.len <= FILES_MAX);
    std.mem.sort(Choice, out.items, {}, struct {
        fn less(_: void, x: Choice, y: Choice) bool {
            return before(rank(x.label, "").?, x.label, rank(y.label, "").?, y.label);
        }
    }.less);
    return out.items;
}

/// Whether the agent may not read folder `rel` (a kit's).
fn refused(h: *const harness.Harness, a: Allocator, rel: []const u8) Allocator.Error!bool {
    return switch (try harness.reads.resolve(h, a, std.mem.trimEnd(u8, rel, "/"))) {
        .ok => false,
        .err => true,
    };
}

/// A name the draft can hold and the model can be given: text, with no quote or control.
fn plain(name: []const u8) bool {
    for (name) |c| if (c < ' ' or c == 127 or c == '"') return false;
    return std.unicode.utf8ValidateSlice(name);
}

/// The best rows of `all` for `word`, best first, into `out`: how many, and how many more fit. With
/// no word yet, they keep the list's order; letters merely in order count only when nothing fits
/// better.
pub fn best(all: []const Choice, word: []const u8, out: *[SHOWN]Choice) struct { u32, u32 } {
    var ranks: [SHOWN]u32 = undefined;
    var n: u32 = 0;
    var fit: u32 = 0;
    var loose: u32 = 0;
    for (all) |c| {
        const r = rank(c.label, word) orelse continue;
        if (r < LETTERS) fit += 1 else loose += 1;
        var at = n;
        while (at > 0 and if (word.len == 0)
            r < ranks[at - 1]
        else
            before(r, c.label, ranks[at - 1], out[at - 1].label)) at -= 1;
        if (at == SHOWN) continue;
        var k = @min(n, SHOWN - 1);
        while (k > at) : (k -= 1) {
            out[k] = out[k - 1];
            ranks[k] = ranks[k - 1];
        }
        out[at] = c;
        ranks[at] = r;
        n = @min(n + 1, SHOWN);
    }
    while (n > 0 and ranks[0] < LETTERS and ranks[n - 1] == LETTERS) n -= 1;
    assert(n <= SHOWN);
    assert(n <= all.len);
    return .{ n, (if (fit > 0) fit else loose) - n };
}

/// The rank of a path that only has the word's letters, in order.
const LETTERS = 16;

fn before(r: u32, a: []const u8, s: u32, b: []const u8) bool {
    if (r != s) return r < s;
    if (a.len != b.len) return a.len < b.len;
    return std.mem.order(u8, a, b) == .lt;
}

/// How well `path` fits `word` (lower is better), null when it does not: its name starts with
/// it, the path does, the name holds it, the path does, or its letters in order. Any case.
fn rank(path: []const u8, word: []const u8) ?u32 {
    const trimmed = std.mem.trimEnd(u8, path, "/");
    const slash = std.mem.lastIndexOfScalar(u8, trimmed, '/');
    const name = trimmed[if (slash) |s| s + 1 else 0..];
    if (word.len == 0) return @intCast(@min(std.mem.countScalar(u8, trimmed, '/'), LETTERS - 1));
    if (std.ascii.startsWithIgnoreCase(name, word)) return 0;
    if (std.ascii.startsWithIgnoreCase(path, word)) return 1;
    if (std.ascii.findIgnoreCase(name, word) != null) return 2;
    if (std.ascii.findIgnoreCase(path, word) != null) return 3;
    var k: usize = 0;
    for (path) |c| {
        if (k < word.len and std.ascii.toLower(c) == std.ascii.toLower(word[k])) k += 1;
    }
    return if (k == word.len) LETTERS else null;
}

test "the caret is the end of what changed" {
    const t = std.testing;
    try t.expectEqual(@as(usize, 1), caretOf("", "@"));
    try t.expectEqual(@as(usize, 7), caretOf("size @ now", "size @a now"));
    try t.expectEqual(@as(usize, 6), caretOf("size @a now", "size @ now"));
    try t.expectEqual(@as(usize, 3), caretOf("aa", "aaa"));
    try t.expectEqual(@as(usize, 0), caretOf("abc", ""));
    try t.expectEqual(@as(usize, 3), caretOf("abc", "abc"));
}

test "the best rows: a name before its path, any case, letters in order, at most SHOWN" {
    const t = std.testing;
    const names = [_][]const u8{
        "lib/amp/readme.md", "lib/Amp.shcomp", "a/my_amp.va", "amp/", "a_x_mp", "bias.shcomp",
    };
    var all: [names.len]Choice = undefined;
    for (names, &all) |n, *c| c.* = .{ .label = n };
    var out: [SHOWN]Choice = undefined;
    try t.expectEqual(.{ 4, 0 }, best(&all, "amp", &out));
    const want = [_][]const u8{
        "amp/", "lib/Amp.shcomp", "a/my_amp.va", "lib/amp/readme.md",
    };
    for (want, out[0..4]) |w, g| try t.expectEqualStrings(w, g.label);
    try t.expectEqual(.{ 1, 0 }, best(&all, "axp", &out)); // nothing fits better
    try t.expectEqual(.{ COMMANDS.len, 0 }, best(&COMMANDS, "", &out));
    try t.expectEqualStrings("clear", out[0].label); // the list's order
    const many: [SHOWN + 7]Choice = @splat(.{ .label = "same" });
    try t.expectEqual(.{ SHOWN, 7 }, best(&many, "", &out));
    try t.expectEqual(.{ 0, 0 }, best(&all, "zzz", &out));
}

test "picking a row writes it over the word, quoted when it has a blank" {
    const t = std.testing;
    var m: Menu = .init(t.allocator);
    defer m.deinit();
    m.open = true;
    m.start = 5;
    m.end = 8;
    m.n = 2;
    m.shown[0] = .{ .label = "amp.shcomp" };
    m.shown[1] = .{ .label = "my amp.va" };
    const a = m.arena.allocator();
    try t.expectEqualStrings("size @amp.shcomp now", (try m.write(a, "size @am now", 0)).?);
    try t.expectEqualStrings("size @\"my amp.va\" ", (try m.write(a, "size @am", 1)).?);
    try t.expect(try m.write(a, "size @am", 2) == null);
    try t.expect(try m.write(a, "", 0) == null);
    m.step(false);
    try t.expectEqual(@as(u32, 1), m.hl);
    m.step(true);
    try t.expectEqual(@as(u32, 0), m.hl);
    m.dismiss();
    try t.expect(m.rows().len == 0 and m.shut.? == 5);
}
