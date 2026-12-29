//! The properties form's rows: a record of the open document in, what the form shows of it out. An
//! instance has its name, its cell, whether it is netlisted, one row per parameter of its cell and
//! the overrides the cell does not declare; every other object has `props_record.zig`'s. `check`
//! says what a typed text is worth and what is wrong with it.
//!
//! Reads the document, the cells' interfaces and the active elab state; writes nothing. Texts are
//! in the form's arena. Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../../entity/doc/doc.zig");
const elab = @import("../../entity/elab/elab.zig");
const expr = @import("../../entity/expr/expr.zig");
const router = @import("../../router/dialog.zig");
const ed = @import("editor.zig");
const elab_step = @import("elab_step.zig");
const eval_text = @import("eval_text.zig");
const props_record = @import("props_record.zig");
const Editor = ed.Editor;
const RecordBuf = doc.RecordBuf;
const DocHandle = doc.open.DocHandle;
const Row = router.form.Row;
const Choice = router.form.Choice;
const eql = std.mem.eql;

/// The attributes of an instance its own rows edit.
const NAME = "name";
const IGNORE = "ignore";
const NETLIST = [_]Choice{
    .{ .value = "", .label = "Included" },
    .{ .value = "true", .label = "Ignored" },
    .{ .value = "open", .label = "Ignored, pins open" },
    .{ .value = "short", .label = "Ignored, pins shorted" },
};

/// Why a cell reference is refused.
const NO_CELL = "The project has no such cell to place";

/// What the form shows of one object.
pub const Read = struct {
    title: []const u8,
    sub: []const u8 = "",
    /// The tooltip of the cell reference: the cell's `doc`.
    about: []const u8 = "",
    heading: []const u8,
    enters: bool = false,
    rows: []Row,
};

/// Whether the form edits anything of a record of `kind`.
pub fn editable(kind: @FieldType(RecordBuf, "kind")) bool {
    return switch (kind) {
        .inst, .label, .port, .text, .wire, .pin => true,
        .line, .rect, .arc, .circle, .poly, .stext, .shape => true,
        else => false,
    };
}

/// What an object is called: an instance's and a pin's name, a label's and a port's net.
pub fn nameOf(rec: *const RecordBuf) []const u8 {
    return switch (rec.kind) {
        .inst => first(rec, NAME),
        .label, .port => rec.fields[4],
        .pin => rec.fields[0],
        else => "",
    };
}

/// What `rec` stores at `slot` ("": nothing).
pub fn storedText(rec: *const RecordBuf, slot: router.form.Slot) []const u8 {
    return switch (slot) {
        .attr => |k| first(rec, k),
        .field => |i| rec.fields[i],
    };
}

/// The rows of `rec`, an `editable` record of document `h`, in `s`; `checkAll` says what they are
/// worth.
pub fn read(e: *const Editor, s: Allocator, h: DocHandle, rec: *const RecordBuf) !Read {
    assert(editable(rec.kind));
    var out: Read = .{ .title = "", .heading = "INSTANCE", .rows = &.{} };
    if (rec.kind == .inst) {
        var rows: std.ArrayList(Row) = .empty;
        try instance(e, s, h, rec, &rows, &out);
        out.rows = rows.items;
        if (out.title.len == 0) out.title = if (out.sub.len > 0) out.sub else "Instance";
    } else {
        const named = props_record.title(rec);
        out.title = try s.dupe(u8, named[0]);
        out.sub = named[1];
        out.heading = try std.ascii.allocUpperString(s, props_record.heading(rec));
        out.rows = try props_record.rows(s, rec);
    }
    assert(out.rows.len > 0);
    assert(out.title.len > 0);
    return out;
}

/// Sets every row to what is stored, with what it is worth and what is wrong with it (`check`).
pub fn checkAll(
    e: *const Editor,
    s: Allocator,
    h: DocHandle,
    rec: *const RecordBuf,
    rows: []Row,
) Allocator.Error!void {
    for (rows) |*r| if (r.control != .fixed) {
        r.value = r.original;
        try check(e, s, h, rec, r);
    };
}

/// The first value of attribute `key` of `rec` ("" without one).
fn first(rec: *const RecordBuf, key: []const u8) []const u8 {
    const at = rec.findAttr(key) orelse return "";
    return if (at.values.len > 0) at.values[0] else "";
}

