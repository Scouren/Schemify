//! Plan mode: the agent reads and runs, and ends with a plan: a
//! Markdown file of the project (`plans/<name>.md`), staged with `file.stage` as any file is. The
//! person reads it as a card, edits it there, and builds it. Being a file it outlives a summary,
//! a new chat and the app. The person's words win: a plan they edited is not staged over before
//! the agent was told what it says now.
//!
//! The door asks `refusal` before its gate, so no ask, no rule and no mode of the person's answers
//! a call Plan mode does not let through; agents it spawns are held to the same. Allocation
//! failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const toolcenter = @import("../../../entity/toolcenter/toolcenter.zig");
const call_mod = @import("../tools/call.zig");
const errors = @import("../tools/errors.zig");
const Harness = call_mod.Harness;
const Out = std.ArrayList(u8);

/// Where a plan is, in the project.
pub const DIR = "plans/";
/// Bytes of a plan (`file.stage`'s text as the model may read it back).
pub const TEXT_MAX = 16 << 10;
const NAME_MAX = 64;

/// What a message sent in Plan mode ends with.
pub const FRAMING = "Mode: Plan. Read and simulate what you need; the app refuses every tool " ++
    "that changes something. Ask the person when a requirement is open. When you know how to do " ++
    "it, write the plan with file.stage to plans/<name>.md (what is asked and its numbers, the " ++
    "circuit and why, the sizing and what it rests on, the steps in order, how each is checked) " ++
    "and end your turn: the person edits it, and builds it from there.";
const DENIED = "denied in Plan mode: {s} changes something. Read and simulate, then put the " ++
    "plan in plans/<name>.md with file.stage and end your turn";
const EDITED = "refused: the person edited the plan, and their words stand. {s} now reads:\n" ++
    "{s}\nStage it again only with their edits in it";
const TOLD = "The person edited the plan. {s} now reads:\n{s}\n";

/// Plan mode of one conversation, and the plan its card shows.
// tidy: allow-fn(bool-heavy-struct) one row per conversation, never a table
pub const Plan = struct {
    on: bool = false,
    /// The staged file that is the plan (0: none), and its text as the person has it.
    id: u32 = 0,
    text: Out = .empty,
    /// They changed it since it was staged, and since the agent was last told.
    dirty: bool = false,
    edited: bool = false,

    /// Frees the text.
    pub fn deinit(p: *Plan, gpa: Allocator) void {
        p.text.deinit(gpa);
        p.* = undefined;
    }

    /// A new conversation has no plan.
    pub fn clear(p: *Plan) void {
        p.id = 0;
        p.text.clearRetainingCapacity();
        p.dirty = false;
        p.edited = false;
        assert(p.text.items.len == 0);
    }
};

/// Whether project-relative `rel` is a plan's path: `plans/<name>.md`, the name plain.
pub fn named(rel: []const u8) bool {
    const rest = std.mem.cutPrefix(u8, rel, DIR) orelse return false;
    const name = std.mem.cutSuffix(u8, rest, ".md") orelse return false;
    if (name.len == 0 or name.len > NAME_MAX or name[0] == '.') return false;
    for (name) |c| {
        const plain = std.ascii.isAlphanumeric(c) or c == '-' or c == '_' or c == '.';
        if (!plain) return false;
    }
    return true;
}

/// Why the door does not let a call through.
pub const No = struct { class: errors.Class, why: []const u8 };

/// Why the door does not let this call through, in `a`; null: it may go on to the gate.
pub fn refusal(
    h: *Harness,
    a: Allocator,
    t: *const toolcenter.Tool,
    args: toolcenter.Args,
) Allocator.Error!?No {
    assert(t.name.len > 0);
    const stages = std.mem.eql(u8, t.name, "file.stage");
    if (stages) if (try overEdit(h, a, args.str("path"))) |why| {
        return .{ .class = .stale, .why = why };
    };
    if (!h.plan.on) return null;
    if (stages and named(args.str("path"))) return null;
    // Its target comes through the door again, as itself.
    if (std.mem.eql(u8, t.name, "tools.call")) return null;
    // `sim.optimize` runs, and stages what it found.
    const runs = t.effect == .spawn and !std.mem.eql(u8, t.name, "sim.optimize");
    if (t.effect == .read or runs) return null;
    return .{ .class = .denied, .why = try std.fmt.allocPrint(a, DENIED, .{t.name}) };
}

