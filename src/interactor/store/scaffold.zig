//! `schemify plugin new <kind> <name>`: a new package folder that `check` passes once its module is
//! built. A Python plugin is the template here (`python/`: no toolchain, no module to build);
//! another language starts from the SDK's (`examples/plugins/<lang>`, walked in name order);
//! `hello` is renamed in both. A theme is its look (`config/theme.lua`) and its manifest. Each gets
//! the listing, a README with a screenshot slot, a CHANGELOG, a LICENSE, placeholder PNGs, a check
//! (`tests/` of a Python plugin, `test.sh`) and a CI workflow.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const ops = @import("store_ops.zig");
const author = @import("author.zig");
const platform = ops.platform;
const Res = ops.Res;
const Context = ops.Context;

/// The repository whose `examples/plugins/<lang>` and `sdk/` a plugin starts from.
pub const SDK = "https://github.com/Scouren/Schemify";
/// The Python template, `(rel, text)`.
const PYTHON_FILES = [_][2][]const u8{
    .{ "config/plugin.lua", @embedFile("python/config/plugin.lua") },
    .{ "config/tools.lua", @embedFile("python/config/tools.lua") },
    .{ "src/plugin.py", @embedFile("python/src/plugin.py") },
    TYPES,
    LUARC,
};
/// `--lang` words of the SDK, the template folder each copies, and its build line (`NAME`: the
/// name).
const LANGS = [_][3][]const u8{
    .{
        "rust",
        "rust",
        "cargo build --release --target wasm32-unknown-unknown && " ++
            "cp target/wasm32-unknown-unknown/release/NAME.wasm .",
    },
    .{ "c", "c", "make" },
    .{ "zig", "zig", "zig build" },
    .{ "go", "go", "tinygo build -target=wasm-unknown -no-debug -o NAME.wasm ./src" },
    .{
        "odin", "odin",
        "odin build src -target:freestanding_wasm32 -no-entry-point -o:size -out:NAME.wasm " ++
            "-source-code-locations:filename -collection:schemify=sdk/odin " ++
            "-extra-linker-flags:\"--global-base=1048576 -z stack-size=1048576\" && " ++
            "sh sdk/merge.sh NAME.wasm",
    },
    .{ "as", "assemblyscript", "npm install && npm run build" },
};
/// Most files a template may hold.
const TEMPLATE_FILES_MAX = 256;
/// The Zig template's dependency on `sdk/`, which its own repository names by path instead.
const ZIG_DEPENDENCY =
    "        // In your own repository, keep a copy of sdk/ and name it here. " ++
    "`schemify plugin new`\n        // writes one.\n" ++
    "        .schemify = .{ .path = \"sdk\" },\n";
/// `actions/checkout` v4.2.2, pinned by commit (an Action is pinned by SHA, never a tag).
const CHECKOUT = "actions/checkout@11bd71901bbe5b1630ceea73d27597364c9af683 # v4.2.2";
/// A starting theme: two tokens and the canvas roles over them.
const THEME_PLUGIN = "---@type schemify.Plugin\nreturn {\n  name = \"NAME\",\n" ++
    "  theme = \"dark\", -- or \"light\": what it is made for; its look is in theme.lua\n}\n";
const THEME = "---@type schemify.UiRow[]\nreturn {\n  { \"color\", \"canvas\", \"101418\" },\n" ++
    "  { \"color\", \"wire\", \"4f8fc9\" },\n" ++
    "  { \"style\", \"canvas.bg\", fg = \"@canvas\" },\n" ++
    "  { \"style\", \"canvas.wire\", fg = \"@wire\" },\n}\n";
/// For an editor's Lua language server: the tables of config/, declared.
const TYPES = [2][]const u8{ ".lua/types.lua", @embedFile("types.lua") };
const LUARC = [2][]const u8{
    ".luarc.json",
    "{\n  \"runtime.version\": \"Lua 5.4\",\n  \"workspace.library\": [\".lua\"],\n" ++
        "  \"workspace.checkThirdParty\": false\n}\n",
};
/// The CI workflow's head; the scaffold appends the checkout and the test.
const CI = "name: check\non: [push, pull_request]\npermissions:\n  contents: read\njobs:\n" ++
    "  check:\n    runs-on: ubuntu-latest\n    steps:\n" ++
    "      # Install your language's toolchain and `schemify` here (testing.md in the SDK).\n";
