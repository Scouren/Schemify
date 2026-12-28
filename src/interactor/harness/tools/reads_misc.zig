//! `settings.list`, `keymap.list` and `file.search`: the loaded config's option rows and keymap
//! rows, and a text search over the project's files.
//!
//! The config is `Ports.config` (the app's loaded one); without it these answer that there
//! is none. `keymap.list` lists the rows the person's config sets, then the composed UI's
//! (the editor's `Ui.keymap_rows`: the default UI's bindings and the plugins'). `file.search`
//! never reads a kit file (`Kits.isKit`), skips hidden directories and binary files, and
//! its lines pass the scrub like every result.
// tidy: allow-file(allocation-in-loop, missing-reserve) cold, arena-backed, one call's rows

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const json = @import("../../../entity/json/json.zig");
const config = @import("../../../entity/config/config.zig");
const elab = @import("../../../entity/elab/elab.zig");
const expr = @import("../../../entity/expr/expr.zig");
const platform = @import("../../platform/platform.zig");
const toolcenter = @import("../../../entity/toolcenter/toolcenter.zig");
const call_mod = @import("call.zig");
const reply = @import("reply.zig");
const ports = @import("ports.zig");
const design = @import("design.zig");
const reads = @import("reads.zig");
const Harness = call_mod.Harness;
const Reply = call_mod.Reply;
const Args = toolcenter.Args;
const Out = std.ArrayList(u8);

/// Bytes `file.search` reads of one file, and files it reads.
const FILE_MAX: usize = 1 << 20;
/// Bytes of a matching line shown.
const LINE_MAX: usize = 200;

fn noConfig(a: Allocator, name: []const u8) Allocator.Error!Reply {
    return .{ .err = try std.fmt.allocPrint(a, "{s}: no config in this run", .{name}) };
}

const hasWords = reads.hasWords;

/// `type` and its bounds as the model reads them.
fn typeOf(a: Allocator, out: *Out, kind: config.options.OptKind) Allocator.Error!void {
    switch (kind) {
        .bool, .name, .colors, .url => try out.print(a, "\"{s}\"", .{@tagName(kind)}),
        .number => |n| {
            const scale: f64 = @floatFromInt(n.scale);
            const lo = @as(f64, @floatFromInt(n.min)) / scale;
            const hi = @as(f64, @floatFromInt(n.max)) / scale;
            try out.print(a, "\"number {d}..{d}\"", .{ lo, hi });
        },
        .word => |w| {
            try out.appendSlice(a, "\"one of ");
            for (w.words, 0..) |x, i| try out.print(a, "{s}{s}", .{ if (i > 0) " " else "", x });
            try out.appendSlice(a, if (w.unset) " or nil\"" else "\"");
        },
    }
}

/// The value of option row `i` as Lua spells it.
fn valueText(a: Allocator, o: *const config.options.Options, i: usize) Allocator.Error![]const u8 {
    var text: Out = .empty;
    try config.options.textOf(a, &text, o.get(i), config.options.OPTIONS[i].kind);
    return text.items;
}

/// `settings.list`: every option row: key, doc, type, value, default, layer, lock, user_only.
pub fn settingsList(h: *Harness, a: Allocator, args: Args) Allocator.Error!Reply {
    assert(config.options.OPTIONS.len > 0);
    const cfg = h.ports.config orelse return noConfig(a, "settings.list");
    const defaults: config.options.Options = .{};
    const query = args.optStr("query") orelse "";
    const section = args.optStr("section");
    var out: Out = .empty;
    try out.appendSlice(a, "{\"settings\":[");
    var n: usize = 0;
    for (config.options.OPTIONS, 0..) |row, i| {
        if (section) |s| if (!std.ascii.eqlIgnoreCase(s, row.group)) continue;
        if (query.len > 0 and !hasWords(row.key, query) and !hasWords(row.doc, query)) continue;
        if (n > 0) try out.append(a, ',');
        n += 1;
        try out.appendSlice(a, "{\"key\":");
        try json.writeStr(row.key, a, &out);
        try reply.field(a, &out, "section", row.group);
        try reply.field(a, &out, "doc", row.doc);
        try out.appendSlice(a, ",\"type\":");
        try typeOf(a, &out, row.kind);
        try reply.field(a, &out, "value", try valueText(a, &cfg.table.opts, i));
        try reply.field(a, &out, "default", try valueText(a, &defaults, i));
        try reply.field(a, &out, "layer", cfg.table.layerOf(i).debugName());
        try reply.flag(a, &out, "locked", cfg.table.policy.locks(i));
        try reply.flag(a, &out, "user_only", row.user_only);
        try out.append(a, '}');
    }
    try out.print(a, "],\"total\":{d}}}", .{n});
    return .{ .done = out.items };
}

