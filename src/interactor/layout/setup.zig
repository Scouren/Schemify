//! What a layout check or the viewer needs of the person's configuration: the project's kit
//! (the manifest's `PDK` and `PDK_ROOT`), the program word and rule deck of a check's step, and
//! where each program runs (`programsJson`, passed to the layout provider so a path or an ssh
//! host of the person's own reaches it). The programs themselves run in the provider
//! (docs/plugins/layout-check.md). Texts are in the caller's arena `a`.
// tidy: allow-file(allocation-in-loop, missing-reserve) cold, per command, in an arena

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const config = @import("../../entity/config/config.zig");
const platform = @import("../platform/platform.zig");
const storeVersion = @import("../pdk/store.zig").storeVersion;
const evidence = @import("evidence.zig");

const Launch = config.programs.Launch;
const Role = config.programs.Role;
const Res = platform.Res;

/// A kit: its variant directory and name.
pub const Kit = struct { dir: []const u8, name: []const u8 };

/// What a resolution reads of this machine and the user's config.
pub const Where = struct {
    io: Io,
    /// The user's rows; null: none (every program is found on `PATH`).
    table: ?*const config.Table = null,
    /// `PATH`'s value.
    path: ?[]const u8 = null,
    /// The project's kit (no name: none): a program it ships files for is tried first.
    kit: Kit = .{ .dir = "", .name = "" },
};

/// The directory that holds the project's kit, for a child's sandbox to read; none when the project
/// uses no kit. The arguments are `kit`'s.
pub fn kitRoot(
    a: Allocator,
    root: []const u8,
    sets: anytype,
    env: anytype,
) Allocator.Error![]const []const u8 {
    const k = switch (try kit(a, root, sets, env)) {
        .ok => |x| x,
        .err => return &.{},
    };
    return a.dupe([]const u8, &.{std.fs.path.dirname(k.dir) orelse return &.{}});
}

/// The project's kit: `PDK` and `PDK_ROOT` from `sets` (the manifest's `set` rows, the last
/// wins) then `env`; `${NAME}` in the root expands from the same (at most 16 passes), and a
/// relative root is the project's. `sets` and `env` are slices of `{name, value}` rows.
pub fn kit(a: Allocator, root: []const u8, sets: anytype, env: anytype) Allocator.Error!Res(Kit) {
    assert(root.len > 0);
    const none = "the project uses no kit: pick one on the PDKs page";
    // A kit whose root holds one process names no variant: it is called as the project's store
    // calls it (`.schemify/pdks/asap7/<version>/root`), where its models are when its root is not.
    const set_root = lookup(sets, env, "PDK_ROOT");
    const own = storeVersion(set_root orelse "") orelse
        storeVersion(lookup(sets, env, "PDK_MODELS") orelse "");
    const named = lookup(sets, env, "PDK");
    const pdk = named orelse if (own) |x| x.family else "";
    if (pdk.len == 0) return .{ .err = none };
    var dir: []const u8 = set_root orelse if (own) |x|
        try std.fmt.allocPrint(a, ".schemify/pdks/{s}/{s}", .{ x.family, x.version })
    else
        return .{ .err = "the project names no PDK_ROOT (pdk.use writes it)" };
    for (0..16) |_| {
        const open = std.mem.indexOf(u8, dir, "${") orelse break;
        const close = std.mem.indexOfScalarPos(u8, dir, open, '}') orelse break;
        const name = dir[open + 2 .. close];
        dir = try std.fmt.allocPrint(a, "{s}{s}{s}", .{
            dir[0..open], lookup(sets, env, name) orelse "", dir[close + 1 ..],
        });
    }
    const abs = if (std.fs.path.isAbsolute(dir)) dir else try std.fs.path.join(a, &.{ root, dir });
    if (named == null) return .{ .ok = .{ .dir = abs, .name = pdk } };
    return .{ .ok = .{ .dir = try std.fs.path.join(a, &.{ abs, pdk }), .name = pdk } };
}

fn lookup(sets: anytype, env: anytype, name: []const u8) ?[]const u8 {
    var last: ?[]const u8 = null;
    for (sets) |s| if (std.mem.eql(u8, s.name, name)) {
        last = s.value;
    };
    if (last) |v| return v;
    for (env) |e| if (std.mem.eql(u8, e.name, name)) return e.value;
    return null;
}

