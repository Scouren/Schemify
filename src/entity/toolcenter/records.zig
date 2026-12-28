//! The one reader of `tools.records`: the core file at comptime (`table.zig`) and a package's file
//! at run time (`dynamic.zig`) go through `Reader.next`. It allocates nothing: an item's texts are
//! slices of the source, its fields go into the caller's buffer, and a block text (`doc` or
//! `example` followed by ` | ` lines) is unfolded by `unfold` into a buffer of `unfoldLen` bytes.
//!
//! Grammar: line 1 `schemify 1 tools`; blank and `#` lines anywhere; a record line `tool
//! <name>` or `verb <name>`; its attributes indented two spaces; block lines four spaces then
//! `|`. A quoted value runs from the first `"` to the line's last byte, which must be `"`:
//! there are no escapes. Failure: the first malformed line stops the read with
//! `error.Rejected` and `Reader.reject` says where and why (a trust-boundary check).

const std = @import("std");
const assert = std.debug.assert;
const row = @import("row.zig");

const Field = row.Field;

/// The header line.
pub const HEADER = "schemify 1 tools";

/// A doc or example: quoted text as is, or a block's raw lines for `unfold`.
pub const Text = struct {
    raw: []const u8 = "",
    block: bool = false,
};

/// One `tool` record as declared. Optional columns are null when the record omits them.
pub const Decl = struct {
    name: []const u8,
    group: ?row.Group = null,
    effect: ?row.Effect = null,
    runs: ?row.Runner = null,
    /// The command after the runner (`runs job sim.simulate`), or "".
    target: []const u8 = "",
    admit: row.Admit = .none,
    tier: row.Tier = .deferred,
    long: bool = false,
    /// A package tool's capability (`provides layout.check`), or "".
    provides: []const u8 = "",
    /// `ui verb "<running>" "<done>"`; null when the record has none.
    verbs: ?[2][]const u8 = null,
    /// `ui target`, `ui sum` and `ui show`.
    ui: row.Ui = .{},
    doc: Text = .{},
    example: Text = .{},
    fields: []Field = &.{},
};

/// One `verb` record.
pub const VerbDecl = struct {
    name: []const u8,
    group: ?row.Group = null,
    doc: []const u8 = "",
    argv: []const u8 = "",
    same: []const u8 = "",
};

/// What `next` read.
pub const Item = union(enum) { tool: Decl, verb: VerbDecl };

/// Where and why a read stopped.
pub const Reject = struct { line: u32 = 0, why: []const u8 = "" };

const ToolKey = enum {
    group,
    effect,
    runs,
    admit,
    tier,
    long,
    provides,
    ui,
    field,
    doc,
    example,
};
const VerbKey = enum { group, doc, argv, same };

