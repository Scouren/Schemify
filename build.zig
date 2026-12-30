//! One binary, `schemify` (src/main.zig), and one test binary (src/test.zig), over one module:
//! files under `src/` import each other by path. What comes from outside `src/` is in `External`.
//! Which step to use when: AGENTS.md "Builds".

const std = @import("std");
const Build = std.Build;
const Module = Build.Module;
const LazyPath = Build.LazyPath;
const Import = Module.Import;

pub fn build(b: *Build) void {
    const target = b.standardTargetOptions(.{});
    // `zig build --release` is ReleaseSafe, the mode releases ship in (flake.nix).
    const optimize = b.standardOptimizeOption(.{ .preferred_optimize_mode = .safe });
    const dev = b.option(bool, "dev-cli", "Build the dev verbs and SCHEMIFY_DEV_* hooks " ++
        "(default: on in Debug, off in release modes)") orelse (optimize == .debug);
    const src: Source = .{
        .target = target,
        .optimize = optimize,
        .imports = external(b, target, optimize, dev),
    };
    const py = python(b, target);

    const main = src.root(b, "src/main.zig");
    const exe = b.addExecutable(.{ .name = "schemify", .root_module = main });
    b.installArtifact(exe);
    b.step("program", "Install schemify alone, without the Python packages and the plugins")
        .dependOn(&b.addInstallArtifact(exe, .{}).step);
    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    run.step.dependOn(py);
    b.step("run", "Open Schemify").dependOn(&run.step);

    tests(b, src, exe, py);
    lint(b);
    storeSign(b);
}

/// How a root file of `src/` becomes a module: every root has the same imports.
const Source = struct {
    target: Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    imports: []const Import,

    fn root(s: Source, b: *Build, path: []const u8) *Module {
        return b.createModule(.{
            .root_source_file = b.path(path),
            .target = s.target,
            .optimize = s.optimize,
            .imports = s.imports,
        });
    }
};

/// LCGF's `-Drender` values: the window's back end. `auto` is the target's own API (Vulkan, Metal,
/// Direct3D 12), and `lcgf_app.run` falls back to its software window where there is no GPU.
const Render = enum { auto, sw, vk, metal, d3d12, gles, web, wgpu };

/// Everything `src/` imports by name.
fn external(
    b: *Build,
    target: Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    dev: bool,
) []const Import {
    const lua = @import("src/entity/config/build.zig");
    const wasmi = @import("src/interactor/plugin/build.zig");
    const guests = "tests/fixtures/plugins/";
    const render = b.option(Render, "render", "Window back end (default auto)") orelse .auto;
    const lcgf = b.dependency("lcgf", .{
        .target = target,
        .optimize = optimize,
        .render = render,
    });
    const options = b.addOptions();
    options.addOption([]const u8, "version", @import("build.zig.zon").version);
    options.addOption(bool, "dev_cli", dev);
    return b.allocator.dupe(Import, &.{
        .{ .name = "lcgf", .module = lcgf.module("lcgf") },
        .{ .name = "lcgf_app", .module = lcgf.module("lcgf_app") },
        .{ .name = "build_options", .module = options.createModule() },
        .{ .name = "lua_c", .module = lua.module(b, target, optimize) },
        .{ .name = "wasmi_c", .module = wasmi.module(b, target, optimize) },
        .{ .name = "default_ui", .module = defaultUi(b) },
        records(b, "ui", "src/core_layer.lua", null),
        records(b, "ui", "src/core_light.lua", null),
        records(b, "tools", "src/entity/toolcenter/tools.lua", null),
        records(b, "tools", "src/interactor/run/engine/tools.lua", "engine_tools"),
        .{ .name = "ui_fonts", .module = file(b, b.path("assets/fonts/fonts.zig")) },
        // What a new plugin's editor completes its config files from, for `@embedFile`.
        .{ .name = "types.lua", .module = file(b, b.path("assets/lua/types.lua")) },
        // Wasm guests, for `@embedFile`: the container of every Python plugin, then the tests'.
        wasm(b, "pyshim", PYSHIM),
        wasm(b, "zig_child", guests ++ "zig-child/plugin.zig"),
        wasm(b, "zig_tab", guests ++ "zig-tab/plugin.zig"),
        wasm(b, "zig_trap", guests ++ "zig-tab/trap.zig"),
        .{ .name = "schemify_sdk", .module = file(b, b.path(SDK)) },
    }) catch @panic("OOM");
}

const SDK = "sdk/zig/schemify.zig";
const PYSHIM = "src/interactor/plugin/pyshim.zig";

