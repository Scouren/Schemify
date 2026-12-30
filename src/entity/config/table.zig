//! The user-config table and the request rows one Lua call returns: plain data, written only by
//! this module's Lua callbacks (`api*.zig`) and the side-file appliers, read by the editor and the
//! headless mode.
//!
//! Memory: every string and list a row holds is allocated from the arena the owning
//! `Config` passes to the writer; rows are never freed one by one. `// ponytail:` a replaced
//! row leaves its old bytes in the arena until the config is rebuilt (load / project run);
//! bounded by the Lua memory cap per run. Add a compacting rebuild if a long session shows
//! up in a profile.
//!
//! Invariants (`Table.assertInvariants`): every capacity below, keymap (chord, when) pairs
//! unique, package names unique, `pdk_roots` and `custom` sorted, `env` sorted and unique.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;

const options = @import("options.zig");
const settings = @import("settings.zig");
const policy = @import("policy.zig");
const programs = @import("programs.zig");
const tools = @import("tools.zig");
const layout = @import("layout.zig");
const autocmd = @import("autocmd.zig");

/// Most keymaps in one config.
pub const KEYMAPS_MAX = 4096;
/// Most user packages (also most built-ins off, most bundles).
pub const PACKS_MAX = 128;
/// Most event hooks.
pub const HOOKS_MAX = 1024;
/// Most autocommand groups.
pub const GROUPS_MAX = 256;
/// Most user commands.
pub const USER_COMMANDS_MAX = 1024;
/// Most requests one call may queue; the next one fails the call with an error request.
pub const REQUESTS_MAX = 256;
/// Most `env` entries of one `schemify.sim` row.
pub const SIM_ENV_MAX = 64;
/// Most `schemify.sim` rows that name a `host`.
pub const HOST_SIMS_MAX = 64;
/// Canvas layers a colour can be set for (`layer_colors`).
pub const USER_LAYERS = 22;
/// Most Lua functions one config keeps (keymaps + hooks + commands, plus headroom).
pub const FUNCTIONS_MAX = 8192;
/// The contexts a keymap row may name (`opts.when`): the UI's `When::NAMES`.
pub const KEY_CONTEXTS = [_][]const u8{
    "canvas",      "tool.select", "tool.move",   "tool.wire", "tool.shape", "tool.place",
    "tool.vertex", "tool.zoom",   "tool.plugin", "dialog",    "text-input",
};

comptime {
    assert(KEYMAPS_MAX + HOOKS_MAX + USER_COMMANDS_MAX <= FUNCTIONS_MAX);
    assert(FUNCTIONS_MAX <= std.math.maxInt(u16) + 1);
    assert(KEYMAPS_MAX <= std.math.maxInt(u16));
}

/// Rust's `Result<T, String>`: a value, or the refusal text (allocated by the caller's arena).
pub fn Res(comptime T: type) type {
    return union(enum) { ok: T, err: []const u8 };
}

/// A Lua function kept by the runtime: an index into the state's kept functions, valid for
/// the life of the `Config` that returned it.
pub const FnId = u16;

/// Every external program Schemify starts; the index of `Table.sims` and `PROGRAMS`.
pub const SimKind = enum(u5) {
    ngspice,
    openvaf,
    iverilog,
    espice,
    xyce,
    ltspice,
    spectre,
    hspice,
    klayout,
    magic,
    netgen,
    gpurify,
    calibre,
    pegasus,
    assura,
    icv,
    git,
    interop,

    /// Every kind, in table order.
    pub const ALL = std.enums.values(SimKind);
    /// The kinds that run a netlist.
    pub const SIMULATORS = [_]SimKind{ .ngspice, .espice, .xyce, .ltspice, .spectre, .hspice };
    /// Number of kinds.
    pub const COUNT = ALL.len;

    /// The `schemify.sim` name.
    pub fn word(k: SimKind) []const u8 {
        return @tagName(k);
    }

    /// The kind named `w`, or null.
    pub fn parse(w: []const u8) ?SimKind {
        return std.meta.stringToEnum(SimKind, w);
    }

    /// Whether the kind is one of the simulators (`SIMULATORS`).
    pub fn isSimulator(k: SimKind) bool {
        return std.mem.indexOfScalar(SimKind, &SIMULATORS, k) != null;
    }
};

