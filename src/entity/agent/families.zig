//! The tools as an agent is offered them: a few, each a family of rows of the tool center that
//! answer one question at another scope. `what` picks the row; without it the first one runs.
//! Every executor, its arguments and its checks stay the rows' own: only the client's door is
//! narrower: an agent chooses better among twenty tools than among a hundred, and plain calls stay
//! cheap.
//!
//! A core row is in one family, or in `APART` with its reason. Pure; allocation failure is the
//! only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const json = @import("../json/json.zig");
const toolcenter = @import("../toolcenter/toolcenter.zig");
const Tool = toolcenter.Tool;
const Field = toolcenter.row.Field;
const Out = std.ArrayList(u8);

/// The argument that picks a member.
pub const WHAT = "what";

/// `row`: a package's; a core tool is found by its name.
pub const Member = struct { what: []const u8, tool: []const u8, row: ?*const Tool = null };

pub const Family = struct {
    name: []const u8,
    /// Which question it answers; "" for a family of one, whose row says it.
    lead: []const u8 = "",
    /// The client should hold it from the start; it finds the others by search.
    always: bool = false,
    members: []const Member,
};

pub const FAMILIES = [_]Family{
    .{
        .name = "netlist_read",
        .always = true,
        .lead = "Read the design: a cell or bench as a netlist, or a question about it.",
        .members = &.{
            .{ .what = "cell", .tool = "netlist.read" },
            .{ .what = "find", .tool = "doc.find" },
            .{ .what = "nets", .tool = "elab.nets" },
            .{ .what = "tree", .tool = "doc.tree" },
            .{ .what = "list", .tool = "doc.list" },
            .{ .what = "check", .tool = "check" },
            .{ .what = "value", .tool = "expr.eval" },
            .{ .what = "diff", .tool = "doc.diff" },
        },
    },
    .{
        .name = "netlist_stage",
        .always = true,
        .lead = "Change circuits as netlists; the person accepts what is staged.",
        .members = &.{
            .{ .what = "edit", .tool = "netlist.stage" },
            .{ .what = "best", .tool = "best.restore" },
            .{ .what = "import", .tool = "netlist.import" },
        },
    },
    .{
        .name = "edit_stage",
        .always = true,
        .lead = "Change what a netlist does not hold: a bench's specs, corners and code, a " ++
            "cell's parameters, a script or a plan.",
        .members = &.{
            .{ .what = "records", .tool = "edit.stage" },
            .{ .what = "file", .tool = "file.stage" },
        },
    },
    .{
        .name = "sim_run",
        .always = true,
        .lead = "Simulate a bench.",
        .members = &.{
            .{ .what = "run", .tool = "sim.run" },
            .{ .what = "sweep", .tool = "sim.sweep" },
            .{ .what = "mc", .tool = "sim.mc" },
            .{ .what = "stability", .tool = "sim.stability" },
        },
    },
    .{
        .name = "sim_search",
        .always = true,
        .lead = "Let the simulator find sizes against a bench's specs, or say what moves them.",
        .members = &.{
            .{ .what = "sizes", .tool = "sim.optimize" },
            .{ .what = "slopes", .tool = "sim.sensitivity" },
        },
    },
    .{
        .name = "job",
        .always = true,
        .lead = "Long work: wait for it, list it, stop it.",
        .members = &.{
            .{ .what = "wait", .tool = "task.status" },
            .{ .what = "list", .tool = "task.list" },
            .{ .what = "cancel", .tool = "task.cancel" },
        },
    },
    .{
        .name = "results_read",
        .always = true,
        .lead = "What a run measured.",
        .members = &.{
            .{ .what = "run", .tool = "results.read" },
            .{ .what = "list", .tool = "results.list" },
            .{ .what = "log", .tool = "sim.log" },
            .{ .what = "artifact", .tool = "artifact.read" },
        },
    },
    .{
        .name = "device_op",
        .always = true,
        .lead = "What the devices of a run do.",
        .members = &.{
            .{ .what = "op", .tool = "waves.op" },
            .{ .what = "noise", .tool = "waves.noise" },
        },
    },
    .{
        .name = "waves_measure",
        .always = true,
        .lead = "Numbers from a run's waveforms.",
        .members = &.{
            .{ .what = "measure", .tool = "waves.measure" },
            .{ .what = "samples", .tool = "waves.read" },
            .{ .what = "list", .tool = "waves.list" },
        },
    },
    .{
        .name = "pdk_devices",
        .always = true,
        .lead = "What the kits offer.",
        .members = &.{
            .{ .what = "devices", .tool = "pdk.devices" },
            .{ .what = "kits", .tool = "pdk.list" },
            .{ .what = "kit", .tool = "pdk.info" },
        },
    },
    .{
        .name = "gate_check",
        .always = true,
        .lead = "The app's own verdict on a design block.",
        .members = &.{
            .{ .what = "check", .tool = "gate.check" },
            .{ .what = "status", .tool = "gate.status" },
            .{ .what = "done", .tool = "gate.done" },
            .{ .what = "infeasible", .tool = "gate.infeasible" },
        },
    },
    .{
        .name = "editor_state",
        .always = true,
        .lead = "What is open, selected and staged in the person's window.",
        .members = &.{
            .{ .what = "window", .tool = "ui.state" },
            .{ .what = "selection", .tool = "select.get" },
            .{ .what = "staged", .tool = "edit.show" },
            .{ .what = "project", .tool = "project.info" },
            .{ .what = "simulator", .tool = "sim.active" },
            .{ .what = "simulators", .tool = "sim.list" },
        },
    },
    .{
        .name = "layout_check",
        .lead = "Check a block's layout, or read what the last check found.",
        .members = &.{
            .{ .what = "drc", .tool = "layout.drc" },
            .{ .what = "lvs", .tool = "layout.lvs" },
            .{ .what = "erc", .tool = "layout.erc" },
            .{ .what = "pex", .tool = "layout.pex" },
            .{ .what = "report", .tool = "layout.report" },
            .{ .what = "geometry", .tool = "layout.read" },
            .{ .what = "tools", .tool = "layout.tools" },
        },
    },
    .{
        .name = "editor_show",
        .lead = "Show the person something in their window, or see it as a picture.",
        .members = &.{
            .{ .what = "select", .tool = "select.set" },
            .{ .what = "waves", .tool = "waves.show" },
            .{ .what = "plot", .tool = "waves.image" },
            .{ .what = "cell", .tool = "doc.image" },
            .{ .what = "layout", .tool = "layout.open" },
            .{ .what = "layout_picture", .tool = "layout.image" },
            .{ .what = "window", .tool = "ui.screenshot" },
        },
    },
    .{
        .name = "command_run",
        .lead = "Any other command of the editor.",
        .members = &.{
            .{ .what = "run", .tool = "commands.run" },
            .{ .what = "search", .tool = "commands.search" },
        },
    },
    .{
        .name = "netlist_files",
        .lead = "Netlists as files: write one, translate one, turn one into a script.",
        .members = &.{
            .{ .what = "emit", .tool = "netlist.emit" },
            .{ .what = "translate", .tool = "netlist.translate" },
            .{ .what = "script", .tool = "netlist.script" },
            .{ .what = "to_script", .tool = "netlist.to_script" },
            .{ .what = "dialects", .tool = "netlist.dialects" },
            .{ .what = "draw", .tool = "netlist.draw" },
        },
    },
    .{
        .name = "topology",
        .lead = "The library of proven circuits.",
        .members = &.{
            .{ .what = "search", .tool = "topology.search" },
            .{ .what = "stage", .tool = "topology.stage" },
        },
    },
    .{
        .name = "store",
        .lead = "Packages, simulators and kits the person can install; installing asks them.",
        .members = &.{
            .{ .what = "list", .tool = "store.list" },
            .{ .what = "info", .tool = "store.info" },
            .{ .what = "install", .tool = "store.install" },
            .{ .what = "update", .tool = "store.update" },
            .{ .what = "remove", .tool = "store.remove" },
            .{ .what = "outdated", .tool = "store.outdated" },
            .{ .what = "loaded", .tool = "packages.list" },
            .{ .what = "enable", .tool = "packages.enable" },
        },
    },
    .{
        .name = "python",
        .lead = "The app's own Python, with its netlist and layout packages.",
        .members = &.{
            .{ .what = "run", .tool = "python.run" },
            .{ .what = "packages", .tool = "python.env" },
        },
    },
    .{ .name = "skill_read", .members = &.{.{ .what = "", .tool = "skill.read" }} },
};