/// The program word that runs check `role`: the person's step's tool, else the first of the
/// `offers` that can run the check unnamed. Only an installed program counts (`installed`): null
/// when there is none, and the store installs one. No word is assumed.
pub fn checkWord(a: Allocator, at: Where, role: Role) Allocator.Error!?[]const u8 {
    const i = role.checkIndex().?;
    const own: config.programs.Step = if (at.table) |t| t.steps[i] orelse .{} else .{};
    // A step on a host (Calibre on a CAD server) runs there: nothing to find here.
    if (own.tool.len > 0 and own.host.len > 0) return own.tool;
    if (own.tool.len > 0) return if (try installed(a, at, own.tool)) own.tool else null;
    return autoWord(a, at, role);
}

/// The program check `role` runs with when no step names one: an installed one the kit ships files
/// for, else the first installed one.
pub fn autoWord(a: Allocator, at: Where, role: Role) Allocator.Error!?[]const u8 {
    var other: ?[]const u8 = null;
    for (try offers(a, at.table, role)) |o| {
        if (!o.auto or !try installed(a, at, o.word)) continue;
        if (at.kit.name.len == 0 or try kitHas(a, at, o.word)) return o.word;
        other = other orelse o.word;
    }
    return other;
}

/// A program that can run a check.
pub const Offer = struct {
    /// Its word in a step row.
    word: []const u8,
    /// As a person reads it.
    name: []const u8,
    /// It runs the check without being picked: an open tool with the kit's own rules, or one the
    /// person added. A licensed one wants its deck, a KLayout extraction its script.
    auto: bool = true,
};

/// The programs that can run check `role`, in the order they are tried and shown: the open ones,
/// the person's own, the licensed ones.
pub fn offers(a: Allocator, t: ?*const config.Table, role: Role) Allocator.Error![]const Offer {
    assert(role.checkIndex() != null);
    var out: std.ArrayList(Offer) = .empty;
    try out.append(a, .{ .word = "klayout", .name = "KLayout", .auto = role != .pex });
    switch (role) {
        .drc, .pex => try out.append(a, .{ .word = "magic", .name = "Magic" }),
        .lvs => try out.append(a, .{ .word = "netgen", .name = "Magic + Netgen" }),
        else => {},
    }
    try out.append(a, .{ .word = "gpurify", .name = "GPurify" });
    if (t) |x| for (x.custom.items) |*c| {
        if (c.roles.has(role)) try out.append(a, .{ .word = c.name, .name = c.name });
    };
    for (&config.programs.PROGRAMS) |*p| if (p.group == .signoff and p.roles.has(role)) {
        try out.append(a, .{ .word = @tagName(p.kind), .name = p.name, .auto = false });
    };
    return out.items;
}

/// The deck GPurify carries for the kit named `kit_name` (`sky130A`); null: none.
pub fn gpurifyDeck(kit_name: []const u8) ?[]const u8 {
    const decks = [_][2][]const u8{
        .{ "sky130", "sky130" },         .{ "gf180mcu", "gf180mcu" },
        .{ "ihp-sg13g2", "ihp_sg13g2" }, .{ "asap7", "asap7" },
    };
    for (decks) |d| if (std.ascii.startsWithIgnoreCase(kit_name, d[0])) return d[1];
    return null;
}

/// Whether program `word` has rules for the kit: files the kit ships (`<kit>/libs.tech/<word>`), or
/// a deck the program carries.
pub fn kitHas(a: Allocator, at: Where, word: []const u8) Allocator.Error!bool {
    if (at.kit.name.len == 0) return false;
    if (std.mem.eql(u8, word, "gpurify")) return gpurifyDeck(at.kit.name) != null;
    const dir = try std.fs.path.join(a, &.{ at.kit.dir, "libs.tech", word });
    return platform.fs.isDir(at.io, dir);
}

/// Whether program `word` runs here: a store install or any program on `PATH` (where
/// `toolpath.apply` puts the store's installs first), or a path or ssh host of the person's
/// own program rows.
pub fn installed(a: Allocator, at: Where, word: []const u8) Allocator.Error!bool {
    assert(word.len > 0);
    const found = try foundWord(a, at, try launchOf(a, at, word));
    return !std.mem.eql(u8, found, "not found");
}

