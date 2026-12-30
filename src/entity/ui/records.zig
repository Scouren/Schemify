//! Parser for UI contributions written as line records: text in, a `Contribution` of edits plus the
//! rejected lines out. Also the virtualized-list helpers that write such records (`window`,
//! `spacer`).
//!
//! ```text
//! node <id> <kind>          # attrs: parent <id> | order <int> | <prop> <value>
//! set <id> <prop> <value>   # prop may also be `parent` or `order`
//! remove <id>
//! style <selector>          # attrs: <style-prop> <value> | <style-prop> @<token>
//! key <chord> <command|-> [when <context>]
//! color <token> <rrggbb[aa]>
//! size <token> <px>
//! pane <id> <title> dock <left|right|bottom> size <px>   # id: one word, no `.`
//! ```
//!
//! Each line is accepted or rejected on its own (`Reject` rows in line order); attributes of a
//! rejected record are `orphan_attr`. A local lexer, not `entity/format`'s: the subset has no
//! header, no verbatim lines, and its own control-character and escape rules. Lines split as Rust's
//! `str::lines` (LF, or CR LF).

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const keymap = @import("../keymap/keymap.zig");
const kinds = @import("kinds.zig");
const strings_mod = @import("strings.zig");
const tables = @import("tables.zig");

const Kind = kinds.Kind;
const Prop = kinds.Prop;
const StyleProp = kinds.StyleProp;
const Dock = kinds.Dock;
const Sym = strings_mod.Sym;
const Strings = strings_mod.Strings;
const Contribution = tables.Contribution;
const Edit = tables.Edit;
const Chord = keymap.Chord;
const When = keymap.When;

/// Allocation failure, or a full interner or contribution (`Contribution.CAPACITY` edits).
pub const Error = strings_mod.Error;

/// Why a line was rejected.
pub const RejectReason = enum(u8) {
    /// Unterminated quote, bad escape, a verbatim line, or a stray character.
    syntax,
    /// Record word is not `node`, `set`, `remove`, `style`, `key`, `color`, `size`, `pane`.
    unknown_record,
    /// `node` kind is not a `Kind`.
    unknown_kind,
    /// Attribute or `set` prop is not a `Prop` / `StyleProp` (or `parent`, `order`).
    unknown_prop,
    /// Value malformed for its prop (colour, length, integer, chord, context).
    bad_value,
    /// Wrong number of values.
    arity,
    /// Indented attribute with no accepted record above it.
    orphan_attr,
};

/// One rejected line; the rest of the contribution is still applied.
pub const Reject = struct { line: u32, reason: RejectReason };

/// Values of a line passed on to the record and attribute parsers (one past the largest
/// arity, `pane`'s seven).
const TOKENS_SEEN = 8;

const Bad = error{ Syntax, UnknownRecord, UnknownKind, UnknownProp, BadValue, Arity, OrphanAttr };

/// The record whose indented attributes follow.
const Context = union(enum) { none, node: Sym, style: Sym };

/// Where a parse interns the free text of `label`, `value`, `tooltip` and `accel`.
const Region = enum { permanent, live };

/// Parses contribution text into `out` (empty on entry), interning every string into
/// `strings` and appending one `Reject` per rejected line to `rejects`.
pub fn parse(
    gpa: Allocator,
    strings: *Strings,
    text: []const u8,
    out: *Contribution,
    rejects: *std.ArrayList(Reject),
) Error!void {
    const live_before = strings.liveLen();
    try parseInto(gpa, strings, .permanent, text, out, rejects);
    assert(strings.liveLen() == live_before); // a permanent parse leaves the live region
    assert(out.edits.items.len <= Contribution.CAPACITY);
}

/// Parses like `parse`, but interns the free text of `label`, `value`, `tooltip` and
/// `accel` into the live region as one generation: the previous call's handles for text
/// this one no longer uses die, so tables composed from the previous result must be
/// recomposed (or `patchLast`ed) before they are read again.
pub fn parseLive(
    gpa: Allocator,
    strings: *Strings,
    text: []const u8,
    out: *Contribution,
    rejects: *std.ArrayList(Reject),
) Error!void {
    const outs: *[1]Contribution = out;
    const rej: *[1]std.ArrayList(Reject) = rejects;
    try parseLiveParts(gpa, strings, &.{text}, outs, rej);
    assert(out.edits.items.len <= Contribution.CAPACITY);
}

