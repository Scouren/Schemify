//! The chat's ports over the real app tables: the store door reads the Store overlay's
//! listing (`Editor.store.items`) and the project's PDK files, the UI door the editor's
//! selection and session, and the plugin host's function registry reaches the harness once
//! the app hands it over (`Setup.funcs`). Each row is called through the tool door of a chat
//! built by `Chat.create` over a `Screen`, as the running app builds it.
// tidy: allow-file(missing-assertion) tests: expect* are the checks

const std = @import("std");
const t = std.testing;
const platform = @import("../platform/platform.zig");
const store = @import("../../entity/store/store.zig");
const editor = @import("../commands/editor.zig");
const plugin_host = @import("../plugin/bridge/bridge.zig");
const app_mod = @import("../../app.zig");
const chat_mod = @import("chat.zig");

const COMMIT = "0123456789abcdef0123456789abcdef01234567";
const App = app_mod.App;
const Screen = app_mod.Screen;

/// The app over the fixture project with its chat (no gateway: the gate stays closed).
const World = struct {
    arena: std.heap.ArenaAllocator,
    tmp: t.TmpDir,
    env: std.process.Environ.Map,
    ctx: platform.Context,
    app: App,
    root: []const u8,

    fn init(w: *World, funcs: @FieldType(chat_mod.setup.Setup, "funcs")) !void {
        try w.initWith(funcs, null, null, null);
    }

    fn initWith(
        w: *World,
        funcs: @FieldType(chat_mod.setup.Setup, "funcs"),
        dyn: @FieldType(chat_mod.setup.Setup, "dyn"),
        plugin: @FieldType(chat_mod.setup.Setup, "plugin"),
        package_dir: @FieldType(chat_mod.setup.Setup, "package_dir"),
    ) !void {
        w.arena = .init(t.allocator);
        const a = w.arena.allocator();
        w.tmp = t.tmpDir(.{});
        for ([_][]const u8{ "schemify.project", "amp.shcomp" }) |name| {
            const from = try std.fmt.allocPrint(a, "tests/fixtures/draw/proj/{s}", .{name});
            const bytes = try std.Io.Dir.cwd().readFileAlloc(t.io, from, a, .limited(1 << 20));
            try w.tmp.dir.writeFile(t.io, .{ .sub_path = name, .data = bytes });
        }
        w.root = try w.tmp.dir.realPathFileAlloc(t.io, ".", a);
        w.env = if (plugin != null) try t.environ.createMap(t.allocator) else .init(t.allocator);
        w.ctx = .{ .io = t.io, .gpa = t.allocator, .environ = &w.env };
        const cell = try std.fs.path.join(a, &.{ w.root, "amp.shcomp" });
        w.app = .{ .ed = try Screen.create(&w.ctx, a, cell) };
        const sc = w.app.ed.?;
        sc.chat = try .create(t.allocator, &w.ctx, &sc.ed, .{
            .root = w.root,
            .funcs = funcs,
            .dyn = dyn,
            .plugin = plugin,
            .package_dir = package_dir,
        });
    }

    fn deinit(w: *World) void {
        w.app.deinit();
        w.env.deinit();
        w.tmp.cleanup();
        w.arena.deinit();
    }

    fn ok(w: *World, name: []const u8, args: []const u8) ![]const u8 {
        const c = w.app.ed.?.chat.?;
        const r = try c.h.call(w.arena.allocator(), name, args);
        if (r == .done) return r.done;
        std.debug.print("{s} failed: {s}\n", .{ name, if (r == .err) r.err else "not done" });
        return error.TestUnexpectedResult;
    }

    fn holds(w: *World, part: []const u8, name: []const u8, args: []const u8) !void {
        const got = try w.ok(name, args);
        if (std.mem.indexOf(u8, got, part) == null) {
            std.debug.print("`{s}` not in {s}\n", .{ part, got });
            return error.TestUnexpectedResult;
        }
    }

    /// The store session's turn: it took the editor's requests and found nothing to fetch.
    fn landed(w: *World) !void {
        const sc = w.app.ed.?;
        sc.ed.store.reqs.clearRetainingCapacity();
        _ = try sc.chat.?.frame(&sc.ed);
        try sc.chat.?.h.tick();
    }

    fn bad(w: *World, name: []const u8, args: []const u8) ![]const u8 {
        const c = w.app.ed.?.chat.?;
        const r = try c.h.call(w.arena.allocator(), name, args);
        try t.expect(r == .err);
        return r.err;
    }
};

