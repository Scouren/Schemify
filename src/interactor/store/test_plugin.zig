//! `schemify plugin`, below its command line: new
//! → check → preview over this checkout's SDK template, the README and grant rules by name, a
//! theme's rules, publish as `entry` with release URLs plus `merge`, and the examples passing
//! `check`.

const std = @import("std");
const testing = std.testing;
const t = @import("test_store.zig");
const ops = @import("store_ops.zig");
const store = ops.store;
const signed = @import("../../entity/signed/signed.zig");

fn problems(w: *t.World, dir: []const u8) ![]const []const u8 {
    return ops.check_mod.check(&w.ctx, w.a(), "git", dir, signed.day("2026-11-08").?);
}

fn joined(a: std.mem.Allocator, ls: []const []const u8) ![]const u8 {
    return std.mem.join(a, "\n", ls);
}

fn cwd(a: std.mem.Allocator) ![]const u8 {
    return std.Io.Dir.cwd().realPathFileAlloc(testing.io, ".", a);
}

test "new, check, preview round trip" {
    var w: t.World = undefined;
    try w.init();
    defer w.deinit();
    const a = w.a();
    const c = &w.ctx;
    const pkg = w.path("netcount");
    const sc = ops.scaffold_mod.scaffold;
    const made = try sc(c, a, .{
        .kind = "plugin",
        .name = "netcount",
        .lang = "rust",
        .sdk = try std.fs.path.join(a, &.{ try cwd(a), "deps/plugin-sdk" }),
        .out = pkg,
        .publisher = "acme",
    });
    try testing.expect(made == .ok);
    for ([_][]const u8{
        "listing",  "README.md", "CHANGELOG.md",                "LICENSE",
        "icon.png", "test.sh",   ".github/workflows/check.yml",
    }) |f| _ = try w.read(try std.fs.path.join(a, &.{ "netcount", f }));
    // It builds where it stands: the SDK is inside, and no path leaves the package.
    _ = try w.read("netcount/sdk/lib/libschemify.a");
    _ = try w.read("netcount/sdk/rust/Cargo.toml");
    try testing.expect(!t.has(try w.read("netcount/Cargo.toml"), "../"));
    const manifest = try w.read("netcount/config/plugin.lua");
    try testing.expect(t.has(manifest, "module = \"netcount.wasm\""));
    try testing.expect(t.has(try joined(a, try problems(&w, pkg)), "build the module first"));
    _ = try w.write("netcount/netcount.wasm", "\x00asm\x01\x00\x00\x00");
    const none = try problems(&w, pkg);
    if (none.len != 0) std.debug.print("{s}\n", .{try joined(a, none)});
    try testing.expectEqual(@as(usize, 0), none.len);
    const built = (try ops.author.entry(c, a, "git", pkg, .local, 0)).ok;
    var pe: store.Error = undefined;
    const index = try store.readPreview(a, try store.previewText(a, &.{built.entry}), &pe);
    const e = index.entries[0];
    try testing.expectEqualStrings("netcount", e.name);
    try testing.expectEqualStrings("acme", e.publisher);
    const f = e.releases[0].fetch.url;
    const wasm_url = try std.fmt.allocPrint(a, "file://{s}/netcount.wasm", .{pkg});
    try testing.expectEqualStrings(wasm_url, f.url);
    const want_sha = ops.packages.sha256Hex("\x00asm\x01\x00\x00\x00");
    try testing.expectEqualStrings(&want_sha, &std.fmt.bytesToHex(f.sha256, .lower));
    try testing.expectEqualStrings(
        &ops.packages.sha256Hex(try w.read("netcount/icon.png")),
        &std.fmt.bytesToHex(e.shown.icon.?.sha256, .lower),
    );
    try negativeSpace(&w, pkg);
}