/// The MIT licence text after its copyright line.
const MIT = @embedFile("mit.txt");

const List = std.ArrayList([]const u8);

/// The language that needs no SDK, and the default.
pub const PYTHON = "python";

/// What `plugin new` asks for: `kind` `plugin` or `theme`; `name`; for a plugin, the `lang`
/// template (`PYTHON`, else of the SDK checkout `sdk`); the folder `out` (which must not exist);
/// `publisher`.
pub const New = struct {
    kind: []const u8,
    name: []const u8,
    lang: []const u8 = PYTHON,
    sdk: []const u8 = "",
    out: []const u8,
    publisher: []const u8 = "your-org",
};

/// Writes package `name` of `kind` (`plugin` or `theme`) into `out` (which must not exist);
/// a plugin copies the `lang` template from the SDK checkout `sdk`. Returns the files
/// written, relative to `out`.
pub fn scaffold(ctx: *const Context, a: Allocator, n: New) Allocator.Error!Res([]const []const u8) {
    const kind = n.kind;
    const name = n.name;
    const lang = n.lang;
    const sdk = n.sdk;
    const out = n.out;
    if (!okName(name)) return .{ .err = try std.fmt.allocPrint(
        a,
        "{s}: a name is a-z, then a-z 0-9 _ (it names code too)",
        .{name},
    ) };
    if (platform.fs.exists(ctx.io, out)) {
        return .{ .err = try std.fmt.allocPrint(a, "{s}: exists (nothing was written)", .{out}) };
    }
    assert(out.len > 0);
    var files: List = .empty;
    const theme = std.mem.eql(u8, kind, "theme");
    var listing: []const u8 = "";
    var body: []const u8 = "A dark theme: restyles the canvas and the chrome.";
    var build: []const u8 = "true";
    if (std.mem.eql(u8, kind, "plugin") and std.mem.eql(u8, lang, PYTHON)) {
        for (PYTHON_FILES) |t| {
            const text = try std.mem.replaceOwned(u8, a, t[1], "hello", name);
            if (try write(ctx, a, out, t[0], text, &files)) |e| return .{ .err = e };
        }
        body = "A function for expressions and a tool for the agent, in Python.";
        build = "python3 -m py_compile src/plugin.py";
        listing = "grant spawn:python3 Starts the plugin's own program\n";
    } else if (std.mem.eql(u8, kind, "plugin")) {
        const row = for (LANGS) |r| {
            if (std.mem.eql(u8, r[0], lang)) break r;
        } else return .{ .err = try std.fmt.allocPrint(
            a,
            "--lang: one of python rust c zig go odin as, not {s}",
            .{lang},
        ) };
        const template = try std.fs.path.join(a, &.{ sdk, "examples/plugins", row[1] });
        if (try copy(ctx, a, template, out, name, &files)) |e| return .{ .err = e };
        if (try vendor(ctx, a, sdk, out, row[1], &files)) |e| return .{ .err = e };
        for ([_][2][]const u8{ TYPES, LUARC }) |f|
            if (try write(ctx, a, out, f[0], f[1], &files)) |e| return .{ .err = e };
        body = "Count nets (Tools menu) logs the nets that have a single connection.";
        build = try std.mem.replaceOwned(u8, a, row[2], "NAME", name);
    } else if (theme) {
        const plugin = try std.mem.replaceOwned(u8, a, THEME_PLUGIN, "NAME", name);
        for ([_][2][]const u8{
            .{ "config/plugin.lua", plugin }, .{ "config/theme.lua", THEME }, TYPES, LUARC,
        }) |f| if (try write(ctx, a, out, f[0], f[1], &files)) |e| return .{ .err = e };
        listing = "includes canvas chrome\nvariants dark\ntoken canvas.bg 101418\n" ++
            "token canvas.wire 4f8fc9\n";
    } else return .{ .err = try std.fmt.allocPrint(a, "{s}: kind is plugin or theme", .{kind}) };
    const texts = try sideTexts(a, &n, listing, body, build);
    for (texts) |t| if (try write(ctx, a, out, t[0], t[1], &files)) |e| return .{ .err = e };
    const pngs = [_]struct { []const u8, u32, u32 }{
        .{ "icon.png", 256, 256 },
        .{ "screenshot.png", 640, 360 },
    };
    for (pngs) |p| {
        const bytes = try png(a, p[1], p[2], .{ 0x4e, 0xa3, 0xe0 });
        if (try write(ctx, a, out, p[0], bytes, &files)) |e| return .{ .err = e };
    }
    assert(files.items.len <= TEMPLATE_FILES_MAX + 16);
    return .{ .ok = files.items };
}

