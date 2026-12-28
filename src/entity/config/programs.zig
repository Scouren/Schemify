//! The program table: every external program Schemify starts is one row of `PROGRAMS`
//! (program_rows.zig), indexed by `SimKind`: its name, its group (the store tab it lists on), its
//! roles (what steps it can run), whether its install modes apply and why not, its probe flag, and
//! the command template of each check it runs. The person adds more as `Custom` rows in
//! `lua/tools.lua`, and picks which program runs each check as a `Step`. Every spawn site resolves
//! its program here (`launch`): the user's local path, else the program's name on `PATH`
//! (`.on_path`, which the spawn site turns into a name with `onPath` and its own probe), or the ssh
//! wrapper for a host row.
//!
//! Pure: no filesystem. Rust's `found` (the PATH probe) lives in `interactor/platform`; every
//! function here that needs it takes the probe as a parameter.
//!
//! A layout or sign-off checker on an ssh host runs with the project's absolute paths, so the
//! project must sit at the same path there. Failure: refusals are text (`customRefusal`); misuse
//! is an assert.

const std = @import("std");
const assert = std.debug.assert;

const table = @import("table.zig");
const rows = @import("program_rows.zig");

const SimKind = table.SimKind;
const Table = table.Table;

/// The program rows, one per `SimKind` (program_rows.zig).
pub const PROGRAMS = rows.PROGRAMS;

/// Which store tab a program lists on.
pub const Group = enum(u3) {
    /// Runs a netlist (the Simulators tab).
    simulator,
    /// Compiles a model or a digital half for a simulator (the Simulators tab).
    compiler,
    /// An open layout tool (the Layout tab).
    layout,
    /// A licensed sign-off checker (the Layout tab).
    signoff,
    /// A system program Schemify drives (Settings → Tools).
    system,
};

/// One step a program can run; the tag name is its word (`schemify.tool`'s `roles`).
pub const Role = enum(u4) {
    simulate,
    compile,
    view,
    drc,
    lvs,
    erc,
    pex,
    vcs,
    fetch,

    /// Every role, in bit order.
    pub const ALL = std.enums.values(Role);
    /// The checks a `Step` picks a program for, in the checks display's order.
    pub const CHECKS = [4]Role{ .drc, .erc, .lvs, .pex };

    /// Its word (`schemify.tool`'s `roles`, `schemify.step`'s first argument).
    pub fn word(r: Role) []const u8 {
        return @tagName(r);
    }

    /// The role named `w` (exact, lower case), or null.
    pub fn parse(w: []const u8) ?Role {
        return std.meta.stringToEnum(Role, w);
    }

    /// Its position in `CHECKS` (the index of `Table.steps`); null for a non-check role.
    pub fn checkIndex(r: Role) ?u2 {
        const i = std.mem.indexOfScalar(Role, &CHECKS, r) orelse return null;
        assert(CHECKS[i] == r);
        return @intCast(i);
    }
};

/// A set of `Role`s, bit `@intFromEnum(role)` per role.
pub const Roles = struct {
    bits: u16 = 0,

    /// The set of `roles`.
    pub fn of(roles: []const Role) Roles {
        var bits: u16 = 0;
        for (roles) |r| bits |= @as(u16, 1) << @backingInt(r);
        assert(@popCount(bits) <= roles.len);
        return .{ .bits = bits };
    }

    /// Whether `role` is in the set.
    pub fn has(s: Roles, role: Role) bool {
        return s.bits & (@as(u16, 1) << @backingInt(role)) != 0;
    }
};

/// One check role's argument template (`{deck}`, `{gds}`, `{cell}`, `{netlist}`, `{report}`,
/// `{reports}`, `{work}`; ` && ` runs the program again with the next part).
pub const Template = struct { role: Role, args: []const u8 };

/// What Schemify knows of one program (static rows only).
pub const Program = struct {
    kind: SimKind,
    /// The name the store and the panes show.
    name: []const u8,
    /// The program's file name on `PATH` when no row names a path.
    binary: []const u8,
    /// Other file names it installs as, tried in order when `binary` is absent (`onPath`).
    also: []const []const u8 = &.{},
    group: Group,
    roles: Roles,
    /// The flag that prints its version and exits; null: Probe checks the file exists.
    version_flag: ?[]const u8,
    /// Why the SSH card cannot apply; null: it can.
    no_ssh: ?[]const u8,
    /// Why the Download card can never apply; null: it applies where a recipe has a build.
    no_download: ?[]const u8,
    /// Per check role, the arguments after the program. Empty for the open tools.
    templates: []const Template = &.{},
};

/// A program the person added (`schemify.tool`): strings live in the caller's arena.
pub const Custom = struct {
    /// Its word (`validToolName`), unique, never a `SimKind` word.
    name: []const u8,
    /// The program's file here, or its path on `host` (empty there: its name on `PATH`).
    path: []const u8,
    /// The ssh destination it runs on, null for this machine.
    host: ?[]const u8 = null,
    /// The arguments that print its version (Probe); empty: Probe checks the file.
    probe: []const u8 = "",
    roles: Roles,
    /// Per check role it runs, its argument template.
    templates: []const Template = &.{},
};