/// The instance's own rows, then its cell's parameters, then the overrides the cell lacks.
fn instance(
    e: *const Editor,
    s: Allocator,
    h: DocHandle,
    rec: *const RecordBuf,
    rows: *std.ArrayList(Row),
    out: *Read,
) Allocator.Error!void {
    assert(rec.kind == .inst);
    const cell = try s.dupe(u8, rec.fields[1]);
    const name = try s.dupe(u8, first(rec, NAME));
    out.title = name;
    out.sub = cell;
    try rows.appendSlice(s, &.{
        .{
            .group = .object,
            .syntax = .name,
            .to = .{ .attr = NAME },
            .label = "Name",
            .original = name,
        },
        .{
            .group = .object,
            .syntax = .cell,
            .to = .{ .field = 1 },
            .label = "Cell",
            .original = cell,
        },
        .{
            .group = .object,
            .control = .choice,
            .to = .{ .attr = IGNORE },
            .label = "Netlist",
            .choices = &NETLIST,
            .original = try s.dupe(u8, first(rec, IGNORE)),
        },
    });
    const own = rows.items.len;
    if (interface(e, h, cell)) |iface| {
        out.about = try s.dupe(u8, iface.headerValue("doc") orelse "");
        out.enters = schematicOf(iface);
        for (0..iface.params.len) |k| {
            const p = try iface.record(s, .{ .table = .params, .row = @intCast(k) });
            try rows.append(s, try param(e, s, rec, &p));
        }
    }
    for (rec.attrs) |at| {
        const known = for (rows.items[own..]) |r| {
            if (eql(u8, r.to.attr, at.key)) break true;
        } else false;
        if (known or !doc.schematic.isOverride(at.key)) continue;
        try rows.append(s, .{
            .group = .unknown,
            .to = .{ .attr = try s.dupe(u8, at.key) },
            .label = try s.dupe(u8, at.key),
            .tip = "the cell has no such parameter",
            .original = try std.mem.join(s, " ", at.values),
        });
    }
}

/// The interface of cell `ref` as document `h` refers to it; null when it has none.
fn interface(e: *const Editor, h: DocHandle, ref: []const u8) ?*const doc.Document {
    const row = e.project.resolve(h, ref) catch return null;
    return e.project.interface(row);
}

fn schematicOf(iface: *const doc.Document) bool {
    for (iface.impls.items(.fields)) |f| {
        if (eql(u8, iface.strings.get(f[1]), "schematic")) return true;
    }
    return false;
}

/// The row of parameter `p` (a record of the cell) as instance `rec` sets it.
fn param(e: *const Editor, s: Allocator, rec: *const RecordBuf, p: *const RecordBuf) !Row {
    assert(p.kind == .param);
    const key = p.fields[0];
    const default = p.fields[1];
    const kind = first(p, "kind");
    const derived = cached(rec, key);
    var r: Row = .{
        .group = .params,
        .syntax = syntaxOf(kind),
        .to = .{ .attr = key },
        .label = key,
        .kind = kind,
        .unit = first(p, "unit"),
        .tip = first(p, "doc"),
        .hint = derived orelse default,
        // What Virtuoso derived stands under the override: only an empty field means it.
        .default = if (derived == null) default else "",
        .original = try s.dupe(u8, first(rec, key)),
    };
    if (p.findAttr("computed") != null) {
        r.control = .fixed;
        r.default = "";
        r.original = "";
        r.value = try fixedText(e, s, rec, key);
        return r;
    }
    if (eql(u8, kind, "bool") and isFlag(default) and (r.original.len == 0 or isFlag(r.original))) {
        r.control = .flag;
        r.syntax = .any;
        return r;
    }
    const words = if (p.findAttr("choices")) |c| c.values else &.{};
    const listed = r.original.len == 0 or eql(u8, r.original, default) or has(words, r.original);
    if (eql(u8, kind, "choice") and words.len > 0 and listed) {
        r.control = .choice;
        r.syntax = .any;
        r.choices = try choices(s, r.hint, words);
    }
    return r;
}

/// How the text of a parameter of `kind` is read.
pub fn syntaxOf(kind: []const u8) router.form.Syntax {
    const templated = eql(u8, kind, "string") or eql(u8, kind, "choice");
    return if (templated) .template else .expr;
}