/// A page of a list: the rows before `offset` and past `limit` are counted, not written.
const Page = struct {
    offset: usize,
    limit: usize,
    total: usize = 0,
    shown: usize = 0,

    /// Whether the next row is on the page.
    fn take(p: *Page) bool {
        p.total += 1;
        if (p.total <= p.offset or p.shown == p.limit) return false;
        p.shown += 1;
        return true;
    }
};

/// One row of `keymap.list`.
fn keyRow(
    a: Allocator,
    out: *Out,
    n: *Page,
    r: [4][]const u8,
    set_by: []const u8,
) Allocator.Error!void {
    if (!n.take()) return;
    if (n.shown > 1) try out.append(a, ',');
    try out.appendSlice(a, "{\"chord\":");
    try json.writeStr(r[0], a, out);
    try reply.field(a, out, "command", r[1]);
    try reply.field(a, out, "context", r[2]);
    try reply.field(a, out, "description", r[3]);
    try reply.field(a, out, "set_by", set_by);
    try out.append(a, '}');
}

/// `keymap.list`: the config's keymap rows (chord, command, context, who set it) and the
/// composed UI's (the default UI's and the plugins') that no config row replaces.
pub fn keymapList(h: *Harness, a: Allocator, args: Args) Allocator.Error!Reply {
    assert(config.table.KEYMAPS_MAX > 0);
    const cfg = h.ports.config orelse return noConfig(a, "keymap.list");
    const query = args.optStr("query") orelse "";
    const rows = cfg.table.keymaps.slice();
    var out: Out = .empty;
    try out.appendSlice(a, "{\"keymaps\":[");
    var n: Page = .{
        .offset = @intCast(args.int("offset", 0)),
        .limit = @intCast(args.int("limit", 50)),
    };
    for (0..rows.len) |i| {
        const chord = rows.items(.chord)[i];
        const command = switch (rows.items(.target)[i]) {
            .command => |c| c,
            .function => |f| try std.fmt.allocPrint(a, "{s}{d}", .{ config.table.FN_COMMAND, f }),
            .unbind => "-",
        };
        const desc = rows.items(.description)[i];
        if (query.len > 0 and !hasWords(chord, query) and !hasWords(command, query) and
            !hasWords(desc, query)) continue;
        try keyRow(a, &out, &n, .{ chord, command, rows.items(.when)[i].word(), desc }, "config");
    }
    const built: []const ports.Ui.KeyRow = if (h.ports.ui) |u| blk: {
        const f = u.keymap_rows orelse break :blk &.{};
        break :blk try f(u.ctx, a);
    } else &.{};
    for (built) |r| {
        // ponytail: a config row hides the built-in of the same chord and context by a
        // case-insensitive text match; `shift+a` and `A` are one chord only when typed alike.
        if (replaced(rows, r)) continue;
        if (query.len > 0 and !hasWords(r.chord, query) and !hasWords(r.command, query)) continue;
        const context = if (std.mem.eql(u8, r.context, "always")) "" else r.context;
        try keyRow(a, &out, &n, .{ r.chord, r.command, context, "" }, "built-in");
    }
    try out.print(a, "],\"total\":{d}", .{n.total});
    try reads.more(a, &out, n.total, n.offset + n.shown, "keys");
    try out.append(a, '}');
    return .{ .done = out.items };
}

/// Whether a config row binds the chord of `r` in its context.
fn replaced(rows: anytype, r: ports.Ui.KeyRow) bool {
    const own: []const u8 = if (std.mem.eql(u8, r.context, "always")) "" else r.context;
    for (rows.items(.chord), rows.items(.when)) |c, w| {
        if (std.ascii.eqlIgnoreCase(c, r.chord) and std.mem.eql(u8, w.word(), own)) return true;
    }
    return false;
}

