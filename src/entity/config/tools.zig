//! The tools file `lua/tools.lua`: program rows, kit paths, custom programs, check steps and chosen
//! capability providers the store overlay writes, read by a strict tokenizer (nothing runs), and
//! the appliers that lay its rows over the config table. Strings live in the caller's arena; a bad
//! line is one warning (`tools.lua:N: …`).

const std = @import("std");
const assert = std.debug.assert;
const text = @import("../text/text.zig");

const custom = @import("custom.zig");
const programs = @import("programs.zig");
const settings = @import("settings.zig");
const table = @import("table.zig");

const Allocator = std.mem.Allocator;
const SimKind = table.SimKind;
const Sim = table.Sim;
const Role = programs.Role;
const Table = table.Table;

/// The tools file, relative to the config root.
pub const FILE = "lua/tools.lua";
/// Most `schemify.pdk_root` families one config holds.
pub const PDK_ROOTS_MAX = 64;
/// Most rows of one tools file.
pub const ROWS_MAX = SimKind.COUNT + table.HOST_SIMS_MAX + PDK_ROOTS_MAX + programs.CUSTOM_MAX +
    4 + table.PROVIDERS_MAX + table.NAMED_SIMS_MAX;

/// What a row sets; a later row with the same key replaces it. Ordered as Rust derives.
pub const Key = union(enum) {
    sim: struct { kind: SimKind, host: ?[]const u8 = null },
    /// A simulator that is no `SimKind`.
    named: []const u8,
    pdk_root: []const u8,
    tool: []const u8,
    step: Role,
    provider: []const u8,

    /// Rust's derived `Ord`.
    pub fn order(a: Key, b: Key) std.math.Order {
        const ta = @backingInt(std.meta.activeTag(a));
        const tb = @backingInt(std.meta.activeTag(b));
        if (ta != tb) return std.math.order(ta, tb);
        return switch (a) {
            .sim => |s| blk: {
                const o = std.math.order(@backingInt(s.kind), @backingInt(b.sim.kind));
                if (o != .eq) break :blk o;
                const ha = s.host orelse break :blk if (b.sim.host == null) .eq else .lt;
                const hb = b.sim.host orelse break :blk .gt;
                break :blk std.mem.order(u8, ha, hb);
            },
            .named => |n| std.mem.order(u8, n, b.named),
            .pdk_root => |f| std.mem.order(u8, f, b.pdk_root),
            .tool => |n| std.mem.order(u8, n, b.tool),
            .step => |r| std.math.order(@backingInt(r), @backingInt(b.step)),
            .provider => |c| std.mem.order(u8, c, b.provider),
        };
    }

    /// Rust's `PartialEq`.
    pub fn eql(a: Key, b: Key) bool {
        return a.order(b) == .eq;
    }
};

/// One line of the tools file.
pub const Row = union(enum) {
    sim: struct { kind: SimKind, host: ?[]const u8 = null, sim: Sim },
    named: table.NamedSim,
    pdk_root: struct { family: []const u8, path: []const u8 },
    tool: programs.Custom,
    step: struct { role: Role, step: programs.Step },
    /// The package that provides a capability of the core (`table.Provider`).
    provider: table.Provider,

    /// The row's key.
    pub fn key(r: *const Row) Key {
        return switch (r.*) {
            .sim => |s| .{ .sim = .{ .kind = s.kind, .host = s.host } },
            .named => |n| .{ .named = n.name },
            .pdk_root => |p| .{ .pdk_root = p.family },
            .tool => |c| .{ .tool = c.name },
            .step => |s| .{ .step = s.role },
            .provider => |p| .{ .provider = p.cap },
        };
    }
};