/// `parseLive` of several texts as one live generation: part `i` into `outs[i]` and
/// `rejects[i]`. For a projection several owners write, checked apart, composed as one.
pub fn parseLiveParts(
    gpa: Allocator,
    strings: *Strings,
    parts: []const []const u8,
    outs: []Contribution,
    rejects: []std.ArrayList(Reject),
) Error!void {
    assert(outs.len == parts.len);
    assert(rejects.len == parts.len);
    strings.beginLive();
    defer strings.endLive(gpa);
    for (parts, outs, rejects) |text, *out, *rej| {
        try parseInto(gpa, strings, .live, text, out, rej);
    }
}

/// `parseLive` of `text` into the generation the last call made, which stays whole: for one
/// part of it written again while the others hold. Every new text is kept until the next
/// `parseLiveParts`, so a caller counts them (`Strings.liveLen`).
pub fn parseLiveMore(
    gpa: Allocator,
    strings: *Strings,
    text: []const u8,
    out: *Contribution,
    rejects: *std.ArrayList(Reject),
) Error!void {
    const live_before = strings.liveLen();
    try parseInto(gpa, strings, .live, text, out, rejects);
    assert(strings.liveLen() >= live_before);
}

/// The rows `[start, end)` a virtualized list lays out: `rows` rows `pitch` px apart, its
/// scroll pane `offset` px past the first row. The window is `len` rows starting `len / 8`
/// rows above the first visible one, rounded down to a multiple of 16 so a small scroll
/// leaves the window, and so the contribution text, unchanged. Asserts `pitch > 0`, `len > 0`.
pub fn window(offset: f32, pitch: f32, rows: u32, len: u32) [2]u32 {
    assert(pitch > 0);
    assert(len > 0);
    // Rust's `as u32`: NaN and negatives to 0, saturating above.
    const f = @max(offset, 0) / pitch;
    const visible: u32 = if (!(f < 4294967296.0)) std.math.maxInt(u32) else @intFromFloat(f);
    const first = @min(visible, rows);
    const start = ((first -| len / 8) / 16) * 16;
    const end = @min(start + len, rows);
    assert(start <= end);
    assert(end - start <= len);
    return .{ start, end };
}

/// Appends `px` of empty column to contribution text `t`: `panel` nodes `{id}.{k}` under
/// `parent`, each with its own `style` record (the id with `.` as `-`, then `-full` for the
/// full-height ones), at most `LENGTH_MAX` tall. With the parent's child `gap` after each
/// they span exactly `px`. Writes nothing for 0. Asserts `gap < LENGTH_MAX` and that the
/// last piece (`px % LENGTH_MAX`) is 0 or at least `gap`.
pub fn spacer(
    gpa: Allocator,
    t: *std.ArrayList(u8),
    parent: []const u8,
    id: []const u8,
    px: u32,
    gap: u32,
) Allocator.Error!void {
    const max = kinds.LENGTH_MAX;
    assert(gap < max);
    const before = t.items.len;
    const full = px / max;
    const rest = px % max;
    assert(rest == 0 or rest >= gap);
    if (full > 0) {
        try t.appendSlice(gpa, "style ");
        try appendDashed(gpa, t, id);
        try t.print(gpa, "-full\n  height {d}\n", .{max - gap});
    }
    // One full piece: the fixed words, a 10-digit index, the id twice and the parent.
    const piece = 48 + 2 * id.len + parent.len;
    try t.ensureUnusedCapacity(gpa, full * piece);
    for (0..full) |k| {
        const at = t.items.len;
        t.printAssumeCapacity("node {s}.{d} panel\n  parent {s}\n  style ", .{ id, k, parent });
        const dashed = t.items.len;
        t.appendSliceAssumeCapacity(id);
        std.mem.replaceScalar(u8, t.items[dashed..], '.', '-');
        t.appendSliceAssumeCapacity("-full\n");
        assert(t.items.len - at <= piece);
    }
    if (rest > 0) {
        try t.appendSlice(gpa, "style ");
        try appendDashed(gpa, t, id);
        try t.print(gpa, "\n  height {d}\nnode {s}.{d} panel\n  parent {s}\n  style ", .{
            rest - gap, id, full, parent,
        });
        try appendDashed(gpa, t, id);
        try t.append(gpa, '\n');
    }
    assert((t.items.len == before) == (px == 0));
}

fn appendDashed(gpa: Allocator, t: *std.ArrayList(u8), id: []const u8) Allocator.Error!void {
    const at = t.items.len;
    try t.appendSlice(gpa, id);
    std.mem.replaceScalar(u8, t.items[at..], '.', '-');
    assert(t.items.len == at + id.len);
}