/// A stage over a plan the person edited: told what it says now, once, and not staged.
fn overEdit(h: *Harness, a: Allocator, rel: []const u8) Allocator.Error!?[]const u8 {
    const p = &h.plan;
    if (!p.edited) return null;
    const f = h.fileOf(p.id) orelse return null;
    if (!std.mem.eql(u8, f.rel, rel)) return null;
    const path = try a.dupe(u8, f.rel);
    try settle(h, a);
    p.edited = false;
    return try std.fmt.allocPrint(a, EDITED, .{ path, p.text.items });
}

/// Puts the person's edit in the staged file's place: what is staged is what they see.
pub fn settle(h: *Harness, a: Allocator) Allocator.Error!void {
    const p = &h.plan;
    if (!p.dirty) return;
    p.dirty = false;
    const f = h.fileOf(p.id) orelse return;
    const rel = try a.dupe(u8, f.rel);
    const abs = try a.dupe(u8, f.abs);
    const label = try a.dupe(u8, f.label);
    const id = h.next_file;
    const over = try h.stageFile(rel, abs, p.text.items, label);
    assert(over == true); // of one path: it took the place of the old one
    p.id = id;
    assert(h.fileOf(id) != null);
}

/// Follows the newest staged plan: the one the card shows. Whether that changed.
pub fn follow(h: *Harness, gpa: Allocator) Allocator.Error!bool {
    const p = &h.plan;
    var newest: u32 = 0;
    for (h.files.items) |f| if (named(f.rel) and f.id > newest) {
        newest = f.id;
    };
    if (newest == p.id) return false;
    p.clear();
    if (newest == 0) return true;
    try p.text.appendSlice(gpa, h.fileOf(newest).?.text);
    p.id = newest;
    assert(p.id != 0);
    return true;
}

/// The person's plan text as they type it.
pub fn edit(h: *Harness, gpa: Allocator, text: []const u8) Allocator.Error!void {
    const p = &h.plan;
    if (p.id == 0 or std.mem.eql(u8, p.text.items, text)) return;
    p.text.clearRetainingCapacity();
    try p.text.appendSlice(gpa, text);
    p.dirty = true;
    p.edited = true;
}

/// What a message says besides its words: the mode, and the plan when the person edited it.
pub fn framing(h: *Harness, a: Allocator, out: *Out) Allocator.Error!void {
    const p = &h.plan;
    try settle(h, a);
    if (p.edited) if (h.fileOf(p.id)) |f| {
        try out.print(a, TOLD, .{ f.rel, p.text.items });
    };
    p.edited = false;
    if (p.on) try out.appendSlice(a, FRAMING);
}

/// The plan as a summary's restart is told it; nothing when there is none.
pub fn facts(h: *const Harness, a: Allocator, out: *Out) Allocator.Error!void {
    const f = h.fileOf(h.plan.id) orelse return;
    const text = h.plan.text.items;
    const n = @min(text.len, TEXT_MAX);
    try out.print(a, "\nThe plan ({s}, staged, not built yet):\n{s}\n", .{ f.rel, text[0..n] });
}

test "a plan's path is one plain Markdown file of plans/" {
    const t = std.testing;
    for ([_][]const u8{ "plans/ota.md", "plans/two-stage_v1.2.md" }) |x| try t.expect(named(x));
    const long: [80]u8 = @splat('x');
    for ([_][]const u8{
        "plans/.md",               "plans/..md",  "plans/a/b.md",
        "plans/../x.md",           "ota.md",      "plans/a.py",
        "plans/" ++ long ++ ".md", "/plans/a.md", "plans/a b.md",
        "./plans/a.md",            "",
    }) |x| try t.expect(!named(x));
}