test "store.list, store.info and packages.list read the overlay's listing" {
    var w: World = undefined;
    try w.init(null);
    defer w.deinit();
    // Cold, a read is not answered off the frame: the store's worker fetches the index and
    // the reply is a task (test_store.zig runs the worker). Here none runs: it landed empty.
    try w.holds("\"task\":\"t1\"", "store.list", "{}");
    try w.holds("View > Store", "packages.list", "{}");
    try w.landed();
    try w.holds("\"rows\":[]", "task.status", "{\"task\":\"t1\"}");
    try w.holds("\"task\":\"t2\"", "store.info", "{\"kind\":\"pdk\",\"name\":\"x\"}");
    try w.landed();
    try w.holds("View > Store", "task.status", "{\"task\":\"t2\"}");
    const release: store.Release = .{
        .version = .{ .major = 1, .minor = 2, .patch = 0 },
        .fetch = .{ .git = .{ .url = "https://x.test/r.git", .commit = COMMIT } },
        .grants = &.{.{ .word = "files", .reason = "reads kit decks" }},
    };
    const entry: store.Entry = .{
        .name = "sky130",
        .publisher = "skywater",
        .kind = .pdk,
        .license = "Apache-2.0",
        .categories = &.{"pdk"},
        .summary = "SkyWater 130 nm",
        .releases = &.{release},
    };
    const rows = [_]store.items.Item{
        .{ .name = "dusk", .kind = .theme, .summary = "dark", .have = .{ .store = "0.3.0" } },
        .{
            .name = "sky130",
            .publisher = "skywater",
            .kind = .pdk,
            .summary = "SkyWater 130 nm",
            .latest = "1.2.0",
            .entry = &entry,
        },
    };
    w.app.ed.?.ed.store.items = &rows;
    defer w.app.ed.?.ed.store.items = &.{};
    // The preview catalogue (no index configured) says it is not the index.
    try w.holds("\"task\":\"t3\"", "store.list", "{}");
    try w.landed();
    try w.holds("the store index is not loaded", "task.status", "{\"task\":\"t3\"}");
    w.app.ed.?.ed.store.list = .index;
    try t.expectEqualStrings(
        "{\"rows\":[{\"kind\":\"theme\",\"name\":\"dusk\",\"version\":\"0.3.0\"," ++
            "\"summary\":\"dark\",\"installed\":true},{\"kind\":\"pdk\",\"name\":\"sky130\"," ++
            "\"version\":\"1.2.0\",\"summary\":\"SkyWater 130 nm\",\"installed\":false}]," ++
            "\"note\":null}",
        try w.ok("store.list", "{}"),
    );
    const info = try w.ok("store.info", "{\"kind\":\"pdk\",\"name\":\"sky130\"}");
    for ([_][]const u8{
        "\"publisher\":\"skywater\"",
        "\"versions\":[\"1.2.0\"]",
        "\"grants\":[{\"word\":\"files\",\"reason\":\"reads kit decks\"}]",
    }) |part| try t.expect(std.mem.indexOf(u8, info, part) != null);
    try t.expectEqualStrings(
        "store.info: no theme `sky130` in the store",
        try w.bad("store.info", "{\"kind\":\"theme\",\"name\":\"sky130\"}"),
    );
    try t.expectEqualStrings(
        "{\"packages\":[{\"kind\":\"theme\",\"name\":\"dusk\",\"version\":\"0.3.0\"," ++
            "\"source\":\"store\",\"on\":true,\"grants\":[],\"refused\":[],\"adds\":{" ++
            "\"tools\":[],\"commands\":[]}}],\"note\":null}",
        try w.ok("packages.list", "{}"),
    );
    try t.expectEqualStrings(
        "{\"packages\":[],\"note\":null}",
        try w.ok("packages.list", "{\"kind\":\"pdk\"}"),
    );
}