/// A pull reader over one file.
pub const Reader = struct {
    src: []const u8,
    pos: usize = 0,
    line: u32 = 0,
    reject: Reject = .{},

    /// A reader past the header line, or `error.Rejected` when it is missing.
    pub fn init(src: []const u8) error{Rejected}!Reader {
        var r: Reader = .{ .src = src };
        const first = r.take() orelse return r.fail("line 1 must be `" ++ HEADER ++ "`");
        if (!std.mem.eql(u8, first, HEADER)) return r.fail("line 1 must be `" ++ HEADER ++ "`");
        assert(r.line == 1);
        return r;
    }

    /// The next record, or null at the end. `fields` receives a tool's fields.
    pub fn next(r: *Reader, fields: *[row.FIELDS_MAX]Field) error{Rejected}!?Item {
        assert(r.pos <= r.src.len);
        const head = while (r.take()) |l| {
            if (!skip(l)) break l;
        } else return null;
        if (std.mem.startsWith(u8, head, "tool ")) {
            return .{ .tool = try r.tool(head[5..], fields) };
        }
        if (std.mem.startsWith(u8, head, "verb ")) return .{ .verb = try r.verb(head[5..]) };
        return r.fail("a record starts with `tool <name>` or `verb <name>`");
    }

    fn tool(r: *Reader, name: []const u8, fields: *[row.FIELDS_MAX]Field) !Decl {
        if (!validName(name, "abcdefghijklmnopqrstuvwxyz0123456789_.")) {
            return r.fail("a tool name is 1 to 64 of a-z, 0-9, `_` and `.`");
        }
        var d: Decl = .{ .name = name };
        var n: usize = 0;
        while (r.attr()) |a| {
            const key = std.meta.stringToEnum(ToolKey, a.key) orelse
                return r.fail("unknown tool attribute");
            switch (key) {
                .group => d.group = try r.word(row.Group, a.val),
                .effect => d.effect = try r.word(row.Effect, a.val),
                .admit => d.admit = try r.word(row.Admit, a.val),
                .tier => d.tier = try r.word(row.Tier, a.val),
                .long => d.long = try r.flag(a.val),
                .provides => d.provides = std.mem.trim(u8, a.val, " "),
                .runs => {
                    const sp = std.mem.indexOfScalar(u8, a.val, ' ') orelse a.val.len;
                    d.runs = try r.word(row.Runner, a.val[0..sp]);
                    d.target = std.mem.trim(u8, a.val[sp..], " ");
                },
                .ui => try r.ui(&d, a.val),
                .doc => d.doc = try r.text(a.val),
                .example => d.example = try r.text(a.val),
                .field => {
                    if (n == row.FIELDS_MAX) return r.fail("at most 8 fields");
                    fields[n] = try r.field(a.val);
                    for (fields[0..n]) |x| if (eq(x.name, fields[n].name)) {
                        return r.fail("two fields of one name");
                    };
                    n += 1;
                },
            }
        }
        if (d.doc.raw.len == 0) return r.fail("a tool needs a doc");
        if (d.example.raw.len == 0) return r.fail("a tool needs an example");
        if (d.effect == null or d.runs == null) return r.fail("a tool needs effect and runs");
        d.fields = fields[0..n];
        if (uiOf(&d)) |why| return r.fail(why);
        assert(d.fields.len <= row.FIELDS_MAX);
        return d;
    }

    fn verb(r: *Reader, name: []const u8) !VerbDecl {
        if (!validName(name, "abcdefghijklmnopqrstuvwxyz0123456789-")) {
            return r.fail("a verb name is 1 to 64 of a-z, 0-9 and `-`");
        }
        var v: VerbDecl = .{ .name = name };
        while (r.attr()) |a| {
            const key = std.meta.stringToEnum(VerbKey, a.key) orelse
                return r.fail("unknown verb attribute");
            switch (key) {
                .group => v.group = try r.word(row.Group, a.val),
                .doc => v.doc = try r.quoted(a.val),
                .argv => v.argv = try r.quoted(a.val),
                .same => v.same = a.val,
            }
        }
        if (v.doc.len == 0) return r.fail("a verb needs a doc");
        assert(v.name.len > 0);
        return v;
    }

    /// `<name> <ty> [args] [required] "<doc>"`.
    fn field(r: *Reader, val: []const u8) !Field {
        const q = std.mem.indexOfScalar(u8, val, '"') orelse return r.fail("a field needs a doc");
        const doc = try r.quoted(val[q..]);
        var it = std.mem.tokenizeScalar(u8, val[0..q], ' ');
        const name = it.next() orelse return r.fail("a field needs a name");
        if (!validName(name, "abcdefghijklmnopqrstuvwxyz0123456789_")) {
            return r.fail("a field name is 1 to 64 of a-z, 0-9 and `_`");
        }
        const ty_word = it.next() orelse return r.fail("a field needs a type");
        var rest = std.mem.trim(u8, it.rest(), " ");
        const required = std.mem.endsWith(u8, rest, "required");
        if (required) rest = std.mem.trimEnd(u8, rest[0 .. rest.len - "required".len], " ");
        const ty = try r.tyOf(ty_word, rest);
        assert(name.len > 0);
        return .{ .name = name, .ty = ty, .required = required, .doc = doc };
    }

    fn tyOf(r: *Reader, word_: []const u8, args: []const u8) !row.Ty {
        assert(word_.len > 0);
        assert(r.line > 0);
        if (eq(word_, "enum")) {
            if (args.len == 0) return r.fail("an enum needs words");
            return .{ .@"enum" = args };
        }
        if (eq(word_, "int")) {
            var it = std.mem.tokenizeScalar(u8, args, ' ');
            const lo = std.fmt.parseInt(i64, it.next() orelse "", 10) catch
                return r.fail("int takes two whole numbers");
            const hi = std.fmt.parseInt(i64, it.next() orelse "", 10) catch
                return r.fail("int takes two whole numbers");
            if (it.next() != null or lo > hi) return r.fail("int takes lo <= hi");
            return .{ .int = .{ .lo = lo, .hi = hi } };
        }
        if (args.len != 0) return r.fail("this type takes no words");
        if (eq(word_, "str")) return .str;
        if (eq(word_, "num")) return .num;
        if (eq(word_, "str_list")) return .str_list;
        if (eq(word_, "obj")) return .obj;
        return r.fail("a type is str, int, num, enum, str_list or obj");
    }

    /// One `ui` line: `verb "<running>" "<done>"`, `target <argument>`, `sum "<template>"` or
    /// `show <kind> [<path> [<column> ...]]`.
    fn ui(r: *Reader, d: *Decl, val: []const u8) !void {
        const sp = std.mem.indexOfScalar(u8, val, ' ') orelse val.len;
        const body = std.mem.trimStart(u8, val[sp..], " ");
        const part = std.meta.stringToEnum(enum { verb, target, sum, show }, val[0..sp]) orelse
            return r.fail("ui takes verb, target, sum or show");
        switch (part) {
            .verb => d.verbs = try r.verbs(body),
            .target => d.ui.target = body,
            .sum => d.ui.sum = try r.quoted(body),
            .show => {
                var it = std.mem.tokenizeScalar(u8, body, ' ');
                d.ui.show = try r.word(row.Show, it.next() orelse "");
                if (it.next()) |path| d.ui.path = path;
                d.ui.columns = it.rest();
            },
        }
        assert(d.ui.path.len > 0);
    }

    /// `"<running>" "<done>"`.
    fn verbs(r: *Reader, body: []const u8) ![2][]const u8 {
        const cut = std.mem.indexOf(u8, body, "\" \"") orelse
            return r.fail("ui verb takes two quoted texts");
        const running = try r.quoted(body[0 .. cut + 1]);
        const out = [2][]const u8{ running, try r.quoted(body[cut + 2 ..]) };
        for (out) |v| {
            const long = v.len > row.VERB_MAX or std.mem.indexOfScalar(u8, v, '"') != null;
            if (long) return r.fail("a ui verb is at most 32 bytes, with no quote in it");
        }
        assert(out[0].len > 0);
        assert(out[1].len > 0);
        return out;
    }

    /// `"..."` on the line, or a block of `    |` lines after it.
    fn text(r: *Reader, val: []const u8) !Text {
        if (val.len != 0) return .{ .raw = try r.quoted(val) };
        const start = r.pos;
        var end = start;
        while (r.pos < r.src.len and blockLine(r.peek())) {
            _ = r.take();
            end = r.pos;
        }
        if (end == start) return r.fail("an empty text");
        return .{ .raw = r.src[start..end], .block = true };
    }

    fn quoted(r: *Reader, val: []const u8) ![]const u8 {
        if (val.len < 3 or val[0] != '"' or val[val.len - 1] != '"') {
            return r.fail("a quoted text is \"...\" and not empty");
        }
        return val[1 .. val.len - 1];
    }

    fn flag(r: *Reader, val: []const u8) !bool {
        if (val.len != 0) return r.fail("a flag takes no value");
        return true;
    }

    fn word(r: *Reader, comptime E: type, val: []const u8) !E {
        return std.meta.stringToEnum(E, val) orelse r.fail("an unknown word");
    }

    const Attr = struct { key: []const u8, val: []const u8 };

    /// The record's next attribute line, or null at its end (the next record or EOF).
    fn attr(r: *Reader) ?Attr {
        while (r.pos < r.src.len) {
            const l = r.peek();
            if (skip(l) and !std.mem.startsWith(u8, l, "  ")) {
                _ = r.take();
                continue;
            }
            if (!std.mem.startsWith(u8, l, "  ") or blockLine(l)) return null;
            _ = r.take();
            const body = std.mem.trim(u8, l, " ");
            if (body.len == 0 or body[0] == '#') continue;
            const sp = std.mem.indexOfScalar(u8, body, ' ') orelse body.len;
            return .{ .key = body[0..sp], .val = std.mem.trimStart(u8, body[sp..], " ") };
        }
        return null;
    }

    fn peek(r: *const Reader) []const u8 {
        assert(r.pos < r.src.len);
        const nl = std.mem.indexOfScalarPos(u8, r.src, r.pos, '\n') orelse r.src.len;
        return std.mem.trimEnd(u8, r.src[r.pos..nl], "\r");
    }

    fn take(r: *Reader) ?[]const u8 {
        if (r.pos >= r.src.len) return null;
        const l = r.peek();
        const nl = std.mem.indexOfScalarPos(u8, r.src, r.pos, '\n') orelse r.src.len;
        r.pos = @min(nl + 1, r.src.len);
        r.line += 1;
        return l;
    }

    fn fail(r: *Reader, why: []const u8) error{Rejected} {
        @branchHint(.cold);
        assert(why.len > 0);
        r.reject = .{ .line = r.line, .why = why };
        return error.Rejected;
    }
};