fn negativeSpace(w: *t.World, pkg: []const u8) !void {
    const a = w.a();
    const readme = try w.read("netcount/README.md");
    _ = try w.write("netcount/README.md", try std.mem.concat(a, u8, &.{
        readme, "<img src=x>\n![remote](https://e.org/x.png)\n",
    }));
    const manifest = try w.read("netcount/config/plugin.lua");
    const end = std.mem.lastIndexOfScalar(u8, manifest, '}').?;
    const asks = try std.mem.concat(a, u8, &.{
        manifest[0..end], "  grants = { \"read_project\" },\n}\n",
    });
    _ = try w.write("netcount/config/plugin.lua", asks);
    const first = try joined(a, try problems(w, pkg));
    try testing.expect(t.has(first, "no `grant read_project <reason>`"));
    const listing = try w.read("netcount/listing");
    const short = try std.mem.concat(a, u8, &.{ listing, "grant read_project Reads\n" });
    _ = try w.write("netcount/listing", short);
    const all = try joined(a, try problems(w, pkg));
    const wants = [_][]const u8{
        "grant read_project: say what", "raw HTML", "images come from the package",
    };
    for (wants) |want| {
        if (!t.has(all, want)) std.debug.print("{s}: {s}\n", .{ want, all });
        try testing.expect(t.has(all, want));
    }
    const dusk = w.path("dusk");
    const sc = ops.scaffold_mod.scaffold;
    try testing.expect(try sc(&w.ctx, a, .{ .kind = "theme", .name = "dusk", .out = dusk }) == .ok);
    const clean = try problems(w, dusk);
    if (clean.len != 0) std.debug.print("{s}\n", .{try joined(a, clean)});
    try testing.expectEqual(@as(usize, 0), clean.len);
    _ = try w.write("dusk/dusk.records", "remove canvas\n");
    _ = try w.write("dusk/x.wasm", "\x00asm");
    const bad = try joined(a, try problems(w, dusk));
    try testing.expect(t.has(bad, "removes `canvas`") and t.has(bad, "holds no code"));
    const lua = "return { { \"remove\", \"canvas\" }, { \"style\", \"core.row\", fg = \"@x\" } }";
    _ = try w.write("dusk/config/theme.lua", lua);
    const said = try joined(a, try problems(w, dusk));
    try testing.expect(t.has(said, "theme.lua: `remove canvas`: removes `canvas`"));
    try testing.expect(t.has(said, "theme.lua: `style core.row`: `core.` nodes"));
    // What the app drops from a theme, the check names, each by its line.
    _ = try w.write("dusk/dusk.records", "color ink 101010\nnode a label\n" ++
        "  parent core.grants.list\nset file.save command core.grants.ok\n" ++
        "key ctrl+j edit.accept_staged\nstyle core.row\nkey ctrl+k view.zoom_full\n" ++
        "set file.save parent core.grants\nset file.save command \"core.\\nx\"\n");
    const gone = try joined(a, try problems(w, dusk));
    for ([_][]const u8{
        "records:3: `core.` nodes",            "records:4: core.grants.ok: only",
        "records:5: edit.accept_staged: only", "records:6: `core.` nodes",
        "records:8: core.grants: `core.`",     "records:9: core.\\nx: only",
    }) |want| {
        errdefer std.debug.print("{s}\n", .{gone});
        try testing.expect(t.has(gone, want));
    }
    try testing.expect(!t.has(gone, "records:1:") and !t.has(gone, "records:7:"));
}

test "a new Python plugin needs no toolchain and no SDK, and is ready as it is" {
    var w: t.World = undefined;
    try w.init();
    defer w.deinit();
    const a = w.a();
    const pkg = try std.fs.path.join(a, &.{ w.root, "sizer" });
    const New = ops.scaffold_mod.New;
    const n: New = .{ .kind = "plugin", .name = "sizer", .out = pkg, .publisher = "acme" };
    try testing.expect(try ops.scaffold_mod.scaffold(&w.ctx, a, n) == .ok);
    try testing.expect(t.has(try w.read("sizer/config/plugin.lua"), "\"src/plugin.py\""));
    for ([_][]const u8{ "config/tools.lua", "src/plugin.py", "tests/check.sh", ".luarc.json" }) |f|
        _ = try w.read(try std.fs.path.join(a, &.{ "sizer", f }));
    try testing.expect(t.has(try w.read("sizer/config/tools.lua"), "\"sizer.greet\""));
    try testing.expect(!t.has(try w.read("sizer/src/plugin.py"), "hello."));
    const none = try problems(&w, pkg);
    if (none.len != 0) std.debug.print("{s}\n", .{try joined(a, none)});
    try testing.expectEqual(@as(usize, 0), none.len);
    // What the app would refuse of its tools is said before anybody installs it.
    const text = try w.read("sizer/config/tools.lua");
    for ([_][3][]const u8{
        .{ "effect = \"read\"", "efect = \"read\"", "tool sizer.greet: unknown key `efect`" },
        .{ "effect = \"read\"", "effect = \"eats\"", "an unknown word" },
    }) |x| {
        const bad = try std.mem.replaceOwned(u8, a, text, x[0], x[1]);
        _ = try w.write("sizer/config/tools.lua", bad);
        try testing.expect(t.has(try joined(a, try problems(&w, pkg)), x[2]));
    }
}