/// The window's own look and keys (`builtin/default-ui`).
fn defaultUi(b: *Build) *Module {
    const m = file(b, b.path("builtin/default-ui/default_ui.zig"));
    for ([_][]const u8{ "ui", "keymap", "modern" }) |n| {
        const x = records(b, "ui", b.fmt("builtin/default-ui/{s}.lua", .{n}), null);
        m.addImport(x.name, x.module);
    }
    return m;
}

/// The records of a file written in Lua, for `@embedFile("<name>.records")`: the window's own rows
/// and tools, and the programs of a plugin's page (src/sheet_main.zig, on the computer that
/// builds). `as` is another name than the file's.
fn records(b: *Build, kind: []const u8, path: []const u8, as: ?[]const u8) Import {
    const host = b.graph.host;
    const lua = @import("src/entity/config/build.zig");
    const exe = b.addExecutable(.{ .name = "sheet", .root_module = b.createModule(.{
        .root_source_file = b.path("src/sheet_main.zig"),
        .target = host,
        .optimize = .debug,
        .imports = &.{.{ .name = "lua_c", .module = lua.module(b, host, .debug) }},
    }) });
    const run = b.addRunArtifact(exe);
    run.addArg(kind);
    run.addFileArg(b.path(path));
    const name = b.fmt("{s}.records", .{as orelse std.fs.path.stem(path)});
    return .{ .name = name, .module = file(b, run.captureStdOut(.{ .basename = name })) };
}

fn wasm(b: *Build, name: []const u8, root: []const u8) Import {
    return .{ .name = b.fmt("{s}.wasm", .{name}), .module = file(b, guest(b, name, root, null)) };
}

fn file(b: *Build, path: LazyPath) *Module {
    return b.createModule(.{ .root_source_file = path });
}

/// The wasm module of the plugin at `root`, over the Zig plugin SDK, with `extra` to embed.
fn guest(b: *Build, name: []const u8, root: []const u8, extra: ?Import) LazyPath {
    const sdk = file(b, b.path(SDK));
    // The page the Simulators and Layout tabs share.
    const rack = file(b, b.path("builtin/rack.zig"));
    rack.addImport("schemify", sdk);
    const exe = b.addExecutable(.{ .name = name, .root_module = b.createModule(.{
        .root_source_file = b.path(root),
        .target = b.resolveTargetQuery(.{ .cpu_arch = .wasm32, .os_tag = .freestanding }),
        .optimize = .small,
        .imports = &.{
            .{ .name = "schemify", .module = sdk },
            .{ .name = "rack", .module = rack },
        },
    }) });
    if (extra) |x| exe.root_module.addImport(x.name, x.module);
    exe.entry = .disabled;
    exe.rdynamic = true;
    return exe.getEmittedBin();
}

/// `test`: every test of `src/`, one process per shard; `zig build test -- <text>...` runs those
/// whose name holds a text (`entity.doc`, `opens a cell`), without a rebuild. `test-cli`: the verb
/// cases of tests/fixtures/cli against `exe`. `fuzz`: the fuzz tests under std's runner.
fn tests(b: *Build, src: Source, exe: *Build.Step.Compile, py: *Build.Step) void {
    const step = b.step("test", "Run the tests; `-- <text>...` picks them by name");
    const only = b.option([]const u8, "test-filter", "Compile only the tests whose name holds " ++
        "this: for the release modes, where compiling them all is slow");
    const bin = b.addTest(.{
        .root_module = src.root(b, "src/test.zig"),
        .filters = if (only) |text| b.dupeStrings(&.{text}) else &.{},
        .test_runner = .{ .path = b.path("tools/test_runner.zig"), .mode = .simple },
    });
    b.step("test-bin", "Install the test binary (zig-out/bin/test)")
        .dependOn(&b.addInstallArtifact(bin, .{}).step);
    const shards = b.option(u32, "shards", "Processes the tests run in (default 16)") orelse 16;
    for (0..shards) |i| {
        const run = withBundle(b, bin, py);
        run.addArg(b.fmt("--shard={d}/{d}", .{ i, shards }));
        run.addPassthruArgs();
        step.dependOn(&run.step);
    }

    const cases = b.addExecutable(.{ .name = "test_cli", .root_module = b.createModule(.{
        .root_source_file = b.path("src/test_cli.zig"),
        .target = src.target,
        .optimize = src.optimize,
    }) });
    const cli = withBundle(b, cases, py);
    cli.addArtifactArg(exe);
    cli.addDirectoryArg(b.path("tests/fixtures"));
    cli.addArg(@import("build.zig.zon").version);
    cli.addPassthruArgs();
    b.step("test-cli", "Run the command-line cases (needs the dev verbs)").dependOn(&cli.step);

    const fuzz = b.addTest(.{
        .name = "fuzz",
        .root_module = src.root(b, "src/test.zig"),
        .filters = &.{"fuzz"},
    });
    b.step("fuzz", "Search with the fuzz tests (add --fuzz)")
        .dependOn(&b.addRunArtifact(fuzz).step);
}