/// Where program `word` runs, resolved: a host row, a local row's path, else its name found
/// on `PATH` (the name itself when not found: the launch then fails naming it). A word that
/// names no program row runs by its name on `PATH`.
pub fn launchOf(a: Allocator, at: Where, word: []const u8) Allocator.Error!Launch {
    assert(word.len > 0);
    const l: Launch = if (at.table) |t|
        config.programs.launchTool(t, word) orelse .{ .here = word }
    else if (config.table.SimKind.parse(word)) |k| .{ .on_path = k } else .{ .here = word };
    return switch (l) {
        .on_path => |k| .{ .here = try onPath(a, at, config.programs.program(k)) },
        .here => |p| .{ .here = if (std.mem.indexOfScalar(u8, p, '/') == null)
            try onPathName(a, at, p)
        else
            p },
        .ssh => l,
    };
}

fn onPath(a: Allocator, at: Where, p: *const config.programs.Program) Allocator.Error![]const u8 {
    assert(p.binary.len > 0);
    var name = p.binary;
    if (!isOnPath(at, name)) for (p.also) |b| if (isOnPath(at, b)) {
        name = b;
        break;
    };
    return onPathName(a, at, name);
}

fn onPathName(a: Allocator, at: Where, name: []const u8) Allocator.Error![]const u8 {
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    return a.dupe(u8, platform.process.onPath(at.io, &buf, name, at.path));
}

fn isOnPath(at: Where, name: []const u8) bool {
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const r = platform.process.onPath(at.io, &buf, name, at.path);
    const slash = std.mem.indexOfScalar;
    return slash(u8, name, '/') != null or slash(u8, r, '/') != null;
}

/// Whether the program `l` can run here: a path is a file, `on <host>` for a remote one.
pub fn foundWord(a: Allocator, at: Where, l: Launch) Allocator.Error![]const u8 {
    switch (l) {
        .ssh => |s| return std.fmt.allocPrint(a, "on {s}", .{s.host}),
        .on_path => unreachable, // resolved by `launchOf`
        .here => |p| {
            const st = Io.Dir.cwd().statFile(at.io, p, .{}) catch return "not found";
            return if (st.kind == .file) "found" else "not found";
        },
    }
}

/// The program word that runs `check`: a DRC's `override` first, else `checkWord`; null when
/// that program is not installed here.
pub fn toolWord(
    a: Allocator,
    at: Where,
    check: evidence.Check,
    override: []const u8,
) Allocator.Error!?[]const u8 {
    const own = stepOf(at, check);
    const remote = own.host.len > 0 and (override.len == 0 or std.mem.eql(u8, override, own.tool));
    if (remote and own.tool.len > 0) return own.tool; // runs on the step's host
    if (override.len > 0) return if (try installed(a, at, override)) override else null;
    return checkWord(a, at, roleOf(check));
}

/// The ssh host the step of check `role` runs on; "" none.
pub fn hostOf(at: Where, role: Role) []const u8 {
    const t = at.table orelse return "";
    return if (t.steps[role.checkIndex().?]) |s| s.host else "";
}

/// `check`'s step row as the person wrote it (tool, deck, host, setup); empty fields when none.
pub fn stepOf(at: Where, check: evidence.Check) config.programs.Step {
    const t = at.table orelse return .{};
    return t.steps[roleOf(check).checkIndex().?] orelse .{};
}

/// `,"deck","args","host","setup"` of `check`'s step for a provider's request (the fields set), and
/// `"carried"`, the deck GPurify has for the kit.
pub fn stepJson(a: Allocator, at: Where, check: evidence.Check, out: *std.ArrayList(u8)) Allocator.Error!void {
    const s = stepOf(at, check);
    const fields = [_][2][]const u8{
        .{ "deck", s.deck }, .{ "args", s.args }, .{ "host", s.host }, .{ "setup", s.setup },
    };
    const carried = gpurifyDeck(at.kit.name) orelse "";
    for (fields ++ [_][2][]const u8{.{ "carried", carried }}) |f| {
        if (f[1].len == 0) continue;
        try out.print(a, ",\"{s}\":", .{f[0]});
        try out.appendSlice(a, try std.json.Stringify.valueAlloc(a, f[1], .{}));
    }
}