test "what a package adds: a loaded one's tools and commands, and the grants it was refused" {
    const harness = @import("../harness/harness.zig");
    const Plugins = struct {
        const Plugin = harness.ports.Listed;
        fn list(_: *anyopaque, a: std.mem.Allocator) std.mem.Allocator.Error![]const Plugin {
            return a.dupe(Plugin, &.{
                .{ .name = "gmid", .tools = 7 },
                .{ .name = "sprack", .tools = 8 },
                .{ .name = "quiet" },
            });
        }
    };
    const Dyn = std.meta.Child(std.meta.Child(@FieldType(chat_mod.setup.Setup, "dyn")));
    var dyn: Dyn = .empty;
    defer dyn.deinit(t.allocator);
    const rows = [_]struct { u32, []const u8 }{
        .{ 7, "gmid.size\n  group sizing\n  effect read\n  runs plugin\n  doc\n    | Size it. More.\n" ++
            "  example\n    | {}\n" },
        .{ 8, "sprack.netlist\n  group netlist\n  effect read\n  runs plugin\n" ++
            "  provides netlist.emit\n  doc\n    | Emit.\n  example\n    | {}\n" },
    };
    for (rows) |r| {
        const text = try std.mem.concat(t.allocator, u8, &.{ "schemify 1 tools\ntool ", r[1] });
        defer t.allocator.free(text);
        try t.expect(try dyn.add(t.allocator, r[0], text, .read) == .ok);
    }
    var w: World = undefined;
    try w.initWith(null, &dyn, null, null);
    defer w.deinit();
    const sc = w.app.ed.?;
    sc.chat.?.store.plugins = .{ .ctx = &w, .list = Plugins.list };
    const items = [_]store.items.Item{
        .{ .name = "gmid", .have = .{ .builtin = true }, .granted = &.{"read_project"} },
        .{ .name = "spicerack", .have = .{ .builtin = true } },
        .{ .name = "quiet", .have = .{ .store = "1.0.0" } },
    };
    sc.ed.store.items = &items;
    sc.ed.store.list = .index;
    defer sc.ed.store.items = &.{};
    const adds = "\"adds\":{\"tools\":[{\"name\":\"gmid.size\",\"description\":\"Size it.\"}]";
    _ = try w.ok("store.list", "{}");
    try w.landed();
    try w.holds(adds, "store.info", "{\"kind\":\"plugin\",\"name\":\"gmid\"}");
    // SpiceRack loads as `sprack`; a tool only a core tool calls is not the agent's.
    try w.holds("\"adds\":{\"tools\":[]", "store.info", "{\"kind\":\"plugin\",\"name\":\"spicerack\"}");
    const all = try w.ok("packages.list", "{}");
    try t.expect(std.mem.indexOf(u8, all, adds) != null);
    try t.expect(std.mem.indexOf(u8, all, "\"refused\":[\"write_project\",\"spawn:ngspice\"") != null);
}

test "pdk.list reads the project's installs and the known families" {
    var w: World = undefined;
    try w.init(null);
    defer w.deinit();
    const none = try w.ok("pdk.list", "{}");
    try t.expect(std.mem.startsWith(u8, none, "{\"kits\":[],\"families\":[\"sky130\","));
    try w.tmp.dir.createDirPath(t.io, ".schemify/pdks/sky130/2025.01");
    const files = [_][2][]const u8{
        .{ ".schemify/pdks/INSTALLS", "sky130 2025.01\n" },
        .{ ".schemify/pdks/sky130/2025.01/STATE", "ok\n" },
    };
    for (files) |f| try w.tmp.dir.writeFile(t.io, .{ .sub_path = f[0], .data = f[1] });
    const got = try w.ok("pdk.list", "{}");
    try t.expect(std.mem.startsWith(u8, got, "{\"kits\":[{\"family\":\"sky130\",\"version\":" ++
        "\"2025.01\",\"active\":false,\"locked\":false,\"state\":\"ok\"}],\"families\":["));
}