/// Runs `exe` from the repository's root with the Python bundle this build installs, whatever the
/// shell's SCHEMIFY_SPRACK is. Always runs: fixtures and the environment are read at run time.
fn withBundle(b: *Build, exe: *Build.Step.Compile, py: *Build.Step) *Build.Step.Run {
    // The path is relative to the root, and the tests start children elsewhere: made absolute.
    // The person's own settings, recent files and installs are none of a test's.
    const script = "h=\"$PWD/.zig-cache/test-home\"; " ++
        "export XDG_CONFIG_HOME=\"$h/config\" XDG_STATE_HOME=\"$h/state\"; " ++
        "export XDG_DATA_HOME=\"$h/data\"; " ++
        "SCHEMIFY_SPRACK=$(cd \"$0\" && pwd) exec \"$@\"";
    const run = b.addSystemCommand(&.{ "sh", "-c", script });
    run.addDirectoryArg(.{ .relative = .{ .base = .install_prefix, .sub_path = BUNDLE } });
    run.addArtifactArg(exe);
    run.has_side_effects = true;
    run.expectExitCode(0); // checked, not inherited: steps that share the terminal run in turn
    run.step.dependOn(py);
    return run;
}

/// `lint`: `zig fmt --check` and the rules of tools/ over the tree.
fn lint(b: *Build) void {
    const step = b.step("lint", "Check formatting and the code rules");
    const paths = [_]LazyPath{
        b.path("src"), b.path("tools/test_runner.zig"), b.path("build.zig"),
    };
    step.dependOn(&b.addFmt(.{ .paths = &paths, .check = true }).step);
    const rules = b.addSystemCommand(&.{ "python3", "tools/lint/check_style.py" });
    rules.has_side_effects = true; // the tree is not a declared input
    step.dependOn(&rules.step);
}

/// `store-sign`: the owner's index signer (store/publish.sh runs it).
fn storeSign(b: *Build) void {
    // Static for the store-sign workflow (tools/owner/signer), else this computer's.
    const portable = b.option(bool, "portable-signer", "store-sign: static, any Linux") orelse
        false;
    const target = if (!portable) b.graph.host else b.resolveTargetQuery(.{
        .cpu_arch = .x86_64,
        .os_tag = .linux,
        .abi = .musl,
        .cpu_model = .baseline,
    });
    const m = b.createModule(.{
        .root_source_file = b.path("src/store_sign.zig"),
        .target = target,
        .optimize = if (portable) .safe else .debug,
        .strip = portable,
    });
    const exe = b.addExecutable(.{ .name = "store_sign", .root_module = m });
    b.step("store-sign", "The store index signer (owner)")
        .dependOn(&b.addInstallArtifact(exe, .{}).step);
}

/// Where the app looks for the Python side: `<exe>/../share/schemify/python`, one folder for
/// `sys.path` with each package under its import name, and `<name>_plugin/` per built-in plugin.
const BUNDLE = "share/schemify/python";

/// A built-in plugin, `builtin/<name>/`: `config/` (Lua, `packages/sheets.zig`), `src/`, `tools/`
/// (scripts that run on the person's computer), `tests/`, and its store page (icon.png, README.md,
/// CHANGELOG.md). `lib/`, where there is one, is the repository it is made of.
const Plugin = struct {
    name: []const u8,
    /// Its module: the Python container, one of its own at `src/plugin.zig`, or none.
    module: enum { pyshim, own, none },
    /// The folders that ship, beside `config/`.
    folders: []const []const u8 = &.{},
    /// Where `config/` and the folders are, when not beside the page: in the repository it is.
    from: ?[]const u8 = null,
};

const PLUGINS = [_]Plugin{
    .{
        .name = "gmidw",
        .module = .pyshim,
        .folders = &.{"src"},
        .from = "builtin/gmidw/lib/schemify",
    },
    .{ .name = "cktimg", .module = .pyshim, .folders = &.{"src"} },
    .{ .name = "checks", .module = .own, .folders = &.{"src"} },
    .{ .name = "simulators", .module = .own, .folders = &.{"tools"} },
    .{ .name = "interop", .module = .pyshim },
    .{ .name = "secular", .module = .none },
};

