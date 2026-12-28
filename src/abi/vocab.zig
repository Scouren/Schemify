//! The ABI's closed vocabularies: wire name or number -> enum, and back. Every enum is fixed per
//! ABI version and only grows by appending. Parsing never fails loudly: an unknown name is `null`,
//! which callers turn into `E_PARSE`.

const std = @import("std");
const assert = std.debug.assert;
const text = @import("text.zig");

/// Error codes. Imports return them negated; the numbers are wire values.
pub const Code = enum(u8) {
    denied = 1,
    gone,
    space,
    table,
    column,
    range,
    parse,
    fuel,
    version,
    trap,
    module,

    const wire = [_][]const u8{
        "E_DENIED", "E_GONE", "E_SPACE",   "E_TABLE", "E_COLUMN", "E_RANGE",
        "E_PARSE",  "E_FUEL", "E_VERSION", "E_TRAP",  "E_MODULE",
    };
    const debug = [_][]const u8{
        "Denied", "Gone", "Space",   "Table", "Column", "Range",
        "Parse",  "Fuel", "Version", "Trap",  "Module",
    };

    /// The wire name (`E_PARSE`).
    pub fn wireName(c: Code) []const u8 {
        const name = wire[@backingInt(c) - 1];
        assert(name.len > 2);
        assert(std.mem.startsWith(u8, name, "E_"));
        return name;
    }

    /// The Rust `Debug` spelling (`Parse`) that fault texts use.
    pub fn debugName(c: Code) []const u8 {
        const name = debug[@backingInt(c) - 1];
        assert(name.len > 0);
        assert(std.ascii.isUpper(name[0]));
        return name;
    }

    /// The code with numeric value `raw`; null outside 1..=11.
    pub fn fromRaw(raw: u32) ?Code {
        if (raw == 0 or raw > wire.len) return null;
        const c: Code = @fromBackingInt(@intCast(raw));
        assert(@backingInt(c) == raw);
        return c;
    }

    /// Parses the exact wire name; null for anything else (another case included).
    pub fn fromName(s: []const u8) ?Code {
        for (wire, 1..) |name, i| {
            if (std.mem.eql(u8, name, s)) return @fromBackingInt(@intCast(i));
        }
        return null;
    }

    /// The negated value an import returns (always < 0).
    pub fn neg(c: Code) i32 {
        const ret = -@as(i32, @backingInt(c));
        assert(ret < 0);
        assert(ret >= -@as(i32, wire.len));
        return ret;
    }

    /// Decodes an import's return: non-negative is a value; negative is its code, and
    /// `Range` for a negative value that is no code.
    pub fn check(ret: i32) Error!u32 {
        if (ret >= 0) return @intCast(ret);
        const c = fromRaw(@abs(ret)) orelse return error.Range;
        assert(c.neg() == ret);
        return errorOf(c);
    }
};

/// The codes as a Zig error set, in `Code` order.
pub const Error = error{
    Denied,
    Gone,
    Space,
    Table,
    Column,
    Range,
    Parse,
    Fuel,
    Version,
    Trap,
    Module,
};

const errors = [_]Error{
    error.Denied, error.Gone, error.Space,   error.Table, error.Column, error.Range,
    error.Parse,  error.Fuel, error.Version, error.Trap,  error.Module,
};

/// The code of an error.
pub fn codeOf(e: Error) Code {
    for (errors, 1..) |candidate, i| {
        if (candidate == e) return @fromBackingInt(@intCast(i));
    }
    unreachable;
}

/// The error of a code.
pub fn errorOf(c: Code) Error {
    const e = errors[@backingInt(c) - 1];
    assert(codeOf(e) == c);
    return e;
}

/// Capabilities a user grants at install. The discriminant is the grant bit.
pub const Cap = enum(u8) {
    read_project,
    write_project,
    spawn,
    network,
    clipboard,
    read,
    commands,

    /// The wire name (`read_project`, `spawn`, `read`).
    pub fn wireName(c: Cap) []const u8 {
        return @tagName(c);
    }

    /// Parses an exact wire name.
    pub fn fromName(s: []const u8) ?Cap {
        return std.meta.stringToEnum(Cap, s);
    }
};