/// Bytes `unfold` writes for `t`: a block's lines without their `    | ` prefix, joined
/// with `sep` (" " for a doc, "" for an example); a quoted text as is.
pub fn unfoldLen(t: Text, sep: []const u8) usize {
    if (!t.block) return t.raw.len;
    var n: usize = 0;
    var first = true;
    var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, t.raw, "\r\n"), '\n');
    while (it.next()) |l| {
        n += blockBody(l).len + if (first) 0 else sep.len;
        first = false;
    }
    assert(n <= t.raw.len);
    return n;
}

/// Writes `t` unfolded into `buf` (`unfoldLen(t, sep)` bytes) and returns it.
pub fn unfold(t: Text, sep: []const u8, buf: []u8) []u8 {
    assert(buf.len == unfoldLen(t, sep));
    if (!t.block) {
        @memcpy(buf, t.raw);
        return buf;
    }
    var n: usize = 0;
    var first = true;
    var it = std.mem.splitScalar(u8, std.mem.trimEnd(u8, t.raw, "\r\n"), '\n');
    while (it.next()) |l| {
        if (!first) {
            @memcpy(buf[n..][0..sep.len], sep);
            n += sep.len;
        }
        first = false;
        const b = blockBody(l);
        @memcpy(buf[n..][0..b.len], b);
        n += b.len;
    }
    assert(n == buf.len);
    return buf;
}