/// Whether the first bytes of `bytes` hold a NUL (a binary file).
fn binary(bytes: []const u8) bool {
    return std.mem.indexOfScalar(u8, bytes[0..@min(bytes.len, 4096)], 0) != null;
}

/// Whether `query` may be found in what the kit scrub wrote (`<kit>`), not only in what it read.
fn ofScrub(query: []const u8) bool {
    if (std.mem.indexOfAny(u8, query, "<>") != null) return true;
    return std.mem.indexOf(u8, "kit", query) != null;
}

/// `file.search`: lines of the project's files holding `query`, as path, line and text. Done over
/// frames when there are many files (`read_job.zig`).
pub fn fileSearch(h: *Harness, a: Allocator, args: Args) Allocator.Error!Reply {
    assert(h.ports.root.len > 0);
    if (h.ports.ctx == null) return reply.notYet(a, "file.search");
    return @import("read_job.zig").start(h, a, args, .{ .files = try .begin(h, args) });
}

/// A search of the project's files: which are left, and what was found.
pub const Files = struct {
    arena: std.heap.ArenaAllocator,
    /// Emptied a file: only its matches are kept.
    scratch: std.heap.ArenaAllocator,
    query: []const u8,
    glob: []const u8,
    limit: usize,
    offset: usize,
    root: []const u8,
    files: []const []const u8 = &.{},
    at: usize = 0,
    n: usize = 0,
    total: usize = 0,
    skipped: usize = 0,
    out: Out = .empty,

    /// The search `args` asks for, owned by `h.gpa` (`end` frees it).
    pub fn begin(h: *Harness, args: Args) Allocator.Error!*Files {
        assert(h.ports.root.len > 0);
        const ctx = h.ports.ctx.?;
        const w = try h.gpa.create(Files);
        errdefer h.gpa.destroy(w);
        w.* = .{
            .arena = .init(h.gpa),
            .scratch = .init(h.gpa),
            .query = "",
            .glob = "",
            .limit = @intCast(args.int("limit", 50)),
            .offset = @intCast(args.int("offset", 0)),
            .root = h.ports.root,
        };
        errdefer w.arena.deinit();
        const a = w.arena.allocator();
        w.query = try a.dupe(u8, args.str("query"));
        w.glob = try a.dupe(u8, args.optStr("glob") orelse "");
        w.root = Io.Dir.cwd().realPathFileAlloc(ctx.io, h.ports.root, a) catch h.ports.root;
        var files: std.ArrayList([]const u8) = .empty;
        const skip: []const []const u8 = if (h.kits) |k| k.roots else &.{};
        try platform.fs.listFiles(ctx.io, a, w.root, skip, &files);
        w.files = files.items;
        try w.out.appendSlice(a, "{\"matches\":[");
        return w;
    }

    /// Frees the search.
    pub fn end(w: *Files, gpa: Allocator) void {
        w.scratch.deinit();
        w.arena.deinit();
        gpa.destroy(w);
    }

    /// Searches files until `most` bytes of them were read (a file costs at least `FILE_COST`);
    /// whether it is done (`out` is the reply then).
    pub fn slice(w: *Files, h: *Harness, most: usize) Allocator.Error!bool {
        var read: usize = 0;
        while (w.at < w.files.len) : (w.at += 1) {
            if (read >= most) return false;
            read +|= FILE_COST + try w.file(h, w.files[w.at]);
        }
        const a = w.arena.allocator();
        try w.out.print(a, "],\"total\":{d}", .{w.total});
        if (w.skipped > 0) try w.out.print(a, ",\"skipped\":\"{d} files over {d} KiB\"", .{
            w.skipped, FILE_MAX >> 10,
        });
        try reads.more(a, &w.out, w.total, w.offset + w.n, "lines");
        try w.out.append(a, '}');
        assert(w.at == w.files.len);
        return true;
    }

    /// Searches file `path`; the bytes it read.
    fn file(w: *Files, h: *Harness, path: []const u8) Allocator.Error!usize {
        assert(w.at < w.files.len);
        const io = h.ports.ctx.?.io;
        const rel = path[@min(path.len, w.root.len + 1)..];
        // `**/x` is x anywhere, the root too; another `/` matches against the whole path.
        const g = if (std.mem.startsWith(u8, w.glob, "**/")) w.glob[3..] else w.glob;
        const whole = std.mem.indexOfScalar(u8, g, '/') != null;
        const named = if (whole) rel else std.fs.path.basename(path);
        if (g.len > 0 and !reads.globMatch(g, named)) return 0;
        _ = w.scratch.reset(.retain_capacity);
        const s = w.scratch.allocator();
        // Through the links, as every other read: a link into a kit, or out of the project, is
        // no project file.
        const real = switch (try reads.resolve(h, s, rel)) {
            .ok => |p| p,
            .err => return 0,
        };
        const bytes = Io.Dir.cwd().readFileAlloc(io, real, s, .limited(FILE_MAX)) catch |e| {
            if (e == error.OutOfMemory) return error.OutOfMemory;
            w.skipped += @intFromBool(e == error.StreamTooLong);
            return 0; // an unreadable file has no lines to show
        };
        if (binary(bytes)) return bytes.len;
        // A deck names kit files: their lines, pasted here, are dropped from the answer.
        const dir = std.fs.path.dirname(real) orelse "/";
        if (h.kits) |*k| try k.learnIncludes(io, s, bytes, dir);
        const here = std.mem.indexOf(u8, bytes, w.query) != null;
        if (!here and !ofScrub(w.query)) return bytes.len;
        const clean = if (h.kits) |*k| try k.scrub(s, bytes) else bytes;
        try w.lines(rel, clean, clean.len == bytes.len);
        return bytes.len;
    }

    /// The matching lines of `clean`, the text of `rel`; `kept`: nothing was taken out of it.
    fn lines(w: *Files, rel: []const u8, clean: []const u8, kept: bool) Allocator.Error!void {
        const a = w.arena.allocator();
        var it = std.mem.splitScalar(u8, clean, '\n');
        var no: usize = 0;
        var total = w.total;
        var n = w.n;
        while (it.next()) |l| {
            no += 1;
            if (std.mem.indexOf(u8, l, w.query) == null) continue;
            total += 1;
            if (total <= w.offset or n == w.limit) continue;
            if (n > 0) try w.out.append(a, ',');
            n += 1;
            const text = std.mem.trim(u8, l, " \t\r");
            var cut = @min(text.len, LINE_MAX);
            while (cut > 0 and cut < text.len and text[cut] & 0xC0 == 0x80) cut -= 1;
            try w.out.appendSlice(a, "{\"path\":");
            try json.writeStr(rel, a, &w.out);
            // A file with kit lines taken out has no line numbers the person would find.
            if (kept) try w.out.print(a, ",\"line\":{d}", .{no});
            try w.out.appendSlice(a, ",\"text\":");
            try json.writeStr(text[0..cut], a, &w.out);
            try w.out.append(a, '}');
        }
        w.total = total;
        w.n = n;
        assert(n <= w.limit);
    }
};