/// `,"programs":{<word>:{"path","host","args"}}` of a provider's request: where each layout program
/// runs (a path of the person's own, an ssh host; empty: by its name on `PATH`) and, of a program
/// that is started as a row says, its arguments per check.
pub fn programsJson(a: Allocator, at: Where, out: *std.ArrayList(u8)) Allocator.Error!void {
    assert(out.items.len > 0);
    const P = struct { path: []const u8, host: []const u8, args: std.json.ArrayHashMap([]const u8) };
    var all: std.json.ArrayHashMap(P) = .{};
    var words: std.ArrayList(struct { []const u8, []const config.programs.Template }) = .empty;
    for (&config.programs.PROGRAMS) |*p| if (p.group == .layout or p.group == .signoff) {
        try words.append(a, .{ @tagName(p.kind), p.templates });
    };
    if (at.table) |t| for (t.custom.items) |*c| try words.append(a, .{ c.name, c.templates });
    for (words.items) |w| {
        const l: ?Launch = if (at.table) |t| config.programs.launchTool(t, w[0]) else null;
        var p: P = .{ .path = "", .host = "", .args = .{} };
        if (l) |x| switch (x) {
            .here => |path| p.path = path,
            .on_path => {},
            .ssh => |s| p = .{ .path = s.path, .host = s.host, .args = .{} },
        };
        for (w[1]) |t| try p.args.map.put(a, t.role.word(), t.args);
        try all.map.put(a, w[0], p);
    }
    try out.appendSlice(a, ",\"programs\":");
    try out.appendSlice(a, try std.json.Stringify.valueAlloc(a, all, .{}));
}

/// The program-table role of `check`.
pub fn roleOf(check: evidence.Check) Role {
    return switch (check) {
        .drc => .drc,
        .erc => .erc,
        .lvs => .lvs,
        .pex => .pex,
    };
}

/// The block (directory name) under `.schemify/tools/layout` of `root` whose `<stem>.gds` was
/// written last (ties: the greater name); null when no block has one.
pub fn newestBlock(
    a: Allocator,
    io: Io,
    root: []const u8,
    stem: []const u8,
) Allocator.Error!?[]const u8 {
    assert(stem.len > 0);
    const dir = try std.fs.path.join(a, &.{ root, ".schemify/tools/layout" });
    var d = Io.Dir.cwd().openDir(io, dir, .{ .iterate = true }) catch return null;
    defer d.close(io);
    var best: ?[]const u8 = null;
    var best_t: i96 = 0;
    var it = d.iterate();
    // Bounded by the directory's entries.
    for (0..1 << 16) |_| {
        const e = (it.next(io) catch break) orelse break;
        if (e.kind != .directory) continue;
        const file = try std.fmt.allocPrint(a, "{s}/{s}.gds", .{ e.name, stem });
        const st = d.statFile(io, file, .{}) catch continue;
        const t = st.mtime.nanoseconds;
        const later = best == null or t > best_t or
            (t == best_t and std.mem.order(u8, e.name, best.?) == .gt);
        if (later) {
            best = try a.dupe(u8, e.name);
            best_t = t;
        }
    }
    return best;
}