fn blockBody(l: []const u8) []const u8 {
    const s = std.mem.trimStart(u8, std.mem.trimEnd(u8, l, "\r"), " ");
    assert(s.len > 0);
    assert(s[0] == '|');
    return if (s.len > 1 and s[1] == ' ') s[2..] else s[1..];
}

fn blockLine(l: []const u8) bool {
    return std.mem.startsWith(u8, l, "    |");
}

fn skip(l: []const u8) bool {
    const t = std.mem.trim(u8, l, " ");
    return t.len == 0 or t[0] == '#';
}

/// Why `d`'s `ui` lines cannot be drawn, or null. Core rows fail the build on it, a package's
/// file is refused: what is drawn later needs no check of its own.
fn uiOf(d: *const Decl) ?[]const u8 {
    const u = &d.ui;
    if (u.target.len > 0 and !fieldIn(d, u.target)) return "ui target names an argument";
    if (u.show != .none and !validPath(d, u.path)) return "ui show: a path is names and dots";
    var it = std.mem.tokenizeScalar(u8, u.columns, ' ');
    var n: usize = 0;
    while (it.next()) |c| : (n += 1) {
        if (!dotted(c)) return "ui show: a column is names and dots";
    }
    if (n > row.COLUMNS_MAX) return "ui show: at most 12 columns";
    switch (u.show) {
        .progress => if (n < 2) return "ui show progress takes a path, a done and a total",
        .none, .sum, .code, .diff, .image => if (n > 0) return "this ui show takes no columns",
        .table, .kv, .list => {},
    }
    return sumOf(d);
}