/// One tools file: rows sorted by `Key`, keys unique, at most `ROWS_MAX`.
pub const Tools = struct {
    rows: std.ArrayList(Row) = .empty,

    /// Reads a tools file; one `tools.lua:N: …` warning per skipped line.
    // tidy: allow-fn(allocation-in-loop) error path: one message, then return
    pub fn parse(arena: Allocator, src: []const u8, warnings: *std.ArrayList([]const u8)) !Tools {
        var t: Tools = .{};
        const warned = warnings.items.len;
        var it = text.lines.lines(src);
        var n: usize = 0;
        while (it.next()) |raw| : (n += 1) {
            const line = text.unicode.trim(raw);
            if (line.len == 0 or std.mem.startsWith(u8, line, "--")) continue;
            const why = switch (try parseLine(arena, line)) {
                .ok => |row| try t.set(arena, row),
                .err => |e| e,
            };
            if (why) |e| try warnings.append(
                arena,
                try std.fmt.allocPrint(arena, "tools.lua:{d}: {s}", .{ n + 1, e }),
            );
        }
        assert(t.rows.items.len <= ROWS_MAX);
        assert(warnings.items.len - warned <= n); // a warning per line at most
        return t;
    }

    /// The file's text: a header comment, then one line per row in key order.
    // tidy: allow-fn(allocation-in-loop) a writer: length known only as written
    pub fn write(t: *const Tools, gpa: Allocator, out: *std.ArrayList(u8)) !void {
        const start = out.items.len;
        assert(t.rows.items.len <= ROWS_MAX);
        try out.appendSlice(gpa, "-- Written by Schemify (the store overlay, Settings). A " ++
            "schemify.sim, schemify.tool,\n" ++
            "-- schemify.step or schemify.pdk_root in init.lua overrides a row; this " ++
            "file is rewritten whole.\n");
        for (t.rows.items) |*row| switch (row.*) {
            .sim => |s| {
                try writeSim(gpa, out, s.kind.word(), s.host orelse "", &s.sim);
                try out.appendSlice(gpa, " })\n");
            },
            .named => |n| {
                try writeSim(gpa, out, n.name, n.host, &n.sim);
                if (n.sim.grammar) |g| {
                    try out.appendSlice(gpa, ", grammar = ");
                    try settings.quote(gpa, out, g);
                    try out.appendSlice(gpa, ", raw = ");
                    try writeList(gpa, out, n.raw);
                    try out.appendSlice(gpa, ", raw_format = ");
                    try settings.quote(gpa, out, n.raw_format);
                    try out.appendSlice(gpa, ", veriloga = ");
                    try settings.quote(gpa, out, n.veriloga);
                }
                try out.appendSlice(gpa, " })\n");
            },
            .pdk_root => |p| {
                try out.appendSlice(gpa, "schemify.pdk_root{ [");
                try settings.quote(gpa, out, p.family);
                try out.appendSlice(gpa, "] = ");
                try settings.quote(gpa, out, p.path);
                try out.appendSlice(gpa, " }\n");
            },
            .tool => |*c| try custom.writeCustom(gpa, out, c),
            .step => |s| try custom.writeStep(gpa, out, s.role, s.step),
            .provider => |p| {
                try out.appendSlice(gpa, "schemify.provider(");
                try settings.quote(gpa, out, p.cap);
                try out.appendSlice(gpa, ", { package = ");
                try settings.quote(gpa, out, p.package);
                try out.appendSlice(gpa, " })\n");
            },
        };
        assert(std.mem.count(u8, out.items[start..], "\n") == t.rows.items.len + 2);
    }

    fn find(t: *const Tools, k: Key) struct { bool, usize } {
        var lo: usize = 0;
        var hi = t.rows.items.len;
        while (lo < hi) {
            const mid = lo + (hi - lo) / 2;
            switch (t.rows.items[mid].key().order(k)) {
                .lt => lo = mid + 1,
                .gt => hi = mid,
                .eq => return .{ true, mid },
            }
        }
        assert(lo <= t.rows.items.len);
        if (lo < t.rows.items.len) assert(t.rows.items[lo].key().order(k) == .gt);
        return .{ false, lo };
    }

    /// Adds `row` or replaces the row with its key; the refusal or null.
    pub fn set(t: *Tools, arena: Allocator, row: Row) !?[]const u8 {
        if (try rowRefusal(arena, &row)) |why| return why;
        const f = t.find(row.key());
        if (f[0]) {
            t.rows.items[f[1]] = row;
        } else {
            if (t.rows.items.len >= ROWS_MAX) return try std.fmt.allocPrint(
                arena,
                "more than {d} rows",
                .{ROWS_MAX},
            );
            try t.rows.insert(arena, f[1], row);
        }
        for (1..@max(t.rows.items.len, 1)) |i| assert(
            t.rows.items[i - 1].key().order(t.rows.items[i].key()) == .lt,
        );
        return null;
    }

    /// Removes the row with `key`; whether there was one.
    pub fn remove(t: *Tools, k: Key) bool {
        const f = t.find(k);
        if (!f[0]) return false;
        _ = t.rows.orderedRemove(f[1]);
        assert(!t.find(k)[0]);
        return true;
    }
};