/// Core rows no client is offered: it has its own, only the person uses them, or `gate.check`
/// answers them all.
const APART = [_][]const u8{
    "commands.describe",    "tools.list",         "tools.call",       "doc.read",
    "sim.cancel",           "settings.list",      "settings.set",     "keymap.list",
    "config.read",          "config.stage",       "file.list",        "file.search",
    "web.fetch",            "todo.write",         "gate.add_block",   "recompute.bench",
    "recompute.yield",      "recompute.center",   "recompute.sndr",   "recompute.equivalence",
    "recompute.assertions", "recompute.em",       "recompute.freeze", "recompute.burndown",
    "recompute.widths",     "recompute.lookups",  "recompute.labels", "recompute.drc",
    "recompute.lvs",        "recompute.coupling",
};

comptime {
    @setEvalBranchQuota(4_000_000);
    var n: usize = APART.len;
    for (APART) |x| if (toolcenter.table.find(x) == null) @compileError("no core tool " ++ x);
    for (FAMILIES) |f| {
        n += f.members.len;
        if (f.members.len > 1 and f.lead.len == 0) @compileError("say what " ++ f.name ++ " is");
        for (f.members) |m| {
            const t = toolcenter.table.find(m.tool) orelse @compileError("no core tool " ++ m.tool);
            for (t.fields) |x| if (std.mem.eql(u8, x.name, WHAT)) @compileError(m.tool ++ ": what");
            for (f.members) |o| for (toolcenter.table.find(o.tool).?.fields) |y| {
                const x = fieldOf(t, y.name) orelse continue;
                if (!alike(x.ty, y.ty)) @compileError(f.name ++ ": two types of " ++ y.name);
            };
        }
    }
    if (n != toolcenter.table.CORE.len) @compileError("a core tool is in no family, or in two");
}