comptime {
    assert(SimKind.COUNT == 18);
    assert(SimKind.SIMULATORS.len + 12 == SimKind.COUNT);
}

/// Events a hook or a lazy package can wait for.
pub const Event = enum(u3) {
    load,
    doc_opened,
    doc_closed,
    doc_changed,
    selection_changed,
    saved,
    run_done,

    /// Every event, in wire order.
    pub const ALL = std.enums.values(Event);

    /// The wire word.
    pub fn word(e: Event) []const u8 {
        return @tagName(e);
    }

    /// The event named `w`, or null.
    pub fn parse(w: []const u8) ?Event {
        return std.meta.stringToEnum(Event, w);
    }
};

/// How loud a notification is.
pub const Level = enum(u2) { err, warn, info };

/// What one Lua call asks the binary to do, in call order.
pub const Request = union(enum) {
    /// `schemify.cmd(name, args)`: name is one word of at most 128 bytes.
    command: struct { name: []const u8, args: []const u8 },
    /// `schemify.notify`, `print`, or an error (`file:line: message`) at `.err`.
    notify: struct { level: Level, text: []const u8 },
};

/// Neovim's `nargs`: how many arguments a user command accepts.
pub const Nargs = enum(u3) {
    zero,
    one,
    optional,
    any,
    some,

    /// Rust's `Debug` name, as the nargs mismatch message shows it.
    pub fn debugName(n: Nargs) []const u8 {
        const names = [_][]const u8{ "Zero", "One", "Optional", "Any", "Some" };
        return names[@backingInt(n)];
    }
};

/// A keymap row's context: none, or one of `KEY_CONTEXTS` (index + 1).
pub const When = enum(u4) {
    none,
    canvas,
    @"tool.select",
    @"tool.move",
    @"tool.wire",
    @"tool.shape",
    @"tool.place",
    @"tool.vertex",
    @"tool.zoom",
    @"tool.plugin",
    dialog,
    @"text-input",

    /// The record word; "" for none.
    pub fn word(w: When) []const u8 {
        return if (w == .none) "" else @tagName(w);
    }

    /// The context named `w` ("" is none), or null.
    pub fn parse(w: []const u8) ?When {
        if (w.len == 0) return .none;
        const found = std.meta.stringToEnum(When, w) orelse return null;
        return if (found == .none) null else found;
    }
};

comptime {
    for (KEY_CONTEXTS, 1..) |w, i| {
        assert(std.mem.eql(u8, @tagName(@as(When, @fromBackingInt(@intCast(i)))), w));
    }
}

/// What a keymap runs.
pub const Target = union(enum) {
    /// A command of the command table.
    command: []const u8,
    /// A kept Lua function: the editor runs it through `Config.call`.
    function: FnId,
    /// Nothing: `schemify.keymap.del` unbinds the chord in its context.
    unbind,
};

/// One keymap row; `Keymaps` holds them as columns.
pub const Keymap = struct {
    chord: []const u8,
    when: When,
    target: Target,
    description: []const u8,
};

/// Keymap rows in `set` order, one per (chord, when); a later set or del replaces in place.
const Keymaps = std.MultiArrayList(Keymap);

/// One `NAME=value` entry of a program row's environment.
pub const EnvVar = struct { name: []const u8, value: []const u8 };

/// One `schemify.sim` row.
pub const Sim = struct {
    /// Program; empty only in a host row (the default program on the host's PATH).
    path: []const u8,
    args: []const []const u8 = &.{},
    /// Sorted by name, names unique, at most `SIM_ENV_MAX`.
    env: []const EnvVar = &.{},
    /// A simulator's `.spgrammar` file.
    grammar: ?[]const u8 = null,
};

