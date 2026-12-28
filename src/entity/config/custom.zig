//! The tools file's `schemify.tool` and `schemify.step` rows: a call's fields in (from the strict
//! reader's tokens or from Lua's table), a `Custom` program or a check's `Step` out, and back to
//! the one line the writer emits. Strings live in the caller's arena.

const std = @import("std");
const assert = std.debug.assert;

const programs = @import("programs.zig");
const settings = @import("settings.zig");
const table = @import("table.zig");
const tools = @import("tools.zig");

const Allocator = std.mem.Allocator;
const Custom = programs.Custom;
const Role = programs.Role;
const Step = programs.Step;
const Res = table.Res;

/// A field's value: a string, or a list of strings.
pub const Val = union(enum) {
    str: []const u8,
    list: []const []const u8,
    /// `{ NAME = "value", … }`, in file order.
    map: []const [2][]const u8,
};
/// One field of a call, in order; names unique.
pub const Field = struct { name: []const u8, value: Val };

/// `schemify.tool(name, fields)`'s program, or the refusal.
// tidy: allow-fn(allocation-in-loop, missing-reserve) error paths; templates counted as read
pub fn customFrom(arena: Allocator, name: []const u8, fields: []const Field) !Res(Custom) {
    var c: Custom = .{ .name = name, .path = "", .roles = .{} };
    var templates: std.ArrayList(programs.Template) = .empty;
    for (fields) |f| {
        const k = f.name;
        if (std.mem.eql(u8, k, "path") and f.value == .str) {
            c.path = f.value.str;
        } else if (std.mem.eql(u8, k, "host") and f.value == .str) {
            c.host = f.value.str;
        } else if (std.mem.eql(u8, k, "probe") and f.value == .str) {
            c.probe = f.value.str;
        } else if (std.mem.eql(u8, k, "roles") and f.value == .list) {
            for (f.value.list) |w| {
                const r = Role.parse(w) orelse return .{
                    .err = try std.fmt.allocPrint(arena, "`{s}`: not a role", .{w}),
                };
                c.roles.bits |= programs.Roles.of(&.{r}).bits;
            }
        } else if (f.value == .str) {
            const r = Role.parse(k);
            if (r == null or r.?.checkIndex() == null) return .{
                .err = try std.fmt.allocPrint(arena, "`{s}`: not a tool field", .{k}),
            };
            try templates.append(arena, .{ .role = r.?, .args = f.value.str });
            c.roles.bits |= programs.Roles.of(&.{r.?}).bits; // what it has arguments for, it does
        } else return .{ .err = try std.fmt.allocPrint(arena, "`{s}`: a string", .{k}) };
    }
    std.mem.sort(programs.Template, templates.items, {}, lessRole);
    c.templates = templates.items;
    if (try programs.customRefusal(arena, &c)) |why| return .{ .err = why };
    assert(c.templates.len <= 4);
    return .{ .ok = c };
}

fn lessRole(_: void, a: programs.Template, b: programs.Template) bool {
    return @backingInt(a.role) < @backingInt(b.role);
}

/// `schemify.step(role, fields)`'s check and pick, or the refusal.
// tidy: allow-fn(allocation-in-loop) error path: one message, then return
pub fn stepFrom(
    arena: Allocator,
    role: []const u8,
    fields: []const Field,
) !Res(struct { Role, Step }) {
    const r = Role.parse(role) orelse return .{
        .err = try std.fmt.allocPrint(arena, "`{s}`: not a check", .{role}),
    };
    var s: Step = .{};
    for (fields) |f| {
        if (f.value != .str) return .{
            // tidy: allow(allocation-in-loop) error path: one message, then return
            .err = try std.fmt.allocPrint(arena, "`{s}`: a string", .{f.name}),
        };
        const v = f.value.str;
        if (std.mem.eql(u8, f.name, "tool")) {
            s.tool = v;
        } else if (std.mem.eql(u8, f.name, "deck")) {
            s.deck = v;
        } else if (std.mem.eql(u8, f.name, "args")) {
            s.args = v;
        } else if (std.mem.eql(u8, f.name, "host")) {
            s.host = v;
        } else if (std.mem.eql(u8, f.name, "setup")) {
            s.setup = v;
        } else return .{
            // tidy: allow(allocation-in-loop) error path: one message, then return
            .err = try std.fmt.allocPrint(arena, "`{s}`: not a step field", .{f.name}),
        };
    }
    if (try stepRefusal(arena, r, s)) |why| return .{ .err = why };
    assert(r.checkIndex() != null);
    return .{ .ok = .{ r, s } };
}