/// `schemify.sim("<name>", { host = …, path = …, args = …, env = …`, left open.
fn writeSim(
    gpa: Allocator,
    out: *std.ArrayList(u8),
    name: []const u8,
    host: []const u8,
    sim: *const Sim,
) !void {
    assert(name.len > 0);
    try out.appendSlice(gpa, "schemify.sim(");
    try settings.quote(gpa, out, name);
    try out.appendSlice(gpa, ", { ");
    if (host.len > 0) {
        try out.appendSlice(gpa, "host = ");
        try settings.quote(gpa, out, host);
        try out.appendSlice(gpa, ", ");
    }
    try out.appendSlice(gpa, "path = ");
    try settings.quote(gpa, out, sim.path);
    if (sim.args.len != 0) {
        try out.appendSlice(gpa, ", args = ");
        try writeList(gpa, out, sim.args);
    }
    if (sim.env.len == 0) return;
    try out.appendSlice(gpa, ", env = {");
    for (sim.env, 0..) |v, i| {
        try out.appendSlice(gpa, if (i == 0) " " else ", ");
        try out.appendSlice(gpa, v.name);
        try out.appendSlice(gpa, " = ");
        try settings.quote(gpa, out, v.value);
    }
    try out.appendSlice(gpa, " }");
}

fn writeList(gpa: Allocator, out: *std.ArrayList(u8), list: []const []const u8) !void {
    assert(list.len > 0);
    try out.appendSlice(gpa, "{ ");
    for (list, 0..) |a, i| {
        if (i != 0) try out.appendSlice(gpa, ", ");
        try settings.quote(gpa, out, a);
    }
    try out.appendSlice(gpa, " }");
}

/// Why `n` cannot be a simulator's row, or null: the same rules for init.lua and the tools file.
pub fn namedRefusal(arena: Allocator, n: *const table.NamedSim) !?[]const u8 {
    const chars = std.mem.indexOfNone(u8, n.name, table.NAMED_CHARS) == null;
    if (n.name.len == 0 or n.name.len > table.NAMED_MAX or !chars) {
        return "a simulator name is letters, digits, `.`, `_` and `-` (at most 32)";
    }
    if (SimKind.parse(n.name) != null) return "that name is a program of Schemify's";
    if (n.host.len > 0 and !programs.validHost(n.host)) return "`host` must be `[user@]host`";
    if (n.host.len == 0 and n.sim.path.len == 0) return "`path` is required";
    var bad = custom.hasControl(n.sim.path);
    for (n.sim.args) |a| bad = bad or custom.hasControl(a);
    for (n.raw) |a| bad = bad or custom.hasControl(a);
    for (n.sim.env) |v| {
        if (!validEnvName(v.name)) return "an `env` name is [A-Za-z_][A-Za-z0-9_]*";
        bad = bad or custom.hasControl(v.value);
    }
    if (n.sim.env.len > table.SIM_ENV_MAX) return "more than 64 `env` names";
    if (bad) return "a control character";
    const g = n.sim.grammar orelse return null;
    if (custom.hasControl(g)) return "a control character";
    const file = std.mem.endsWith(u8, g, ".spgrammar");
    if (!file and !table.isGrammarWord(g)) {
        return try std.fmt.allocPrint(arena, "`{s}` is neither a simulator's netlists " ++
            "(ngspice xyce hspice spectre vacask ltspice) nor a .spgrammar file", .{g});
    }
    if (n.raw.len == 0 or n.raw.len > 8) return "`raw` lists 1 to 8 files";
    for (n.raw) |f| if (f.len == 0 or f[0] == '/' or std.mem.indexOf(u8, f, "..") != null) {
        return "`raw` names files the simulator writes beside the netlist";
    };
    // What a run on a host sends back (`run/remote.zig` `script`).
    if (n.host.len > 0) for (n.raw) |f| if (std.mem.indexOfScalar(u8, f, '/') != null or
        for ([_][]const u8{ ".raw", ".ac0", ".sw0", ".tr0" }) |end| {
            if (std.mem.endsWith(u8, f, end)) break false;
        } else true) return "a run on a host sends back .raw, .ac0, .sw0 and .tr0 files only";
    return null;
}

