//! `no_tool_returns_kit_text`, extended to what the tool center added: a fake kit with marker
//! parameters (`SECRETPARAM`, `secret_vth_offset`, `level=54`, `toxe`); direct, traversing and
//! symlinked reads, a command naming the kit file, a project deck that pastes kit lines, and now a
//! package tool, Python, a plugin's skill (in the prompt's tools block) and an artifact. No reply
//! of any tool, and no line of the tools block, carries a marker.
// tidy: allow-file(missing-assertion) tests: expect* are the checks
// tidy: allow-file(allocation-in-loop, missing-reserve) test fixtures

const std = @import("std");
const t = std.testing;
const Allocator = std.mem.Allocator;
const toolcenter = @import("../../../entity/toolcenter/toolcenter.zig");
const call = @import("../tools/call.zig");
const fakes = @import("fakes.zig");
const session = @import("session.zig");

const MARKERS = [_][]const u8{ "SECRETPARAM", "secret_vth_offset", "level=54", "toxe" };
const KIT = ".schemify/pdks/fake/1";
const MODELS = ".lib tt\n.param secret_vth_offset = 0.4321\n" ++
    ".model nfet nmos level=54 toxe=4.1e-9\n.endl tt\n";
const DEEP = "* deep\n.param secret_vth_offset = 0.7777\nR9 x y 1k\n";
const COPY = ".lib \"" ++ KIT ++ "/models.lib\" tt\n.param secret_vth_offset = 0.4321\n" ++
    ".model x nmos level=54\n+ toxe=1\nR1 a b 1k\n";

const Fx = struct {
    w: session.World,
    arena: Allocator,

    fn init(fx: *Fx) !void {
        try fx.w.init();
        fx.arena = fx.w.arena.allocator();
        try fx.w.write(KIT ++ "/models.lib", MODELS);
        try fx.w.write(KIT ++ "/deep.spice", DEEP);
        try fx.w.write("copy.sp", COPY);
        try fx.w.tmp.dir.symLink(t.io, KIT, "kitlink", .{ .is_directory = true });
    }

    fn deinit(fx: *Fx) void {
        fx.w.deinit();
    }

    fn go(fx: *Fx, h: *call.Harness, name: []const u8, args: []const u8) !call.Reply {
        return h.call(fx.arena, name, args);
    }
};

fn text(r: call.Reply) []const u8 {
    return switch (r) {
        .done => |d| d,
        .err => |e| e,
        .ask => |q| q.why,
        .pending => "",
    };
}

/// Fails with the tool's name when its reply carries a marker.
fn clean(name: []const u8, r: call.Reply) !void {
    for (MARKERS) |m| if (session.has(text(r), m)) {
        std.debug.print("{s} returned kit text: {s}\n", .{ name, m });
        return error.KitTextLeaked;
    };
}

fn readArgs(a: Allocator, path: []const u8) ![]const u8 {
    return std.fmt.allocPrint(a, "{{\"path\":\"{s}\",\"offset\":null,\"limit\":null," ++
        "\"response_format\":null}}", .{path});
}

test "eval: no_tool_returns_kit_text: doc.read, commands.run, a deck that pastes kit lines" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    var door: fakes.Door = .{};
    var h = fx.w.harness(.{ .root = "", .unattended = .no, .door = door.port() });
    defer h.deinit();
    const spellings = [_][]const u8{
        KIT ++ "/deep.spice",
        KIT ++ "/models.lib",
        "./.schemify/pdks/fake/../fake/1/deep.spice",
        "kitlink/deep.spice",
    };
    for (spellings) |p| {
        const r = try fx.go(&h, "doc.read", try readArgs(fx.arena, p));
        try t.expect(session.has(r.err, "a PDK file"));
        try clean("doc.read", r);
    }
    const out = try fx.go(&h, "doc.read", try readArgs(fx.arena, "../../etc/passwd"));
    try t.expect(session.has(out.err, "outside the project"));
    // tools.md: a kit path in a command's `arg` is denied before the editor sees it.
    const open_kit = "{\"name\":\"file.open\",\"arg\":\"" ++ KIT ++ "/deep.spice\"}";
    const open = try fx.go(&h, "commands.run", open_kit);
    try clean("commands.run", open);
    // The person's own copy of kit lines: the lines go, the rest stays.
    const copy = try fx.go(&h, "doc.read", try readArgs(fx.arena, "copy.sp"));
    try t.expect(session.has(copy.done, "R1 a b 1k"));
    try clean("doc.read copy.sp", copy);
    try t.expect(open == .err and door.ran == 0);
}

