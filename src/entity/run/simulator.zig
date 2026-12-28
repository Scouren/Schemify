//! A simulator's run description and the reader of a simulator wrapper's `simulator.records` (read
//! without running Python). Bytes in, one row or the refusal `simulator.records:{line}: {why}` out;
//! the row's texts live in the caller's arena. No I/O.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
/// The values of a line (`results_read.split`).
pub const values = @import("results_read.zig").split;

/// Which `entity/wave` reader reads the raw files.
pub const RawFormat = enum(u8) { spice3, hspice_ascii };
/// How a Verilog-A leaf is built.
pub const VerilogA = enum(u2) { none, hdl, osdi };
/// How a Verilog leaf is built.
pub const Verilog = enum(u2) { none, native, d_cosim };
/// Declared capabilities.
pub const Flags = bitpack struct(u8) {
    control: bool = false,
    subckt_params: bool = false,
    xspice: bool = false,
    keeps_names: bool = false,
    case_sensitive: bool = false,
    remote: bool = false,
    _: u2 = 0,
};

/// One simulator's run description.
pub const SimDesc = struct {
    name: []const u8,
    /// SPRack dialect word, or the `.spgrammar` path (absolute after install).
    grammar: []const u8,
    format_words: []const []const u8 = &.{},
    code_words: []const []const u8 = &.{},
    program: []const u8,
    /// Template: `{netlist}` `{raw}` `{dir}`.
    args: []const []const u8,
    env: []const [2][]const u8 = &.{},
    raw: []const []const u8,
    raw_format: RawFormat = .spice3,
    /// Lines added before `.end` after the deck step.
    post: []const []const u8 = &.{},
    /// `@{dev}[{param}]` or empty (op() refused with X006).
    op_vector: []const u8 = "",
    /// `.option seed={n}` or empty.
    seed: []const u8 = "",
    version_arg: []const u8 = "--version",
    veriloga: VerilogA = .none,
    verilog: Verilog = .none,
    flags: Flags = .{},
};

/// The row, or the refusal text.
pub const Read = union(enum) { ok: SimDesc, err: []const u8 };

const Key = enum {
    name,
    grammar,
    format_words,
    code_words,
    veriloga,
    verilog,
    features,
    case,
    keeps_names,
    op_vector,
    seed,
    program,
    args,
    env,
    raw,
    raw_format,
    post,
    remote,
    version,
};

/// Reads `simulator.records` text; `taken` lists names already used (built-ins, other wrappers).
/// Validation (3): unknown record, required field missing or repeated, name collision, a `program`
/// with `/`, an unknown placeholder, counts past the limits.
pub fn read(a: Allocator, src: []const u8, taken: []const []const u8) Allocator.Error!Read {
    var it = std.mem.splitScalar(u8, src, '\n');
    if (!std.mem.eql(
        u8,
        std.mem.trimEnd(u8, it.first(), "\r"),
        "schemify 1 simulator",
    )) return bad(a, 1, "not a simulator file");
    var d: SimDesc = .{ .name = "", .grammar = "", .program = "", .args = &.{}, .raw = &.{} };
    var seen = std.EnumSet(Key).empty;
    var env: std.ArrayList([2][]const u8) = .empty;
    var post: std.ArrayList([]const u8) = .empty;
    var n: usize = 1;
    while (it.next()) |raw_line| {
        n += 1;
        const l = std.mem.trimEnd(u8, raw_line, "\r");
        if (std.mem.trim(u8, l, " \t").len == 0 or l[0] == '#') continue;
        const t = std.mem.trimStart(u8, l, " \t");
        if (t[0] == '|') {
            if (!seen.contains(.post)) return bad(a, n, "a `|` line outside `post`");
            if (post.items.len >= 16) return bad(a, n, "more than 16 `post` lines");
            try post.append(a, std.mem.trimStart(u8, t[1..], " "));
            continue;
        }
        const v = try values(a, t) orelse return bad(a, n, "malformed value");
        const key = std.meta.stringToEnum(Key, v[0]) orelse return bad(
            a,
            n,
            try std.fmt.allocPrint(a, "unknown record `{s}`", .{v[0]}),
        );
        if (seen.contains(key) and key != .env) return bad(
            a,
            n,
            try std.fmt.allocPrint(a, "`{s}` repeated", .{v[0]}),
        );
        seen.insert(key);
        if (try field(a, &d, key, v[1..], &env)) |why| return bad(a, n, why);
    }
    for ([_]Key{ .name, .grammar, .program, .args, .raw, .raw_format }) |k| if (!seen.contains(k))
        return bad(a, 1, try std.fmt.allocPrint(a, "`{t}` missing", .{k}));
    for (taken) |x| if (std.mem.eql(u8, x, d.name)) return bad(
        a,
        2,
        try std.fmt.allocPrint(a, "name `{s}` is taken", .{d.name}),
    );
    if (d.format_words.len == 0) d.format_words = try defaultWords(a, d.name);
    if (d.code_words.len == 0) d.code_words = try defaultWords(a, d.name);
    d.env = env.items;
    d.post = post.items;
    assert(d.name.len > 0);
    assert(d.args.len > 0);
    return .{ .ok = d };
}

