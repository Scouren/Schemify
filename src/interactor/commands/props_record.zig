//! The properties form's rows of every object but an instance: its text, then one row per attribute
//! the record's schema gives one value (a bool is a check box, listed words a dropdown), so an
//! attribute the format gains is a row here with no code. `check` says of a typed text what a file
//! with it would be told. Texts in the form's arena.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../../entity/doc/doc.zig");
const format = @import("../../entity/format/format.zig");
const router = @import("../../router/dialog.zig");
const RecordBuf = doc.RecordBuf;
const Row = router.form.Row;
const Choice = router.form.Choice;
const Kind = @FieldType(RecordBuf, "kind");
const eql = std.mem.eql;

/// What the object reads like without an attribute, as the canvas draws it (`scene/symbols.zig`,
/// `scene/draw.zig`).
const DEFAULTS = [_][2][]const u8{ .{ "layer", "4" }, .{ "width", "1" }, .{ "dash", "0" } };

/// What attributes mean, where the word does not say it.
const TIPS = [_][2][]const u8{
    .{ "layer", "the drawing layer, 0 to 21: its colour and whether it is shown" },
    .{ "width", "line width, 1 to 4" },
    .{ "dash", "dash length, 1 to 15; 0 is a solid line" },
    .{ "size", "text size" },
    .{ "domain", "what the pin carries" },
    .{ "inherit", "the net the pin joins by itself in the cells that place the symbol" },
    .{ "number", "the pin's number on its package" },
};

/// The numbers an attribute takes, as docs/spec/format.md has them: a file may hold others, which
/// are drawn as the nearest of these or not at all.
const Range = struct { key: []const u8, lo: f64, hi: f64, say: []const u8 };
const RANGES = [_]Range{
    .{ .key = "layer", .lo = 0, .hi = 21, .say = "Type a whole number from 0 to 21" },
    .{ .key = "width", .lo = 1, .hi = 4, .say = "Type a whole number from 1 to 4" },
    .{ .key = "dash", .lo = 0, .hi = 15, .say = "Type a whole number from 0 to 15" },
    .{ .key = "size", .lo = 0.01, .hi = 100, .say = "Type a number from 0.01 to 100, such as 0.4" },
};

/// A port's attribute that says which way it goes. `props_cmd` shows and stores its pin's direction
/// when the symbol has one.
pub const DIR = "dir";

/// The text of a record of `kind`: its label and its positional field.
fn textField(kind: Kind) ?struct { []const u8, u32 } {
    return switch (kind) {
        .label, .port => .{ "Net", 4 },
        .text => .{ "Text", 4 },
        .stext => .{ "Text", 3 },
        .pin => .{ "Name", 0 },
        else => null,
    };
}

/// What `rec` is called in the form's head, and the word beside it.
pub fn title(rec: *const RecordBuf) [2][]const u8 {
    const f = if (textField(rec.kind)) |x| rec.fields[x[1]] else "";
    return switch (rec.kind) {
        .label, .port, .pin => if (f.len > 0) .{ f, @tagName(rec.kind) } else .{ heading(rec), "" },
        else => .{ heading(rec), "" },
    };
}

/// What kind of object `rec` is.
pub fn heading(rec: *const RecordBuf) []const u8 {
    assert(rec.kind != .inst);
    const kind = if (rec.kind == .shape)
        std.meta.stringToEnum(Kind, rec.fields[1]) orelse .shape
    else
        rec.kind;
    return switch (kind) {
        .label => "Label",
        .port => "Port",
        .text, .stext => "Text",
        .wire => "Wire",
        .pin => "Pin",
        .line => "Line",
        .rect => "Rectangle",
        .arc => "Arc",
        .circle => "Circle",
        .poly => "Polygon",
        else => "Shape",
    };
}

/// The rows of `rec`, in `s`.
pub fn rows(s: Allocator, rec: *const RecordBuf) Allocator.Error![]Row {
    assert(rec.kind != .inst);
    const schema = rec.kind.schema();
    var out: std.ArrayList(Row) = .empty;
    if (textField(rec.kind)) |x| try out.append(s, .{
        .group = .object,
        .syntax = .record,
        .to = .{ .field = x[1] },
        .label = x[0],
        .original = try s.dupe(u8, rec.fields[x[1]]),
    });
    if (rec.kind == .pin) try out.append(s, .{
        .group = .object,
        .control = .choice,
        .to = .{ .field = 1 },
        .label = "Direction",
        .choices = try words(s, schema.fields.fixed[1].choice, ""),
        .original = try s.dupe(u8, rec.fields[1]),
    });
    for (schema.attrs) |*at| if (hasRow(rec, at)) try out.append(s, try attribute(s, rec, at));
    if (rec.kind == .port) for (out.items) |*r| if (r.to == .attr and eql(u8, r.to.attr, DIR)) {
        r.label = "Direction";
        r.default = "";
        r.choices = try words(s, schema.attr(DIR).?.schema.shape.fixed[0].choice, "");
    };
    return out.items;
}

