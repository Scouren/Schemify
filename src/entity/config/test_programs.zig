//! Tests of programs.zig: same inputs and expected values. Rust's PATH probe is a fake (`Probe`)
//! here.

const std = @import("std");
const testing = std.testing;

const table = @import("table.zig");
const programs = @import("programs.zig");

const SimKind = table.SimKind;
const Role = programs.Role;
const Roles = programs.Roles;
const Custom = programs.Custom;
const PROGRAMS = programs.PROGRAMS;

/// A fake PATH: `found` is true for the listed names.
const Probe = struct {
    names: []const []const u8,

    pub fn found(p: Probe, name: []const u8) bool {
        for (p.names) |n| {
            if (std.mem.eql(u8, n, name)) return true;
        }
        return false;
    }
};

const empty_path: Probe = .{ .names = &.{} };

// Rust: rows_are_coherent
test "rows are coherent" {
    for (&PROGRAMS) |*p| {
        try testing.expectEqual(p.kind, SimKind.parse(p.kind.word()).?);
        try testing.expect(p.binary.len != 0);
        try testing.expect(p.name.len != 0);
        for (p.templates) |t| {
            try testing.expect(p.roles.has(t.role));
            try testing.expect(t.role.checkIndex() != null);
        }
        if (p.group == .signoff) {
            for (Role.ALL) |r| {
                if (!p.roles.has(r) or r.checkIndex() == null) continue;
                var any = false;
                for (p.templates) |t| any = any or t.role == r;
                try testing.expect(any);
            }
        }
        try testing.expectEqual(p.roles.has(.simulate), p.kind.isSimulator());
    }
    for (Role.ALL) |r| try testing.expectEqual(r, Role.parse(r.word()).?);
    try testing.expect(programs.takesHost(.klayout));
    try testing.expect(!programs.takesHost(.git));
}

// Rust: launch_resolves_host_then_path_then_name
test "launch resolves host then path then name" {
    const gpa = testing.allocator;
    var t: table.Table = .{};
    defer t.hosts.deinit(gpa);
    defer t.custom.deinit(gpa);
    const xyce = programs.launch(&t, .xyce);
    try testing.expectEqual(SimKind.xyce, xyce.on_path);
    try testing.expectEqualStrings("Xyce", programs.onPath(programs.program(.xyce), empty_path));
    t.sims[@backingInt(SimKind.calibre)] = .{ .path = "/cad/calibre" };
    try testing.expectEqualStrings("/cad/calibre", programs.launch(&t, .calibre).here);
    try t.hosts.append(gpa, .{ .kind = .calibre, .host = "me@farm", .sim = .{
        .path = "/eda/bin/calibre",
    } });
    const ssh = programs.launchTool(&t, "calibre").?.ssh;
    try testing.expectEqualStrings("me@farm", ssh.host);
    try testing.expectEqualStrings("/eda/bin/calibre", ssh.path);
    try t.custom.append(gpa, .{
        .name = "pvs",
        .path = "/opt/pvs",
        .probe = "-version",
        .roles = .of(&.{.drc}),
        .templates = &.{.{ .role = .drc, .args = "-drc {deck}" }},
    });
    try testing.expectEqualStrings("/opt/pvs", programs.launchTool(&t, "pvs").?.here);
    try testing.expectEqual(null, programs.launchTool(&t, "nope"));
}

// Rust: openvaf_reloaded_is_the_openvaf_row_when_openvaf_is_not_installed
test "openvaf-r is the openvaf row when openvaf is not installed" {
    // Oracle: (OpenVAF-Reloaded installs `openvaf-r`).
    const p = programs.program(.openvaf);
    try testing.expectEqualStrings("openvaf-r", programs.onPath(p, Probe{
        .names = &.{"openvaf-r"},
    }));
    try testing.expectEqualStrings("openvaf", programs.onPath(p, Probe{
        .names = &.{ "openvaf", "openvaf-r" },
    }));
    // Named in the failure.
    try testing.expectEqualStrings("openvaf", programs.onPath(p, empty_path));
    for (&PROGRAMS) |*q| {
        if (q.kind != .openvaf) try testing.expectEqual(0, q.also.len);
    }
}

// Rust: resolve_replaces_a_known_binary_only
test "resolve replaces a known binary only" {
    var t: table.Table = .{};
    t.sims[@backingInt(SimKind.interop)] = .{ .path = "/opt/interop/bin/schemify-interop" };
    var buf: [SimKind.COUNT]programs.Local = undefined;
    const locals = programs.localPrograms(&t, &buf);
    var a = [_][]const u8{ "schemify-interop", "ciel" };
    try testing.expect(programs.resolve(&a, locals));
    try testing.expectEqualStrings("/opt/interop/bin/schemify-interop", a[0]);
    var b = [_][]const u8{"curl"};
    try testing.expect(!programs.resolve(&b, locals));
    try testing.expectEqualStrings("curl", b[0]);
    try testing.expectEqualStrings("git", programs.here(&t, .git, empty_path));
}

fn refused(c: Custom) !bool {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    return (try programs.customRefusal(arena_state.allocator(), &c)) != null;
}

// Rust: custom_rows_are_checked
test "custom rows are checked" {
    const drc = [_]programs.Template{.{ .role = .drc, .args = "-drc {deck}" }};
    const ok: Custom = .{
        .name = "pvs",
        .path = "/opt/pvs",
        .roles = .of(&.{ .drc, .view }),
        .templates = &drc,
    };
    try testing.expect(!try refused(ok));
    var c = ok;
    c.name = "calibre";
    try testing.expect(try refused(c));
    c = ok;
    c.name = "Pvs";
    try testing.expect(try refused(c));
    c = ok;
    c.path = "";
    try testing.expect(try refused(c));
    c = ok;
    c.host = "-oProxyCommand=x";
    try testing.expect(try refused(c));
    c = ok;
    c.roles = .{};
    try testing.expect(try refused(c));
    c = ok;
    c.templates = &.{};
    try testing.expect(try refused(c));
    c = ok;
    c.templates = &.{ drc[0], .{ .role = .lvs, .args = "x" } };
    try testing.expect(try refused(c));
    c = ok;
    c.probe = "a\nb";
    try testing.expect(try refused(c));
    c = ok;
    c.path = "";
    c.host = "farm";
    try testing.expect(!try refused(c));
}