test "publish writes the entry from a release" {
    var w: t.World = undefined;
    try w.init();
    defer w.deinit();
    const a = w.a();
    const c = &w.ctx;
    const wasm = "\x00asm\x01\x00\x00\x00fixture";
    const icon = try ops.scaffold_mod.png(a, 256, 256, .{ 1, 2, 3 });
    _ = try w.write("pkg/gmid.wasm", wasm);
    _ = try w.write("pkg/icon.png", icon);
    _ = try w.write("pkg/README.md", "# gmid\n");
    _ = try w.write("pkg/CHANGELOG.md", "# Changelog\n\n## [0.5.0] - 2026-11-02\n");
    _ = try w.write(
        "pkg/schemify.project",
        "schemify 1 project\n\nplugin gmid path gmid.wasm\n  grant read_project\n",
    );
    _ = try w.write("pkg/listing", "schemify-listing 1\npublisher acme\nlicense MIT\n" ++
        "categories sizing\n" ++
        "summary gm/Id sizing.\nicon icon.png\ngrant read_project Reads the cells it sizes\n" ++
        "tool gmid.lookup Read a lookup table\n");
    const day = signed.day("2026-11-27").?;
    const urls: ops.author.Urls = .{ .release = .{ .base = "https://e.org/v0.5.0" } };
    const pkg = w.path("pkg");
    const first = (try ops.author.entry(c, a, "git", pkg, urls, day)).ok;
    const want = try std.fmt.allocPrint(a, "entry gmid\npublisher acme\nkind plugin\n" ++
        "license MIT\n" ++
        "categories sizing\nsummary gm/Id sizing.\nreadme https://e.org/v0.5.0/README.md\n" ++
        "icon https://e.org/v0.5.0/icon.png {s}\nchangelog https://e.org/v0.5.0/CHANGELOG.md\n" ++
        "release 0.5.0 url https://e.org/v0.5.0/gmid.wasm {s}\nasset {d} 2026-11-27\n" ++
        "grant read_project Reads the cells it sizes\ntool gmid.lookup Read a lookup table\n", .{
        &ops.packages.sha256Hex(icon), &ops.packages.sha256Hex(wasm), wasm.len,
    });
    try testing.expectEqualStrings(want, try store.entryTextAlloc(a, &first.entry));
    try testing.expectEqual(@as(usize, 4), first.files.len);
    _ = try w.write("pkg/CHANGELOG.md", "## 0.6.0\n\n## 0.5.0\n");
    const urls6: ops.author.Urls = .{ .release = .{ .base = "https://e.org/v0.6.0" } };
    const second = (try ops.author.entry(c, a, "git", pkg, urls6, day)).ok;
    const merged = (try ops.author.merge(a, first.entry, second.entry)).ok;
    try testing.expectEqual(@as(usize, 2), merged.releases.len);
    try testing.expectEqual(@as(u32, 6), merged.releases[0].version.minor);
    try testing.expectEqual(@as(u32, 5), merged.releases[1].version.minor);
    _ = try w.write("pkg/CHANGELOG.md", "## 0.4.0\n");
    const old = (try ops.author.entry(c, a, "git", pkg, urls, day)).ok;
    try testing.expect(t.has((try ops.author.merge(a, merged, old.entry)).err, "not newer"));
    var other = old.entry;
    other.publisher = "evil";
    try testing.expect(t.has((try ops.author.merge(a, merged, other)).err, "is not the listing's"));
}

