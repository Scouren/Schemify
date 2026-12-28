//! `skill.read`: the skills there are, or one's text without its front matter, a piece at a
//! time, with the files beside it, or one of those. What the history holds already is not given
//! twice (`skills.Loaded`); a summary restart forgets that. Paths stay inside the skill's folder
//! (`skills.extra`). Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const json = @import("../../../entity/json/json.zig");
const toolcenter = @import("../../../entity/toolcenter/toolcenter.zig");
const call_mod = @import("call.zig");
const reply = @import("reply.zig");
const skills = @import("../agent/skills.zig");
const Harness = call_mod.Harness;
const Reply = call_mod.Reply;
const Out = std.ArrayList(u8);

/// Bytes of text one answer holds, as JSON writes them: the files and names take the rest of
/// the 16 KiB a result may have.
const PIECE_MAX = 10 << 10;
/// Bytes of the list of files.
const FILES_MAX = 4 << 10;

/// Bytes of the list of skills, a line each.
const LIST_MAX = 8 << 10;

const NONE = "no skill of that name: a call with no name lists them";
const THEIRS = "only the person calls it, with its /name";

/// Answers the call.
pub fn read(h: *Harness, a: Allocator, args: toolcenter.Args) Allocator.Error!Reply {
    if (h.ports.ctx == null) return reply.notYet(a, "skill.read");
    const name = args.optStr("name") orelse "";
    if (name.len == 0) {
        var said: Out = .empty;
        try skills.index(a, &said, try skills.list(h, a), LIST_MAX);
        var out: Out = .empty;
        try out.appendSlice(a, "{\"skills\":");
        try json.writeStr(said.items, a, &out);
        try out.append(a, '}');
        return .{ .done = out.items };
    }
    const s = switch (try skills.look(h, a, name)) {
        .ok => |s| s,
        .none => return fail(a, name, NONE),
        .err => |why| return fail(a, name, why),
    };
    const whole = skills.keyOf(&s, "", s.text, null);
    if (!h.skills.may(&s)) return fail(a, name, if (s.trusted) THEIRS else NONE);
    const file = args.optStr("file") orelse "";
    const text = if (file.len == 0) s.text else switch (try skills.extra(h, a, &s, file)) {
        .ok => |x| x,
        .err => |why| return fail(a, name, why),
    };
    const from = start(text, @intCast(args.int("offset", 0)));
    const key = skills.keyOf(&s, file, text, from);
    if (h.skills.has(key) or (file.len == 0 and h.skills.has(whole))) {
        return .{ .done = "{\"already_loaded\":true,\"note\":\"its text is above, unchanged\"}" };
    }
    try h.skills.add(h.gpa, key);
    const own = try h.gpa.dupe(u8, s.name);
    errdefer h.gpa.free(own);
    try h.skills.fresh.append(h.gpa, own);
    try skills.usedNow(h, a, &s);
    return .{ .done = try piece(h, a, &s, file, text, from) };
}

/// The answer: the text from `from`, then where it goes on, or what files there are.
fn piece(
    h: *Harness,
    a: Allocator,
    s: *const skills.Skill,
    file: []const u8,
    text: []const u8,
    from: usize,
) Allocator.Error![]const u8 {
    assert(from <= text.len);
    const to = fitting(text, from);
    var safe: Out = .empty;
    try skills.inert(a, &safe, text[from..to]);
    var out: Out = .empty;
    try out.appendSlice(a, "{\"skill\":");
    try json.writeStr(s.name, a, &out);
    if (file.len > 0) try reply.field(a, &out, "file", file);
    try out.print(a, ",\"bytes\":{d},\"offset\":{d},\"text\":", .{ text.len, from });
    try json.writeStr(safe.items, a, &out);
    if (to < text.len) try out.print(a, ",\"more\":\"offset {d}\"", .{to});
    const others = if (file.len == 0 and to == text.len) try skills.extras(h, a, s) else &.{};
    if (others.len > 0) {
        try out.appendSlice(a, ",\"files\":[");
        const begin = out.items.len;
        for (others, 0..) |x, i| {
            if (out.items.len - begin > FILES_MAX) break;
            try out.appendSlice(a, if (i > 0) ",{\"file\":" else "{\"file\":");
            try json.writeStr(x.path, a, &out);
            try out.print(a, ",\"bytes\":{d}}}", .{x.size});
        }
        try out.append(a, ']');
    }
    try out.append(a, '}');
    return out.items;
}

/// `offset`, at a character of `text`.
fn start(text: []const u8, offset: usize) usize {
    var i = @min(offset, text.len);
    while (i > 0 and i < text.len and text[i] & 0xC0 == 0x80) i -= 1;
    return i;
}

/// The end of the piece from `from`: at most `PIECE_MAX` bytes of JSON, at a character.
fn fitting(text: []const u8, from: usize) usize {
    var used: usize = 0;
    var to = from;
    while (to < text.len) {
        const c = text[to];
        // A tag the harness writes gets one byte more (`skills.inert`).
        const cost: usize = switch (c) {
            '"', '\\', '\n', '<' => 2,
            0...9, 11...31 => 6,
            else => 1,
        };
        if (used + cost > PIECE_MAX) break;
        used += cost;
        to += 1;
    }
    while (to < text.len and text[to] & 0xC0 == 0x80) to -= 1;
    assert(to > from or from == text.len);
    return to;
}

fn fail(a: Allocator, name: []const u8, why: []const u8) Allocator.Error!Reply {
    const shown = skills.clip(name, 80);
    return .{ .err = try std.fmt.allocPrint(a, "skill.read: {s}: {s}", .{ shown, why }) };
}