/// One parse: the shared state of the record and attribute parsers.
const Parser = struct {
    gpa: Allocator,
    strings: *Strings,
    region: Region,
    out: *Contribution,

    fn push(p: *Parser, edit: Edit) Error!void {
        if (p.out.edits.items.len >= Contribution.CAPACITY) return error.CapacityExceeded;
        try p.out.edits.append(p.gpa, edit);
        assert(p.out.edits.items.len <= Contribution.CAPACITY);
    }

    fn intern(p: *Parser, s: []const u8) Error!Sym {
        assert(s.len < 1 << 30);
        return p.strings.intern(p.gpa, s);
    }
};

/// `parse` and `parseLive`: one pass over the lines, each accepted or rejected alone.
fn parseInto(
    gpa: Allocator,
    strings: *Strings,
    region: Region,
    text: []const u8,
    out: *Contribution,
    rejects: *std.ArrayList(Reject),
) Error!void {
    assert(text.len < std.math.maxInt(u32));
    assert(out.edits.items.len == 0);
    assert(rejects.items.len == 0);
    var p: Parser = .{ .gpa = gpa, .strings = strings, .region = region, .out = out };
    var scratch: std.ArrayList(u8) = .empty;
    defer scratch.deinit(gpa);
    var context: Context = .none;
    var pos: usize = 0;
    var line: u32 = 0;
    // Bounded by the text: every pass consumes one line.
    while (pos < text.len) {
        const nl = std.mem.indexOfScalarPos(u8, text, pos, '\n');
        var raw = text[pos .. nl orelse text.len];
        pos = if (nl) |i| i + 1 else text.len;
        if (nl != null and raw.len > 0 and raw[raw.len - 1] == '\r') raw = raw[0 .. raw.len - 1];
        line += 1;
        const body = std.mem.trimStart(u8, raw, " \t");
        if (body.len == 0 or body[0] == '#') continue;
        const indented = body.len != raw.len;
        if (!indented) context = .none;
        lineInto(&p, &scratch, body, indented, &context) catch |e| {
            const reason = rejectOf(e) orelse return @as(Error, @errorCast(e));
            // tidy: allow(allocation-in-loop) one row per rejected line, the caller's list
            try rejects.append(gpa, .{ .line = line, .reason = reason });
            if (!indented) context = .none;
        };
    }
    assert(out.edits.items.len <= Contribution.CAPACITY);
    const rej = rejects.items;
    for (rej[@min(1, rej.len)..], 0..) |r, i| assert(rej[i].line < r.line); // in line order
}

fn rejectOf(e: (Error || Bad)) ?RejectReason {
    return switch (e) {
        error.Syntax => .syntax,
        error.UnknownRecord => .unknown_record,
        error.UnknownKind => .unknown_kind,
        error.UnknownProp => .unknown_prop,
        error.BadValue => .bad_value,
        error.Arity => .arity,
        error.OrphanAttr => .orphan_attr,
        error.OutOfMemory, error.CapacityExceeded => null,
    };
}

/// One non-blank line: a record (sets `context`) or an attribute of `context`.
fn lineInto(
    p: *Parser,
    scratch: *std.ArrayList(u8),
    body: []const u8,
    indented: bool,
    context: *Context,
) (Error || Bad)!void {
    assert(body.len > 0);
    assert(body[0] != ' ');
    assert(body[0] != '\t');
    if (!std.unicode.utf8ValidateSlice(body)) return error.Syntax;
    var toks: [TOKENS_SEEN][]const u8 = undefined;
    const n = try tokenize(p.gpa, scratch, body, &toks);
    // A record has at most seven values and an attribute two: one more is enough to be
    // refused by arity exactly as the whole line would be.
    const t = toks[0..@min(n, TOKENS_SEEN)];
    if (indented) return attr(p, t, context.*);
    context.* = try record(p, t);
}

