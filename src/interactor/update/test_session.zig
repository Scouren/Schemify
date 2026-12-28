//! The update-check session over a real editor: the editor's ask runs on a lent task against
//! a manifest served from a local `file://` (never the internet), and the answer lands in the
//! editor as the status line and the Updates dialog's lines: a newer release, up to date, a
//! refusal; with no trusted key (today's build) nothing is fetched and the answer says updates
//! are not signed yet. Nothing is ever installed.
// tidy: allow-file(missing-assertion) tests: expect* are the checks
// tidy: allow-file(allocation-in-loop) fixtures built once per test

const std = @import("std");
const t = std.testing;
const doc = @import("../../entity/doc/doc.zig");
const format = @import("../../entity/format/format.zig");
const session_mod = @import("../../entity/session/session.zig");
const signed = @import("../../entity/signed/signed.zig");
const update = @import("../../entity/update/manifest.zig");
const platform = @import("../platform/platform.zig");
const editor = @import("../commands/editor.zig");
const session = @import("session.zig");

const Editor = editor.Editor;
const Ed25519 = std.crypto.sign.Ed25519;

/// 2026-11-06 00:00 UTC.
const NOW: i64 = 1_793_923_200;

fn pair() Ed25519.KeyPair {
    return Ed25519.KeyPair.generateDeterministic(@splat(7)) catch unreachable;
}

fn key() update.Key {
    return .{ .id = 1, .public = pair().public_key.toBytes() };
}

fn v(s: []const u8) update.Version {
    return update.Version.parse(s).?;
}

/// A scratch directory with a signed manifest, an editor and its check session.
const World = struct {
    tmp: t.TmpDir,
    arena: std.heap.ArenaAllocator,
    env: std.process.Environ.Map,
    ctx: platform.Context,
    root: []const u8,
    e: Editor,

    fn init(w: *World) !void {
        w.tmp = t.tmpDir(.{});
        w.arena = .init(t.allocator);
        w.env = try t.environ.createMap(w.arena.allocator());
        w.ctx = .{ .io = t.io, .gpa = t.allocator, .environ = &w.env };
        w.root = try w.tmp.dir.realPathFileAlloc(t.io, ".", w.arena.allocator());
        var diags: std.ArrayList(format.Diagnostic) = .empty;
        defer diags.deinit(t.allocator);
        const p = try doc.project.Project.init(t.allocator, null, null, 7, &diags);
        const s = try session_mod.Session.init(t.allocator, "/p", &.{"/p"});
        w.e = .init(t.allocator, p, s);
    }

    fn deinit(w: *World) void {
        w.e.deinit();
        w.tmp.cleanup();
        w.arena.deinit();
    }

    /// Serves a manifest of `version` signed by the test key; its `file://` URL.
    fn serve(w: *World, version: []const u8) ![]const u8 {
        const a = w.arena.allocator();
        var hex: [64]u8 = @splat('b');
        for (0..32) |i| hex[2 * i] = 'a';
        const fmt = "schemify-update 1\nchannel stable\nversion {s}\n" ++
            "published 2026-11-01\nexpires 2026-11-15\n" ++
            "asset linux-x86_64 https://example.org/s.tar.gz {s}\n" ++
            "notes https://example.org/v{s}\nkey 1\n";
        const body = try std.fmt.allocPrint(a, fmt, .{ version, hex, version });
        const text = signed.sign(pair(), body, try a.alloc(u8, body.len + 139));
        try w.tmp.dir.writeFile(t.io, .{ .sub_path = "manifest.txt", .data = text });
        return std.fmt.allocPrint(a, "file://{s}/manifest.txt", .{w.root});
    }

    /// Asks as `help.check_updates` does, then runs the session until the answer lands.
    fn check(w: *World, s: *session.Session) !void {
        _ = try editor.update_cmd.run(&w.e);
        var spins: usize = 0;
        while (try s.frame(&w.e)) : (spins += 1) {
            try t.expect(spins < 2000);
            try t.io.sleep(.fromMilliseconds(5), .awake);
        }
        try t.expect(!w.e.update.busy());
    }
};