/// The listing, README, CHANGELOG, LICENSE, check and CI workflow, as `(rel, text)`.
fn sideTexts(
    a: Allocator,
    n: *const New,
    listing: []const u8,
    body: []const u8,
    build: []const u8,
) Allocator.Error![6][2][]const u8 {
    const kind = n.kind;
    const name = n.name;
    const publisher = n.publisher;
    const theme = std.mem.eql(u8, kind, "theme");
    const python = !theme and std.mem.eql(u8, n.lang, PYTHON);
    const check = if (python) "tests/check.sh" else "test.sh";
    const grant = if (python) ", grant = { \"spawn:python3\" }" else "";
    assert(name.len > 0);
    assert(kind.len > 0);
    const p = std.fmt.allocPrint;
    return .{
        .{ author.LISTING, try p(a, "schemify-listing 1\npublisher {s}\nlicense MIT\n" ++
            "categories {s}\nsummary {s}\nicon icon.png\n" ++
            "screenshot screenshot.png The {s} {s} in Schemify\nimage screenshot.png\n{s}", .{
            publisher, if (theme) "dark" else "docs", std.mem.trimEnd(u8, body, "."),
            name,      kind,                          listing,
        }) },
        .{ author.README, try p(a, "# {s}\n\n{s}\n\n## Screenshot\n\nReplace `screenshot.png` " ++
            "with a PNG of the {s} at work (at most 1 MiB; JPEG is not shown).\n\n" ++
            "![The {s} {s} in Schemify](screenshot.png)\n\n## Build\n\n```sh\n{s}\n" ++
            "schemify plugin check .\n```\n\n## Try it\n\nIn your `init.lua`:\n\n```lua\n" ++
            "schemify.pack.add {{\n  {{ path = \"/path/to/{s}\"{s} }},\n}}\n```\n\n" ++
            "How to list it in the store: " ++ SDK ++
            "/blob/main/docs/plugins/publishing.md\n", .{
            name, body, kind, name, kind, build, name, grant,
        }) },
        .{ author.CHANGELOG, "# Changelog\n\n## 0.1.0\n\n- First release.\n" },
        .{ "LICENSE", try p(a, "MIT License\n\nCopyright (c) {s}\n\n{s}", .{ publisher, MIT }) },
        .{ check, try p(a, "#!/bin/sh\n# Builds the module and checks the package as the " ++
            "store index will.\nset -eu\n{s}\nschemify plugin check .\n", .{build}) },
        .{ ".github/workflows/check.yml", try p(a, "{s}      - uses: {s}\n" ++
            "      - run: sh {s}\n", .{
            CI, CHECKOUT, check,
        }) },
    };
}

fn okName(name: []const u8) bool {
    if (name.len == 0 or name.len > 64 or !std.ascii.isLower(name[0])) return false;
    assert(name.len >= 1);
    assert(name.len <= 64);
    for (name) |b| {
        if (!(std.ascii.isLower(b) or std.ascii.isDigit(b) or b == '_')) return false;
    }
    assert(std.ascii.isLower(name[0]));
    return true;
}