test "the kit comes from the manifest's PDK and PDK_ROOT, expanded, relative to the project" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const A = struct { name: []const u8, value: []const u8 };
    const sets = [_]A{
        .{ .name = "PDK_ROOT", .value = "${HOME_PDKS}/ciel" },
        .{ .name = "PDK", .value = "sky130A" },
    };
    const env = [_]A{.{ .name = "HOME_PDKS", .value = "/opt/pdks" }};
    const k = (try kit(a, "/proj", &sets, &env)).ok;
    try std.testing.expectEqualStrings("/opt/pdks/ciel/sky130A", k.dir);
    try std.testing.expectEqualStrings("sky130A", k.name);
    const rel = [_]A{ .{ .name = "PDK_ROOT", .value = "pdks" }, .{ .name = "PDK", .value = "gf" } };
    try std.testing.expectEqualStrings("/proj/pdks/gf", (try kit(a, "/proj", &rel, &env)).ok.dir);
    const flat = [_]A{.{ .name = "PDK_ROOT", .value = ".schemify/pdks/asap7/58d7/root" }};
    const seven = (try kit(a, "/proj", &flat, &env)).ok;
    try std.testing.expectEqualStrings("asap7", seven.name);
    try std.testing.expectEqualStrings("/proj/.schemify/pdks/asap7/58d7/root", seven.dir);
    // The root somewhere else, its models in the store, as a kit used from its own directory.
    const models = ".schemify/pdks/asap7/local/models/corners.lib";
    const out = [_]A{
        .{ .name = "PDK_ROOT", .value = "kits/asap7" },
        .{ .name = "PDK_MODELS", .value = models },
    };
    const here = (try kit(a, "/proj", &out, &env)).ok;
    try std.testing.expectEqualStrings("asap7", here.name);
    try std.testing.expectEqualStrings("/proj/kits/asap7", here.dir);
    const bare = (try kit(a, "/proj", out[1..], &env)).ok;
    try std.testing.expectEqualStrings("/proj/.schemify/pdks/asap7/local", bare.dir);
    const none = try kit(a, "/proj", &[_]A{}, &[_]A{});
    try std.testing.expect(std.mem.startsWith(u8, none.err, "the project uses no kit"));
    const no_root = (try kit(a, "/proj", rel[1..], &env)).err;
    try std.testing.expect(std.mem.startsWith(u8, no_root, "the project names no PDK_ROOT"));
}

test "a check's program word is an installed program only, never a default" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const bin = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    const none: Where = .{ .io = t.io, .path = bin };
    for ([_]Role{ .drc, .lvs, .erc, .pex }) |role| {
        try t.expect(try checkWord(a, none, role) == null);
    }
    try t.expect(try toolWord(a, none, .drc, "klayout") == null);
    const exe = try tmp.dir.createFile(t.io, "netgen", .{ .permissions = .fromMode(0o755) });
    exe.close(t.io);
    try t.expectEqualStrings("netgen", (try checkWord(a, none, .lvs)).?);
    try t.expect(try checkWord(a, none, .drc) == null);
    try t.expectEqualStrings("netgen", (try toolWord(a, none, .lvs, "")).?);
}

test "a check goes to the installed program the kit has rules for; one's own tool counts" {
    const t = std.testing;
    var arena: std.heap.ArenaAllocator = .init(t.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const bin = try tmp.dir.realPathFileAlloc(t.io, ".", a);
    for ([_][]const u8{ "klayout", "magic", "mydrc" }) |n| {
        const exe = try tmp.dir.createFile(t.io, n, .{ .permissions = .fromMode(0o755) });
        exe.close(t.io);
    }
    try tmp.dir.createDirPath(t.io, "kit/libs.tech/magic");
    var at: Where = .{ .io = t.io, .path = bin };
    try t.expectEqualStrings("klayout", (try checkWord(a, at, .drc)).?);
    at.kit = .{ .dir = try std.fs.path.join(a, &.{ bin, "kit" }), .name = "kit" };
    try t.expectEqualStrings("magic", (try checkWord(a, at, .drc)).?);
    try t.expectEqualStrings("klayout", (try checkWord(a, at, .erc)).?); // the only one there is
    try t.expectEqualStrings("magic", (try checkWord(a, at, .pex)).?); // KLayout wants a script
    var table: config.Table = .{};
    const mine: config.programs.Custom = .{
        .name = "mydrc",
        .path = try std.fs.path.join(a, &.{ bin, "mydrc" }),
        .roles = .of(&.{.lvs}),
        .templates = &.{.{ .role = .lvs, .args = "{gds} -o {report}" }},
    };
    try table.custom.append(a, mine);
    at.table = &table;
    try t.expectEqualStrings("klayout", (try checkWord(a, at, .lvs)).?);
    try tmp.dir.deleteFile(t.io, "klayout");
    try t.expectEqualStrings("mydrc", (try checkWord(a, at, .lvs)).?);
    var out: std.ArrayList(u8) = .empty;
    try out.append(a, '{');
    try programsJson(a, at, &out);
    try t.expect(std.mem.indexOf(u8, out.items, "mydrc\",\"host\":\"\",\"args\":{\"lvs\":" ++
        "\"{gds} -o {report}\"}") != null);
    try t.expect(std.mem.indexOf(u8, out.items, "\"klayout\":{\"path\":\"\"") != null);
}
