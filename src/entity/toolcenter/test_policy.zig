//! The gate matrix: every core tool and command row × the five callers × a set of policies, with
//! consent, commit and settings denied whatever the rules say, and deny winning over ask and allow.

const std = @import("std");
const commands = @import("../commands/cmd.zig");
const row = @import("row.zig");
const table = @import("table.zig");
const policy = @import("policy.zig");

const Verdict = policy.Verdict;
const Caller = policy.Caller;
const Policy = policy.Policy;
const expect = std.testing.expect;
const expectEqual = std.testing.expectEqual;

const POLICIES = [_]Policy{
    .{},
    .{ .user = "allow *\nallow commands.run:edit.accept_staged\n" },
    .{ .user = "deny *\n" },
    .{ .project = "allow *\nask sim.*\n" },
    .{ .org = "kind plugin\nagent ask *\n", .user = "allow *\n" },
    .{ .org = "agent off\n" },
    .{ .ask_mode = true, .user = "allow *\n" },
    .{ .private = true, .user = "allow *\n" },
};

fn decide(t: *const row.Tool, c: Caller, p: *const Policy) Verdict {
    return policy.decide(t, c, p, .{}).verdict;
}

test "matrix: rows × callers × policies hold the hard rules" {
    for (0..table.len()) |i| {
        const t = table.at(i);
        for (std.enums.values(Caller)) |c| for (&POLICIES) |*p| {
            const v = decide(&t, c, p);
            if (t.source != .command and c != .agent) try expectEqual(Verdict.deny, v);
            if (c != .agent) continue;
            switch (t.effect) {
                .commit, .consent => try expectEqual(Verdict.deny, v),
                .settings, .install, .exec => try expect(v != .allow),
                else => {},
            }
            if (t.source == .command and t.effect == .settings) try expectEqual(Verdict.deny, v);
            if (p.ask_mode and t.effect != .read) try expectEqual(Verdict.deny, v);
            if (std.mem.eql(u8, p.org, "agent off\n")) try expectEqual(Verdict.deny, v);
            if (std.mem.eql(u8, p.user, "deny *\n")) try expectEqual(Verdict.deny, v);
        };
    }
}

test "matrix: the recorded Caller rules for command rows are unchanged" {
    for (std.enums.values(commands.Cmd)) |cmd| {
        const t = table.commandRow(cmd);
        const p: Policy = .{};
        try expectEqual(Verdict.allow, decide(&t, .user, &p));
        const needs = cmd.needsUser();
        const ws = cmd.writesSettings();
        try expectEqual(needs or ws, decide(&t, .config, &p) == .deny);
        try expectEqual(needs, decide(&t, .stream, &p) == .deny);
        const core_name = std.mem.startsWith(u8, t.name, "core.");
        try expectEqual(needs or ws or core_name, decide(&t, .plugin, &p) == .deny);
        const user_only = policy.decide(&t, .stream, &p, .{ .user_only = true });
        try expectEqual(needs or ws, user_only.verdict == .deny);
    }
}

test "the agent's verdict on a command follows its effect" {
    const want = [_]struct { e: row.Effect, v: Verdict }{
        .{ .e = .view, .v = .allow },
        .{ .e = .spawn, .v = .allow },
        .{ .e = .writes, .v = .ask },
        .{ .e = .leaves, .v = .ask },
        .{ .e = .commit, .v = .deny },
        .{ .e = .settings, .v = .deny },
        .{ .e = .consent, .v = .deny },
    };
    const p: Policy = .{};
    for (want) |w| {
        for (std.enums.values(commands.Cmd)) |cmd| {
            const t = table.commandRow(cmd);
            if (t.effect != w.e) continue;
            try expectEqual(w.v, decide(&t, .agent, &p));
        }
    }
}

test "defaults by effect, rules by layer, deny wins" {
    const none: Policy = .{};
    const get = struct {
        fn f(name: []const u8) row.Tool {
            return table.lookup(name).?;
        }
    }.f;
    try expectEqual(Verdict.allow, decide(&get("doc.read"), .agent, &none));
    try expectEqual(Verdict.allow, decide(&get("edit.stage"), .agent, &none));
    try expectEqual(Verdict.allow, decide(&get("sim.run"), .agent, &none));
    try expectEqual(Verdict.ask, decide(&get("pdk.remote.refresh"), .agent, &none));
    try expectEqual(Verdict.ask, decide(&get("store.install"), .agent, &none));
    try expectEqual(Verdict.ask, decide(&get("settings.set"), .agent, &none));
    try expectEqual(Verdict.ask, decide(&get("python.run"), .agent, &none));
    const p: Policy = .{
        .user = "# mine\nallow commands.run:file.image_*\nask sim.*\ndeny sim.run\n",
    };
    try expectEqual(Verdict.allow, decide(&get("file.image_export.png_export"), .agent, &p));
    try expectEqual(Verdict.ask, decide(&get("sim.mc"), .agent, &p));
    const run = policy.decide(&get("sim.run"), .agent, &p, .{});
    try expectEqual(Verdict.deny, run.verdict);
    try expectEqual(policy.Why.user, run.why);
    const proj: Policy = .{ .project = "allow web.fetch\n" };
    try expectEqual(Verdict.ask, decide(&get("web.fetch"), .agent, &proj));
    const host: Policy = .{ .user = "allow web.fetch:example.org\n" };
    const fetch = get("web.fetch");
    const good = policy.decide(&fetch, .agent, &host, .{ .subject = "example.org" });
    try expectEqual(Verdict.allow, good.verdict);
    const evil = policy.decide(&fetch, .agent, &host, .{ .subject = "evil.org" });
    try expectEqual(Verdict.ask, evil.verdict);
    const set = get("settings.set");
    const locked = policy.decide(&set, .agent, &.{ .user = "allow *\n" }, .{ .user_only = true });
    try expectEqual(policy.Decision{ .verdict = .deny, .why = .hard }, locked);
    const private = policy.decide(&fetch, .agent, &.{ .private = true }, .{});
    try expectEqual(policy.Why.private, private.why);
}

test "check validates rules files with the recorded texts" {
    try expectEqual(@as(?policy.Bad, null), policy.check("# c\nallow a\n\ndeny b*\n", false));
    const form = "expected `allow|deny|ask <pattern>`";
    try std.testing.expectEqualStrings(form, policy.check("permit x", false).?.why);
    try expectEqual(@as(u32, 2), policy.check("allow a\nallow a b\n", false).?.line);
    const org = "kind plugin\nagent off\nagent deny web.*\n";
    try expectEqual(@as(?policy.Bad, null), policy.check(org, true));
    try expect(policy.check("agent permit x\n", true) != null);
    var many: [257 * 8]u8 = undefined;
    for (0..257) |i| @memcpy(many[i * 8 ..][0..8], "allow a\n");
    try std.testing.expectEqualStrings("more than 256 rules", policy.check(&many, false).?.why);
}