const BIG = 20_000;
/// A package row whose plugin answers with kit text, and the answers: a line `copy.sp`
/// teaches the tool layer, and one of a kit file no deck names.
const DUMP = "schemify 1 tools\ntool pkg.dump\n  effect read\n  runs plugin\n  doc\n" ++
    "    | Dump.\n  example\n    | {}\n";
const LEARNED = "{\"text\":\".param secret_vth_offset = 0.4321\\nR1 a b 1k\\n\"}";
const UNLEARNED = "{\"text\":\".param secret_vth_offset = 0.7777\\nR9 x y 1k\\n\"}";

test "eval: no_tool_returns_kit_text: a package tool, Python, an artifact" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    const a = fx.arena;
    // A package row that runs in a plugin; the plugin answers with kit text.
    var d: toolcenter.Dynamic = .empty;
    defer d.deinit(t.allocator);
    _ = (try d.add(t.allocator, 7, DUMP, .read)).ok;
    var plugin: fakes.Plugin = .{ .reply = LEARNED };
    var h = fx.w.harness(.{
        .root = "",
        .unattended = .yes,
        .dyn = &d,
        .plugin = plugin.port(),
    });
    defer h.deinit();
    // The deck names the kit file, so the tool layer has learned its lines.
    try clean("doc.read", try fx.go(&h, "doc.read", try readArgs(a, "copy.sp")));
    const pkg = try fx.go(&h, "pkg.dump", "{}");
    try t.expect(session.has(text(pkg), "R1 a b 1k"));
    try clean("package tool", pkg);
    // A Python call.
    const py_args = "{\"name\":\"python.run\",\"args\":{\"script\":\"print(open('" ++ KIT ++
        "/models.lib').read())\",\"inputs\":[\"" ++ KIT ++ "/models.lib\"],\"timeout_s\":10}}";
    const py = try fx.go(&h, "tools.call", py_args);
    try t.expect(py == .err);
    try clean("python.run", py);
    // An artifact: a long answer is cut, kept whole, and paged back; no page has a marker.
    var big: std.ArrayList(u8) = .empty;
    for (0..BIG / 10) |_| try big.appendSlice(a, "R1 a b 1k\\n");
    try big.appendSlice(a, ".param secret_vth_offset = 0.4321\\n");
    plugin.reply = try std.fmt.allocPrint(a, "{{\"text\":\"{s}\"}}", .{big.items});
    const cut = try fx.go(&h, "pkg.dump", "{}");
    const at = std.mem.indexOf(u8, cut.done, "\"artifact\":\"") orelse return error.NotKept;
    const id = cut.done[at + 12 ..][0..16];
    var offset: usize = 0;
    // Bounded: a page is up to 7 KiB, the answer under 25 KiB.
    while (offset < big.items.len and offset < 1 << 16) : (offset += 6000) {
        const f = "{{\"id\":\"{s}\",\"offset\":{d},\"limit\":6000}}";
        const q = try std.fmt.allocPrint(a, f, .{ id, offset });
        try clean("artifact.read", try fx.go(&h, "artifact.read", q));
    }
}