/// Why `row` cannot be a tools row, or null.
pub fn rowRefusal(arena: Allocator, row: *const Row) !?[]const u8 {
    switch (row.*) {
        .named => |*n| {
            const why = try namedRefusal(arena, n) orelse return null;
            return try std.fmt.allocPrint(arena, "`{s}`: {s}", .{ n.name, why });
        },
        .sim => |s| {
            const name = s.kind.word();
            if (s.host != null and !programs.takesHost(s.kind)) return try std.fmt.allocPrint(
                arena,
                "`{s}`: it runs here (no `host`)",
                .{name},
            );
            if (s.host) |h| if (!programs.validHost(h)) return try std.fmt.allocPrint(
                arena,
                "`{s}`: `host` must be `[user@]host`",
                .{name},
            );
            if (s.host == null and s.sim.path.len == 0) return try std.fmt.allocPrint(
                arena,
                "`{s}`: `path` is required",
                .{name},
            );
            var bad = custom.hasControl(s.sim.path);
            for (s.sim.args) |a| bad = bad or custom.hasControl(a);
            if (s.sim.env.len > table.SIM_ENV_MAX) return try std.fmt.allocPrint(
                arena,
                "`{s}`: more than {d} `env` names",
                .{ name, table.SIM_ENV_MAX },
            );
            for (s.sim.env) |v| {
                if (!validEnvName(v.name)) return try std.fmt.allocPrint(
                    arena,
                    "`{s}`: `env` name `{s}` is not [A-Za-z_][A-Za-z0-9_]*",
                    .{ name, v.name },
                );
                bad = bad or custom.hasControl(v.value);
            }
            if (bad) return try std.fmt.allocPrint(arena, "`{s}`: a control character", .{name});
            return null;
        },
        .pdk_root => |p| {
            if (!validFamily(p.family)) return try std.fmt.allocPrint(
                arena,
                "`{s}`: not a PDK family",
                .{p.family},
            );
            if (p.path.len == 0 or p.path.len > 1024 or custom.hasControl(p.path)) {
                return try std.fmt.allocPrint(
                    arena,
                    "`{s}`: the path must be 1 to 1024 bytes of text",
                    .{p.family},
                );
            }
            return null;
        },
        .tool => |*c| return programs.customRefusal(arena, c),
        .step => |s| return custom.stepRefusal(arena, s.role, s.step),
        .provider => |p| {
            if (!validCapability(p.cap)) return "`provider`: not a capability's name";
            if (p.package.len == 0 or p.package.len > 64 or custom.hasControl(p.package)) {
                return "`provider`: `package` names the package";
            }
            return null;
        },
    }
}

/// Whether `c` is written as a capability is: `a-z _ .`, 1 to 64. Which ones exist is the tool
/// table's (`toolcenter.row.CAPABILITIES`), which the config does not read.
fn validCapability(c: []const u8) bool {
    if (c.len == 0 or c.len > 64) return false;
    for (c) |x| if (!std.ascii.isLower(x) and x != '_' and x != '.') return false;
    return true;
}

/// Whether `n` is an environment variable name a `schemify.sim` `env` row writes bare.
fn validEnvName(n: []const u8) bool {
    if (n.len == 0 or n.len > 128 or std.ascii.isDigit(n[0])) return false;
    for (n) |c| if (!std.ascii.isAlphanumeric(c) and c != '_') return false;
    return true;
}

/// Whether `f` names a kit family: 1 to 32 of `a–z 0–9 _ -`, starting with a letter.
pub fn validFamily(f: []const u8) bool {
    if (f.len < 1 or f.len > 32 or !std.ascii.isLower(f[0])) return false;
    for (f) |c| {
        if (!std.ascii.isLower(c) and !std.ascii.isDigit(c) and c != '_' and c != '-') return false;
    }
    assert(f[0] != '-');
    return true;
}