/// A simulator the user defines or tunes by name, outside `SimKind`:
/// `schemify.sim("mini", { grammar = "mini.spgrammar", path = "mini", raw = { "out.raw" } })`.
/// `grammar` set: a simulator of its own (a `.spgrammar` and how to run it, which
/// `run.catalogue` lists beside the built-ins); unset: the command row of a catalogue
/// simulator that is no `SimKind` (`vacask`, a wrapper package). `grammar` is a `.spgrammar` file,
/// or a word of `GRAMMARS`: it reads that simulator's netlists.
pub const NamedSim = struct {
    name: []const u8,
    sim: Sim,
    /// The ssh destination it runs on ("" here).
    host: []const u8 = "",
    /// Raw files in the order read; empty without `grammar`.
    raw: []const []const u8 = &.{},
    /// `spice3` or `hspice-ascii`.
    raw_format: []const u8 = "spice3",
    /// `none`, `hdl` or `osdi`.
    veriloga: []const u8 = "none",
};

/// The package that answers for a capability of the core, when several provide it
/// (`schemify.provider` of the tools file); strings in the table's arena.
pub const Provider = struct { cap: []const u8, package: []const u8 };

/// Most `Provider` rows.
pub const PROVIDERS_MAX = 64;

/// The netlists a simulator of the person's own may read by word, and its longest name.
pub const GRAMMARS = [_][]const u8{ "ngspice", "xyce", "hspice", "spectre", "vacask", "ltspice" };
/// Longest name of a `NamedSim`.
pub const NAMED_MAX = 32;
/// The characters of one.
pub const NAMED_CHARS = "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789._-";

/// Whether `g` is one of `GRAMMARS`.
pub fn isGrammarWord(g: []const u8) bool {
    for (GRAMMARS) |w| if (std.mem.eql(u8, w, g)) return true;
    return false;
}

/// Most `NamedSim` rows.
pub const NAMED_SIMS_MAX = 64;

/// A simulator on another machine: unique by (kind, host).
pub const HostSim = struct { kind: SimKind, host: []const u8, sim: Sim };

/// Where the user keeps one kit: `PDK_ROOT_<FAMILY>`.
pub const PdkRoot = struct { family: []const u8, path: []const u8 };

/// A bundle the store installed: (name, location).
pub const BundleRow = struct { name: []const u8, location: []const u8 };

/// Where a package comes from; `word` is its lockfile word.
pub const Source = union(enum) {
    git: struct { url: []const u8, rev: ?[]const u8 = null },
    url: struct { url: []const u8, sha256: []const u8 },
    path: []const u8,
    index: struct { version: []const u8, fetch: *const Source },
    builtin: []const u8,
    file: struct { path: []const u8, sha256: []const u8 },

    /// The lockfile `kind` word.
    pub fn word(s: Source) []const u8 {
        return @tagName(s);
    }

    /// `s` with every text copied into `a` (an index source's `fetch` is a plain source).
    pub fn dupe(s: Source, a: Allocator) Allocator.Error!Source {
        assert(s != .index or s.index.fetch.* != .index); // one level
        return switch (s) {
            .git => |g| .{ .git = .{
                .url = try a.dupe(u8, g.url),
                .rev = if (g.rev) |r| try a.dupe(u8, r) else null,
            } },
            .url => |u| .{ .url = .{
                .url = try a.dupe(u8, u.url),
                .sha256 = try a.dupe(u8, u.sha256),
            } },
            .path => |p| .{ .path = try a.dupe(u8, p) },
            .builtin => |n| .{ .builtin = try a.dupe(u8, n) },
            .file => |f| .{ .file = .{
                .path = try a.dupe(u8, f.path),
                .sha256 = try a.dupe(u8, f.sha256),
            } },
            .index => |x| blk: {
                const fetch = try a.create(Source);
                fetch.* = try x.fetch.dupe(a);
                break :blk .{ .index = .{
                    .version = try a.dupe(u8, x.version),
                    .fetch = fetch,
                } };
            },
        };
    }
};