test "select.get, select.set and ui.state answer through the chat's ui door" {
    var w: World = undefined;
    try w.init(null);
    defer w.deinit();
    try w.holds("\"count\":0", "select.get", "{}");
    _ = try w.ok("select.set", "{\"ids\":[\"m00001\"]}");
    try t.expectEqual(@as(usize, 1), w.app.ed.?.ed.selected().len);
    try w.holds("\"name\":\"M1\"", "select.get", "{}");
    try w.holds("\"path\":\"amp.shcomp\"", "ui.state", "{}");
    try w.holds("\"staged\":[]", "edit.show", "{\"path\":\"amp.shcomp\"}");
}

test "the plugin host's registry reaches the harness through the setup" {
    var marker: u8 = 0;
    const Funcs = @typeInfo(@FieldType(chat_mod.setup.Setup, "funcs")).optional.child;
    // The registry is only handed over here; `callFn` is never called.
    const funcs: Funcs = .{ .ctx = &marker, .callFn = undefined };
    var w: World = undefined;
    try w.init(funcs);
    defer w.deinit();
    try t.expect(w.app.ed.?.chat.?.h.ports.funcs.?.ctx.? == @as(*anyopaque, &marker));
}

/// The chat over the fixture project with the sample gm/Id tables and the built-in plugin on.
fn gmidWorld(w: *World, b: *plugin_host.Bridge) !void {
    const py = t.environ.getPosix("SCHEMIFY_SPRACK") orelse return error.SkipZigTest;
    const door: @FieldType(chat_mod.setup.Setup, "plugin") = .{
        .ctx = b,
        .call = app_mod.pluginCall,
        .start = app_mod.pluginStart,
        .poll = app_mod.pluginPoll,
        .stop = app_mod.pluginStop,
    };
    try w.initWith(b.registry(), b.dyn(), door, null);
    errdefer w.deinit(); // its threads outlive a test that fails here
    const a = w.arena.allocator();
    for ([_][]const u8{ "gmid.chars", "nfet_01v8.glut", "pfet_01v8.glut" }) |name| {
        const from = try std.fmt.allocPrint(a, "tests/fixtures/gmid/{s}", .{name});
        const bytes = try std.Io.Dir.cwd().readFileAlloc(t.io, from, a, .limited(1 << 20));
        try w.tmp.dir.writeFile(t.io, .{ .sub_path = name, .data = bytes });
    }
    const Spec = @import("../packages/packages.zig").PackSpec;
    const spec: Spec = .{ .name = "gmid", .source = .{ .builtin = "gmid" } };
    var notes: std.ArrayList([]const u8) = .empty;
    const src: plugin_host.Bridge.Sources = .{
        .specs = &.{spec},
        .pydirs = &.{py},
        .notes = &notes,
    };
    try t.expectEqual(@as(u32, 1), try b.enableProcesses(&w.ctx, a, w.root, src));
}

test "the built-in gm/Id plugin answers gmid.lookup and gmid.size through the chat's package door" {
    var b = try plugin_host.Bridge.create(t.allocator);
    defer b.destroy();
    var w: World = undefined;
    try gmidWorld(&w, b);
    defer w.deinit();
    const a = w.arena.allocator();
    const call = "{\"device\":\"nfet_01v8\",\"gm_id\":15,\"l\":5e-7";
    try w.holds("\"vgs\":0.71842342793", "gmid.lookup", call ++ "}");
    try w.holds("\"gain\":112.2060599", "gmid.lookup", call ++ "}");
    try w.holds("\"w\":3.8813910", "gmid.size", call ++ ",\"id\":1e-5}");
    try w.holds("\"gain\":", "gmid.lookup", call ++ ",\"vds\":0.6}");
    const unknown = try w.bad("gmid.lookup", "{\"device\":\"nch\",\"gm_id\":15,\"l\":5e-7}");
    try t.expect(std.mem.indexOf(u8, unknown, "no table for device `nch`") != null);
    try t.expect(std.mem.indexOf(u8, unknown, "devices are nfet_01v8, pfet_01v8") != null);
    const far = try w.bad("gmid.lookup", "{\"device\":\"nfet_01v8\",\"gm_id\":15,\"l\":5e-9}");
    try t.expect(std.mem.indexOf(u8, far, "L is outside the table") != null);
    // The long tool spawns a simulator: it asks first, as any package tool above read does.
    const c = w.app.ed.?.chat.?;
    try t.expect((try c.h.call(a, "gmid.characterize", "{}")) == .ask);
}