/// A `w` × `h` PNG of one colour (8-bit RGB): the scaffold's placeholder icon and screenshot. The
/// IDAT stream is Zig's zlib at level 9.
pub fn png(a: Allocator, w: u32, h: u32, rgb: [3]u8) Allocator.Error![]u8 {
    assert(w >= 1);
    assert(w <= 4096);
    assert(h >= 1);
    assert(h <= 4096);
    const row = 1 + 3 * @as(usize, w);
    const raw = try a.alloc(u8, row * h);
    for (0..h) |y| {
        raw[y * row] = 0;
        for (0..w) |x| @memcpy(raw[y * row + 1 + 3 * x ..][0..3], &rgb);
    }
    var z: std.Io.Writer.Allocating = try .initCapacity(a, 4096);
    const window = try a.alloc(u8, std.compress.flate.max_window_len);
    var c = std.compress.flate.Compress.init(&z.writer, window, .zlib, .level_9) catch
        return error.OutOfMemory;
    c.writer.writeAll(raw) catch return error.OutOfMemory;
    c.finish() catch return error.OutOfMemory;
    var ihdr: [13]u8 = undefined;
    std.mem.writeInt(u32, ihdr[0..4], w, .big);
    std.mem.writeInt(u32, ihdr[4..8], h, .big);
    ihdr[8..13].* = .{ 8, 2, 0, 0, 0 };
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "\x89PNG\r\n\x1a\n");
    for ([_]struct { *const [4]u8, []const u8 }{
        .{ "IHDR", &ihdr }, .{ "IDAT", z.written() }, .{ "IEND", "" },
    }) |ch| {
        var len: [4]u8 = undefined;
        std.mem.writeInt(u32, &len, @intCast(ch[1].len), .big);
        try out.appendSlice(a, &len);
        const start = out.items.len;
        try out.appendSlice(a, ch[0]);
        try out.appendSlice(a, ch[1]);
        var crc: [4]u8 = undefined;
        std.mem.writeInt(u32, &crc, std.hash.Crc32.hash(out.items[start..]), .big);
        try out.appendSlice(a, &crc);
    }
    assert(std.mem.eql(u8, out.items[12..16], "IHDR"));
    return out.items;
}

/// Copies the template `from` to `to`, skipping built modules and directories and renaming
/// `hello` to `name` in file names and text. Null, or the error text.
fn copy(
    ctx: *const Context,
    a: Allocator,
    from: []const u8,
    to: []const u8,
    name: []const u8,
    files: *List,
) Allocator.Error!?[]const u8 {
    assert(from.len > 0);
    assert(to.len > 0);
    var stack: List = .empty;
    try stack.append(a, from);
    while (stack.pop()) |dir| {
        var h = std.Io.Dir.cwd().openDir(ctx.io, dir, .{ .iterate = true }) catch |e|
            return try std.fmt.allocPrint(a, "{s}: {s} (the SDK template)", .{
                dir,
                platform.osText(e),
            });
        defer h.close(ctx.io);
        var names: List = .empty;
        var it = h.iterate();
        while (it.next(ctx.io) catch null) |e| try names.append(a, try a.dupe(u8, e.name));
        std.mem.sortUnstable([]const u8, names.items, {}, ops.less);
        for (names.items) |n| {
            const p = try std.fs.path.join(a, &.{ dir, n });
            if (platform.fs.isDir(ctx.io, p)) {
                const built = [_][]const u8{ "target", "node_modules", ".zig-cache", "zig-out" };
                for (built) |b| {
                    if (std.mem.eql(u8, n, b)) break;
                } else try stack.append(a, p);
                continue;
            }
            const rel = try std.mem.replaceOwned(u8, a, p[from.len + 1 ..], "hello", name);
            const full = files.items.len == TEMPLATE_FILES_MAX;
            if (std.mem.endsWith(u8, rel, ".wasm") or full) continue;
            const bytes = switch (try platform.fs.read(ctx.io, a, p)) {
                .ok => |b| b,
                .err => |e| return e,
            };
            const text = if (std.unicode.utf8ValidateSlice(bytes))
                try local(a, try std.mem.replaceOwned(u8, a, bytes, "hello", name), name)
            else
                bytes;
            if (try write(ctx, a, to, rel, text, files)) |e| return e;
        }
    }
    if (files.items.len == 0) return try std.fmt.allocPrint(a, "{s}: no template there", .{from});
    return null;
}