/// Which program runs one check, and with what (`schemify.step`).
pub const Step = struct {
    /// A `SimKind` word or a `Custom` name; empty: no program (the check is off).
    tool: []const u8 = "",
    /// The rule deck the template's `{deck}` names; empty: the kit's open deck.
    deck: []const u8 = "",
    /// Arguments that replace the program's template; empty: the template.
    args: []const u8 = "",
    /// The ssh destination `[user@]host` the check runs on (Calibre on a CAD server); empty:
    /// where the program's own row says.
    host: []const u8 = "",
    /// A shell script the host sources before the program (its licence and PATH); empty: none.
    setup: []const u8 = "",
};

/// Where a program runs. `.on_path`: no row names it; the spawn site resolves the name with
/// `onPath(program(kind), probe)` (Rust resolved it inside `launch`).
pub const Launch = union(enum) {
    /// On this machine: the program's path.
    here: []const u8,
    /// On this machine, by name on `PATH`.
    on_path: SimKind,
    /// On an ssh destination: the program there (empty: its name on the host's `PATH`).
    ssh: struct { host: []const u8, path: []const u8 },
};

/// A program with a local row: what an argv built by binary name starts instead (`resolve`).
pub const Local = struct { binary: []const u8, path: []const u8 };

/// Most custom programs one tools file holds.
pub const CUSTOM_MAX = 32;

/// Program `kind`'s row.
pub fn program(kind: SimKind) *const Program {
    const p = &PROGRAMS[@backingInt(kind)];
    assert(p.kind == kind);
    return p;
}

/// Whether a `host` row may name `kind`: its program row allows SSH (Rust
/// `SimKind::takes_host`).
pub fn takesHost(kind: SimKind) bool {
    return program(kind).no_ssh == null;
}

/// The name a row-less launch runs: `binary` when `probe.found(name)`, else the first of
/// `also` found, else `binary` (whose launch then fails naming it). `probe` is any value with
/// `fn found(self, []const u8) bool` (the platform's PATH probe, a test's fake).
pub fn onPath(p: *const Program, probe: anytype) []const u8 {
    assert(p.binary.len != 0);
    if (probe.found(p.binary)) return p.binary;
    for (p.also) |b| {
        assert(b.len != 0);
        if (probe.found(b)) return b;
    }
    return p.binary;
}

/// Whether `dest` is an ssh destination a `sim` row may name: `[user@]host` with `user`
/// `[a-z_][a-z0-9._-]{0,31}` and `host` `[A-Za-z0-9][A-Za-z0-9.-]{0,252}`. No port, IPv6
/// literal or ssh option, so a valid destination never starts with `-`.
pub fn validHost(dest: []const u8) bool {
    const at = std.mem.indexOfScalar(u8, dest, '@');
    const host = if (at) |i| dest[i + 1 ..] else dest;
    const user_ok = if (at) |i| validUser(dest[0..i]) else true;
    const host_ok = host.len >= 1 and host.len <= 253 and std.ascii.isAlphanumeric(host[0]) and
        for (host) |c| {
            if (!std.ascii.isAlphanumeric(c) and c != '.' and c != '-') break false;
        } else true;
    const ok = user_ok and host_ok;
    // Provable from the grammar above: postconditions.
    assert(!ok or dest[0] != '-');
    assert(!ok or std.mem.indexOfAny(u8, dest, " \t\r\n") == null);
    return ok;
}

/// Whether `name` can name a custom program: 1 to 32 of `a–z 0–9 _ -`, starting with a
/// letter, and no built-in program's word.
pub fn validToolName(name: []const u8) bool {
    if (name.len < 1 or name.len > 32) return false;
    if (!std.ascii.isLower(name[0])) return false;
    for (name) |c| {
        if (!std.ascii.isLower(c) and !std.ascii.isDigit(c) and c != '_' and c != '-') return false;
    }
    assert(name.len <= 32);
    return SimKind.parse(name) == null;
}

/// Why `c` cannot be a custom program (text allocated in `arena`), or null: a
/// `validToolName`, a path here (on a host it may be empty), a `validHost`, at least one
/// role, a template exactly for each check role it has, no control character in any word.
pub fn customRefusal(arena: std.mem.Allocator, c: *const Custom) !?[]const u8 {
    const n = c.name;
    if (!validToolName(n)) {
        return try refuse(arena, n, "a tool name is a-z 0-9 _ -, not a built-in's");
    }
    if (c.host) |h| {
        if (!validHost(h)) return try refuse(arena, n, "`host` must be `[user@]host`");
    }
    if (c.host == null and c.path.len == 0) return try refuse(arena, n, "`path` is required");
    if (c.roles.bits == 0) return try refuse(arena, n, "name at least one role");
    for (Role.CHECKS) |r| {
        var has: usize = 0;
        for (c.templates) |t| has += @intFromBool(t.role == r);
        if (has > 1 or (has == 1) != c.roles.has(r)) {
            // tidy: allow(allocation-in-loop) the refusal returns at once: one allocation
            return try std.fmt.allocPrint(arena, "`{s}`: one `{s}` template per check role", .{
                n, r.word(),
            });
        }
    }
    for (c.templates) |t| {
        if (t.role.checkIndex() == null) {
            return try refuse(arena, n, "templates are for drc, erc, lvs, pex");
        }
    }
    var control = hasControl(c.path) or hasControl(c.probe);
    for (c.templates) |t| control = control or hasControl(t.args);
    if (control) return try refuse(arena, n, "a control character");
    assert(validToolName(n));
    return null;
}