test "idw.lookup and gmw.lookup answer through the chat's package door, outside the gmid prefix" {
    var b = try plugin_host.Bridge.create(t.allocator);
    defer b.destroy();
    var w: World = undefined;
    try gmidWorld(&w, b);
    defer w.deinit();
    const dev = "{\"device\":\"nfet_01v8\",\"l\":5e-7";
    try w.holds("\"vgs\":0.7184234", "idw.lookup", dev ++ ",\"jd\":2.5763959056726686}");
    try w.holds("\"gm_id\":15", "idw.lookup", dev ++ ",\"jd\":2.5763959056726686}");
    const gmw = dev ++ ",\"gm_w\":38.64593858509003,\"vds\":null}";
    try w.holds("\"vgs\":0.718", "gmw.lookup", gmw);
    try w.holds("\"jd\":2.5", "gmw.lookup", gmw);
    const none = try w.bad("idw.lookup", "{\"device\":\"nch\",\"jd\":2.5,\"l\":5e-7}");
    try t.expect(std.mem.indexOf(u8, none, "devices are nfet_01v8, pfet_01v8") != null);
    const zero = try w.bad("gmw.lookup", dev ++ ",\"gm_w\":0}");
    try t.expect(std.mem.indexOf(u8, zero, "gm_w and l are positive") != null);
}

test "a package's runs python tool runs through the chat's package door, in the Python runner" {
    const py = t.environ.getPosix("SCHEMIFY_SPRACK") orelse return error.SkipZigTest;
    // An untrusted package's script runs only under the OS sandbox.
    if (!platform.sandbox.available()) return error.SkipZigTest;
    var b = try plugin_host.Bridge.create(t.allocator);
    defer b.destroy();
    var w: World = undefined;
    const door: @FieldType(chat_mod.setup.Setup, "plugin") = .{
        .ctx = b,
        .call = app_mod.pluginCall,
        .start = app_mod.pluginStart,
        .poll = app_mod.pluginPoll,
        .stop = app_mod.pluginStop,
    };
    const dirs: @FieldType(chat_mod.setup.Setup, "package_dir") = .{
        .ctx = b,
        .dir = app_mod.pluginPackageDir,
    };
    try w.initWith(b.registry(), b.dyn(), door, dirs);
    defer w.deinit();
    const a = w.arena.allocator();
    const packages = @import("../packages/packages.zig");
    const spec: packages.PackSpec = .{
        .name = "pyscript",
        .source = .{ .path = "tests/fixtures/plugins/py-script" },
        .grant = &.{"spawn:python3"},
    };
    const paths: packages.Paths = .{ .pack = "/nonexistent", .lock = "/nonexistent", .git = "git" };
    var notes: std.ArrayList([]const u8) = .empty;
    const src: plugin_host.Bridge.Sources = .{
        .specs = &.{spec},
        .paths = &paths,
        .pydirs = &.{py},
        .notes = &notes,
    };
    if (try b.enableProcesses(&w.ctx, a, w.root, src) == 0) return error.SkipZigTest;
    try t.expect(b.dyn().find("pyscript.hello") != null);
    const c = w.app.ed.?.chat.?;
    var r = try c.h.call(a, "pyscript.hello", "{\"who\":\"ada\"}");
    if (r == .ask) r = try c.h.answer(a, r.ask.id, true); // a package tool above read asks
    try t.expect(std.mem.indexOf(u8, r.done, "\"state\":\"running\"") != null);
    for (0..4000) |_| {
        try c.h.tick();
        const st = (try c.h.call(a, "task.status", "{\"task\":\"t1\"}")).done;
        if (std.mem.indexOf(u8, st, "\"state\":\"running\"") == null) {
            try t.expect(std.mem.indexOf(u8, st, "\"stdout\":\"hello ada\\n\"") != null);
            return;
        }
        t.io.sleep(.fromMilliseconds(2), .awake) catch {};
    }
    return error.NeverEnded;
}