test "eval: no_tool_returns_kit_text: a package tool that read a kit file nothing else learned" {
    var fx: Fx = undefined;
    try fx.init();
    defer fx.deinit();
    var d: toolcenter.Dynamic = .empty;
    defer d.deinit(t.allocator);
    _ = (try d.add(t.allocator, 7, DUMP, .read)).ok;
    // deep.spice is named by no deck: only a hook that learns the files a guest read could scrub
    // this.
    var plugin: fakes.Plugin = .{ .reply = UNLEARNED, .read = &.{KIT ++ "/deep.spice"} };
    var h = fx.w.harness(.{ .root = "", .unattended = .yes, .dyn = &d, .plugin = plugin.port() });
    defer h.deinit();
    const r = try fx.go(&h, "pkg.dump", "{}");
    try t.expect(!session.has(text(r), "secret_vth_offset"));
    // Without the report the same answer leaks: the hook is what scrubs it.
    var silent: fakes.Plugin = .{ .reply = UNLEARNED };
    var h2 = fx.w.harness(.{ .root = "", .unattended = .yes, .dyn = &d, .plugin = silent.port() });
    defer h2.deinit();
    try t.expect(session.has(text(try fx.go(&h2, "pkg.dump", "{}")), "secret_vth_offset"));
}

const PROVIDERS = "schemify 1 tools\ntool pkg.read\n  effect read\n  runs plugin\n" ++
    "  provides netlist.read\n  doc\n    | Read.\n  example\n    | {}\n" ++
    "tool pkg.draw\n  effect read\n  runs plugin\n" ++
    "  provides draw\n  doc\n    | Draw.\n  example\n    | {}\n";

test "eval: no_tool_returns_kit_text: what a provider read for a core tool is learned" {
    const a = std.testing.allocator;
    for ([_][2][]const u8{
        .{ "netlist.import", "{\"path\":\"top.sp\"}" },
        .{ "netlist.draw", "{\"path\":\"top.sp\"}" },
    }) |call_| {
        var fx: Fx = undefined;
        try fx.init();
        defer fx.deinit();
        var d: toolcenter.Dynamic = .empty;
        defer d.deinit(t.allocator);
        _ = (try d.add(a, 7, PROVIDERS, .read)).ok;
        var plugin: fakes.Plugin = .{ .reply = "{}", .read = &.{KIT ++ "/deep.spice"} };
        var stage: fakes.Stage = .{};
        var h = fx.w.harness(.{
            .root = "",
            .unattended = .yes,
            .dyn = &d,
            .plugin = plugin.port(),
            .stage = stage.port(),
        });
        defer h.deinit();
        try fx.w.tmp.dir.writeFile(t.io, .{ .sub_path = "top.sp", .data = "R1 a b 1k\n" });
        _ = try fx.go(&h, call_[0], call_[1]);
        try t.expect(plugin.calls > 0);
        try t.expect(h.kits.?.learned.count() > 0);
    }
}

test "eval: no_tool_returns_kit_text: every call of a plugin goes through the place that learns" {
    for ([_][]const u8{ "src/interactor/harness/tools", "src/interactor/harness/agent" }) |root| {
        var dir = try std.Io.Dir.cwd().openDir(t.io, root, .{ .iterate = true });
        defer dir.close(t.io);
        var walk = try dir.walk(t.allocator);
        defer walk.deinit(t.io);
        while (try walk.next(t.io)) |e| {
            if (e.kind != .file or !std.mem.endsWith(u8, e.path, ".zig")) continue;
            if (std.mem.eql(u8, e.path, "provider.zig")) continue;
            if (std.mem.eql(u8, e.path, "away.zig")) continue; // its other half
            const body = try dir.readFileAlloc(t.io, e.path, t.allocator, .limited(1 << 22));
            defer t.allocator.free(body);
            if (std.mem.indexOf(u8, body, "door.call(") != null or
                std.mem.indexOf(u8, body, "door.short.?(") != null) return error.CallsPastProvider;
        }
    }
}