/// The home directories `expandHome` reads (Rust's `HOME`, then `USERPROFILE`).
pub const Home = struct { home: ?[]const u8 = null, userprofile: ?[]const u8 = null };

/// Lays `tools` over `t` (before the init file runs, so its rows win).
pub fn apply(arena: Allocator, tools: *const Tools, t: *Table, home: Home) !void {
    for (tools.rows.items) |*row| {
        try setIn(arena, t, row, home);
        if (row.* == .step) t.steps_src[row.step.role.checkIndex().?] = .user_settings;
    }
    assert(t.hosts.items.len <= table.HOST_SIMS_MAX);
    assert(t.pdk_roots.items.len <= PDK_ROOTS_MAX);
}

/// Sets `row` in `t`, replacing its key's row (rows past a capacity are dropped).
pub fn setIn(arena: Allocator, t: *Table, row: *const Row, home: Home) !void {
    assert(t.custom.items.len <= programs.CUSTOM_MAX);
    switch (row.*) {
        .sim => |s| if (s.host) |h| {
            for (t.hosts.items) |*r| if (r.kind == s.kind and std.mem.eql(u8, r.host, h)) {
                r.sim = s.sim;
                return;
            };
            if (t.hosts.items.len < table.HOST_SIMS_MAX) try t.hosts.append(
                arena,
                .{ .kind = s.kind, .host = h, .sim = s.sim },
            );
        } else {
            t.sims[@backingInt(s.kind)] = s.sim;
        },
        .named => |n| {
            for (t.named_sims.items) |*o| {
                if (!std.mem.eql(u8, o.name, n.name)) continue;
                o.* = n;
                break;
            } else if (t.named_sims.items.len < table.NAMED_SIMS_MAX) {
                try t.named_sims.append(arena, n);
            }
        },
        .pdk_root => |p| try setRoot(arena, t, p.family, p.path, home),
        .tool => |c| {
            var i: usize = 0;
            while (i < t.custom.items.len and std.mem.order(
                u8,
                t.custom.items[i].name,
                c.name,
            ) == .lt) i += 1;
            if (i < t.custom.items.len and std.mem.eql(u8, t.custom.items[i].name, c.name)) {
                t.custom.items[i] = c;
            } else if (t.custom.items.len < programs.CUSTOM_MAX) try t.custom.insert(arena, i, c);
        },
        .step => |s| t.steps[s.role.checkIndex().?] = s.step,
        .provider => |p| {
            for (t.providers.items) |*o| {
                if (!std.mem.eql(u8, o.cap, p.cap)) continue;
                o.* = p;
                break;
            } else if (t.providers.items.len < table.PROVIDERS_MAX) {
                try t.providers.append(arena, p);
            }
        },
    }
    t.epoch +%= 1;
    assert(t.custom.items.len <= programs.CUSTOM_MAX);
    assert(t.hosts.items.len <= table.HOST_SIMS_MAX);
}

/// Removes `key`'s row from `t`.
pub fn unapply(t: *Table, k: Key) void {
    assert(t.hosts.items.len <= table.HOST_SIMS_MAX);
    switch (k) {
        .sim => |s| if (s.host) |h| {
            var i: usize = 0;
            while (i < t.hosts.items.len) {
                const r = t.hosts.items[i];
                if (r.kind == s.kind and std.mem.eql(
                    u8,
                    r.host,
                    h,
                )) _ = t.hosts.orderedRemove(i) else i += 1;
            }
        } else {
            t.sims[@backingInt(s.kind)] = null;
        },
        .named => |n| removeWhere(table.NamedSim, &t.named_sims, n, "name"),
        .pdk_root => |f| removeWhere(table.PdkRoot, &t.pdk_roots, f, "family"),
        .tool => |n| removeWhere(programs.Custom, &t.custom, n, "name"),
        .step => |r| t.steps[r.checkIndex().?] = null,
        .provider => |c| removeWhere(table.Provider, &t.providers, c, "cap"),
    }
    t.epoch +%= 1;
    assert(t.hosts.items.len <= table.HOST_SIMS_MAX);
}