test "the examples pass check" {
    var w: t.World = undefined;
    try w.init();
    defer w.deinit();
    const a = w.a();
    const root = try cwd(a);
    for ([_][]const u8{ "examples/listing", "deps/plugin-sdk/examples/plugins/rust" }) |dir| {
        const p = try problems(&w, try std.fs.path.join(a, &.{ root, dir }));
        if (p.len != 0) std.debug.print("{s}: {s}\n", .{ dir, try joined(a, p) });
        try testing.expectEqual(@as(usize, 0), p.len);
    }
    const listing = try std.fs.path.join(a, &.{ root, "examples/listing" });
    const urls: ops.author.Urls = .{ .release = .{
        .base = "https://github.com/acme/dusk/releases/download/v1.0.0",
        .repo = "https://github.com/acme/dusk",
    } };
    const day = signed.day("2026-11-08").?;
    const built = (try ops.author.entry(&w.ctx, a, "git", listing, urls, day)).ok;
    var e: store.Error = undefined;
    const text = try w.arena.allocator().dupe(u8, try std.Io.Dir.cwd().readFileAlloc(
        testing.io,
        "examples/listing/packages/dusk",
        a,
        .unlimited,
    ));
    const shown = try store.entryFile(a, text, &e);
    try testing.expectEqualDeep(shown.shown, built.entry.shown);
    try testing.expectEqualDeep(shown.releases[0].asset, built.entry.releases[0].asset);
    try testing.expectEqualStrings(shown.readme.?, built.entry.readme.?);
    try testing.expectEqualStrings(shown.summary, built.entry.summary);
}

test "a plugin with a child or no module releases as its git commit, never as one file" {
    var w: t.World = undefined;
    try w.init();
    defer w.deinit();
    const a = w.a();
    const c = &w.ctx;
    for ([_][2][]const u8{
        .{ "warm", "plugin warm path warm.wasm\n  grant spawn:python3\n  prefix warm\n  tools tools.records\n  child python3 plugin.py\n" },
        .{ "words", "plugin words\n  prefix words\n  skill skill.md\n" },
    }) |x| {
        const at = struct {
            fn f(arena: std.mem.Allocator, n: []const u8, file: []const u8) ![]const u8 {
                return std.fs.path.join(arena, &.{ n, file });
            }
        }.f;
        _ = try w.write(try at(a, x[0], "schemify.project"), try std.mem.concat(a, u8, &.{ "schemify 1 project\n\n", x[1] }));
        _ = try w.write(try at(a, x[0], "warm.wasm"), "\x00asm\x01\x00\x00\x00");
        _ = try w.write(try at(a, x[0], "plugin.py"), "pass\n");
        _ = try w.write(try at(a, x[0], "tools.records"), "");
        _ = try w.write(try at(a, x[0], "skill.md"), "# words\n");
        _ = try w.write(try at(a, x[0], "README.md"), "# It\n");
        _ = try w.write(try at(a, x[0], "CHANGELOG.md"), "## 1.0.0\n\n- x\n");
        const grant = if (x[0][1] == 'a') "grant spawn:python3 Runs the warm child of this plugin\n" else "";
        _ = try w.write(try at(a, x[0], "listing"), try std.mem.concat(a, u8, &.{
            "schemify-listing 1\npublisher acme\nlicense MIT\ncategories docs\nsummary It.\n", grant,
        }));
        const dir = w.path(x[0]);
        const local = (try ops.author.entry(c, a, "git", dir, .local, 0)).ok.entry;
        try testing.expect(local.releases[0].fetch == .git);
        _ = try problems(&w, dir); // reads no module URL: must not trap
        const urls: ops.author.Urls = .{ .release = .{ .base = "https://x.example/v1" } };
        const why = (try ops.author.entry(c, a, "git", dir, urls, 0)).err;
        try testing.expect(t.has(why, "needs its repository URL"));
        const p = try ops.packages.packDir(c, a, dir, null);
        try testing.expect(t.has(p.err, "share it as a git repository"));
        const probe = (try ops.packages.probe.probeDir(c, a, dir)).ok; // a git install of it
        try testing.expectEqualStrings(x[0], probe.spec.name);
    }
}