/// The value the cell computes for parameter `key` of instance `rec`.
pub fn fixedText(
    e: *const Editor,
    s: Allocator,
    rec: *const RecordBuf,
    key: []const u8,
) Allocator.Error![]const u8 {
    return eval_text.shown(s, evaluated(e, rec, key) orelse return "?", "");
}

/// The default first, then the words that are not it.
fn choices(s: Allocator, default: []const u8, words: []const []const u8) ![]const Choice {
    var out: std.ArrayList(Choice) = try .initCapacity(s, words.len + 1);
    const label = try std.fmt.allocPrint(s, "{s} (default)", .{default});
    out.appendAssumeCapacity(.{ .value = "", .label = label });
    for (words) |w| {
        if (!eql(u8, w, default)) out.appendAssumeCapacity(.{ .value = w, .label = w });
    }
    assert(out.items.len >= 1);
    return out.items;
}

/// Whether a text is what a check box stores.
pub fn isFlag(v: []const u8) bool {
    return eql(u8, v, "true") or eql(u8, v, "false");
}

fn has(words: []const []const u8, v: []const u8) bool {
    for (words) |w| if (eql(u8, w, v)) return true;
    return false;
}

/// What Virtuoso derived for parameter `key` (`cached <key> <value> <digest>`), if anything.
fn cached(rec: *const RecordBuf, key: []const u8) ?[]const u8 {
    for (rec.attrs) |at| {
        if (eql(u8, at.key, "cached") and at.values.len > 1 and eql(u8, at.values[0], key)) {
            return at.values[1];
        }
    }
    return null;
}

/// Instance `rec` in the active elab state: its cell's interface and its nodes' first.
const Elaborated = struct { st: *const elab.CellState, iface: *const elab.Iface, row: u32 };

fn elaborated(e: *const Editor, rec: *const RecordBuf) ?Elaborated {
    const st = e.elab.current(e) orelse return null;
    const h, _ = e.active() orelse return null;
    const loc = e.project.doc(h).?.locate(.inst, rec.fields[0]) orelse return null;
    if (loc.row >= st.inst_iface.items.len) return null;
    const at = st.inst_iface.items[loc.row];
    if (at == elab.values.NONE) return null;
    return .{ .st = st, .iface = &st.ifaces.items[at], .row = loc.row };
}

/// The value parameter `key` of instance `rec` has now; null when it has none or is in error.
fn evaluated(e: *const Editor, rec: *const RecordBuf, key: []const u8) ?expr.Value {
    const x = elaborated(e, rec) orelse return null;
    const k = x.iface.param(x.st.names.find(key) orelse return null) orelse return null;
    const n = x.st.graph.instParam(x.row, k) orelse return null;
    return x.st.graph.vals.items[n].value(&x.st.names);
}

/// Says of row `r` of `rec` what its text is worth and what is wrong with it: what is typed is
/// read here, what is stored is what elab and the checks say of it.
pub fn check(e: *const Editor, s: Allocator, h: DocHandle, rec: *const RecordBuf, r: *Row) !void {
    assert(r.control != .fixed);
    r.worth = "";
    r.problem = "";
    r.tone = .warn;
    if (r.mixed.len > 0 and !r.touched) return; // each its own: the checks name it
    if (r.mixed.len == 0 and eql(u8, r.value, r.original)) return stored(e, s, rec, r);
    switch (r.syntax) {
        .any => {},
        .record => try checkRecord(e, s, h, rec, r),
        .name => try checkName(e, h, rec, r),
        .cell => _ = e.project.resolve(h, r.value) catch |err| return bad(r, switch (err) {
            error.E001 => NO_CELL,
            else => try sentence(s, doc.Code.fromError(err).meaning()),
        }),
        .expr, .template => try expression(e, s, rec, r),
    }
}

fn bad(r: *Row, why: []const u8) void {
    assert(why.len > 0);
    r.problem = why;
    r.tone = .bad;
}