/// Whether one argument may be both: the same type, or words of a list and any word.
fn alike(x: toolcenter.row.Ty, y: toolcenter.row.Ty) bool {
    const text = (x == .str or x == .@"enum") and (y == .str or y == .@"enum");
    return text or std.meta.activeTag(x) == std.meta.activeTag(y);
}

fn fieldOf(t: *const Tool, name: []const u8) ?*const Field {
    for (t.fields) |*f| if (std.mem.eql(u8, f.name, name)) return f;
    return null;
}

/// The tool center's row of member `m`.
pub fn rowOf(m: Member) *const Tool {
    return m.row orelse toolcenter.table.find(m.tool).?;
}

/// Most tools of one package offered each by its name; a package with more is one family.
const APART_MAX = 2;

/// What packages add, over their offered `rows`, in `a`: a family of one for each row, under the
/// name `wire` gives it, or one family of the package, named as its rows' prefix.
pub fn added(a: Allocator, rows: []const Tool) Allocator.Error![]const Family {
    var out: std.ArrayList(Family) = .empty;
    for (rows, 0..) |*t, i| {
        const own = std.mem.sliceTo(t.name, '.');
        var mine: std.ArrayList(Member) = .empty;
        for (rows) |*o| {
            const mark = std.mem.cutPrefix(u8, o.name, own) orelse continue;
            if (mark.len < 2 or mark[0] != '.') continue;
            try mine.append(a, .{ .what = mark[1..], .tool = o.name, .row = o });
        }
        if (mine.items.len > APART_MAX and fits(mine.items)) {
            const first = for (rows[0..i]) |*o| {
                if (std.mem.eql(u8, std.mem.sliceTo(o.name, '.'), own)) break false;
            } else true;
            if (!first) continue;
            const lead = try std.fmt.allocPrint(a, "What the package `{s}` adds.", .{own});
            try out.append(a, .{ .name = own, .lead = lead, .members = mine.items });
        } else {
            const name = try a.dupe(u8, t.name);
            std.mem.replaceScalar(u8, name, '.', '_'); // which some clients refuse
            const one = try a.dupe(Member, &.{.{ .what = "", .tool = t.name, .row = t }});
            const always = std.mem.eql(u8, t.name, "gmid.point");
            try out.append(a, .{ .name = name, .always = always, .members = one });
        }
    }
    return out.items;
}

