//! The three rules files read into `Harness.policy`: the organisation's policy (its `agent …`
//! lines), the project's `.schemify/rules/tools.rules` (tightens only: an `allow` line is inert)
//! and the person's `<state>/prompt/tools.rules`. A missing file is an empty layer. Order and
//! precedence are `toolcenter.policy.decide`'s; this module only reads and checks.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const platform = @import("../../platform/platform.zig");
const toolcenter = @import("../../../entity/toolcenter/toolcenter.zig");
const Policy = toolcenter.Policy;

/// Project-relative.
pub const PROJECT = ".schemify/rules/tools.rules";
/// Relative to the state directory.
pub const USER = "prompt/tools.rules";
/// Bytes read of one file; a longer one is ignored whole (a cut rules file could drop a
/// `deny`), and noted.
pub const FILE_MAX: usize = 64 << 10;

/// The policy of the project at `root` (absolute) for the person whose state directory is
/// `state` ("" = none) under the organisation file at `org_path`. Texts live in `a`; a
/// file that is too long or holds a bad line is noted in `notes` (a bad line is inert).
pub fn load(
    io: std.Io,
    a: Allocator,
    root: []const u8,
    state: []const u8,
    org_path: []const u8,
    notes: *std.ArrayList([]const u8),
) Allocator.Error!Policy {
    assert(std.fs.path.isAbsolute(root));
    var p: Policy = .{};
    p.org = try layer(io, a, org_path, true, notes);
    p.project = try layer(io, a, try std.fs.path.join(a, &.{ root, PROJECT }), false, notes);
    if (state.len > 0) {
        p.user = try layer(io, a, try std.fs.path.join(a, &.{ state, USER }), false, notes);
    }
    return p;
}

/// Whether the organisation's policy leaves the assistant on (no `agent off` line).
pub fn orgAllows(p: *const Policy) bool {
    return !toolcenter.policy.orgOff(p.org);
}

fn layer(
    io: std.Io,
    a: Allocator,
    path: []const u8,
    org: bool,
    notes: *std.ArrayList([]const u8),
) Allocator.Error![]const u8 {
    const text = switch (try platform.fs.read(io, a, path)) {
        .ok => |b| b,
        .err => return "",
    };
    if (text.len > FILE_MAX) {
        const why = try std.fmt.allocPrint(a, "{s}: over {d} bytes, ignored", .{ path, FILE_MAX });
        try notes.append(a, why);
        // ponytail: a site policy too long to read fails closed (the assistant is off).
        return if (org) "agent off\n" else "";
    }
    if (toolcenter.policy.check(text, org)) |bad| {
        const why = try std.fmt.allocPrint(a, "{s}:{d}: {s}", .{ path, bad.line, bad.why });
        try notes.append(a, why);
    }
    return text;
}
