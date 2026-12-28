//! The policy file, forced options over init and settings, stripped sources and grants, the
//! dev-only loopback URLs.

const std = @import("std");
const h = @import("helpers.zig");
const config = h.config;
const t = std.testing;
const Policy = config.policy.Policy;

const POLICY =
    \\schemify-policy 1
    \\# Acme's workstations
    \\publisher openfat
    \\kind plugin
    \\kind theme
    \\grant read:project
    \\source builtin
    \\source index
    \\agent off
    \\force privacy_mode true   # Teams and Enterprise default to private
    \\mirror https://example.org/ file:///srv/schemify/mirror/example.org/
    \\
;

fn policy(a: std.mem.Allocator) !Policy {
    return (try Policy.parse(a, POLICY, .release)).ok;
}

fn find(k: []const u8) usize {
    return config.options.find(k).?;
}

test "a policy file reads and its bad lines stop it" {
    var arena = std.heap.ArenaAllocator.init(h.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const p = try policy(a);
    try h.expectTexts(&.{"openfat"}, p.publishers.items);
    try h.expectTexts(&.{ "plugin", "theme" }, p.kinds.items);
    try t.expect(!p.agent);
    try t.expectEqual(1, p.forced.items.len);
    try t.expectEqual(find("privacy_mode"), p.forced.items[0].row);
    try t.expect(p.forced.items[0].value.eql(.{ .bool = true }));
    try t.expectEqualStrings(
        "file:///srv/schemify/mirror/example.org/gmid-0.5.0.wasm",
        try p.rewrite(a, "https://example.org/gmid-0.5.0.wasm"),
    );
    try t.expectEqualStrings("https://other.org/x", try p.rewrite(a, "https://other.org/x"));
    try t.expectEqualDeep(Policy{}, (try Policy.parse(a, "schemify-policy 1\n", .release)).ok);
    for ([_]struct { usize, []const u8 }{
        .{ 1, "schemify-policy 2\n" },
        .{
            2,
            "schemify-policy 1\nallow everything\n",
        },
        .{
            3,
            "schemify-policy 1\n\nkind font\n",
        },
        .{ 2, "schemify-policy 1\nagent maybe\n" },
        .{ 2, "schemify-policy 1\nforce snap 5\n" },
        .{
            2,
            "schemify-policy 1\nforce privacy_mode yes\n",
        },
        .{
            2,
            "schemify-policy 1\nmirror http://a.example/ file:///b/\n",
        },
        .{ 2, "schemify-policy 1\npublisher two words\n" },
    }) |cs| {
        const e = (try Policy.parse(a, cs[1], .release)).err;
        try t.expect(std.mem.startsWith(u8, e, try std.fmt.allocPrint(a, "line {d}:", .{cs[0]})));
    }
}

test "a forced option wins over init and cannot be set in settings" {
    var r = try h.run("schemify.opt.privacy_mode = false");
    defer r.deinit();
    try h.expectNoRequests(r.out.items);
    const s = r.scratch();
    var notes: std.ArrayList([]const u8) = .empty;
    try r.cfg.impose(try policy(s), s, &notes);
    const o = &r.cfg.table.opts;
    try t.expect(o.privacy_mode);
    const privacy = find("privacy_mode");
    try t.expect(r.cfg.table.policy.locks(privacy));
    try t.expect(!r.cfg.table.policy.locks(find("snap")));
    const e = (try r.cfg.setSetting(.user, "privacy_mode", "false", s)).?;
    try t.expect(std.mem.indexOf(u8, e, "organisation's policy") != null);
    try t.expect(try r.cfg.setSetting(.user, "privacy_mode", null, s) != null);
    try t.expect(r.cfg.settings[0].get("privacy_mode") == null);
    try t.expect(r.cfg.table.opts.privacy_mode);
    try t.expectEqual(null, try r.cfg.setSetting(.user, "privacy_mode", "true", s));
    try t.expectEqual(null, try r.cfg.setSetting(.user, "snap", "5", s));
    try t.expectEqual(5_000, r.cfg.table.opts.snap);
    try t.expect(config.options.OPTIONS[privacy].user_only);
}

test "packages lose disallowed sources and grants" {
    var r = try h.run("schemify.pack.add{\n" ++
        "  { src = 'https://example.org/sizer', name = 'sizer', grant = { " ++
        "'read:project', 'net' } },\n" ++
        "  { index = 'gmid', version = '0.5.0', url = 'https://example.org/g.wasm', sha256 = '" ++ h.SHA ++ "', grant = { 'read:project', 'read:PDK_ROOT' } " ++
        "},\n" ++
        "  { builtin = 'interop' },\n}");
    defer r.deinit();
    try h.expectNoRequests(r.out.items);
    const s = r.scratch();
    var notes: std.ArrayList([]const u8) = .empty;
    try r.cfg.impose(try policy(s), s, &notes);
    const packs = r.cfg.table.packs.items;
    try t.expectEqual(2, packs.len);
    try t.expectEqualStrings("gmid", packs[0].name);
    try t.expectEqualStrings("interop", packs[1].name);
    try h.expectTexts(&.{"read:project"}, packs[0].grant);
    try t.expectEqual(2, notes.items.len);
    try t.expect(
        std.mem.indexOf(u8, notes.items[0], "sizer") != null and std.mem.indexOf(
            u8,
            notes.items[1],
            "read:PDK_ROOT",
        ) != null,
    );
    const p = &r.cfg.table.policy;
    try t.expectEqual(null, try p.allowsPackage(s, "openfat", "plugin", &.{"read:project"}));
    try t.expect(
        std.mem.indexOf(u8, (try p.allowsPackage(s, "acme", "plugin", &.{})).?, "acme") != null,
    );
    try t.expect(try p.allowsPackage(s, "openfat", "pdk", &.{}) != null);
    try t.expect(
        std.mem.indexOf(
            u8,
            (try p.allowsPackage(s, "openfat", "plugin", &.{"net"})).?,
            "net",
        ) != null,
    );
}

test "only a dev build takes the local stacks loopback urls" {
    var arena = std.heap.ArenaAllocator.init(h.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const local = "schemify-policy 1\nmirror http://127.0.0.1:8782/ file:///srv/\n" ++
        "force store_index \"file:///home/me/schemify/.local/dev/store/index\"\n";
    try t.expect(try Policy.parse(a, local, .release) == .err);
    const p = (try Policy.parse(a, local, .dev)).ok;
    try t.expectEqualStrings("file:///srv/x", try p.rewrite(a, "http://127.0.0.1:8782/x"));
    for ([_]config.options.Build{ .release, .dev }) |b| {
        try t.expect(
            try Policy.parse(a, "schemify-policy 1\nmirror http://a.org/ file:///b/\n", b) == .err,
        );
    }
}

test "the tool rule lines `agent deny|ask <pattern>` are the harness's, not a parse error" {
    var arena = std.heap.ArenaAllocator.init(h.gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const text = "schemify-policy 1\nagent deny web.*\nagent ask commands.run:file.open\n";
    try t.expect((try Policy.parse(a, text, .release)).ok.agent);
    try t.expect(std.meta.activeTag(try Policy.parse(a, "schemify-policy 1\nagent maybe\n", .release)) == .err);
}