/// Whether the arguments of `members` go into one schema: none is `what`, none has two types.
fn fits(members: []const Member) bool {
    for (members) |m| for (rowOf(m).fields) |*x| {
        if (std.mem.eql(u8, x.name, WHAT)) return false;
        for (members) |o| if (fieldOf(rowOf(o), x.name)) |y| if (!alike(x.ty, y.ty)) return false;
    };
    return true;
}

pub fn find(name: []const u8) ?*const Family {
    for (&FAMILIES) |*f| if (std.mem.eql(u8, f.name, name)) return f;
    return null;
}

/// How a client calls core row `name`, appended to `out`: `sim_run`, `sim_run what=mc`. False when
/// it is offered nowhere.
pub fn called(gpa: Allocator, out: *Out, name: []const u8) Allocator.Error!bool {
    for (&FAMILIES) |*f| for (f.members, 0..) |m, i| {
        if (!std.mem.eql(u8, m.tool, name)) continue;
        try out.appendSlice(gpa, f.name);
        if (i > 0) try out.print(gpa, " " ++ WHAT ++ "={s}", .{m.what});
        return true;
    };
    return false;
}

/// The member `what` names ("" the first); null: no such one.
pub fn member(f: *const Family, what: []const u8) ?*const Tool {
    if (what.len == 0) return rowOf(f.members[0]);
    for (f.members) |m| if (std.mem.eql(u8, m.what, what)) return rowOf(m);
    return null;
}

/// Appends what the family is: its lead, then each member, the first one whole.
pub fn doc(f: *const Family, gpa: Allocator, out: *Out) Allocator.Error!void {
    const first = rowOf(f.members[0]);
    if (f.members.len > 1) {
        const head = "{s}\n" ++ WHAT ++ "={s} (the default): ";
        try out.print(gpa, head, .{ f.lead, f.members[0].what });
    }
    try out.print(gpa, "{s}\nExample: {s}", .{ first.doc, first.example });
    for (f.members[1..]) |m| {
        const t = rowOf(m);
        try out.print(gpa, "\n" ++ WHAT ++ "={s}: {s}", .{ m.what, t.line() });
        if (t.fields.len > 0) try out.print(gpa, " Takes {f}.", .{t.args()});
    }
}

/// Appends the JSON Schema of the family's arguments: every member's, flat, each saying whose it
/// is when it is not all's.
pub fn schema(f: *const Family, gpa: Allocator, out: *Out) Allocator.Error!void {
    if (f.members.len == 1) return toolcenter.args.schema(rowOf(f.members[0]), gpa, out);
    try out.appendSlice(gpa, "{\"type\":\"object\",\"additionalProperties\":false," ++
        "\"properties\":{\"" ++ WHAT ++ "\":{\"type\":\"string\",\"enum\":[");
    for (f.members, 0..) |m, i| {
        if (i > 0) try out.append(gpa, ',');
        try json.writeStr(m.what, gpa, out);
    }
    try out.appendSlice(gpa, "]}");
    for (f.members, 0..) |m, i| for (rowOf(m).fields) |*x| {
        const seen = for (f.members[0..i]) |o| {
            if (fieldOf(rowOf(o), x.name) != null) break true;
        } else false;
        if (seen) continue;
        var one = x.*;
        one.required = false;
        const said = try docOf(f, gpa, x.name);
        defer gpa.free(said);
        one.doc = said;
        const words = try wordsOf(f, gpa, x);
        defer gpa.free(words);
        if (one.ty == .@"enum") one.ty = if (words.len > 0) .{ .@"enum" = words } else .str;
        try out.append(gpa, ',');
        try json.writeStr(x.name, gpa, out);
        try out.append(gpa, ':');
        try toolcenter.args.fieldSchema(&one, gpa, out);
    };
    try out.appendSlice(gpa, "}}");
}

