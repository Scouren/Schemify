//! What the Layout page says: which program runs each layout check now and with which rules, which
//! others could, and the person's own tools (`Store.checks`, `Store.tools`). The answers are
//! `layout.setup`'s, which the checks themselves and Settings ask too, so the page cannot differ.
//!
//! Texts are in the caller's arena. Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const config = @import("../../entity/config/config.zig");
const layout = @import("../layout/layout.zig");
const store = @import("../../entity/store/store.zig");
const ed = @import("editor.zig");
const st = @import("layout_bridge_state.zig");

const Editor = ed.Editor;
const Role = config.programs.Role;
const setup = layout.setup;
const view = store.view;

comptime {
    for (Role.CHECKS, view.CHECKS) |r, c| assert(std.mem.eql(u8, r.word(), c[0]));
}

pub fn refresh(e: *Editor, a: Allocator) Allocator.Error!void {
    const at = try st.where(e, a) orelse return;
    const rows = try a.alloc(view.CheckRow, Role.CHECKS.len);
    for (rows, Role.CHECKS, view.CHECKS) |*r, role, c| {
        r.* = try check(a, at, role);
        r.check, r.title = c;
    }
    e.store.checks = rows;
    e.store.checks_kit = try kitLine(a, at);
    const own = if (at.table) |t| t.custom.items else &.{};
    const tools = try a.alloc(view.ToolRow, own.len);
    for (tools, own) |*x, *c| {
        x.* = .{
            .name = try a.dupe(u8, c.name),
            .path = try a.dupe(u8, c.path),
            .host = try a.dupe(u8, c.host orelse ""),
            .found = try setup.installed(a, at, c.name),
            .args = @splat(""),
        };
        for (c.templates) |t| x.args[t.role.checkIndex().?] = try a.dupe(u8, t.args);
    }
    e.store.tools = tools;
    e.flags.ui_stale = true;
}

fn check(a: Allocator, at: setup.Where, role: Role) Allocator.Error!view.CheckRow {
    const offers = try setup.offers(a, at.table, role);
    const picks = try a.alloc(view.CheckRow.Pick, offers.len);
    for (picks, offers) |*p, o| p.* = .{
        .word = try a.dupe(u8, o.word),
        .name = try a.dupe(u8, o.name),
        // A licensed program may run on a host its step names.
        .usable = !o.auto or try setup.installed(a, at, o.word),
    };
    const step: config.programs.Step = blk: {
        const t = at.table orelse break :blk .{};
        break :blk t.steps[role.checkIndex().?] orelse .{};
    };
    var r: view.CheckRow = .{ .check = "", .title = "", .why = "", .picks = picks };
    r.picked = step.tool.len > 0;
    const runs = try setup.checkWord(a, at, role);
    const word = runs orelse step.tool;
    for (picks) |p| if (std.mem.eql(u8, p.word, word)) {
        r.runs = p.name;
    };
    r.why, r.ready = try why(a, at, step, runs);
    return r;
}

/// The rules the check runs with, or what is missing, and whether a run could start.
fn why(
    a: Allocator,
    at: setup.Where,
    step: config.programs.Step,
    runs: ?[]const u8,
) Allocator.Error!struct { []const u8, bool } {
    const word = runs orelse {
        if (step.tool.len > 0) return .{ "you chose it, and it is not on this computer", false };
        return .{ "no program here can: get one below", false };
    };
    const on = if (step.host.len > 0) try std.fmt.allocPrint(a, " on {s}", .{step.host}) else "";
    if (step.deck.len > 0) return .{ try std.fmt.allocPrint(a, "with {s}{s}", .{
        std.fs.path.basename(step.deck), on,
    }), true };
    if (try setup.kitHas(a, at, word)) {
        const own = std.mem.eql(u8, word, "gpurify");
        const kit = at.kit.name;
        return .{ try std.fmt.allocPrint(a, "with {s} {s}{s}", .{
            if (own) "the rules it carries for" else "the rules of", kit, on,
        }), true };
    }
    if (at.table) |t| for (t.custom.items) |c| if (std.mem.eql(u8, c.name, word)) {
        return .{ "as you described it", true };
    };
    if (at.kit.name.len == 0) return .{ "needs a rule deck: this project uses no kit", false };
    return .{ try std.fmt.allocPrint(a, "needs a rule deck: {s} has none for it", .{
        at.kit.name,
    }), false };
}

/// Which programs the project's kit has rules for.
fn kitLine(a: Allocator, at: setup.Where) Allocator.Error![]const u8 {
    if (at.kit.name.len == 0) return "This project uses no kit";
    var names: std.ArrayList(u8) = .empty;
    for ([_][2][]const u8{
        .{ "klayout", "KLayout" }, .{ "magic", "Magic" },     .{ "netgen", "Netgen" },
        .{ "gpurify", "GPurify" }, .{ "calibre", "Calibre" },
    }) |p| if (try setup.kitHas(a, at, p[0])) {
        if (names.items.len > 0) try names.appendSlice(a, ", ");
        try names.appendSlice(a, p[1]);
    };
    const kit = at.kit.name;
    if (names.items.len == 0) {
        return std.fmt.allocPrint(a, "{s} ships no rules Schemify knows: name decks", .{kit});
    }
    return std.fmt.allocPrint(a, "{s} has rules for {s}", .{ kit, names.items });
}