test "K9: plugin check accepts a package's skills and says what a host would leave out" {
    var w: t.World = undefined;
    try w.init();
    defer w.deinit();
    const a = w.a();
    const ok = "---\nname: {s}\ndescription: It sizes.\n---\n\n1. Size.\n";
    const man = "schemify 1 project\n\nplugin sk\n  prefix sk\n  skill skill.md\n";
    _ = try w.write("sk/schemify.project", man);
    _ = try w.write("sk/skill.md", "Sizing. Open sk:bias with skill.read.\n");
    _ = try w.write("sk/LICENSE", "MIT\n");
    _ = try w.write("sk/README.md", "# It\n\nIt sizes devices, and says how it did.\n");
    _ = try w.write("sk/CHANGELOG.md", "## 1.0.0\n\n- x\n");
    _ = try w.write("sk/listing", "schemify-listing 1\npublisher acme\nlicense MIT\n" ++
        "categories docs\nsummary It sizes devices.\n");
    const before = (try problems(&w, w.path("sk"))).len;
    _ = try w.write("sk/skills/bias/SKILL.md", try std.fmt.allocPrint(a, ok, .{"bias"}));
    _ = try w.write("sk/skills/bias/ref/table.md", "gm/Id table\n");
    try testing.expectEqual(before, (try problems(&w, w.path("sk"))).len);
    // Each of these is refused, by name and by what is wrong with it.
    const long = try a.alloc(u8, (32 << 10) + 1);
    @memset(long, 'x');
    _ = try w.write("sk/skills/long/SKILL.md", long);
    _ = try w.write("sk/skills/other/SKILL.md", try std.fmt.allocPrint(a, ok, .{"another"}));
    _ = try w.write("sk/skills/quiet/SKILL.md", "---\nname: quiet\n---\n");
    _ = try w.write("sk/skills/open/SKILL.md", "---\nname: open\n");
    _ = try w.write("sk/skills/bin/SKILL.md", "---\n\xff\n---\n");
    _ = try w.write("sk/skills/bare/notes.md", "no SKILL.md\n");
    _ = try w.write("sk/skills/loose.md", "x");
    const big = try a.alloc(u8, (256 << 10) + 1);
    @memset(big, 'x');
    _ = try w.write("sk/skills/fat/SKILL.md", try std.fmt.allocPrint(a, ok, .{"fat"}));
    _ = try w.write("sk/skills/fat/data.txt", big);
    _ = try w.write("sk/skill.md", long[0..1025]);
    const got = try std.mem.join(a, "\n", try problems(&w, w.path("sk")));
    for ([_][]const u8{
        "skills/long: its SKILL.md is over 32 KiB",
        "skills/other: its `name` is not its folder's",
        "skills/quiet: its front matter needs `name` and `description`",
        "skills/open: its front matter has no end",
        "skills/bin: its SKILL.md is not UTF-8",
        "skills/bare: not a folder with a SKILL.md",
        "skills/loose.md: not a folder with a SKILL.md",
        "skills/fat: a file over 256 KiB",
        "over the 1 KiB",
    }) |x| if (!t.has(got, x)) {
        std.debug.print("missing: {s}\nin:\n{s}\n", .{ x, got });
        return error.MissingProblem;
    };
    try testing.expect(!t.has(got, "skills/bias"));
    // Over the cap, and with no header to describe them.
    for (0..17) |i| {
        const name = try std.fmt.allocPrint(a, "s{d}", .{i});
        const at = try std.fmt.allocPrint(a, "sk/skills/{s}/SKILL.md", .{name});
        _ = try w.write(at, try std.fmt.allocPrint(a, ok, .{name}));
    }
    var out: std.ArrayList([]const u8) = .empty;
    try ops.packages.skills.check(&w.ctx, a, w.path("sk"), false, &out);
    const all = try std.mem.join(a, "\n", out.items);
    try testing.expect(t.has(all, "skills: over 16 skills"));
    try testing.expect(t.has(all, "the manifest needs a `skill` line"));
    try testing.expect(out.items.len < 32);
}

test "a process plugin that ships no container publishes: the app has its own" {
    var w: t.World = undefined;
    try w.init();
    defer w.deinit();
    const a = w.a();
    const pkg = w.path("shim");
    const made = try ops.scaffold_mod.scaffold(&w.ctx, a, .{
        .kind = "plugin",
        .name = "shim",
        .lang = "c",
        .sdk = try std.fs.path.join(a, &.{ try cwd(a), "deps/plugin-sdk" }),
        .out = pkg,
        .publisher = "acme",
    });
    try testing.expect(made == .ok);
    _ = try w.write("shim/config/tools.lua", "return {}\n");
    _ = try w.write("shim/src/plugin.py", "");
    const listing = try w.read("shim/listing");
    _ = try w.write("shim/listing", try std.mem.concat(a, u8, &.{
        listing, "grant spawn:python3 Runs its program\n",
    }));
    for ([_]struct { []const u8, bool }{ .{ "pyshim.wasm", true }, .{ "other.wasm", false } }) |x| {
        _ = try w.write("shim/config/plugin.lua", try std.mem.concat(a, u8, &.{
            "return { name = \"shim\", module = \"",                                          x[0], "\", prefix = \"shim\", ",
            "child = { \"python3\", \"src/plugin.py\" }, grants = { \"spawn:python3\" } }\n",
        }));
        const text = try joined(a, try problems(&w, pkg));
        const refused = t.has(text, "build the module first") or t.has(text, "build it first");
        if (refused == x[1]) {
            std.debug.print("{s}: {s}\n", .{ x[0], text });
            return error.TestUnexpectedResult;
        }
    }
}