/// What opening a file costs, in bytes of design text searched.
const FILE_COST = 2 << 10;

/// The names `expr.eval` resolves: a bench's vars, then the top cell's params (the values
/// the elaboration gave them), each by its canonical value text.
const Scope = struct {
    e: ?*const elab.Elab,

    fn value(text: []const u8) expr.Value {
        return switch (expr.num_text.parseNum(text)) {
            .ok => |x| .{ .num = x },
            .err => .{ .str = text },
        };
    }

    pub fn lookup(s: Scope, name: []const u8) ?expr.Value {
        const e = s.e orelse return null;
        for (e.bench.var_name.items, e.bench.var_text.items) |n, v| {
            if (std.mem.eql(u8, e.names.get(n), name)) return value(e.names.get(v));
        }
        if (e.top >= e.defs.name.items.len) return null;
        const from = e.defs.param_start.items[e.top];
        const to = e.defs.param_start.items[e.top + 1];
        for (e.defs.param_name.items[from..to], e.defs.param_text.items[from..to]) |n, v| {
            if (std.mem.eql(u8, e.names.get(n), name)) return value(e.names.get(v));
        }
        return null;
    }
};

/// The plugin functions of the run (`Ports.funcs`) as the program's plugin slots call them.
const Plug = struct {
    prog: *const expr.Program,
    funcs: ?elab.Funcs,

    pub fn call(p: Plug, slot: u32, args: []const expr.Value, d: *expr.Diag) expr.Error!expr.Value {
        const name = try std.fmt.allocPrint(d.arena, "{f}", .{p.prog.pluginFn(slot)});
        const r = (p.funcs orelse elab.no_funcs).call(name, args) orelse return d.fail(
            .X006,
            .{},
            "plugin function `{s}` is not loaded",
            .{name},
        );
        return switch (r) {
            .value => |v| v,
            .err => |x| d.fail(x.code, x.span, "{s}", .{x.msg}),
        };
    }
};