/// One parsed grant: the capability and its argument (a slice of the grant text).
pub const Grant = struct { cap: Cap, arg: []const u8 };

/// Longest environment variable name a `read:` grant may carry.
const env_name_bytes_max = 64;

/// Parses one manifest grant (`read_project`, `spawn:ngspice`, `read:PDK_ROOT`); null for an
/// unknown capability, a malformed argument, or an argument on a capability that takes none.
pub fn parseGrant(grant: []const u8) ?Grant {
    const colon = std.mem.indexOfScalar(u8, grant, ':');
    const name = if (colon) |i| grant[0..i] else grant;
    const arg = if (colon) |i| grant[i + 1 ..] else "";
    const cap = Cap.fromName(name) orelse return null;
    const ok = switch (cap) {
        .spawn => arg.len > 0 and std.mem.indexOfAny(u8, arg, "/\\") == null and text.isBare(arg),
        .read => envName(arg),
        else => arg.len == 0 and colon == null,
    };
    if (!ok) return null;
    assert(std.mem.endsWith(u8, grant, arg));
    assert(cap != .spawn or arg.len > 0);
    return .{ .cap = cap, .arg = arg };
}

/// Whether `name` can follow `read:`: `[A-Z_][A-Z0-9_]*`, 1..=64 bytes.
pub fn envName(name: []const u8) bool {
    if (name.len == 0 or name.len > env_name_bytes_max) return false;
    if (!(std.ascii.isUpper(name[0]) or name[0] == '_')) return false;
    for (name[1..]) |b| {
        if (!(std.ascii.isUpper(b) or std.ascii.isDigit(b) or b == '_')) return false;
    }
    assert(text.isBare(name));
    return true;
}

/// Contribution kinds.
pub const Kind = enum(u8) {
    ui,
    commands,
    keymap,
    annotations,
    functions,
    dialects,
    runners,
    checks,
    constraint_types,
    options,
    /// The package's marketplace tab: `node`, `style` and `slot` records (docs/plugins/tabs.md).
    tab,

    /// Number of kinds.
    pub const count = @typeInfo(Kind).@"enum".field_names.len;
    /// The kinds the pinned public SDKs name. `tab` comes with their next release; until then a
    /// module writes `contribute tab` as text.
    pub const sdk_count = count - 1;

    /// The wire name.
    pub fn wireName(k: Kind) []const u8 {
        return @tagName(k);
    }

    /// Parses an exact wire name.
    pub fn fromName(s: []const u8) ?Kind {
        return std.meta.stringToEnum(Kind, s);
    }

    /// Top-level record words legal in a contribution of this kind.
    pub fn words(k: Kind) []const []const u8 {
        return switch (k) {
            .ui => &.{ "node", "style", "remove", "set", "color", "size", "pane" },
            .commands => &.{"command"},
            .keymap => &.{"key"},
            .annotations => &.{"mark"},
            .functions => &.{"function"},
            .dialects => &.{"dialect"},
            .runners => &.{"runner"},
            .checks => &.{"check"},
            .constraint_types => &.{"constraint"},
            .options => &.{"option"},
            .tab => &.{ "node", "style", "slot" },
        };
    }

    /// Whether the kind carries a scope (`contribute annotations <scope>`).
    pub fn scoped(k: Kind) bool {
        return k == .annotations;
    }
};

comptime {
    assert(Kind.count == 11);
    assert(Kind.sdk_count == 10);
    for (0..Kind.count) |i| assert(Kind.words(@fromBackingInt(@intCast(i))).len > 0);
}