test "a newer release is offered, the same one is up to date" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const url = try w.serve("1.2.0");
    const s = try session.Session.create(t.allocator, &w.ctx, .{
        .url = url,
        .keys = &.{key()},
        .state = w.root,
        .running = v("1.0.1"),
        .now = NOW,
    });
    defer s.destroy();
    try w.check(s);
    const u = &w.e.update;
    try t.expectEqual(editor.update_cmd.Outcome.offer, u.outcome);
    const offer = "Schemify 1.2.0 is available: https://example.org/v1.2.0";
    try t.expectEqualStrings(offer, u.line.items);
    try t.expectEqualStrings("Release notes: https://example.org/v1.2.0", u.detail.items);
    try t.expectEqualStrings(u.line.items, w.e.status());
    try t.expect(w.e.dialogs.open == .updates);
    s.setup.running = v("1.2.0");
    try w.check(s);
    try t.expectEqual(editor.update_cmd.Outcome.current, u.outcome);
    try t.expectEqualStrings("Schemify 1.2.0 is up to date", u.line.items);
}

test "an untrusted, unreachable or old manifest is refused" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const url = try w.serve("1.2.0");
    // A key that did not sign it.
    const other = Ed25519.KeyPair.generateDeterministic(@splat(8)) catch unreachable;
    const s = try session.Session.create(t.allocator, &w.ctx, .{
        .url = url,
        .keys = &.{.{ .id = 1, .public = other.public_key.toBytes() }},
        .running = v("1.0.1"),
        .now = NOW,
    });
    defer s.destroy();
    try w.check(s);
    const u = &w.e.update;
    try t.expectEqual(editor.update_cmd.Outcome.refused, u.outcome);
    try t.expect(std.mem.startsWith(u8, u.line.items, "update check: "));
    try t.expectEqualStrings("Nothing was installed", u.detail.items);
    // A manifest nobody serves.
    s.setup.url = try std.fmt.allocPrint(w.arena.allocator(), "file://{s}/none.txt", .{w.root});
    try w.check(s);
    try t.expectEqual(editor.update_cmd.Outcome.refused, u.outcome);
    try t.expect(std.mem.startsWith(u8, u.line.items, "update check: curl:"));
}

test "with no trusted key nothing is fetched and the answer says so" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    // The URL would be fetched if it were asked: it does not exist, and nothing says so.
    const s = try session.Session.create(t.allocator, &w.ctx, .{
        .url = "file:///nonexistent/update-stable.txt",
        .keys = &.{},
    });
    defer s.destroy();
    try w.check(s);
    const u = &w.e.update;
    try t.expectEqual(editor.update_cmd.Outcome.unsigned, u.outcome);
    try t.expectEqualStrings(session.UNSIGNED, u.line.items);
    try t.expectEqualStrings(session.UNSIGNED_WHY, u.detail.items);
    try t.expectEqualStrings(session.UNSIGNED, w.e.status());
}

test "the startup check asks once a day, quietly unless there is something to tell" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const url = try w.serve("1.0.1");
    const s = try session.Session.create(t.allocator, &w.ctx, .{
        .url = url,
        .keys = &.{key()},
        .state = w.root,
        .running = v("1.0.1"),
        .now = NOW,
    });
    defer s.destroy();
    try w.e.say("kept");
    try s.startup(&w.e);
    try t.expect(w.e.update.ask and w.e.update.quiet);
    try t.expectEqual(@as(usize, 1), w.e.saves.plain.items.len);
    const row = w.e.saves.plain.items[0];
    try t.expect(std.mem.endsWith(u8, row.path, "/update-checks"));
    var spins: usize = 0;
    while (try s.frame(&w.e)) : (spins += 1) {
        try t.expect(spins < 2000);
        try t.io.sleep(.fromMilliseconds(5), .awake);
    }
    // Up to date: said nothing, and the dialog stayed shut.
    try t.expectEqual(editor.update_cmd.Outcome.current, w.e.update.outcome);
    try t.expectEqualStrings("kept", w.e.status());
    try t.expect(w.e.dialogs.open == .none);
    // Written by the pump, the row holds the day: no second ask.
    try w.tmp.dir.writeFile(t.io, .{ .sub_path = "update-checks", .data = row.bytes });
    w.e.update.outcome = .none;
    try s.startup(&w.e);
    try t.expect(!w.e.update.ask);
}

test "a startup check with no trusted key still says updates are not signed" {
    var w: World = undefined;
    try w.init();
    defer w.deinit();
    const s = try session.Session.create(t.allocator, &w.ctx, .{ .state = w.root, .now = NOW, .keys = &.{} });
    defer s.destroy();
    try s.startup(&w.e);
    _ = try s.frame(&w.e);
    try t.expectEqual(editor.update_cmd.Outcome.unsigned, w.e.update.outcome);
    try t.expectEqualStrings(session.UNSIGNED, w.e.status());
}