/// What field `name` is, owned: its text, or each text behind the members it is said by.
fn docOf(f: *const Family, gpa: Allocator, name: []const u8) Allocator.Error![]u8 {
    var out: Out = .empty;
    errdefer out.deinit(gpa);
    var all = true;
    var texts: usize = 0;
    for (f.members, 0..) |m, i| {
        const x = fieldOf(rowOf(m), name) orelse {
            all = false;
            continue;
        };
        const told = for (f.members[0..i]) |o| {
            const y = fieldOf(rowOf(o), name) orelse continue;
            if (std.mem.eql(u8, x.doc, y.doc)) break true;
        } else false;
        texts += @intFromBool(!told);
    }
    if (all and texts == 1) {
        try out.appendSlice(gpa, fieldOf(rowOf(f.members[0]), name).?.doc);
        return out.toOwnedSlice(gpa);
    }
    for (f.members, 0..) |m, i| {
        const x = fieldOf(rowOf(m), name) orelse continue;
        const told = for (f.members[0..i]) |o| {
            const y = fieldOf(rowOf(o), name) orelse continue;
            if (std.mem.eql(u8, x.doc, y.doc)) break true;
        } else false;
        if (told) continue;
        if (out.items.len > 0) try out.append(gpa, ' ');
        try out.appendSlice(gpa, m.what);
        for (f.members[i + 1 ..]) |o| {
            const y = fieldOf(rowOf(o), name) orelse continue;
            if (std.mem.eql(u8, x.doc, y.doc)) try out.print(gpa, ", {s}", .{o.what});
        }
        try out.print(gpa, ": {s}", .{x.doc});
    }
    return out.toOwnedSlice(gpa);
}

/// The words of enum field `x` in every member that has it, owned; "" for another type, or when a
/// member takes any word.
fn wordsOf(f: *const Family, gpa: Allocator, x: *const Field) Allocator.Error![]u8 {
    var out: Out = .empty;
    errdefer out.deinit(gpa);
    if (x.ty != .@"enum") return out.toOwnedSlice(gpa);
    for (f.members) |m| {
        const y = fieldOf(rowOf(m), x.name) orelse continue;
        if (y.ty != .@"enum") {
            out.clearRetainingCapacity();
            return out.toOwnedSlice(gpa);
        }
        var it = std.mem.tokenizeScalar(u8, y.ty.@"enum", ' ');
        while (it.next()) |w| {
            var had = std.mem.tokenizeScalar(u8, out.items, ' ');
            const there = while (had.next()) |h| {
                if (std.mem.eql(u8, h, w)) break true;
            } else false;
            if (there) continue;
            if (out.items.len > 0) try out.append(gpa, ' ');
            try out.appendSlice(gpa, w);
        }
    }
    return out.toOwnedSlice(gpa);
}

/// Whether nothing in the family does more than read or show.
pub fn reads(f: *const Family) bool {
    for (f.members) |m| {
        const e = rowOf(m).effect;
        if (e != .read and e != .view) return false;
    }
    return true;
}

test "every family's schema is JSON, holds each argument once, and says whose it is" {
    const t = std.testing;
    for (&FAMILIES) |*f| {
        var out: Out = .empty;
        defer out.deinit(t.allocator);
        try schema(f, t.allocator, &out);
        const got = try std.json.parseFromSlice(std.json.Value, t.allocator, out.items, .{
            .duplicate_field_behavior = .@"error",
        });
        defer got.deinit();
        const props = got.value.object.get("properties").?.object;
        for (f.members) |m| for (rowOf(m).fields) |x| {
            try t.expect(props.contains(x.name));
        };
    }
    const said = try docOf(find("sim_run").?, t.allocator, "bench");
    defer t.allocator.free(said);
    try t.expect(said.len > 0);
}