/// Log levels; the `log` import takes the discriminant.
pub const Level = enum(u8) {
    @"error",
    warn,
    info,
    debug,

    /// The wire name.
    pub fn wireName(l: Level) []const u8 {
        return @tagName(l);
    }

    /// Parses an exact wire name.
    pub fn fromName(s: []const u8) ?Level {
        return std.meta.stringToEnum(Level, s);
    }

    /// The level with discriminant `raw`; null past `debug`.
    pub fn fromRaw(raw: u32) ?Level {
        if (raw > @backingInt(Level.debug)) return null;
        return @fromBackingInt(@intCast(raw));
    }
};

/// Edit transaction modes.
pub const EditMode = enum(u8) {
    commit,
    stage,

    /// The wire name.
    pub fn wireName(m: EditMode) []const u8 {
        return @tagName(m);
    }

    /// Parses an exact wire name.
    pub fn fromName(s: []const u8) ?EditMode {
        return std.meta.stringToEnum(EditMode, s);
    }
};

const testing = std.testing;

test "codes round trip by value and name" {
    for (1..12) |i| {
        const c = Code.fromRaw(@intCast(i)).?;
        try testing.expectEqual(i, @backingInt(c));
        try testing.expectEqual(c, Code.fromName(c.wireName()).?);
        try testing.expectError(errorOf(c), Code.check(c.neg()));
        try testing.expect(c.neg() < 0);
        try testing.expectEqual(c, codeOf(errorOf(c)));
    }
    try testing.expectEqualStrings("E_PARSE", Code.parse.wireName());
    try testing.expectEqualStrings("Parse", Code.parse.debugName());
    try testing.expectEqual(null, Code.fromRaw(0));
    try testing.expectEqual(null, Code.fromRaw(12));
    try testing.expectEqual(null, Code.fromName("e_parse"));
    try testing.expectEqual(0, try Code.check(0));
    try testing.expectEqual(std.math.maxInt(i32), try Code.check(std.math.maxInt(i32)));
    try testing.expectError(error.Range, Code.check(std.math.minInt(i32)));
    try testing.expectError(error.Range, Code.check(-99));
}

test "grants parse exact forms only" {
    try testing.expectEqual(Cap.read_project, parseGrant("read_project").?.cap);
    try testing.expectEqualStrings("ngspice", parseGrant("spawn:ngspice").?.arg);
    const bad = [_][]const u8{
        "spawn",         "spawn:",     "spawn:/bin/sh", "spawn:a\\b",    "spawn:a b",
        "network:x",     "net",        "",              "read",          "read:",
        "read:pdk_root", "read:1PDK",  "read:PDK/ROOT", "read:PDK-ROOT", "read_project:X",
        "read_project:", "commands:x",
    };
    for (bad) |g| try testing.expectEqual(null, parseGrant(g));
    const env = parseGrant("read:PDK_ROOT").?;
    try testing.expectEqual(Cap.read, env.cap);
    try testing.expectEqualStrings("PDK_ROOT", env.arg);
    try testing.expectEqualStrings("_X9", parseGrant("read:_X9").?.arg);
    try testing.expectEqual(Cap.commands, parseGrant("commands").?.cap);
    try testing.expect(envName(&@as([64]u8, @splat('A'))));
    try testing.expect(!envName(&@as([65]u8, @splat('A'))));
}

test "named enums are dense and round trip" {
    for (0..Kind.count) |i| {
        const k: Kind = @fromBackingInt(@intCast(i));
        try testing.expectEqual(k, Kind.fromName(k.wireName()).?);
        try testing.expectEqual(k == .annotations, k.scoped());
    }
    for (0..4) |i| {
        const l = Level.fromRaw(@intCast(i)).?;
        try testing.expectEqual(l, Level.fromName(l.wireName()).?);
    }
    try testing.expectEqual(null, Level.fromRaw(4));
    try testing.expectEqual(null, Kind.fromName("nope"));
    try testing.expectEqual(null, Kind.fromName("UI"));
    try testing.expectEqual(EditMode.stage, EditMode.fromName("stage").?);
    try testing.expectEqual(null, EditMode.fromName("Stage"));
    try testing.expectEqual(null, Code.fromName("E_NOPE"));
}