/// Whether attribute `at` is one value the object's form has a use for.
fn hasRow(rec: *const RecordBuf, at: *const format.AttrSchema) bool {
    if (at.repeat or at.shape.fixed.len != 1 or at.shape.rest != .none) return false;
    assert(at.key.len > 0);
    if (rec.kind != .shape) return true;
    const form = rec.fields[1];
    if (eql(u8, at.key, "closed")) return eql(u8, form, "poly");
    return !(eql(u8, at.key, "fill") and eql(u8, form, "line"));
}

fn attribute(s: Allocator, rec: *const RecordBuf, at: *const format.AttrSchema) !Row {
    const label = try s.dupe(u8, at.key);
    label[0] = std.ascii.toUpper(label[0]);
    assert(at.shape.fixed.len == 1);
    const stored = if (rec.findAttr(at.key)) |x| x.values[0] else "";
    var r: Row = .{
        .group = .object,
        .to = .{ .attr = at.key },
        .label = label,
        .tip = for (TIPS) |t| {
            if (eql(u8, t[0], at.key)) break t[1];
        } else "",
        .original = try s.dupe(u8, stored),
    };
    switch (at.shape.fixed[0]) {
        .bool => {
            r.control = .flag;
            r.default = "false";
        },
        .choice => |list| {
            r.control = .choice;
            r.default = list[0];
            r.choices = try words(s, list, list[0]);
        },
        else => {
            r.syntax = .record;
            r.default = defaultOf(rec.kind, at.key);
            r.hint = r.default;
        },
    }
    return r;
}

fn defaultOf(kind: Kind, key: []const u8) []const u8 {
    if (eql(u8, key, "size")) return if (kind == .stext) "0.3" else "0.4";
    if (eql(u8, key, "layer") and kind == .stext) return "3";
    for (DEFAULTS) |d| if (eql(u8, d[0], key)) return d[1];
    return "";
}

/// The words of a schema's list; `default` first, as what nothing stored means ("": none does).
fn words(s: Allocator, list: []const []const u8, default: []const u8) ![]const Choice {
    var out: std.ArrayList(Choice) = try .initCapacity(s, list.len);
    if (default.len > 0) out.appendAssumeCapacity(.{
        .value = "",
        .label = try std.fmt.allocPrint(s, "{s} (default)", .{default}),
    });
    for (list) |w| {
        if (!eql(u8, w, default)) out.appendAssumeCapacity(.{ .value = w, .label = w });
    }
    assert(out.items.len == list.len);
    return out.items;
}

/// What is wrong with number `text` for attribute `key`; null: nothing, or it takes no number.
fn outOfRange(key: []const u8, text: []const u8) ?[]const u8 {
    const x = for (RANGES) |x| {
        if (eql(u8, x.key, key)) break x;
    } else return null;
    const v = std.fmt.parseFloat(f64, text) catch return x.say;
    const whole = !eql(u8, key, "size");
    const fits = v >= x.lo and v <= x.hi and (!whole or v == @round(v)); // not for NaN
    return if (fits) null else x.say;
}

/// What a file with row `r`'s text in `rec` would be told; null when it is taken.
pub fn check(
    s: Allocator,
    file: format.FileKind,
    rec: *const RecordBuf,
    r: *const Row,
) Allocator.Error!?[]const u8 {
    var with = rec.*;
    switch (r.to) {
        .field => |i| {
            if (r.value.len == 0) return "This cannot be empty";
            with.fields = try s.dupe([]const u8, rec.fields);
            with.fields[i] = r.value;
        },
        .attr => |k| {
            if (r.value.len == 0) return null; // the attribute goes
            if (outOfRange(k, r.value)) |why| return why;
            var attrs: std.ArrayList(doc.Attr) = .empty;
            for (rec.attrs) |a| if (!eql(u8, a.key, k)) try attrs.append(s, a);
            const values = try s.dupe([]const u8, &.{r.value});
            try attrs.append(s, .{ .key = k, .values = values });
            with.attrs = attrs.items;
        },
    }
    assert(with.kind == rec.kind);
    return if (doc.record.checkRecord(&with, file)) |why| why.detail else null;
}