fn removeWhere(
    comptime T: type,
    list: *std.ArrayList(T),
    v: []const u8,
    comptime field: []const u8,
) void {
    var i: usize = 0;
    const before = list.items.len;
    while (i < list.items.len) {
        if (std.mem.eql(u8, @field(list.items[i], field), v)) _ = list.orderedRemove(i) else i += 1;
    }
    assert(list.items.len <= before);
    for (list.items) |x| assert(!std.mem.eql(u8, @field(x, field), v));
}

/// Sets kit `family`'s path in `t`, sorted by family; dropped past `PDK_ROOTS_MAX`.
pub fn setRoot(
    arena: Allocator,
    t: *Table,
    family: []const u8,
    path: []const u8,
    home: Home,
) !void {
    assert(validFamily(family));
    const p = try expandHome(arena, path, home);
    const roots = &t.pdk_roots;
    var i: usize = 0;
    while (i < roots.items.len and std.mem.order(u8, roots.items[i].family, family) == .lt) i += 1;
    if (i < roots.items.len and std.mem.eql(u8, roots.items[i].family, family)) {
        roots.items[i].path = p;
    } else if (roots.items.len < PDK_ROOTS_MAX) try roots.insert(
        arena,
        i,
        .{ .family = family, .path = p },
    );
    for (1..@max(roots.items.len, 1)) |k| assert(
        std.mem.order(u8, roots.items[k - 1].family, roots.items[k].family) == .lt,
    );
}

/// Records that the user's own Lua set `key`'s row (once per key).
pub fn markInit(arena: Allocator, t: *Table, k: Key) !void {
    for (t.from_init.items) |o| if (o.eql(k)) return;
    try t.from_init.append(arena, k);
    assert(t.from_init.items.len <= ROWS_MAX);
}

/// `path` with a leading `~/` (or a lone `~`) replaced by the home directory (`home.home`,
/// else `home.userprofile`, trailing slashes trimmed); any other path, or no home, as given.
pub fn expandHome(arena: Allocator, path: []const u8, home: Home) ![]const u8 {
    if (path.len == 0 or path[0] != '~') return path;
    const rest = path[1..];
    if (rest.len != 0 and rest[0] != '/' and rest[0] != '\\') return path;
    const h = home.home orelse home.userprofile orelse return path;
    const trimmed = std.mem.trimEnd(u8, h, "/\\");
    const out = try std.mem.concat(arena, u8, &.{ trimmed, rest });
    assert(out.len >= rest.len);
    return out;
}

/// One token of a tools line.
const Tok = union(enum) { word: []const u8, str: []const u8, punct: u8 };

/// Reads one line of the grammar.
fn parseLine(arena: Allocator, line: []const u8) !table.Res(Row) {
    assert(line.len != 0);
    const bad: table.Res(Row) = .{ .err = "not a tools line" };
    const toks = try tokens(arena, line) orelse return bad;
    const P = struct {
        t: []const Tok,
        fn p(s: @This(), i: usize, c: u8) bool {
            return i < s.t.len and s.t[i] == .punct and s.t[i].punct == c;
        }
        fn str(s: @This(), i: usize) ?[]const u8 {
            return if (i < s.t.len and s.t[i] == .str) s.t[i].str else null;
        }
    };
    const x: P = .{ .t = toks };
    if (toks.len == 0 or toks[0] != .word) return bad;
    const f = toks[0].word;
    if (std.mem.eql(u8, f, "schemify.pdk_root")) {
        const shape = x.p(1, '{') and x.p(2, '[') and x.p(4, ']') and x.p(5, '=') and x.p(7, '}');
        if (toks.len != 8 or !shape) return bad;
        const family = x.str(3) orelse return bad;
        const path = x.str(6) orelse return bad;
        return .{ .ok = .{ .pdk_root = .{ .family = family, .path = path } } };
    }
    if (!(x.p(1, '(') and x.p(3, ',') and x.p(4, '{'))) return bad;
    const word = x.str(2) orelse return bad;
    var fs: std.ArrayList(custom.Field) = .empty;
    const end = try fields(arena, toks, 5, &fs) orelse return bad;
    if (end + 2 != toks.len or !x.p(end + 1, ')')) return bad;
    if (std.mem.eql(u8, f, "schemify.sim")) return simFrom(arena, word, fs.items);
    if (std.mem.eql(
        u8,
        f,
        "schemify.tool",
    )) return switch (try custom.customFrom(arena, word, fs.items)) {
        .ok => |c| .{ .ok = .{ .tool = c } },
        .err => |e| .{ .err = e },
    };
    if (std.mem.eql(
        u8,
        f,
        "schemify.step",
    )) return switch (try custom.stepFrom(arena, word, fs.items)) {
        .ok => |rs| .{ .ok = .{ .step = .{ .role = rs[0], .step = rs[1] } } },
        .err => |e| .{ .err = e },
    };
    if (std.mem.eql(u8, f, "schemify.provider")) {
        const one = fs.items.len == 1 and std.mem.eql(u8, fs.items[0].name, "package");
        if (!one or fs.items[0].value != .str) return bad;
        return .{ .ok = .{ .provider = .{ .cap = word, .package = fs.items[0].value.str } } };
    }
    return bad;
}