/// A value as JSON, and its canonical text.
fn writeValue(a: Allocator, out: *Out, v: expr.Value) Allocator.Error!void {
    assert(out.items.len > 0);
    var text: Out = .empty;
    switch (v) {
        .int => |i| try expr.num_text.appendInt(&text, a, i),
        .num => |x| try expr.num_text.appendNum(&text, a, x),
        .bool => |b| try text.appendSlice(a, if (b) "true" else "false"),
        .str => |x| try text.appendSlice(a, x),
        .cnum => |c| {
            try expr.num_text.appendNum(&text, a, c.re);
            if (c.im >= 0) try text.append(a, '+');
            try expr.num_text.appendNum(&text, a, c.im);
            try text.append(a, 'i');
        },
    }
    try out.appendSlice(a, ",\"value\":");
    switch (v) {
        .int, .num, .bool => try out.appendSlice(a, text.items),
        .str, .cnum => try json.writeStr(text.items, a, out),
    }
    try reply.field(a, out, "text", text.items);
}

fn exprFailed(a: Allocator, d: expr.Diag, scoped: bool) Allocator.Error!Reply {
    const hint = if (d.code == .X004 and !scoped)
        " (name a bench with `cell` to bind its vars)"
    else
        "";
    return .{ .err = try std.fmt.allocPrint(a, "expr.eval: {f}{s}", .{ d, hint }) };
}

/// `expr.eval`: one scalar expression, its identifiers bound to the vars of `cell` when it is
/// a bench and to the cell's own parameters; plugin functions (`gmid.*`) are called through
/// `Ports.funcs` (X006 when none is loaded). Not bound: nets, which are names, not values.
pub fn exprEval(h: *Harness, a: Allocator, args: Args) Allocator.Error!Reply {
    assert(args.str("expr").len > 0); // a required field
    const src = args.str("expr");
    if (!std.unicode.utf8ValidateSlice(src)) return .{ .err = "expr.eval: `expr` is not UTF-8" };
    var d: expr.Diag = .init(a);
    var prog = expr.Program.compile(a, src, .scalar, &d) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Expr => return exprFailed(a, d, false),
    };
    defer prog.deinit(a);
    var held: ?elab.Elab = null;
    defer if (held) |*e| e.deinit(h.gpa);
    if (args.optStr("cell")) |rel| {
        var o = switch (try design.open(h, a, "expr.eval", rel)) {
            .ok => |o| o,
            .err => |e| return .{ .err = e },
        };
        defer o.deinit();
        const req: elab.Request = .{ .env = try design.envOf(h, a) };
        held = switch (try design.elaborate(h, a, rel, &o, req)) {
            .ok => |e| e,
            .err => |why| return .{ .err = why },
        };
    }
    const scope: Scope = .{ .e = if (held) |*e| e else null };
    const inputs = try a.alloc(expr.Value, prog.identCount());
    prog.bind(inputs, scope, &d) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Expr => return exprFailed(a, d, scope.e != null),
    };
    var scratch: expr.Scratch = .init(a);
    defer scratch.deinit();
    const plug: Plug = .{ .prog = &prog, .funcs = h.ports.funcs };
    const v = prog.evalWith(inputs, plug, &scratch, &d) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Expr => return exprFailed(a, d, scope.e != null),
    };
    var out: Out = .empty;
    try out.appendSlice(a, "{\"expr\":");
    try json.writeStr(src, a, &out);
    try writeValue(a, &out, v);
    try out.append(a, '}');
    return .{ .done = out.items };
}