const SUM = "abababababababababababababababababababababababababababababababab";

test "plugin check reads a package's programs, and says what the app refuses" {
    var w: t.World = undefined;
    try w.init();
    defer w.deinit();
    const a = w.a();
    _ = try w.write("fast/schemify.project", "schemify 1 project\n\nplugin fast\n" ++
        "  programs programs.records\n");
    _ = try w.write("fast/LICENSE", "MIT\n");
    _ = try w.write("fast/README.md", "# It\n\nIt brings a fast simulator.\n");
    _ = try w.write("fast/CHANGELOG.md", "## 1.0.0\n\n- x\n");
    _ = try w.write("fast/listing", "schemify-listing 1\npublisher acme\nlicense MIT\n" ++
        "categories simulation\nsummary A fast simulator.\n");
    const good = "schemify 1 programs\nprogram fast\n  title Fast\n  group simulator\n" ++
        "  release 1\n  program fast\n  build linux any https://example.org/f.tgz " ++ SUM ++
        " script build.sh needs cc\n";
    _ = try w.write("fast/programs.records", good);
    const missing = try problems(&w, w.path("fast"));
    try testing.expect(t.has(missing[missing.len - 1], "fast: build.sh is missing"));
    _ = try w.write("fast/build.sh", "#!/bin/sh\n");
    try testing.expectEqual(missing.len - 1, (try problems(&w, w.path("fast"))).len);
    for ([_][3][]const u8{
        .{ "program fast\n  title", "program ngspice\n  title", "`ngspice` is another package's" },
        .{ "https://", "http://", "the address must be https" },
        .{ "script build.sh", "script ../../build.sh", "a file of the package" },
        .{ SUM, "ab", "sha256" },
    }) |c| {
        const bad = try std.mem.replaceOwned(u8, a, good, c[0], c[1]);
        _ = try w.write("fast/programs.records", bad);
        const got = try problems(&w, w.path("fast"));
        try testing.expect(t.has(got[got.len - 1], c[2]));
    }
    // A Python environment: its lock file is read as an install reads it.
    const way = " build linux any https://example.org/f.tgz " ++ SUM ++ " script build.sh needs cc";
    const env = try std.mem.replaceOwned(u8, a, good, way, " pip linux any script lock.txt");
    _ = try w.write("fast/programs.records", env);
    _ = try w.write("fast/lock.txt", "x==1 --hash=sha256:" ++ SUM ++ "\n--no-binary :all:\n");
    const locks = try problems(&w, w.path("fast"));
    try testing.expect(t.has(locks[locks.len - 1], "fast: lock.txt: line 2: an option"));
    // And its marketplace tab: the title, then the page.
    _ = try w.write("fast/programs.records", good);
    for ([_][3][]const u8{
        .{ "Simulators", "schemify 1 tab\n", "this tab's title is the editor's own" },
        .{ "Fast", "node x label\n", "line 1 must be" },
        .{ "Fast", "schemify 1 tab\nset core.x label y\n", "line 2: `set` is no record of a tab" },
    }) |c| {
        const man = "schemify 1 project\n\nplugin fast\n  programs programs.records\n" ++
            "  tab \"{s}\" tab.records\n";
        _ = try w.write("fast/schemify.project", try std.fmt.allocPrint(a, man, .{c[0]}));
        _ = try w.write("fast/tab.records", c[1]);
        const got = try problems(&w, w.path("fast"));
        try testing.expect(t.has(got[got.len - 1], c[2]));
    }
    _ = try w.write("fast/tab.records", "schemify 1 tab\nslot a program fast\n");
    try testing.expectEqual(missing.len - 1, (try problems(&w, w.path("fast"))).len);
}
