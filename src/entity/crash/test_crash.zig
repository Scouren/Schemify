//! The scrubber: no byte of the planted user data survives, the source locations do, and lines are
//! cut on a char boundary. Then the goldens (`tests/fixtures/cli/crash/crash_*.expected`): every
//! case under three homes, and four reports.

const std = @import("std");
const testing = std.testing;
const crash = @import("crash.zig");

const gpa = testing.allocator;

fn scrubbed(a: std.mem.Allocator, text: []const u8, home: ?[]const u8) ![]const u8 {
    var w: std.Io.Writer.Allocating = .init(a);
    try crash.scrub(&w.writer, text, home);
    return w.written();
}

fn has(hay: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, hay, needle) != null;
}

/// The fixtures' escape (`\\ \n \r \t`, printable ASCII, else `\xHH`).
pub fn esc(a: std.mem.Allocator, s: []const u8) ![]const u8 {
    var e: std.ArrayList(u8) = .empty;
    for (s) |ch| switch (ch) {
        '\\' => try e.appendSlice(a, "\\\\"),
        '\n' => try e.appendSlice(a, "\\n"),
        '\r' => try e.appendSlice(a, "\\r"),
        '\t' => try e.appendSlice(a, "\\t"),
        0x20...0x5b, 0x5d...0x7e => try e.append(a, ch),
        else => try e.print(a, "\\x{x:0>2}", .{ch}),
    };
    return e.items;
}

/// The inverse of `esc`.
pub fn unesc(a: std.mem.Allocator, s: []const u8) ![]const u8 {
    var o: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < s.len) : (i += 1) {
        if (s[i] != '\\') {
            try o.append(a, s[i]);
            continue;
        }
        i += 1;
        switch (s[i]) {
            'n' => try o.append(a, '\n'),
            'r' => try o.append(a, '\r'),
            't' => try o.append(a, '\t'),
            'x' => {
                try o.append(a, try std.fmt.parseInt(u8, s[i + 1 ..][0..2], 16));
                i += 2;
            },
            else => try o.append(a, s[i]),
        }
    }
    return o.items;
}

pub fn fixture(a: std.mem.Allocator, name: []const u8) ![]const u8 {
    const path = try std.fmt.allocPrint(a, "tests/fixtures/cli/crash/{s}", .{name});
    return std.Io.Dir.cwd().readFileAlloc(testing.io, path, a, .limited(1 << 20));
}

const SECRETS = [_][]const u8{
    "bob",     "secret_proj", "/home", "C:\\Users", "fileserver", "inv_top",
    "nch_lvt", "w=1.5u",      "1.5u",  "bsim4",     "toxe",       "acme_tapeout",
};

test "the scrubber keeps no user or kit data" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const text =
        \\open /home/bob/secret_proj/inv_top.shcomp: No such file
        \\saving ~/secret_proj/x.sch and C:\Users\bob\secret_proj\inv_top.sym failed
        \\share \\fileserver\acme_tapeout\lib is gone
        \\Os { code: 2, kind: NotFound, message: "inv_top under /home/bob" }
        \\cell `inv_top` has w=1.5u
        \\.model nch_lvt nmos level=54 toxe=1.2e-9
        \\+ vth0=0.4 bsim4
        \\model nch_lvt bsim4 type=n
        \\* acme_tapeout corner file
        \\bare inv_top.shcomp and acme_tapeout.sym names
        \\   3: schemify_editor::editor::Editor::update
        \\             at /home/bob/src/schemify/crates/model/editor/src/editor.rs:637:9
        \\             at /rustc/abc123/library/std/src/panicking.rs:695:5
        \\             at /home/bob/.cargo/registry/src/index.crates.io-1949cf8c6b5b557f/
    ++ "egui-0.31.1/src/context.rs:12:1\n" ++
        \\   at crates/model/cli/src/pack.rs:451:5
        \\             at ./src/crash.rs:120:9
        \\called `Option::unwrap()` on a `None` value
        \\
    ;
    const out = try scrubbed(a, text, "/home/bob");
    for (SECRETS) |s| try testing.expect(!has(out, s));
    const kept = [_][]const u8{
        "crates/model/editor/src/editor.rs:637:9",
        "library/std/src/panicking.rs:695:5",
        "egui-0.31.1/src/context.rs:12:1",
        "crates/model/cli/src/pack.rs:451:5",
        "at src/crash.rs:120:9",
        "schemify_editor::editor::Editor::update",
        "called `Option::unwrap()` on a `None` value",
        "No such file",
    };
    for (kept) |k| try testing.expect(has(out, k));
    try testing.expectEqual(std.mem.count(u8, text, "\n"), std.mem.count(u8, out, "\n"));
    try testing.expect(has(out, "<kit text>") and has(out, "<path>") and has(out, "<file>"));
    const long: [10_000]u8 = @splat('x');
    try testing.expect((try scrubbed(a, &long, null)).len <= 301);
    const e = try a.alloc(u8, 800);
    for (0..400) |i| @memcpy(e[2 * i ..][0..2], "é");
    const cut = try scrubbed(a, e, null);
    try testing.expect(cut.len <= 301);
    try testing.expect(std.unicode.utf8ValidateSlice(cut));
}