/// A project's tools file: its `schemify.step` rows only, one warning per other row.
pub fn projectRows(a: Allocator, src: []const u8, notes: *std.ArrayList([]const u8)) !tools.Tools {
    var t = try tools.Tools.parse(a, src, notes);
    var i: usize = 0;
    while (i < t.rows.items.len) {
        if (t.rows.items[i] == .step) {
            i += 1;
            continue;
        }
        _ = t.rows.orderedRemove(i);
        try notes.append(a, "project tools.lua: only schemify.step rows (program rows are " ++
            "your own init.lua's)");
    }
    for (t.rows.items) |r| assert(r == .step);
    return t;
}

/// Why `s` cannot be check `role`'s step, or null.
// tidy: allow-fn(allocation-in-loop) error path: one message, then return
pub fn stepRefusal(arena: Allocator, role: Role, s: Step) !?[]const u8 {
    const w = role.word();
    if (role.checkIndex() == null) return try std.fmt.allocPrint(arena, "`{s}`: not a check", .{w});
    const kind = table.SimKind.parse(s.tool);
    if (kind) |k| if (!programs.program(k).roles.has(role)) {
        return try std.fmt.allocPrint(arena, "`{s}` does not run {s}", .{ s.tool, w });
    };
    if (s.tool.len != 0 and kind == null and !programs.validToolName(s.tool)) {
        return try std.fmt.allocPrint(arena, "`{s}`: not a tool", .{s.tool});
    }
    for ([_][]const u8{ s.tool, s.deck, s.args, s.host, s.setup }) |x| {
        if (hasControl(x)) return try std.fmt.allocPrint(arena, "`{s}`: a control character", .{w});
    }
    if (s.host.len != 0 and !programs.validHost(s.host)) {
        return try std.fmt.allocPrint(arena, "`{s}`: `host` must be `[user@]host`", .{w});
    }
    return null;
}

/// Whether `s` holds a Unicode control character (Rust `contains(char::is_control)`).
pub fn hasControl(s: []const u8) bool {
    var i: usize = 0;
    while (i < s.len) {
        const n = std.unicode.utf8ByteSequenceLength(s[i]) catch 1;
        const cp = std.unicode.utf8Decode(s[i..@min(s.len, i + n)]) catch s[i];
        if (settings.isControl(cp)) return true;
        i += n;
    }
    assert(i >= s.len);
    return false;
}

/// Appends `c`'s line.
// tidy: allow-fn(allocation-in-loop) a writer: length known only as written
pub fn writeCustom(gpa: Allocator, out: *std.ArrayList(u8), c: *const Custom) !void {
    const start = out.items.len;
    try out.appendSlice(gpa, "schemify.tool(");
    try settings.quote(gpa, out, c.name);
    try out.appendSlice(gpa, ", { ");
    if (c.host) |h| {
        try out.appendSlice(gpa, "host = ");
        try settings.quote(gpa, out, h);
        try out.appendSlice(gpa, ", ");
    }
    try out.appendSlice(gpa, "path = ");
    try settings.quote(gpa, out, c.path);
    if (c.probe.len != 0) {
        try out.appendSlice(gpa, ", probe = ");
        try settings.quote(gpa, out, c.probe);
    }
    try out.appendSlice(gpa, ", roles = { ");
    var first = true;
    for (Role.ALL) |r| {
        if (!c.roles.has(r)) continue;
        if (!first) try out.appendSlice(gpa, ", ");
        try settings.quote(gpa, out, r.word());
        first = false;
    }
    try out.appendSlice(gpa, " }");
    for (c.templates) |t| {
        try out.print(gpa, ", {s} = ", .{t.role.word()});
        try settings.quote(gpa, out, t.args);
    }
    try out.appendSlice(gpa, " })\n");
    assert(std.mem.count(u8, out.items[start..], "\n") == 1);
}

/// Appends check `role`'s step line.
pub fn writeStep(gpa: Allocator, out: *std.ArrayList(u8), role: Role, s: Step) !void {
    const start = out.items.len;
    try out.appendSlice(gpa, "schemify.step(");
    try settings.quote(gpa, out, role.word());
    try out.appendSlice(gpa, ", { tool = ");
    try settings.quote(gpa, out, s.tool);
    for ([_]struct { []const u8, []const u8 }{
        .{ "deck", s.deck }, .{ "args", s.args }, .{ "host", s.host }, .{ "setup", s.setup },
    }) |kv| {
        if (kv[1].len == 0) continue;
        try out.print(gpa, ", {s} = ", .{kv[0]});
        try settings.quote(gpa, out, kv[1]);
    }
    try out.appendSlice(gpa, " })\n");
    assert(std.mem.count(u8, out.items[start..], "\n") == 1);
}