/// Why `d`'s `ui sum` template cannot be filled, or null.
fn sumOf(d: *const Decl) ?[]const u8 {
    var rest = d.ui.sum;
    if (rest.len > row.SUM_MAX) return "ui sum is at most 160 bytes";
    if (std.mem.indexOfScalar(u8, rest, '"') != null) return "ui sum has no quote in it";
    for (rest) |c| if (c < ' ' or c == 0x7f) return "ui sum is one line of text";
    while (std.mem.indexOfAny(u8, rest, "{}")) |at| {
        const end = std.mem.indexOfAnyPos(u8, rest, at + 1, "{}") orelse rest.len;
        if (rest[at] != '{' or end == rest.len or rest[end] != '}') {
            return "ui sum: a field is {name}";
        }
        const f = rest[at + 1 .. end];
        assert(end > at);
        const name = f[0 .. std.mem.indexOfAny(u8, f, "?!") orelse f.len];
        if (name.len + 1 == f.len and f[name.len] == '!') return "ui sum: {name!words}";
        if (!validPath(d, name) or eq(name, ".")) return "ui sum: a field is names and dots";
        rest = rest[end + 1 ..];
    }
    return null;
}

/// Whether `p` is a path: `.`, or names and dots; under `args.` the first is an argument.
fn validPath(d: *const Decl, p: []const u8) bool {
    if (eq(p, ".")) return true;
    if (!dotted(p)) return false;
    if (!std.mem.startsWith(u8, p, "args.")) return true;
    return fieldIn(d, std.mem.sliceTo(p["args.".len..], '.'));
}

fn fieldIn(d: *const Decl, name: []const u8) bool {
    for (d.fields) |f| if (eq(f.name, name)) return true;
    return false;
}

fn dotted(p: []const u8) bool {
    if (p.len == 0 or p.len > row.NAME_MAX) return false;
    if (p[0] == '.' or p[p.len - 1] == '.') return false;
    for (p) |c| if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '.') return false;
    return true;
}