/// `python`: the bundle; `install` includes it.
fn python(b: *Build, target: Build.ResolvedTarget) *Build.Step {
    const step = b.step("python", "Install the Python packages and the built-in plugins");
    b.getInstallStep().dependOn(step);
    extensions(b, step, target);
    for ([_][2][]const u8{
        .{ "sprack", "deps/sprack/python" },
        .{ "cktimg", "builtin/cktimg/lib/python" },
        .{ "gmidw", "builtin/gmidw/lib/python" },
        .{ "rla", "builtin/secular/lib/python/rla" },
    }) |p| bundle(b, step, p[0], p[1], &.{ ".py", ".json" });
    // What an editor completes and checks init.lua, a project's schemify.lua and a plugin's files
    // from.
    for ([_][]const u8{ "types.lua", "config.lua" }) |f| {
        const from = b.path(b.fmt("assets/lua/{s}", .{f}));
        step.dependOn(&b.addInstallFile(from, b.fmt("share/schemify/lua/{s}", .{f})).step);
    }
    // The app's own child, not a plugin (src/interactor/run/engine.zig).
    place(b, step, b.path("src/interactor/run/engine/engine.py"), "schemify_engine", "engine.py");
    for (PLUGINS) |p| {
        const to = b.fmt("{s}_plugin", .{p.name});
        const home = b.fmt("builtin/{s}", .{p.name});
        for ([_][]const u8{ "icon.png", "README.md", "CHANGELOG.md" }) |f| {
            place(b, step, b.path(b.fmt("{s}/{s}", .{ home, f })), to, f);
        }
        const from = p.from orelse home;
        const ships = &.{ ".lua", ".md", ".lock", ".py", ".sh" };
        for ([_][]const []const u8{ &.{"config"}, p.folders }) |folders| for (folders) |f| {
            const at = b.fmt("{s}/{s}", .{ from, f });
            bundle(b, step, b.fmt("{s}/{s}", .{ to, f }), at, ships);
        };
        switch (p.module) {
            .none => {},
            .pyshim => place(b, step, guest(b, "pyshim", PYSHIM, null), to, "pyshim.wasm"),
            .own => {
                const root = b.fmt("{s}/src/plugin.zig", .{home});
                const offers = b.fmt("{s}/config/programs.lua", .{home});
                const programs = records(b, "programs", offers, null);
                place(b, step, guest(b, p.name, root, programs), to, b.fmt("{s}.wasm", .{p.name}));
            },
        }
    }
    return step;
}

/// Installs `from` as `<bundle>/<dir>/<name>`.
fn place(b: *Build, step: *Build.Step, from: LazyPath, dir: []const u8, name: []const u8) void {
    const to = b.fmt(BUNDLE ++ "/{s}/{s}", .{ dir, name });
    step.dependOn(&b.addInstallFile(from, to).step);
}

/// Installs the files of `from` whose names end in one of `only` under `<bundle>/<to>`.
fn bundle(
    b: *Build,
    step: *Build.Step,
    to: []const u8,
    from: []const u8,
    only: []const []const u8,
) void {
    step.dependOn(&b.addInstallDirectory(.{
        .source_dir = b.path(from),
        .install_dir = .prefix,
        .install_subdir = b.fmt(BUNDLE ++ "/{s}", .{to}),
        .include_extensions = only,
    }).step);
}

/// The packages' native extensions. Always ReleaseSafe (Debug makes the tests that run them ~3x
/// slower) and never incremental (`-fincremental` would rebuild them, ~40 s, in every watch
/// session instead of taking them from the cache).
fn extensions(b: *Build, step: *Build.Step, target: Build.ResolvedTarget) void {
    const windows = target.result.os.tag == .windows;
    const ext = if (windows) "_core.pyd" else "_core.abi3.so";
    const sprack = b.dependency("sprack", .{ .target = target, .optimize = .safe });
    const core = sprack.namedLazyPath("_core");
    // ponytail: reaches the Compile behind the named path; move to SPRack's build.zig upstream.
    const maker = b.graph.generated_files.items[@backingInt(core.generated.index)];
    maker.cast(Build.Step.Compile).?.incremental = false;
    place(b, step, core, "sprack", ext);
    if (windows) return; // ponytail: rla's extension is host-only upstream
    const secular = b.dependency("secular", .{ .target = target, .optimize = .safe });
    const lib = b.addLibrary(.{
        .name = "_core",
        .linkage = .dynamic,
        .root_module = b.createModule(.{
            .root_source_file = secular.path("src/host/pyext.zig"),
            .link_libc = true, // glibc's TLS: Zig's is not set up in a dlopen'd library
            .target = target,
            .optimize = .safe,
            .imports = &.{.{ .name = "rla", .module = secular.module("rla") }},
        }),
    });
    lib.linker_allow_shlib_undefined = true; // the interpreter's symbols
    lib.incremental = false;
    place(b, step, lib.getEmittedBin(), "rla", ext);
}