fn dupeAll(a: Allocator, list: []const []const u8) Allocator.Error![]const []const u8 {
    const out = try a.alloc([]const u8, list.len);
    for (out, list) |*o, s| o.* = try a.dupe(u8, s);
    return out;
}

/// One validated `schemify.pack.add` spec.
pub const PackSpec = struct {
    name: []const u8,
    source: Source,
    grant: []const []const u8 = &.{},
    fuel: ?u64 = null,
    lazy_command: []const []const u8 = &.{},
    lazy_event: []const Event = &.{},
    /// `lazy = false`: it loads right after the window is up, not at its first use.
    eager: bool = false,
    /// Added by the project's init file.
    project: bool = false,
    bundle: ?[]const u8 = null,

    /// Whether the plugin waits for a command or an event before it loads.
    pub fn isLazy(p: *const PackSpec) bool {
        return p.lazy_command.len != 0 or p.lazy_event.len != 0;
    }

    /// The spec with every text copied into `a`: one that outlives what it was made from (a
    /// store job's, on its own thread).
    pub fn dupe(p: PackSpec, a: Allocator) Allocator.Error!PackSpec {
        assert(p.name.len > 0);
        var out = p;
        out.name = try a.dupe(u8, p.name);
        out.source = try p.source.dupe(a);
        out.grant = try dupeAll(a, p.grant);
        out.lazy_command = try dupeAll(a, p.lazy_command);
        out.lazy_event = try a.dupe(Event, p.lazy_event);
        out.bundle = if (p.bundle) |x| try a.dupe(u8, x) else null;
        return out;
    }
};

/// One autocommand row.
pub const Hook = struct {
    /// >= 1, never reused; the rows of one `create_autocmd` share it.
    id: u32,
    event: Event,
    function: FnId,
    /// Index + 1 into `Table.groups`; 0 = none.
    group: u16 = 0,
    /// Cell-name globs; empty matches every event.
    pattern: []const []const u8 = &.{},
    once: bool = false,
};

/// One user command.
pub const UserCommand = struct {
    /// `[A-Z][A-Za-z0-9_]*`, at most 64 bytes.
    name: []const u8,
    function: FnId,
    description: []const u8 = "",
    nargs: Nargs = .zero,
};