/// A package tool whose plugin answers with kit text.
const DUMP = "schemify 1 tools\ntool pkg.dump\n  effect read\n  runs plugin\n  doc\n" ++
    "    | Dump.\n  example\n    | {}\n";

fn leakyCall(
    _: *anyopaque,
    _: std.mem.Allocator,
    _: u32,
    _: u32,
    _: []const u8,
    _: []const u8,
) std.mem.Allocator.Error!platform.Res([]const u8) {
    return .{ .ok = "{\"text\":\".param secret_vth_offset = 0.7777\\nR9 x y 1k\\n\"}" };
}

test "a kit file a wasm guest read is learned through the app's door, and scrubbed from a package result" {
    const kit = ".schemify/pdks/fake/1/deep.spice";
    const wasm = try std.Io.Dir.cwd().readFileAlloc(t.io, "tests/fixtures/plugin/hello.wasm", t.allocator, .limited(1 << 22));
    defer t.allocator.free(wasm);
    var b = try plugin_host.Bridge.create(t.allocator);
    defer b.destroy();
    _ = try b.plugins.load("hello", wasm, &.{"read_project"}, 100_000_000);
    const Dynamic = @typeInfo(@typeInfo(@FieldType(chat_mod.setup.Setup, "dyn")).optional.child).pointer.child;
    var d: Dynamic = .empty;
    defer d.deinit(t.allocator);
    _ = (try d.add(t.allocator, 7, DUMP, .read)).ok;
    const door: @FieldType(chat_mod.setup.Setup, "plugin") = .{
        .ctx = b,
        .call = leakyCall,
        .reads = app_mod.pluginReads,
    };
    var w: World = undefined;
    try w.initWith(b.registry(), &d, door, null);
    defer w.deinit();
    b.io.ctx = &w.ctx;
    const a = w.arena.allocator();
    try w.tmp.dir.createDirPath(t.io, ".schemify/pdks/fake/1");
    try w.tmp.dir.writeFile(t.io, .{ .sub_path = kit, .data = ".param secret_vth_offset = 0.7777\nR9 x y 1k\n" });
    const c = w.app.ed.?.chat.?;
    // Nothing names the kit file yet: its line passes (the leak the hook closes).
    const before = (try c.h.call(a, "pkg.dump", "{}")).done;
    try t.expect(std.mem.indexOf(u8, before, "secret_vth_offset") != null);
    // The guest reads it through the host's I/O; the harness learns it at the next call.
    const ed = &w.app.ed.?.ed;
    const at = b.plugins.ids()[0];
    _ = try b.io.request(t.allocator, a, ed, &b.events, .{
        .plugin = at,
        .handle = 1,
        .op = .fs_read,
        .args = &.{kit},
        .data = "",
    });
    const after = (try c.h.call(a, "pkg.dump", "{}")).done;
    try t.expect(std.mem.indexOf(u8, after, "secret_vth_offset") == null);
    try t.expect(std.mem.indexOf(u8, after, "R9 x y 1k") != null);
}

test "the agent simulates with what Simulate would start, and says why when nothing can" {
    var w: World = undefined;
    try w.init(null);
    defer w.deinit();
    const c = w.app.ed.?.chat.?;
    const e = &w.app.ed.?.ed;
    var a: std.heap.ArenaAllocator = .init(t.allocator);
    defer a.deinit();
    for ([_][]const u8{ "xyce", "ngspice", "xyce" }) |name| {
        for (editor.DIALECTS, 0..) |d, i| if (std.mem.eql(u8, d, name)) {
            e.dialect = @intCast(i);
        };
        _ = try c.h.call(a.allocator(), "task.list", "{}");
        try t.expectEqualStrings(name, c.h.ports.sim.?.desc.name);
    }
    const kept = c.sims.items.len;
    _ = try c.h.call(a.allocator(), "task.list", "{}");
    try t.expectEqual(kept, c.sims.items.len); // the same choice keeps nothing new
}