/// A row as it is stored: its evaluated value when its text does not say it, and its findings.
fn stored(e: *const Editor, s: Allocator, rec: *const RecordBuf, r: *Row) !void {
    if (rec.kind != .inst) return;
    if (r.group == .unknown) {
        r.problem = "Not used: clear it to remove it";
        return;
    }
    const text = if (r.value.len > 0) r.value else r.hint;
    if (r.syntax == .expr and !literal(text)) {
        if (evaluated(e, rec, r.to.attr)) |v| r.worth = try worth(s, v);
    }
    const st = e.elab.current(e) orelse return;
    const h, _ = e.active() orelse return;
    const id = doc.ObjId.find(rec.fields[0], &e.project.doc(h).?.strings) orelse return;
    assert(r.problem.len == 0);
    for (st.violations.rows.items) |v| {
        if (v.object != id or v.detail == elab.names.NONE) continue;
        const mine = switch (v.code) {
            .E001 => r.syntax == .cell,
            .E009 => r.syntax == .name,
            .E005, .E006, .E008, .E032, .E038, .E039 => r.group == .params and
                v.param != elab.names.NONE and eql(u8, st.names.get(v.param), r.to.attr),
            else => false, // its pins' are the Connections'
        };
        if (!mine) continue;
        const val = if (v.code == .E005) evaluated(e, rec, r.to.attr) else null;
        const limit = if (val) |n| try outside(e, s, rec, r.to.attr, n) else null;
        r.problem = limit orelse try sentence(s, st.names.get(v.detail));
        if (v.code == .E001 or v.code == .E008 or v.code == .E009) r.tone = .bad;
        return;
    }
    if (r.syntax == .template) try unknownWord(e, s, st, r);
}

/// Whether a text is a number or a word as it stands: what it is worth says nothing more.
fn literal(text: []const u8) bool {
    return text.len == 0 or isFlag(text) or expr.num_text.parseNum(text) == .ok;
}

fn worth(s: Allocator, v: expr.Value) ![]const u8 {
    return std.fmt.allocPrint(s, "= {s}", .{try eval_text.shown(s, v, "")});
}

/// An instance's name: one word no other instance of the cell has.
fn checkName(e: *const Editor, h: DocHandle, rec: *const RecordBuf, r: *Row) !void {
    assert(rec.kind == .inst);
    if (r.value.len == 0) return bad(r, "An instance needs a name");
    if (std.mem.indexOfAny(u8, r.value, " \t") != null) return bad(r, "A name is one word");
    const d = e.project.doc(h) orelse return;
    for (d.instances.items(.name), d.instances.items(.id)) |n, id| {
        if (!eql(u8, d.strings.get(n), r.value)) continue;
        const me = doc.ObjId.find(rec.fields[0], &d.strings);
        if (me == null or id != me.?) return bad(r, "Another instance has this name");
    }
}

/// A field of another record, checked as a file with it would be.
fn checkRecord(e: *const Editor, s: Allocator, h: DocHandle, rec: *const RecordBuf, r: *Row) !void {
    assert(rec.kind != .inst);
    const d = e.project.doc(h) orelse return;
    if (try props_record.check(s, d.kind, rec, r)) |why| bad(r, try sentence(s, why));
}

/// A parameter's text in the scope of the cell the instance is in: an expression and its constant
/// bounds, or a template.
fn expression(e: *const Editor, s: Allocator, rec: *const RecordBuf, r: *Row) !void {
    assert(r.to == .attr);
    if (r.value.len == 0) return; // the default
    const st = e.elab.current(e) orelse return;
    var d: expr.Diag = .init(s);
    if (r.syntax == .template) {
        eval_text.checkTemplate(e.gpa, s, st, r.value, &d) catch |err| return refuse(s, r, &d, err);
        return unknownWord(e, s, st, r);
    }
    const src = try eval_text.withoutUnit(s, r.value, r.unit) orelse r.value;
    const v = eval_text.eval(e.gpa, s, st, src, elab_step.funcsOf(e), &d) catch |err| {
        return refuse(s, r, &d, err);
    };
    if (!literal(src)) r.worth = try worth(s, v);
    if (try outside(e, s, rec, r.to.attr, v)) |why| r.problem = why;
}

