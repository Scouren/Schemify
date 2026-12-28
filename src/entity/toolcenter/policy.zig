//! The tool gate: `decide(row, caller, policy, call)` → allow, ask or deny, and the rule that
//! decided it, over the eleven effects, the caller matrix and the three rules files. A command row
//! is refused to a caller as `caller.zig` refuses it.
//!
//! Security-critical and pure: no rule lifts a hard deny (`consent`, `commit`, a command
//! that writes settings or needs the person, a `user_only` option), and `settings`,
//! `install` and `exec` never become `allow`. Rules texts are borrowed and scanned per
//! call (≤ `RULES_MAX` lines each); `check` validates one before it is used.

const std = @import("std");
const assert = std.debug.assert;
const row = @import("row.zig");

const Tool = row.Tool;
const Effect = row.Effect;

/// Rules a file may hold.
pub const RULES_MAX = 256;

/// The gate's answer.
pub const Verdict = enum(u2) { allow, ask, deny };

/// Who calls: the tag of `editor`'s `Caller` (`user config stream plugin agent`), which
/// the harness passes as `@enumFromInt(@intFromEnum(std.meta.activeTag(caller)))`.
pub const Caller = enum(u3) { user, config, stream, plugin, agent };

/// What decided a verdict, for `schemify tools <name>` and the Tools page.
pub const Why = enum(u4) {
    default,
    /// A rule no file overrides.
    hard,
    /// The caller may not run this row (a tool's one caller).
    caller,
    org,
    project,
    user,
    ask_mode,
    /// `web.*` in a `private` or `nda` project.
    private,
    /// A package tool above `read` asks first.
    package,
};

/// A verdict and its reason.
pub const Decision = struct { verdict: Verdict, why: Why };

// tidy: allow-fn(bool-heavy-struct) one row per window, never a table
/// The project's and person's policy: three validated rules texts (`check`) and flags.
/// `org` is the site policy file: only its `agent …` lines count.
pub const Policy = struct {
    org: []const u8 = "",
    project: []const u8 = "",
    user: []const u8 = "",
    /// The project is `private` or `nda`.
    private: bool = false,
    /// Every project is (the option `privacy_mode`).
    all_private: bool = false,
    /// The chat's Ask mode: only `read` rows run.
    ask_mode: bool = false,
};

/// One call's facts the row cannot give.
pub const Call = struct {
    /// `web.fetch`'s host and the like: rules match `<tool>:<subject>`.
    subject: []const u8 = "",
    /// The option row the call writes is `user_only`.
    user_only: bool = false,
};

/// What `check` found wrong.
pub const Bad = struct { line: u32, why: []const u8 };

/// Validates a rules text. `org`: only `agent off`, `agent deny <p>` and `agent ask <p>` lines
/// count; others are the site policy's own.
pub fn check(text: []const u8, org: bool) ?Bad {
    var it = std.mem.splitScalar(u8, text, '\n');
    var n: u32 = 0;
    var rules: u32 = 0;
    while (it.next()) |raw| {
        n += 1;
        const l = ruleText(raw, org) orelse continue;
        if (org and std.mem.eql(u8, l, "off")) continue;
        const sp = std.mem.indexOfScalar(u8, l, ' ') orelse
            return .{ .line = n, .why = "expected `allow|deny|ask <pattern>`" };
        _ = verdictOf(l[0..sp]) orelse
            return .{ .line = n, .why = "expected `allow|deny|ask <pattern>`" };
        const pat = std.mem.trim(u8, l[sp..], " ");
        if (pat.len == 0 or std.mem.indexOfScalar(u8, pat, ' ') != null) {
            return .{ .line = n, .why = "one pattern per rule" };
        }
        rules += 1;
        if (rules > RULES_MAX) return .{ .line = n, .why = "more than 256 rules" };
    }
    assert(rules <= RULES_MAX);
    return null;
}

/// The gate for one call of row `t` by `caller` under `p`.
pub fn decide(t: *const Tool, caller: Caller, p: *const Policy, call: Call) Decision {
    assert(t.name.len > 0);
    if (t.source == .command) {
        if (commandRefusal(t, caller, call.user_only)) return .{ .verdict = .deny, .why = .caller };
        if (caller != .agent) return .{ .verdict = .allow, .why = .default };
    } else if (caller != .agent) return .{ .verdict = .deny, .why = .caller };
    if (orgOff(p.org)) return .{ .verdict = .deny, .why = .org };
    if (hardDeny(t, call)) return .{ .verdict = .deny, .why = .hard };
    if (p.private and std.mem.startsWith(u8, t.name, "web.")) {
        return .{ .verdict = .deny, .why = .private };
    }
    if (p.ask_mode and t.effect != .read) return .{ .verdict = .deny, .why = .ask_mode };
    var out = defaultOf(t);
    const key: Key = if (t.source == .command)
        .{ .tool = "commands.run", .sep = ":", .rest = t.name }
    else
        .{ .tool = t.name, .sep = if (call.subject.len > 0) ":" else "", .rest = call.subject };
    var best: ?Verdict = null;
    const layers = [_]struct { text: []const u8, why: Why }{
        .{ .text = p.org, .why = .org },
        .{ .text = p.project, .why = .project },
        .{ .text = p.user, .why = .user },
    };
    for (layers) |layer| {
        const v = strongest(layer.text, layer.why, key) orelse continue;
        if (best == null or @backingInt(v) > @backingInt(best.?)) {
            best = v;
            out = .{ .verdict = v, .why = layer.why };
        }
    }
    const never_allow = t.effect == .settings or t.effect == .install or t.effect == .exec;
    if (never_allow and out.verdict == .allow) out.verdict = .ask;
    assert(t.effect != .commit);
    assert(!never_allow or out.verdict != .allow);
    return out;
}