/// The user-config table. Default-initialised is the empty config.
pub const Table = struct {
    opts: options.Options = .{},
    /// Bit i: some Lua layer assigned `OPTIONS[i]`.
    opts_set: u64 = 0,
    /// Per assigning layer (`Layer.bit`), bit i for `OPTIONS[i]`.
    opts_src: [4]u64 = @splat(0),
    policy: policy.Policy = .{},
    plugin_opts: std.ArrayList(settings.PluginOpt) = .empty,
    keymaps: Keymaps = .empty,
    sims: [SimKind.COUNT]?Sim = @splat(null),
    hosts: std.ArrayList(HostSim) = .empty,
    named_sims: std.ArrayList(NamedSim) = .empty,
    pdk_roots: std.ArrayList(PdkRoot) = .empty,
    custom: std.ArrayList(programs.Custom) = .empty,
    steps: [4]?programs.Step = @splat(null),
    /// Per check (`Role.checkIndex`), who set `steps`: the user's tools file
    /// (`.user_settings`), init.lua (`.user`), the project's tools file
    /// (`.project_settings`) or its init file (`.project`); `.default`: nobody.
    steps_src: [4]settings.Layer = @splat(.default),
    providers: std.ArrayList(Provider) = .empty,
    from_init: std.ArrayList(tools.Key) = .empty,
    packs: std.ArrayList(PackSpec) = .empty,
    builtins_off: std.ArrayList([]const u8) = .empty,
    bundles: std.ArrayList(BundleRow) = .empty,
    hooks: std.ArrayList(Hook) = .empty,
    groups: std.ArrayList([]const u8) = .empty,
    commands: std.ArrayList(UserCommand) = .empty,
    layouts: std.ArrayList(layout.Layout) = .empty,
    /// Bumped on every write that may change the table.
    epoch: u32 = 0,
    /// Bumped when the keymap columns may have changed.
    keymaps_epoch: u32 = 0,

    /// The configured program of `kind`, if any.
    pub fn sim(t: *const Table, kind: SimKind) ?*const Sim {
        assert(@backingInt(kind) < t.sims.len);
        if (t.sims[@backingInt(kind)]) |*s| {
            assert(s.path.len != 0);
            return s;
        }
        return null;
    }

    /// The row of the simulator `name` that is no `SimKind`, if the config names one.
    pub fn namedSim(t: *const Table, name: []const u8) ?*const NamedSim {
        assert(name.len != 0);
        for (t.named_sims.items) |*r| if (std.mem.eql(u8, r.name, name)) return r;
        return null;
    }

    /// The row of simulator `kind` on the ssh destination `host`, if the config names one.
    pub fn simOn(t: *const Table, kind: SimKind, host: []const u8) ?*const Sim {
        assert(host.len != 0);
        for (t.hosts.items) |*r| {
            if (r.kind == kind and std.mem.eql(u8, r.host, host)) {
                assert(programs.takesHost(r.kind));
                return &r.sim;
            }
        }
        return null;
    }

    /// Whether anyone assigned `OPTIONS[row]`: else it has its default.
    pub fn assigned(t: *const Table, row: usize) bool {
        return t.layerOf(row) != .default;
    }

    /// The highest layer that assigned `OPTIONS[row]`.
    pub fn layerOf(t: *const Table, row: usize) settings.Layer {
        assert(row < 64);
        const order = [_]settings.Layer{ .project, .project_settings, .user, .user_settings };
        for (order) |l| {
            if (t.opts_src[l.bit()] & (@as(u64, 1) << @intCast(row)) != 0) return l;
        }
        const any = t.opts_src[0] | t.opts_src[1] | t.opts_src[2] | t.opts_src[3];
        assert(any & (@as(u64, 1) << @intCast(row)) == 0);
        return .default;
    }

    /// Plugin option `key`'s literal and the highest layer that assigned it.
    pub fn pluginValue(t: *const Table, key: []const u8) ?struct { []const u8, settings.Layer } {
        assert(key.len != 0);
        var best: ?*const settings.PluginOpt = null;
        for (t.plugin_opts.items) |*o| {
            if (!std.mem.eql(u8, o.key, key)) continue;
            // Rust's max_by_key keeps the last of equal maxima.
            if (best == null or @backingInt(o.layer) >= @backingInt(best.?.layer)) best = o;
        }
        const b = best orelse return null;
        assert(b.layer != .default);
        return .{ b.literal, b.layer };
    }

    /// The `keymap` contribution text: one `key <chord> <command>` line per row (`-` for
    /// an unbind, then ` when <context>`); a function row names `user.lua.<id>`.
    // tidy: allow-fn(allocation-in-loop) a writer: length known only as written
    pub fn records(t: *const Table, gpa: std.mem.Allocator, out: *std.ArrayList(u8)) !void {
        const s = t.keymaps.slice();
        const start = out.items.len;
        for (s.items(.chord), s.items(.target), s.items(.when)) |chord, target, when| {
            switch (target) {
                .command => |c| try out.print(gpa, "key {s} {s}", .{ chord, c }),
                .function => |f| try out.print(gpa, "key {s} " ++ FN_COMMAND ++ "{d}", .{
                    chord, f,
                }),
                .unbind => try out.print(gpa, "key {s} -", .{chord}),
            }
            if (when != .none) try out.print(gpa, " when {s}", .{when.word()});
            try out.append(gpa, '\n');
        }
        assert(std.mem.count(u8, out.items[start..], "\n") == s.len);
    }

    /// Asserts what every table this module hands out holds (the partner of the checks each
    /// writer makes before it appends a row).
    pub fn assertInvariants(t: *const Table) void {
        assert(t.keymaps.len <= KEYMAPS_MAX);
        assert(t.layouts.items.len <= layout.LAYOUTS_MAX);
        assert(t.packs.items.len <= PACKS_MAX);
        assert(t.hooks.items.len <= HOOKS_MAX);
        assert(t.hosts.items.len <= HOST_SIMS_MAX);
        assert(t.groups.items.len <= GROUPS_MAX);
        assert(t.commands.items.len <= USER_COMMANDS_MAX);
        assert(t.pdk_roots.items.len <= tools.PDK_ROOTS_MAX);
        assert(t.custom.items.len <= programs.CUSTOM_MAX);
        for (t.hooks.items) |h| {
            assert(h.id >= 1);
            assert(h.group <= t.groups.items.len);
        }
        for (t.commands.items, 0..) |c, i| {
            assert(autocmd.validCommandName(c.name));
            for (t.commands.items[0..i]) |o| assert(!std.mem.eql(u8, o.name, c.name));
        }
        t.opts.assertInDomain();
        for (t.hosts.items) |h| {
            assert(programs.takesHost(h.kind));
            assert(programs.validHost(h.host));
        }
        for (1..@max(t.pdk_roots.items.len, 1)) |i| {
            const a = t.pdk_roots.items[i - 1].family;
            assert(std.mem.order(u8, a, t.pdk_roots.items[i].family) == .lt);
        }
        for (1..@max(t.custom.items.len, 1)) |i| {
            const a = t.custom.items[i - 1].name;
            assert(std.mem.order(u8, a, t.custom.items[i].name) == .lt);
        }
        for (t.sims) |maybe| {
            const s = maybe orelse continue;
            assert(s.path.len != 0);
            assert(s.env.len <= SIM_ENV_MAX);
            for (1..@max(s.env.len, 1)) |i| {
                assert(std.mem.order(u8, s.env[i - 1].name, s.env[i].name) == .lt);
            }
        }
        for (t.packs.items, 0..) |p, i| {
            for (t.packs.items[0..i]) |o| assert(!std.mem.eql(u8, o.name, p.name));
        }
    }
};