/// A column-0 record; returns the context its attributes apply to.
fn record(p: *Parser, t: []const []const u8) (Error || Bad)!Context {
    assert(t.len > 0);
    assert(t.len <= TOKENS_SEEN);
    const eql = std.mem.eql;
    const w = t[0];
    if (eql(u8, w, "node")) {
        if (t.len != 3) return error.Arity;
        const kind = Kind.parse(t[2]) orelse return error.UnknownKind;
        const id = try p.intern(t[1]);
        try p.push(.{ .node = .{ .id = id, .kind = kind } });
        return .{ .node = id };
    }
    if (eql(u8, w, "set")) {
        if (t.len != 4) return error.Arity;
        try nodeAttr(p, try p.intern(t[1]), t[2], t[3]);
        return .none;
    }
    if (eql(u8, w, "remove")) {
        if (t.len != 2) return error.Arity;
        try p.push(.{ .remove = .{ .id = try p.intern(t[1]) } });
        return .none;
    }
    if (eql(u8, w, "style")) {
        if (t.len != 2) return error.Arity;
        return .{ .style = try p.intern(t[1]) };
    }
    if (eql(u8, w, "color") or eql(u8, w, "size")) {
        if (t.len != 3) return error.Arity;
        // A colour token parses as a colour or names another token, a size token as a length.
        const colour = eql(u8, w, "color");
        const probe: StyleProp = if (colour) .fg else .width;
        const alias = colour and t[2].len > 1 and t[2][0] == '@';
        if (!alias and probe.parseValue(t[2]) == null) return error.BadValue;
        const name = try p.intern(t[1]);
        try p.push(.{ .token = .{ .name = name, .value = try p.intern(t[2]) } });
        return .none;
    }
    if (eql(u8, w, "key")) return keyRecord(p, t);
    if (eql(u8, w, "pane")) return paneRecord(p, t);
    return error.UnknownRecord;
}

fn keyRecord(p: *Parser, t: []const []const u8) (Error || Bad)!Context {
    assert(t.len > 0);
    assert(std.mem.eql(u8, t[0], "key"));
    const when: When = switch (t.len) {
        3 => .always,
        5 => if (std.mem.eql(u8, t[3], "when"))
            When.parse(t[4]) orelse return error.BadValue
        else
            return error.Syntax,
        else => return error.Arity,
    };
    const chord = Chord.parse(t[1]) orelse return error.BadValue;
    const command: Sym = if (std.mem.eql(u8, t[2], "-")) .none else try p.intern(t[2]);
    try p.push(.{ .key = .{ .chord = chord, .when = when, .command = command } });
    return .none;
}

fn paneRecord(p: *Parser, t: []const []const u8) (Error || Bad)!Context {
    assert(t.len > 0);
    assert(std.mem.eql(u8, t[0], "pane"));
    if (t.len != 7) return error.Arity;
    if (!std.mem.eql(u8, t[3], "dock") or !std.mem.eql(u8, t[5], "size")) return error.Syntax;
    // The id is a command argument (`view.pane.<id>`) and part of node ids the app's own records
    // write: one plain word, so no quoted id carries a record of its own into them.
    for (t[1]) |b| {
        if (!std.ascii.isAlphanumeric(b) and b != '_' and b != '-') return error.BadValue;
    }
    if (t[1].len == 0) return error.BadValue;
    const dock = Dock.parse(t[4]) orelse return error.BadValue;
    const size = kinds.parseInt(u16, t[6]) orelse return error.BadValue;
    const id = try p.intern(t[1]);
    const title = try p.intern(t[2]);
    try p.push(.{ .pane = .{ .id = id, .title = title, .dock = dock, .size = size } });
    return .none;
}

/// An indented attribute of the record above.
fn attr(p: *Parser, t: []const []const u8, context: Context) (Error || Bad)!void {
    assert(t.len > 0);
    if (t.len != 2) return error.Arity;
    const before = p.out.edits.items.len;
    switch (context) {
        .none => return error.OrphanAttr,
        .node => |id| try nodeAttr(p, id, t[0], t[1]),
        .style => |selector| {
            const prop = StyleProp.parse(t[0]) orelse return error.UnknownProp;
            if (t[1].len > 0 and t[1][0] == '@') {
                if (t[1].len == 1) return error.BadValue;
                const token = try p.intern(t[1][1..]);
                const Ref = @FieldType(Edit, "style_ref");
                const ref: Ref = .{ .selector = selector, .prop = prop, .token = token };
                try p.push(.{ .style_ref = ref });
            } else {
                const value = prop.parseValue(t[1]) orelse return error.BadValue;
                try p.push(.{ .style = .{ .selector = selector, .prop = prop, .value = value } });
            }
        },
    }
    assert(p.out.edits.items.len == before + 1);
}