/// The `Caller` refusals for a command row (`caller.zig` `refuse`, dispatch's `core.` gate for
/// plugins).
fn commandRefusal(t: *const Tool, caller: Caller, user_only: bool) bool {
    const c = t.cmd().?;
    assert(t.source == .command);
    if (caller != .user and c.needsUser()) return true;
    const settings_barred = switch (caller) {
        .plugin, .config, .agent => true,
        .stream => user_only,
        .user => false,
    };
    if (c.writesSettings() and settings_barred) return true;
    return caller == .plugin and std.mem.startsWith(u8, t.name, "core.");
}

fn hardDeny(t: *const Tool, call: Call) bool {
    assert(t.name.len > 0);
    assert(t.source != .command or t.cmd() != null);
    return switch (t.effect) {
        .commit, .consent => true,
        .settings => t.source == .command or call.user_only,
        else => false,
    };
}

/// The agent's default: reads, views, stages and spawns run; the rest ask; a package row above
/// `read` asks.
fn defaultOf(t: *const Tool) Decision {
    assert(t.effect != .commit);
    assert(t.effect != .consent);
    if (t.source == .package and t.effect != .read) return .{ .verdict = .ask, .why = .package };
    const v: Verdict = switch (t.effect) {
        .read, .view, .stage, .spawn => .allow,
        .writes, .leaves, .settings, .install, .exec => .ask,
        .commit, .consent => .deny,
    };
    return .{ .verdict = v, .why = .default };
}

/// A rule key: `tool` or `tool` ++ `sep` ++ `rest`.
const Key = struct {
    tool: []const u8,
    sep: []const u8,
    rest: []const u8,

    fn eql(k: Key, s: []const u8) bool {
        const n = k.tool.len + k.sep.len + k.rest.len;
        assert(n >= k.tool.len);
        return s.len == n and k.startsWith(s);
    }

    /// Whether the full key starts with `s`.
    fn startsWith(k: Key, s: []const u8) bool {
        assert(k.tool.len > 0);
        var at: usize = 0;
        for ([_][]const u8{ k.tool, k.sep, k.rest }) |part| {
            const take = @min(part.len, s.len - at);
            if (!std.mem.eql(u8, part[0..take], s[at..][0..take])) return false;
            at += take;
            if (at == s.len) return true;
        }
        assert(at < s.len);
        return false;
    }
};

/// The strongest verdict among `text`'s rules matching `key`; a project file may only
/// tighten, so its `allow` lines are ignored.
fn strongest(text: []const u8, why: Why, key: Key) ?Verdict {
    var best: ?Verdict = null;
    var it = std.mem.splitScalar(u8, text, '\n');
    var n: usize = 0;
    while (it.next()) |raw| : (n += 1) {
        assert(n <= text.len);
        const l = ruleText(raw, why == .org) orelse continue;
        const sp = std.mem.indexOfScalar(u8, l, ' ') orelse continue;
        const v = verdictOf(l[0..sp]) orelse continue;
        if (v == .allow and why != .user) continue;
        if (!matches(std.mem.trim(u8, l[sp..], " "), key)) continue;
        if (best == null or @backingInt(v) > @backingInt(best.?)) best = v;
    }
    assert(best != .allow or why == .user);
    return best;
}

/// The `matches`: a pattern ending `*` is a prefix of the key or the tool; otherwise it equals one
/// of them.
fn matches(pattern: []const u8, key: Key) bool {
    assert(pattern.len > 0);
    assert(key.tool.len > 0);
    if (pattern.len > 0 and pattern[pattern.len - 1] == '*') {
        const prefix = pattern[0 .. pattern.len - 1];
        return key.startsWith(prefix) or std.mem.startsWith(u8, key.tool, prefix);
    }
    return key.eql(pattern) or std.mem.eql(u8, pattern, key.tool);
}

/// A rule line's text: trimmed, comments and blanks skipped; in the org file only the
/// `agent …` lines, without the word.
fn ruleText(raw: []const u8, org: bool) ?[]const u8 {
    const l = std.mem.trim(u8, raw, " \t\r");
    if (l.len == 0 or l[0] == '#') return null;
    if (!org) return l;
    if (!std.mem.startsWith(u8, l, "agent ")) return null;
    const rest = std.mem.trim(u8, l["agent ".len..], " ");
    assert(rest.len < l.len);
    return rest;
}

/// Whether the organisation's policy text holds an `agent off` line.
pub fn orgOff(text: []const u8) bool {
    var it = std.mem.splitScalar(u8, text, '\n');
    while (it.next()) |raw| {
        const l = ruleText(raw, true) orelse continue;
        if (std.mem.eql(u8, l, "off")) return true;
    }
    return false;
}

fn verdictOf(w: []const u8) ?Verdict {
    return std.meta.stringToEnum(Verdict, w);
}