/// The fields from token `i` to the closing `}`; its index, or null for a bad shape or a
/// name given twice.
fn fields(
    arena: Allocator,
    toks: []const Tok,
    start: usize,
    out: *std.ArrayList(custom.Field),
) !?usize {
    const isP = struct {
        fn f(t: []const Tok, i: usize, c: u8) bool {
            return i < t.len and t[i] == .punct and t[i].punct == c;
        }
    }.f;
    var i = start;
    while (!isP(toks, i, '}')) {
        if (i >= toks.len or toks[i] != .word) return null;
        const name = toks[i].word;
        if (!isP(toks, i + 1, '=')) return null;
        for (out.items) |o| if (std.mem.eql(u8, o.name, name)) return null;
        i += 2;
        if (i >= toks.len) return null;
        const value: custom.Val = switch (toks[i]) {
            .str => |s| .{ .str = s },
            .punct => |c| blk: {
                if (c != '{') return null;
                var list: std.ArrayList([]const u8) = .empty;
                i += 1;
                if (i + 1 < toks.len and toks[i] == .word and isP(toks, i + 1, '=')) {
                    const m = try mapFrom(arena, toks, i) orelse return null;
                    i = m[1];
                    break :blk .{ .map = m[0] };
                }
                while (!isP(toks, i, '}')) {
                    if (i >= toks.len or toks[i] != .str) return null;
                    try list.append(arena, toks[i].str);
                    i += if (isP(toks, i + 1, ',')) 2 else 1;
                }
                break :blk .{ .list = list.items };
            },
            .word => return null,
        };
        try out.append(arena, .{ .name = name, .value = value });
        i += 1;
        if (isP(toks, i, ',')) i += 1;
        assert(i <= toks.len + 1);
    }
    return i;
}

/// The `NAME = "value"` entries from token `start` to the closing `}`, and its index; null
/// for a bad shape or a name given twice.
fn mapFrom(
    arena: Allocator,
    toks: []const Tok,
    start: usize,
) !?struct { []const [2][]const u8, usize } {
    var out: std.ArrayList([2][]const u8) = .empty;
    var i = start;
    while (i < toks.len and !(toks[i] == .punct and toks[i].punct == '}')) {
        if (i + 2 >= toks.len or toks[i] != .word) return null;
        if (!(toks[i + 1] == .punct and toks[i + 1].punct == '=')) return null;
        if (toks[i + 2] != .str) return null;
        for (out.items) |o| if (std.mem.eql(u8, o[0], toks[i].word)) return null;
        try out.append(arena, .{ toks[i].word, toks[i + 2].str });
        i += 3;
        if (i < toks.len and toks[i] == .punct and toks[i].punct == ',') i += 1;
    }
    if (i >= toks.len) return null;
    assert(toks[i].punct == '}');
    return .{ out.items, i };
}