/// A template's text as its own repository has it: the SDK beside it (`sdk/`, `vendor`) instead
/// of three folders up, and a Zig package's fingerprint its own.
fn local(a: Allocator, bytes: []const u8, name: []const u8) Allocator.Error![]const u8 {
    var t: []const u8 = bytes;
    for ([_][2][]const u8{
        .{ "../../../sdk/merge.sh", "sh sdk/merge.sh" },
        .{ "=> ../../../sdk", "=> ./sdk" }, // Go takes a path only with its ./
        .{ "../../../sdk", "sdk" },
        .{ "b.dependency(\"schemify\", .{}).path(\"zig/schemify.zig\")", "b.path(\"sdk/zig/schemify.zig\")" },
        .{ ZIG_DEPENDENCY, "" },
    }) |r| t = try std.mem.replaceOwned(u8, a, t, r[0], r[1]);
    const key = ".fingerprint = 0x";
    const at = std.mem.indexOf(u8, t, key) orelse return t;
    const end = std.mem.indexOfScalarPos(u8, t, at, ',') orelse return t;
    // Zig's rule: the name's CRC above a 32-bit id (any but 0 and all ones).
    const crc: u64 = std.hash.Crc32.hash(name);
    const id: u64 = @as(u32, @truncate(std.hash.Wyhash.hash(0, name))) | 1;
    return std.fmt.allocPrint(a, "{s}{s}{x}{s}", .{ t[0..at], key, (crc << 32) | (id & 0x7fff_ffff), t[end..] });
}

/// Copies the SDK that language folder `lang` needs into `out/sdk`: the built library, `merge.sh`,
/// the language's binding and the Zig source (a native test of a Rust plugin builds it).
fn vendor(
    ctx: *const Context,
    a: Allocator,
    sdk: []const u8,
    out: []const u8,
    lang: []const u8,
    files: *List,
) Allocator.Error!?[]const u8 {
    assert(lang.len > 0);
    const from = try std.fs.path.join(a, &.{ sdk, "sdk" });
    const to = try std.fs.path.join(a, &.{ out, "sdk" });
    for ([_][]const u8{ "lib", "zig", lang }, 0..) |part, i| {
        if (i == 2 and std.mem.eql(u8, lang, "zig")) continue;
        const dir = try std.fs.path.join(a, &.{ from, part });
        var list: List = .empty;
        try platform.fs.listFiles(ctx.io, a, dir, &.{try std.fs.path.join(a, &.{ dir, "conformance" })}, &list);
        for (list.items) |p| {
            const bytes = switch (try platform.fs.read(ctx.io, a, p)) {
                .ok => |b| b,
                .err => |e| return e,
            };
            if (try write(ctx, a, to, p[from.len + 1 ..], bytes, files)) |e| return e;
        }
    }
    const merge = switch (try platform.fs.read(ctx.io, a, try std.fs.path.join(a, &.{ from, "merge.sh" }))) {
        .ok => |b| b,
        .err => |e| return try std.fmt.allocPrint(a, "{s} (an SDK of 2.0.0 or newer)", .{e}),
    };
    return write(ctx, a, to, "merge.sh", merge, files);
}

/// Writes `bytes` to `dir/rel` (parents made) and notes `rel`. Null, or the error text.
fn write(
    ctx: *const Context,
    a: Allocator,
    dir: []const u8,
    rel: []const u8,
    bytes: []const u8,
    files: *List,
) Allocator.Error!?[]const u8 {
    assert(rel.len > 0);
    const path = try std.fs.path.join(a, &.{ dir, rel });
    const cwd = std.Io.Dir.cwd();
    cwd.createDirPath(ctx.io, std.fs.path.dirname(path).?) catch |e| return platform.osText(e);
    cwd.writeFile(ctx.io, .{ .sub_path = path, .data = bytes }) catch |e|
        return try platform.fail(a, path, e);
    try files.append(a, rel);
    assert(files.items.len > 0);
    return null;
}