fn defaultWords(a: Allocator, name: []const u8) Allocator.Error![]const []const u8 {
    assert(name.len > 0);
    assert(name.len <= 32);
    const w = try a.alloc([]const u8, 2);
    w[0] = name;
    w[1] = "spice";
    return w;
}

fn field(
    a: Allocator,
    d: *SimDesc,
    key: Key,
    v: []const []const u8,
    env: *std.ArrayList([2][]const u8),
) Allocator.Error!?[]const u8 {
    assert(key != .post or v.len < 1 << 20);
    assert(v.len < 1 << 20);
    const one = v.len == 1;
    switch (key) {
        .name => {
            if (!one or !isName(v[0])) return "`name` is one word [a-z][a-z0-9_-]{0,31}";
            d.name = v[0];
        },
        .grammar => {
            const outside = std.mem.indexOf(u8, v[0], "..") != null or
                (v[0].len > 0 and v[0][0] == '/');
            if (!one or outside) return "`grammar` is a path inside the package";
            d.grammar = v[0];
        },
        .format_words, .code_words => {
            if (v.len < 1 or v.len > 8) return "1 to 8 words";
            if (key == .format_words) d.format_words = v else d.code_words = v;
        },
        .veriloga, .verilog, .features, .case => return choice(d, key, v),
        .keeps_names, .remote, .raw_format => return choice(d, key, v),
        .op_vector, .seed, .version => {
            if (!one) return "one value";
            const slot = switch (key) {
                .op_vector => &d.op_vector,
                .seed => &d.seed,
                else => &d.version_arg,
            };
            slot.* = v[0];
        },
        .program => {
            if (!one or std.mem.indexOfAny(
                u8,
                v[0],
                "/\\",
            ) != null) return "`program` is a word looked up on PATH";
            d.program = v[0];
        },
        .args => {
            if (v.len > 64) return "more than 64 arguments";
            for (v) |x| if (!placeholdersOk(x)) return try std.fmt.allocPrint(
                a,
                "unknown placeholder in `{s}` ({{netlist}} {{raw}} {{dir}})",
                .{x},
            );
            d.args = v;
        },
        .env => {
            if (v.len != 2) return "expected `env <KEY> <value>`";
            if (env.items.len >= 16) return "more than 16 `env` records";
            try env.append(a, .{ v[0], v[1] });
        },
        .raw => {
            if (v.len < 1 or v.len > 8) return "1 to 8 raw files";
            d.raw = v;
        },
        .post => if (v.len != 0) return "`post` takes `|` lines",
    }
    return null;
}

/// The enum and flag records of `field`.
fn choice(d: *SimDesc, key: Key, v: []const []const u8) ?[]const u8 {
    assert(v.len < 1 << 20);
    const one = v.len == 1;
    switch (key) {
        .veriloga => d.veriloga = (if (one) std.meta.stringToEnum(
            VerilogA,
            v[0],
        ) else null) orelse return "expected none|hdl|osdi",
        .verilog => d.verilog = (if (one) std.meta.stringToEnum(
            Verilog,
            v[0],
        ) else null) orelse return "expected none|native|d_cosim",
        .features => for (v) |w| {
            if (std.mem.eql(u8, w, "control")) d.flags.control = true else if (std.mem.eql(
                u8,
                w,
                "subckt_params",
            )) d.flags.subckt_params = true else if (std.mem.eql(
                u8,
                w,
                "xspice",
            )) d.flags.xspice = true else return "features: control subckt_params xspice";
        },
        .case => d.flags.case_sensitive = (yesNo(
            v,
            "sensitive",
            "insensitive",
        )) orelse return "expected insensitive|sensitive",
        .keeps_names => d.flags.keeps_names = (yesNo(
            v,
            "yes",
            "no",
        )) orelse return "expected yes|no",
        .remote => d.flags.remote = (yesNo(v, "yes", "no")) orelse return "expected yes|no",
        .raw_format => d.raw_format = if (one and std.mem.eql(
            u8,
            v[0],
            "spice3",
        )) .spice3 else if (one and std.mem.eql(
            u8,
            v[0],
            "hspice-ascii",
        )) .hspice_ascii else return "expected spice3|hspice-ascii",
        else => unreachable,
    }
    assert(key != .name);
    return null;
}