test "golden: scrub equals the golden for every case under three homes" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var cases = std.mem.splitScalar(u8, try fixture(a, "crash.cases"), '\n');
    var want = std.mem.splitScalar(u8, try fixture(a, "crash_scrub.expected"), '\n');
    var all: std.ArrayList(u8) = .empty;
    var n: u32 = 0;
    while (cases.next()) |line| {
        if (line.len == 0 and cases.peek() == null) break;
        const input = try unesc(a, line);
        if (n < 17) try all.print(a, "{s}\n", .{input});
        n += 1;
        for ([_]?[]const u8{ "/home/bob", null, "/" }) |home| {
            const w = want.next().?;
            if (has(input, ".zig")) continue;
            try testing.expectEqualStrings(w, try esc(a, try scrubbed(a, input, home)));
        }
    }
    try testing.expectEqual(56, n);
    const whole = try scrubbed(a, all.items, "/home/bob");
    try testing.expectEqualStrings(want.next().?, try esc(a, whole));
}

test "zig source locations are kept from src/ or lib/std/ on" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_][2][]const u8{
        .{ "src/a/d.zig:1:3: 0x1 in open (schemify)", "src/a/d.zig:1:3: 0x1 in open (schemify)" },
        .{ "/home/bob/s/src/main.zig:1:2", "src/main.zig:1:2" },
        .{ "/nix/store/x-zig/lib/std/Io.zig:9:1:", "lib/std/Io.zig:9:1:" },
        .{ "/home/bob/p/x/src/a.zig:1:2x /home/bob/src/b.sch", "<path> <path>" },
        .{ "/rustc/a/library/x.zig", "<path>" },
    };
    for (cases) |c| {
        const got = try scrubbed(a, c[0], "/home/bob");
        try testing.expectEqualStrings(c[1], got[0 .. got.len - 1]);
    }
}

test "golden: reports equal the golden" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var want = std.mem.splitScalar(u8, try fixture(a, "crash_report.expected"), '\n');
    var long_msg: std.ArrayList(u8) = .empty;
    for (0..40) |i| try long_msg.print(a, "m{d} /home/bob/x{d}.sch\n", .{ i, i });
    var long_bt: std.ArrayList(u8) = .empty;
    for (0..300) |i| try long_bt.print(a, "  {d}: f{d}\n", .{ i, i });
    const cases = [_]crash.Panic{
        .{
            .app = "schemify-test",
            .version = "0.1.0",
            .location = "crates/model/cli/tests/crash.rs:56:9",
            .message = "cannot open /home/bob/secret_proj/inv_top.shcomp",
            .backtrace = "   0: a::b\n             at ./src/x.rs:1:2\n",
            .home = "/home/bob",
        },
        .{
            .app = "schemify",
            .version = "0.1.0",
            .location = "",
            .message = "(no message)",
            .backtrace = "",
            .home = null,
        },
        .{
            .app = "schemify-gui",
            .version = "0.1.0",
            .location = "/home/bob/x.rs:1:2\nsecond",
            .message = long_msg.items,
            .backtrace = long_bt.items,
            .home = "/home/bob",
        },
        .{
            .app = "x",
            .version = "0.1.0",
            .location = "a\r\nb",
            .message = "only\r\n",
            .backtrace = "\n\n",
            .home = "",
        },
    };
    for (cases) |c| {
        var w: std.Io.Writer.Allocating = .init(a);
        try crash.report(&w.writer, c);
        try testing.expectEqualStrings(want.next().?, try esc(a, w.written()));
        try testing.expect(std.mem.count(u8, w.written(), "\n") <= 6 + 32 + 256);
    }
}