/// Where program `kind` runs: its host row when it takes one (the first), else its local
/// row's path, else `.on_path`.
pub fn launch(t: *const Table, kind: SimKind) Launch {
    assert(t.hosts.items.len <= table.HOST_SIMS_MAX);
    if (takesHost(kind)) {
        for (t.hosts.items) |*h| {
            if (h.kind == kind) return .{ .ssh = .{ .host = h.host, .path = h.sim.path } };
        }
    }
    const s = t.sim(kind) orelse return .{ .on_path = kind };
    assert(s.path.len != 0); // a local program has a path or a name
    return .{ .here = s.path };
}

/// Where the program a step or a store pick names runs: a built-in's `launch`, or a custom
/// row's path or host; null for a word that names neither.
pub fn launchTool(t: *const Table, word: []const u8) ?Launch {
    if (SimKind.parse(word)) |kind| return launch(t, kind);
    const c = findCustom(t, word) orelse return null;
    assert(std.mem.eql(u8, c.name, word));
    if (c.host) |h| return .{ .ssh = .{ .host = h, .path = c.path } };
    return .{ .here = c.path };
}

/// The program here of `kind`, which takes no host (git, a compiler): its local row's path,
/// else `onPath(program(kind), probe)`. Asserts `!takesHost(kind)`.
pub fn here(t: *const Table, kind: SimKind, probe: anytype) []const u8 {
    assert(!takesHost(kind)); // it may run on a host: use launch
    const p = switch (launch(t, kind)) {
        .here => |p| p,
        .on_path => |k| onPath(program(k), probe),
        .ssh => unreachable, // checked above
    };
    assert(p.len != 0);
    return p;
}

/// `(binary, path)` for every program with a local row, written into `buf`; returns the
/// filled prefix (`resolve`'s table).
pub fn localPrograms(t: *const Table, buf: *[SimKind.COUNT]Local) []const Local {
    var n: usize = 0;
    for (SimKind.ALL) |k| {
        const s = t.sim(k) orelse continue;
        buf[n] = .{ .binary = program(k).binary, .path = s.path };
        n += 1;
    }
    assert(n <= SimKind.COUNT);
    return buf[0..n];
}

/// Replaces `words[0]` by its local program when it names one of `locals`' binaries
/// (`localPrograms`); leaves any other argv alone. Returns whether it replaced.
pub fn resolve(words: [][]const u8, locals: []const Local) bool {
    if (words.len == 0) return false;
    assert(locals.len <= SimKind.COUNT);
    for (locals) |p| {
        if (!std.mem.eql(u8, p.binary, words[0])) continue;
        words[0] = p.path;
        assert(words[0].len != 0); // a local row has a path
        return true;
    }
    return false;
}

// ---- private ----

/// `` `name`: why `` in `arena`.
fn refuse(arena: std.mem.Allocator, name: []const u8, why: []const u8) ![]const u8 {
    assert(why.len != 0);
    const text = try std.fmt.allocPrint(arena, "`{s}`: {s}", .{ name, why });
    assert(text.len == name.len + why.len + 4);
    return text;
}

/// The custom row named `word`, if any.
fn findCustom(t: *const Table, word: []const u8) ?*const Custom {
    assert(t.custom.items.len <= CUSTOM_MAX);
    for (t.custom.items) |*c| {
        if (std.mem.eql(u8, c.name, word)) return c;
    }
    return null;
}

/// Whether `user` matches `[a-z_][a-z0-9._-]{0,31}`.
fn validUser(user: []const u8) bool {
    if (user.len < 1 or user.len > 32) return false;
    if (!std.ascii.isLower(user[0]) and user[0] != '_') return false;
    for (user) |c| {
        const ok = std.ascii.isLower(c) or std.ascii.isDigit(c) or
            c == '.' or c == '_' or c == '-';
        if (!ok) return false;
    }
    assert(user.len >= 1);
    return true;
}

/// Rust `str::contains(char::is_control)` on UTF-8: U+0000–U+001F, U+007F, U+0080–U+009F
/// (`C2 80`–`C2 9F`).
fn hasControl(s: []const u8) bool {
    for (s, 0..) |b, i| {
        if (b < 0x20 or b == 0x7f) return true;
        if (b == 0xc2 and i + 1 < s.len and s[i + 1] >= 0x80 and s[i + 1] <= 0x9f) return true;
    }
    return false;
}