fn yesNo(v: []const []const u8, yes: []const u8, no: []const u8) ?bool {
    assert(yes.len > 0);
    assert(no.len > 0);
    if (v.len != 1) return null;
    if (std.mem.eql(u8, v[0], yes)) return true;
    if (std.mem.eql(u8, v[0], no)) return false;
    return null;
}

fn isName(w: []const u8) bool {
    assert(w.len < 1 << 32);
    comptime assert('a' < 'z');
    if (w.len == 0 or w.len > 32 or !std.ascii.isLower(w[0])) return false;
    for (w) |c| {
        const ok = std.ascii.isLower(c) or std.ascii.isDigit(c) or c == '_' or c == '-';
        if (!ok) return false;
    }
    return true;
}

fn placeholdersOk(x: []const u8) bool {
    assert(x.len < 1 << 32);
    assert(std.mem.indexOfScalar(u8, x, '\n') == null);
    var rest = x;
    // Bounded by `x`: each pass moves past one `}`.
    while (std.mem.indexOfScalar(u8, rest, '{')) |i| {
        const end = std.mem.indexOfScalarPos(u8, rest, i, '}') orelse return false;
        const p = rest[i + 1 .. end];
        if (!(std.mem.eql(
            u8,
            p,
            "netlist",
        ) or std.mem.eql(u8, p, "raw") or std.mem.eql(u8, p, "dir"))) return false;
        rest = rest[end + 1 ..];
    }
    return true;
}

fn bad(a: Allocator, line: usize, why: []const u8) Allocator.Error!Read {
    assert(line >= 1);
    assert(why.len > 0);
    return .{ .err = try std.fmt.allocPrint(a, "simulator.records:{d}: {s}", .{ line, why }) };
}

const espice =
    \\schemify 1 simulator
    \\name espice
    \\grammar grammar/espice.spgrammar
    \\format_words espice spice
    \\code_words espice spice
    \\veriloga hdl
    \\verilog native
    \\features control subckt_params
    \\case insensitive
    \\keeps_names yes
    \\op_vector "@{dev}[{param}]"
    \\seed ".option seed={n}"
    \\program espice
    \\args -b --tokenizer=ngspice -r {raw} {netlist}
    \\raw out.raw
    \\raw_format spice3
    \\remote yes
    \\version --version
    \\
;

test "the espice wrapper declaration reads" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const d = (try read(arena.allocator(), espice, &.{"ngspice"})).ok;
    try std.testing.expectEqualStrings("espice", d.name);
    try std.testing.expectEqual(VerilogA.hdl, d.veriloga);
    try std.testing.expect(d.flags.keeps_names and d.flags.control and d.flags.remote);
    try std.testing.expectEqualStrings("@{dev}[{param}]", d.op_vector);
    try std.testing.expectEqual(@as(usize, 5), d.args.len);
}

test "wrapper declarations are refused with their line" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_][2][]const u8{
        .{ "schemify 1 simulator\nname x\nfoo 1\n", "simulator.records:3: unknown record `foo`" },
        .{
            "schemify 1 simulator\nname ngspice\ngrammar g\nprogram p\nargs {netlist}\n" ++
                "raw out.raw\nraw_format spice3\n",
            "simulator.records:2: name `ngspice` is taken",
        },
        .{
            "schemify 1 simulator\nname x\nprogram /bin/x\n",
            "simulator.records:3: `program` is a word looked up on PATH",
        },
        .{
            "schemify 1 simulator\nname x\nargs {deck}\n",
            "simulator.records:3: unknown placeholder in `{deck}` ({netlist} {raw} {dir})",
        },
        .{ "schemify 1 simulator\nname x\nname y\n", "simulator.records:3: `name` repeated" },
        .{ "schemify 1 simulator\nname x\n", "simulator.records:1: `grammar` missing" },
    };
    for (cases) |c| try std.testing.expectEqualStrings(
        c[1],
        (try read(a, c[0], &.{"ngspice"})).err,
    );
}