/// `schemify.sim(word, fields)`'s row: `host`, `path`, `args` and `env` (`env` sorted by name), and
/// for a simulator that is no `SimKind` also `grammar`, `raw`, `raw_format` and `veriloga`.
// tidy: allow-fn(allocation-in-loop) error path: one message, then return
fn simFrom(arena: Allocator, word: []const u8, fs: []const custom.Field) !table.Res(Row) {
    assert(word.len > 0);
    const kind = SimKind.parse(word);
    var host: ?[]const u8 = null;
    var sim: Sim = .{ .path = "" };
    var named: table.NamedSim = .{ .name = word, .sim = sim };
    for (fs) |f| {
        if (std.mem.eql(u8, f.name, "host") and f.value == .str) {
            host = f.value.str;
        } else if (std.mem.eql(u8, f.name, "path") and f.value == .str) {
            sim.path = f.value.str;
        } else if (std.mem.eql(u8, f.name, "args") and f.value == .list) {
            sim.args = f.value.list;
        } else if (std.mem.eql(u8, f.name, "env") and f.value != .str) {
            sim.env = try envOf(arena, f.value);
        } else if (kind == null and f.value == .str and std.mem.eql(u8, f.name, "grammar")) {
            sim.grammar = f.value.str;
        } else if (kind == null and f.value == .list and std.mem.eql(u8, f.name, "raw")) {
            named.raw = f.value.list;
        } else if (kind == null and f.value == .str and std.mem.eql(u8, f.name, "raw_format")) {
            named.raw_format = f.value.str;
        } else if (kind == null and f.value == .str and std.mem.eql(u8, f.name, "veriloga")) {
            named.veriloga = f.value.str;
        } else return .{
            .err = try std.fmt.allocPrint(arena, "`{s}`: not a sim field here", .{f.name}),
        };
    }
    named.sim = sim;
    named.host = host orelse "";
    const k = kind orelse {
        // With no grammar it tunes a program Schemify knows.
        if (sim.grammar == null and !table.isGrammarWord(word)) return .{
            .err = try std.fmt.allocPrint(arena, "`{s}`: not a program", .{word}),
        };
        return .{ .ok = .{ .named = named } };
    };
    return .{ .ok = .{ .sim = .{ .kind = k, .host = host, .sim = sim } } };
}

/// A parsed `env` value as sorted rows; an empty list is no env (a non-empty list is not one:
/// the row then fails `rowRefusal`'s name check with an empty name).
fn envOf(arena: Allocator, v: custom.Val) ![]const table.EnvVar {
    assert(v != .str);
    var out: std.ArrayList(table.EnvVar) = .empty;
    try out.ensureTotalCapacity(arena, switch (v) {
        .map => |m| m.len,
        .list => |l| l.len,
        .str => unreachable,
    });
    switch (v) {
        .map => |m| for (m) |kv| try out.append(arena, .{ .name = kv[0], .value = kv[1] }),
        .list => |l| for (l) |w| try out.append(arena, .{ .name = "", .value = w }),
        .str => unreachable,
    }
    std.mem.sort(table.EnvVar, out.items, {}, struct {
        fn lt(_: void, l: table.EnvVar, r: table.EnvVar) bool {
            return std.mem.order(u8, l.name, r.name) == .lt;
        }
    }.lt);
    assert(out.items.len <= std.math.maxInt(u16));
    return out.items;
}

/// Words `[A-Za-z0-9_.]+`, quoted strings (`unquote`) and `( ) { } [ ] , =`; null otherwise.
fn tokens(arena: Allocator, line: []const u8) !?[]const Tok {
    var out: std.ArrayList(Tok) = .empty;
    var i: usize = 0;
    while (i < line.len) {
        const c = line[i];
        if (c == ' ') {
            i += 1;
        } else if (std.mem.indexOfScalar(u8, "(){}[],=", c) != null) {
            try out.append(arena, .{ .punct = c });
            i += 1;
        } else if (c == '"') {
            var j = i + 1;
            while (j < line.len and line[j] != '"') j += if (line[j] == '\\') 2 else 1;
            if (j >= line.len) return null;
            const s = try settings.unquote(arena, line[i .. j + 1]) orelse return null;
            try out.append(arena, .{ .str = s });
            i = j + 1;
        } else if (isWordByte(c)) {
            const start = i;
            while (i < line.len and isWordByte(line[i])) i += 1;
            try out.append(arena, .{ .word = line[start..i] });
        } else return null;
    }
    assert(out.items.len <= line.len);
    return out.items;
}

fn isWordByte(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '.';
}