/// A node prop (or `parent`/`order`) as an edit; free text goes live in a live parse.
fn nodeAttr(p: *Parser, id: Sym, name: []const u8, value: []const u8) (Error || Bad)!void {
    const before = p.out.edits.items.len;
    const edit: Edit = if (std.mem.eql(u8, name, "parent"))
        .{ .parent = .{ .id = id, .parent = try p.intern(value) } }
    else if (std.mem.eql(u8, name, "order"))
        .{ .order = .{
            .id = id,
            .order = kinds.parseInt(i32, value) orelse return error.BadValue,
        } }
    else blk: {
        const prop = Prop.parse(name) orelse return error.UnknownProp;
        const v = if (p.region == .live and prop.isText())
            try p.strings.internLive(p.gpa, value)
        else
            try p.intern(value);
        assert(p.region == .live or !v.isLive());
        break :blk .{ .set = .{ .id = id, .prop = prop, .value = v } };
    };
    try p.push(edit);
    assert(p.out.edits.items.len == before + 1);
}

/// Splits one line into values (bare or quoted, escapes resolved) in `scratch`; the first
/// `TOKENS_SEEN` land in `toks`. Returns how many values the line holds.
fn tokenize(
    gpa: Allocator,
    scratch: *std.ArrayList(u8),
    body: []const u8,
    toks: *[TOKENS_SEEN][]const u8,
) (Error || Bad)!usize {
    assert(body.len > 0);
    assert(body[0] != ' ');
    assert(body[0] != '\t');
    scratch.clearRetainingCapacity();
    // A value never decodes longer than its source, so the slices below stay put.
    try scratch.ensureTotalCapacity(gpa, body.len);
    var n: usize = 0;
    var i: usize = 0;
    // Bounded by the line length: every pass consumes at least one byte.
    while (i < body.len) {
        const c = body[i];
        if (c == ' ' or c == '\t') {
            i += 1;
            continue;
        }
        const start = scratch.items.len;
        if (c == '"') {
            i = try quoted(scratch, body, i + 1);
        } else {
            if (c == '#' or c == '|') return error.Syntax;
            while (i < body.len and body[i] != ' ' and body[i] != '\t') : (i += 1) {
                const b = body[i];
                if (b == '"' or b == '\\' or isControl(body, i)) return error.Syntax;
                scratch.appendAssumeCapacity(b);
            }
        }
        if (n < TOKENS_SEEN) toks[n] = scratch.items[start..];
        n += 1;
    }
    if (n == 0) return error.Syntax;
    assert(scratch.items.len <= body.len);
    return n;
}

/// The value of a quoted token whose body starts at `at`; returns the index past the
/// closing quote.
fn quoted(scratch: *std.ArrayList(u8), body: []const u8, at: usize) Bad!usize {
    assert(at > 0);
    assert(body[at - 1] == '"');
    var i = at;
    while (i < body.len) {
        const q = body[i];
        i += 1;
        if (q == '"') return i;
        if (q != '\\') {
            scratch.appendAssumeCapacity(q);
            continue;
        }
        if (i == body.len) return error.Syntax;
        const e = body[i];
        i += 1;
        switch (e) {
            '"', '\\' => scratch.appendAssumeCapacity(e),
            'n' => scratch.appendAssumeCapacity('\n'),
            't' => scratch.appendAssumeCapacity('\t'),
            'u' => {
                var buf: [4]u8 = undefined;
                const cp = try unicodeEscape(body, &i);
                const len = std.unicode.utf8Encode(cp, &buf) catch return error.Syntax;
                scratch.appendSliceAssumeCapacity(buf[0..len]);
            },
            else => return error.Syntax,
        }
    }
    assert(i == body.len);
    return error.Syntax; // unterminated
}

/// The `{hex}` after a `\u` escape: one to six hex digits, a Unicode scalar value.
fn unicodeEscape(body: []const u8, i: *usize) Bad!u21 {
    assert(i.* <= body.len);
    if (i.* == body.len or body[i.*] != '{') return error.Syntax;
    i.* += 1;
    var v: u32 = 0;
    // A brace within seven characters: six hex digits at most, then `}`.
    for (0..7) |k| {
        if (i.* == body.len) return error.Syntax;
        const h = body[i.*];
        i.* += 1;
        if (h == '}' and k > 0) {
            if (v > 0x10_ffff or (v >= 0xd800 and v <= 0xdfff)) return error.Syntax;
            return @intCast(v);
        }
        v = v * 16 + (std.fmt.charToDigit(h, 16) catch return error.Syntax);
        assert(v < 1 << 28);
    }
    return error.Syntax;
}

/// Rust's `char::is_control` at byte `i` of valid UTF-8: C0, DEL, or C1 (U+0080–U+009F).
fn isControl(body: []const u8, i: usize) bool {
    assert(i < body.len);
    const b = body[i];
    if (b < 0x20 or b == 0x7f) return true;
    return b == 0xc2 and i + 1 < body.len and body[i + 1] >= 0x80 and body[i + 1] <= 0x9f;
}