fn eq(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn validName(name: []const u8, comptime alphabet: []const u8) bool {
    if (name.len == 0 or name.len > row.NAME_MAX) return false;
    for (name) |c| {
        if (std.mem.indexOfScalar(u8, alphabet, c) == null) return false;
    }
    return true;
}

test "a tool record reads, with a block doc unfolded" {
    const src =
        \\schemify 1 tools
        \\# a comment
        \\tool doc.read
        \\  effect read
        \\  runs reads
        \\  tier essential
        \\  ui verb "Reading" "Read"
        \\  field path str required "A file."
        \\  field fmt enum concise detailed "How much."
        \\  field limit int 1 4000 "Lines."
        \\  doc
        \\    | Read a
        \\    | file.
        \\  example
        \\    | {"path":"a"}
        \\
        \\verb fmt
        \\  doc "rewrite files"
        \\
    ;
    var r = try Reader.init(src);
    var f: [row.FIELDS_MAX]Field = undefined;
    const d = (try r.next(&f)).?.tool;
    try std.testing.expectEqualStrings("doc.read", d.name);
    try std.testing.expectEqual(@as(usize, 3), d.fields.len);
    try std.testing.expectEqualStrings("Reading", d.verbs.?[0]);
    try std.testing.expectEqualStrings("Read", d.verbs.?[1]);
    try std.testing.expect(d.fields[0].required and !d.fields[1].required);
    try std.testing.expectEqualStrings("concise detailed", d.fields[1].ty.@"enum");
    try std.testing.expectEqual(@as(i64, 4000), d.fields[2].ty.int.hi);
    var buf: [64]u8 = undefined;
    const doc = unfold(d.doc, " ", buf[0..unfoldLen(d.doc, " ")]);
    try std.testing.expectEqualStrings("Read a file.", doc);
    try std.testing.expectEqualStrings("rewrite files", (try r.next(&f)).?.verb.doc);
    try std.testing.expectEqual(@as(?Item, null), try r.next(&f));
}

test "a block doc whose first line is a bare `|` unfolds to its measured length" {
    const t: Text = .{ .raw = "    |\n    | a\n    |\n    | b\n", .block = true };
    var buf: [16]u8 = undefined;
    try std.testing.expectEqualStrings(" a  b", unfold(t, " ", buf[0..unfoldLen(t, " ")]));
}

test "malformed records are rejected with their line" {
    const cases = [_]struct { src: []const u8, line: u32 }{
        .{ .src = "schemify 2 tools\n", .line = 1 },
        .{ .src = HEADER ++ "\ntool Bad\n", .line = 2 },
        .{ .src = HEADER ++ "\ntool a\n  effect read\n  runs reads\n  bogus 1\n", .line = 5 },
        .{ .src = HEADER ++ "\ntool a\n  effect read\n  runs reads\n  doc \"x\"\n", .line = 5 },
        .{ .src = HEADER ++ "\ntool a\n  field x int 3 1 \"d\"\n", .line = 3 },
        .{ .src = HEADER ++ "\ntool a\n  field x str\n", .line = 3 },
        .{ .src = HEADER ++ "\ntool a\n  ui verb \"Reading\"\n", .line = 3 },
        .{ .src = HEADER ++ "\ntool a\n  ui sum \"a\" \"b\"\n", .line = 3 },
        .{ .src = HEADER ++ "\ntool a\n  ui plot x\n", .line = 3 },
        .{ .src = HEADER ++ "\ntool a\n  ui show button .\n", .line = 3 },
        .{ .src = HEADER ++ "\ntool a\n  ui verb \"a\" \"b\" \"c\"\n", .line = 3 },
        .{ .src = HEADER ++ "\ntool a\n  ui verb \"a\" \"\"\n", .line = 3 },
        .{ .src = HEADER ++ "\ntool a\n  field x str \"d\"\n  field x num \"d\"\n", .line = 4 },
    };
    var f: [row.FIELDS_MAX]Field = undefined;
    for (cases) |c| {
        var r = Reader.init(c.src) catch {
            try std.testing.expectEqual(@as(u32, 1), c.line);
            continue;
        };
        try std.testing.expectError(error.Rejected, r.next(&f));
        try std.testing.expectEqual(c.line, r.reject.line);
    }
}

test "ui lines read into the row; one that cannot be drawn refuses the file" {
    const head = HEADER ++ "\ntool a\n  effect read\n  runs plugin\n  field x str \"d\"\n" ++
        "  doc \"d\"\n  example \"e\"\n";
    var f: [row.FIELDS_MAX]Field = undefined;
    const good = head ++ "  ui target x\n  ui sum \"{n} row(s) · {args.x?} · {ok!bad}\"\n" ++
        "  ui show table r.rows name v.max\n";
    var r = try Reader.init(good);
    const u = (try r.next(&f)).?.tool.ui;
    try std.testing.expectEqualStrings("x", u.target);
    try std.testing.expectEqual(row.Show.table, u.show);
    try std.testing.expectEqualStrings("r.rows", u.path);
    try std.testing.expectEqualStrings("name v.max", u.columns);
    for ([_][]const u8{
        "ui target y",                            "ui show table args.y", "ui show table a..",
        "ui show table . a-b",                    "ui show code . a",     "ui show progress . done",
        "ui sum \"{a\"",                          "ui sum \"a}\"",        "ui sum \"{}\"",
        "ui sum \"{a!}\"",                        "ui sum \"{.}\"",       "ui sum \"{args.y}\"",
        "ui sum \"{a{b}}\"",                      "ui sum \"a\x01\"",     "ui sum \"a\" \"b\"",
        "ui show kv . a b c d e f g h i j k l m",
    }) |line| {
        var buf: [512]u8 = undefined;
        const src = try std.fmt.bufPrint(&buf, "{s}  {s}\n", .{ head, line });
        r = try Reader.init(src);
        try std.testing.expectError(error.Rejected, r.next(&f));
    }
}