/// Warns of row `r` when it is a quantity (it has a unit) whose text is one word that names nothing
/// here: it goes into the netlist as it is, where only a `.param` of a bench can give it a value.
fn unknownWord(
    e: *const Editor,
    s: Allocator,
    st: *const elab.CellState,
    r: *Row,
) Allocator.Error!void {
    if (r.unit.len == 0 or r.value.len == 0 or !std.ascii.isAlphabetic(r.value[0])) return;
    for (r.value) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return;
    const h, _ = e.active() orelse return;
    const d = e.project.doc(h) orelse return;
    for (0..d.tableLen(.codes)) |i| {
        const code = try d.record(s, .at(.codes, @intCast(i)));
        for (code.verbatim) |line| if (std.ascii.findIgnoreCase(line, r.value) != null) return;
    }
    var why: expr.Diag = .init(s);
    _ = eval_text.eval(e.gpa, s, st, r.value, elab_step.funcsOf(e), &why) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        r.problem = try sentence(s, why.msg);
    };
}

/// How `v` is outside the constant bounds of parameter `key` of instance `rec`; null when inside.
fn outside(
    e: *const Editor,
    s: Allocator,
    rec: *const RecordBuf,
    key: []const u8,
    v: expr.Value,
) Allocator.Error!?[]const u8 {
    assert(key.len > 0);
    const x = elaborated(e, rec) orelse return null;
    const k = x.iface.param(x.st.names.find(key) orelse return null) orelse return null;
    const num: f64 = switch (v) {
        .num => |n| n,
        .int => |i| @floatFromInt(i),
        else => return null,
    };
    for ([_]usize{ elab.iface.MIN, elab.iface.MAX }) |which| {
        const at = (x.iface.boundKonst(k, which) orelse continue).asF64() orelse continue;
        const low = which == elab.iface.MIN;
        if (if (low) num >= at else num <= at) continue;
        const limit = try eval_text.shown(s, .{ .num = at }, "");
        const f = "{s} the {s} {s}";
        const words: [2][]const u8 = if (low) .{ "Below", "minimum" } else .{ "Above", "maximum" };
        return try std.fmt.allocPrint(s, f, .{ words[0], words[1], limit });
    }
    return null;
}

fn refuse(s: Allocator, r: *Row, d: *const expr.Diag, err: expr.Error) Allocator.Error!void {
    if (err == error.OutOfMemory) return error.OutOfMemory;
    bad(r, try sentence(s, d.msg));
}

/// Diagnostics a circuit designer reads better in other words: how one starts, up to the name it
/// quotes, and what is said before and after that name.
const SAID = [_][3][]const u8{
    .{ "unknown identifier `", "This cell has no parameter or variable ", "" },
    .{ "unknown function `", "There is no function ", "" },
    .{
        "bad SI suffix (trailing letters are not accepted): `",
        "",
        " is not a number: the suffixes are f p n u m k meg g t",
    },
};

/// A diagnostic as a sentence: without the code of an inner one (`X004: `) and without backticks.
fn sentence(s: Allocator, diagnostic: []const u8) Allocator.Error![]const u8 {
    var msg = diagnostic;
    const inner = msg.len > 6 and std.mem.eql(u8, msg[4..6], ": ") and
        std.ascii.isUpper(msg[0]) and std.ascii.isDigit(msg[1]) and std.ascii.isDigit(msg[3]);
    if (inner) msg = msg[6..];
    assert(msg.len > 0);
    for (SAID) |x| {
        if (!std.mem.startsWith(u8, msg, x[0])) continue;
        const quoted = std.mem.sliceTo(msg[x[0].len..], '`');
        return std.mem.concat(s, u8, &.{ x[1], quoted, x[2] });
    }
    const out = try s.alloc(u8, std.mem.replacementSize(u8, msg, "`", ""));
    _ = std.mem.replace(u8, msg, "`", "", out);
    if (msg[0] != '`') out[0] = std.ascii.toUpper(out[0]); // a quoted name keeps its case
    return out;
}

test "a diagnostic is said as a sentence" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    for ([_][2][]const u8{
        .{ "X004: unknown identifier `nope`", "This cell has no parameter or variable nope" },
        .{
            "bad SI suffix (trailing letters are not accepted): `0.5q`",
            "0.5q is not a number: the suffixes are f p n u m k meg g t",
        },
        .{ "`max` needs a number, got str", "max needs a number, got str" },
        .{ "expected `)`", "Expected )" },
    }) |c| try std.testing.expectEqualStrings(c[1], try sentence(arena.allocator(), c[0]));
}