/// Prefix of the command names that stand for Lua-function keymaps (`user.lua.<id>`).
pub const FN_COMMAND = "user.lua.";

test "words round trip and keymap records" {
    for (Event.ALL, 0..) |e, i| {
        try std.testing.expectEqual(i, @backingInt(e));
        try std.testing.expectEqual(e, Event.parse(e.word()).?);
    }
    try std.testing.expectEqual(null, Event.parse("Load"));
    for (SimKind.ALL, 0..) |k, i| {
        try std.testing.expectEqual(i, @backingInt(k));
        try std.testing.expectEqual(k, SimKind.parse(k.word()).?);
    }
    try std.testing.expectEqual(null, SimKind.parse("Ngspice"));
    const gpa = std.testing.allocator;
    var t: Table = .{};
    defer t.keymaps.deinit(gpa);
    try t.keymaps.append(
        gpa,
        .{ .chord = "F5", .when = .none, .target = .{ .function = 42 }, .description = "" },
    );
    try t.keymaps.append(
        gpa,
        .{ .chord = "w", .when = .none, .target = .{ .command = "x.y" }, .description = "d" },
    );
    try t.keymaps.append(
        gpa,
        .{ .chord = "w", .when = .@"tool.wire", .target = .unbind, .description = "" },
    );
    var out: std.ArrayList(u8) = .empty;
    defer out.deinit(gpa);
    try t.records(gpa, &out);
    try std.testing.expectEqualStrings(
        "key F5 user.lua.42\nkey w x.y\nkey w - when tool.wire\n",
        out.items,
    );
}
