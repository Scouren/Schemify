//! A package's `programs.records`: the programs it offers (simulators, compilers, layout tools),
//! what the store says of each, how it runs, and one line per platform that says how it gets
//! there: an official archive, a single file, a build of the official source with a script of
//! the package, a Python or conda environment from a lock file, or the vendor's page.
//!
//!     schemify 1 programs
//!
//!     program ngspice
//!       title ngspice
//!       group simulator
//!       ...
//!       build linux any <https url> <sha256> script build/ngspice.sh needs cc make
//!       page macos any https://formulae.brew.sh/formula/ngspice
//!
//! A simulator's run words are those of `simulator.records` (`run_entity.simulator`), so a tool
//! that speaks a dialect the netlist engine writes needs no code of its own.
//!
//! Text from a package is untrusted: one malformed line refuses the whole file, naming it, and a
//! name someone else owns (`taken`) is refused. Pure; rows are read whole by the store, so AoS,
//! at most `ROWS_MAX`. Texts are in the caller's arena. Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const run = @import("../run/run.zig");
const store = @import("store.zig");

const simulator = run.simulator;
const eql = std.mem.eql;

/// Line 1 of the file.
pub const HEADER = "schemify 1 programs";
/// The programs the app and its Racks own: no other package offers one of these names.
pub const OURS = [_][]const u8{
    "ngspice", "espice",  "xyce",     "ltspice", "spectre", "hspice", "vacask",
    "openvaf", "vera",    "iverilog", "klayout", "magic",   "netgen", "calibre",
    "gpurify", "git",     "interop",  "pegasus", "assura",  "icv",    "ciel",
    "python",  "python3",
};
/// Longest file read.
pub const TEXT_MAX: usize = 256 << 10;
/// Most programs one package offers.
pub const ROWS_MAX = 32;
/// Most platform lines of one program.
pub const WAYS_MAX = 12;
/// Longest text of one attribute.
const VALUE_MAX = 2048;

/// The heading a program is listed under.
pub const Group = enum { simulator, compiler, layout, signoff };
/// The systems a platform line names.
pub const Os = enum { linux, macos, windows };
/// The architectures; `any` is the line of every one that has none of its own.
pub const Arch = enum { any, x86_64, aarch64 };

/// How a program gets onto this computer.
pub const Method = enum {
    /// Download the archive, check it, unpack it.
    archive,
    /// Download one runnable file (an AppImage), check it, make it runnable.
    file,
    /// Download the source, check it, run the package's build script on it.
    build,
    /// A Python environment made from the package's lock file (every package with its hash).
    pip,
    /// A conda-forge environment made from the package's lock file (every file with its hash):
    /// a program whose maker has no build that runs everywhere, with the libraries it needs.
    conda,
    /// Open the vendor's page; the person installs it.
    page,

    /// Whether a lock file of the package says what is downloaded, not an address of the line.
    pub fn locked(m: Method) bool {
        return m == .pip or m == .conda;
    }

    /// Where the files a lock file lists come from, as a person reads it; null: the line's address.
    pub fn index(m: Method) ?[]const u8 {
        return switch (m) {
            .pip => "the Python package index",
            .conda => "conda-forge",
            .archive, .file, .build, .page => null,
        };
    }
};

/// One platform line.
pub const Way = struct {
    method: Method,
    os: Os,
    arch: Arch,
    /// What is downloaded, or the page. Empty with a lock file.
    url: []const u8 = "",
    /// Its sha256, 64 lower-case hex digits; empty for `page` and with a lock file.
    sha256: []const u8 = "",
    /// Its size, 0 unknown.
    bytes: u64 = 0,
    /// Where the programs are inside the archive (`.` its top); a build and an environment put
    /// them in `bin`.
    bin: []const u8 = "bin",
    /// The build script, or the lock file: a file of the package.
    script: []const u8 = "",
    /// Programs a build needs on PATH.
    needs: []const []const u8 = &.{},
    /// More programs of a `conda` environment that belong on PATH beside the one it is for.
    with: []const []const u8 = &.{},

    /// The site it comes from ("" this computer: a package author's own trial).
    pub fn site(w: *const Way) []const u8 {
        if (w.method.index()) |name| return name;
        const at = std.mem.indexOf(u8, w.url, "://") orelse return "";
        const rest = w.url[at + 3 ..];
        return rest[0 .. std.mem.indexOfScalar(u8, rest, '/') orelse rest.len];
    }
};

/// One program.
pub const Row = struct {
    /// Its word (`schemify.sim("<id>")`, `core.program.install.<id>`).
    id: []const u8,
    title: []const u8,
    group: Group,
    summary: []const u8 = "",
    about: []const u8 = "",
    /// `maker · licence`.
    publisher: []const u8 = "",
    /// The licence as the install dialog states it.
    license: []const u8 = "",
    /// The tile icon's colour, `0xrrggbb`.
    color: u32 = 0x4a5568,
    chips: []const []const u8 = &.{},
    analyses: []const []const u8 = &.{},
    /// The vendor's page.
    home: []const u8 = "",
    /// The version the platform lines pin.
    release: []const u8 = "",
    /// The program's file name on PATH, and others it goes by.
    program: []const u8,
    also: []const []const u8 = &.{},
    /// The flag that prints its version; empty: none.
    probe: []const u8 = "",
    /// Why it cannot run over ssh; empty: it can.
    here: []const u8 = "",
    /// Why it is never downloaded; empty: where a line has a file.
    bring: []const u8 = "",
    /// What the install dialog adds (`needs libklu from your system`).
    note: []const u8 = "",
    /// How a simulator runs; null for any other program.
    sim: ?simulator.SimDesc = null,
    ways: []const Way = &.{},

    /// The line of a platform: the architecture's own, else `any`'s.
    pub fn way(r: *const Row, os: []const u8, arch: []const u8) ?*const Way {
        // One that installs is taken before the maker's page beside it.
        for ([_]bool{ false, true }) |page| {
            var best: ?*const Way = null;
            for (r.ways) |*x| {
                if (!eql(u8, @tagName(x.os), os) or (x.method == .page) != page) continue;
                if (eql(u8, @tagName(x.arch), arch)) return x;
                if (x.arch == .any) best = x;
            }
            if (best) |x| return x;
        }
        return null;
    }
};

/// The rows, or the refusal `programs.records:<line>: <why>`.
pub const Read = union(enum) { ok: []const Row, err: []const u8 };

/// Reads `src`. `taken`: the names a package may not use (what the app and its Racks own).
pub fn read(a: Allocator, src: []const u8, taken: []const []const u8) Allocator.Error!Read {
    var r: Reader = .{ .a = a, .it = std.mem.splitScalar(u8, src, '\n') };
    const rows = all(&r, src, taken) catch |e| switch (e) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Refused => {
            assert(r.why.len > 0);
            return .{ .err = r.why };
        },
    };
    assert(rows.len <= ROWS_MAX);
    return .{ .ok = rows };
}

/// Whether `id` can name a program.
pub fn validId(id: []const u8) bool {
    if (id.len == 0 or id.len > 32 or !std.ascii.isLower(id[0])) return false;
    for (id) |c| {
        if (!std.ascii.isLower(c) and !std.ascii.isDigit(c) and c != '_' and c != '-') return false;
    }
    return true;
}

/// Whether `p` is a path inside a package or an archive: relative, `/` between parts, none of
/// them empty, `..` or hidden behind a drive or a backslash. `.` alone is the top (`top`).
pub fn inside(p: []const u8, top: bool) bool {
    if (top and eql(u8, p, ".")) return true;
    if (p.len == 0 or p.len > 256) return false;
    if (std.mem.indexOfAny(u8, p, "\\:") != null) return false;
    for (p) |c| if (c < 0x20 or c == 0x7f) return false;
    var it = std.mem.splitScalar(u8, p, '/');
    while (it.next()) |part| {
        if (part.len == 0 or eql(u8, part, ".") or eql(u8, part, "..")) return false;
        if (part[0] == '-') return false; // never an option of the program it is given to
    }
    return true;
}

// ---- private ----

const Error = Allocator.Error || error{Refused};

const Reader = struct {
    a: Allocator,
    it: std.mem.SplitIterator(u8, .scalar),
    /// The number of the line read last.
    n: usize = 0,
    /// A line read and not used: a record ends at one that starts in column 0.
    held: ?[]const u8 = null,
    /// Why the file is refused.
    why: []const u8 = "",

    fn next(r: *Reader) ?[]const u8 {
        if (r.held) |l| {
            r.held = null;
            return l;
        }
        var n = r.n;
        defer r.n = n;
        while (r.it.next()) |raw| {
            n += 1;
            const l = std.mem.trimEnd(u8, raw, "\r");
            const t = std.mem.trim(u8, l, " \t");
            if (t.len > 0 and t[0] != '#') return l;
        }
        return null;
    }

    /// The next indented line of the record, as written; null at its end.
    fn attr(r: *Reader) ?[]const u8 {
        const l = r.next() orelse return null;
        if (std.ascii.isWhitespace(l[0])) return l;
        r.held = l;
        return null;
    }

    fn refuse(r: *Reader, line: usize, comptime fmt: []const u8, args: anytype) Error {
        assert(r.why.len == 0);
        r.why = try std.fmt.allocPrint(r.a, "programs.records:{d}: " ++ fmt, .{line} ++ args);
        return error.Refused;
    }
};

fn all(r: *Reader, src: []const u8, taken: []const []const u8) Error![]const Row {
    if (src.len > TEXT_MAX) return r.refuse(1, "the file is over 256 KiB", .{});
    if (!std.unicode.utf8ValidateSlice(src)) return r.refuse(1, "the file is not UTF-8", .{});
    if (!eql(u8, r.next() orelse "", HEADER)) {
        return r.refuse(1, "line 1 must be `" ++ HEADER ++ "`", .{});
    }
    assert(r.n == 1);
    var out: std.ArrayList(Row) = .empty;
    while (r.next()) |l| {
        const at = r.n;
        if (out.items.len == ROWS_MAX) return r.refuse(at, "more than 32 programs", .{});
        const v = if (std.ascii.isWhitespace(l[0])) null else try simulator.values(r.a, l);
        if (v == null or v.?.len != 2 or !eql(u8, v.?[0], "program")) {
            return r.refuse(at, "expected `program <name>`", .{});
        }
        const id = v.?[1];
        if (!validId(id)) return r.refuse(at, "a program's name is a-z 0-9 _ -, at most 32", .{});
        for (taken) |x| if (eql(u8, x, id)) {
            return r.refuse(at, "`{s}` is another package's", .{id});
        };
        for (out.items) |x| if (eql(u8, x.id, id)) {
            return r.refuse(at, "two programs of one name", .{});
        };
        try out.append(r.a, try program(r, id));
    }
    return out.items;
}

const Key = enum {
    title,
    group,
    summary,
    about,
    publisher,
    license,
    color,
    chips,
    analyses,
    home,
    release,
    program,
    also,
    probe,
    here,
    bring,
    note,
};

/// The attributes of program `id`, whose line was read last.
fn program(r: *Reader, id: []const u8) Error!Row {
    const a = r.a;
    const at = r.n;
    assert(validId(id));
    var row: Row = .{ .id = id, .title = "", .group = .simulator, .program = "" };
    var seen = std.EnumSet(Key).empty;
    var ways: std.ArrayList(Way) = .empty;
    var words: std.ArrayList(u8) = .empty;
    while (r.attr()) |l| {
        const t = std.mem.trimStart(u8, l, " \t");
        const bar = t[0] == '|'; // a `post` line: the run words' own
        const v: []const []const u8 = if (bar) &.{"|"} else try simulator.values(a, t) orelse
            return r.refuse(r.n, "malformed value", .{});
        for (v) |x| if (x.len > VALUE_MAX) return r.refuse(r.n, "a value is over 2 KiB", .{});
        if (std.meta.stringToEnum(Method, v[0])) |m| {
            if (ways.items.len == WAYS_MAX) return r.refuse(r.n, "over 12 platform lines", .{});
            const w = switch (wayOf(m, v[1..])) {
                .ok => |w| w,
                .err => |why| return r.refuse(r.n, "{s}", .{why}),
            };
            // The maker's page may stand beside a line that installs.
            for (ways.items) |x| if (x.os == w.os and x.arch == w.arch and
                (x.method == .page) == (w.method == .page))
            {
                return r.refuse(r.n, "two lines for one platform", .{});
            };
            try ways.append(a, w);
            continue;
        }
        const key = std.meta.stringToEnum(Key, v[0]);
        // `program` is both: the file name on PATH, and the run word that starts it. The words
        // that are no key here are `simulator.read`'s to check.
        if (key == null or key == .program) try words.print(a, "{s}\n", .{t});
        const k = key orelse continue;
        if (seen.contains(k)) return r.refuse(r.n, "an attribute given twice", .{});
        seen.insert(k);
        if (field(&row, k, v[1..])) |why| return r.refuse(r.n, "{s}", .{why});
    }
    row.ways = ways.items;
    for ([_]Key{ .title, .group, .program }) |k| if (!seen.contains(k)) {
        return r.refuse(at, "`{s}`: no `{t}`", .{ id, k });
    };
    try runOf(r, &row, words.items, at);
    const pinned = for (ways.items) |w| {
        if (w.method != .page) break true;
    } else false;
    if (pinned and row.release.len == 0) return r.refuse(at, "a download needs a `release`", .{});
    assert(row.program.len > 0);
    return row;
}

/// The run words `text` of the program at line `at` into `row.sim`.
fn runOf(r: *Reader, row: *Row, text: []const u8, at: usize) Error!void {
    assert(row.program.len > 0); // `text` holds its line at least
    const runs = std.mem.startsWith(u8, text, "grammar ") or
        std.mem.indexOf(u8, text, "\ngrammar ") != null;
    if (!runs) {
        if (std.mem.count(u8, text, "\n") == 1) return;
        return r.refuse(at, "an unknown attribute, or run words without `grammar`", .{});
    }
    if (row.group != .simulator) return r.refuse(at, "only a simulator has a `grammar`", .{});
    const head = "schemify 1 simulator\nname {s}\n{s}";
    const src = try std.fmt.allocPrint(r.a, head, .{ row.id, text });
    switch (try simulator.read(r.a, src, &.{})) {
        .ok => |d| row.sim = d,
        .err => |why| return r.refuse(at, "{s}", .{why}),
    }
}

/// One attribute into `row`, or why not.
fn field(row: *Row, key: Key, v: []const []const u8) ?[]const u8 {
    assert(v.len < 1 << 20);
    switch (key) {
        .chips, .analyses, .also => {
            if (v.len == 0 or v.len > 16) return "1 to 16 words";
            switch (key) {
                .chips => row.chips = v,
                .analyses => row.analyses = v,
                else => row.also = v,
            }
            return null;
        },
        else => {},
    }
    if (v.len != 1 or v[0].len == 0) return "one value (quote a text of several words)";
    const x = v[0];
    for (x) |c| if (c < 0x20 or c == 0x7f) return "a control character";
    switch (key) {
        .title => if (x.len > 32) return "a title is at most 32 bytes" else {
            row.title = x;
        },
        .group => row.group = std.meta.stringToEnum(Group, x) orelse
            return "`group` is simulator, compiler, layout or signoff",
        .color => {
            if (x.len != 6) return "`color` is six hex digits";
            row.color = std.fmt.parseInt(u24, x, 16) catch return "`color` is six hex digits";
        },
        .home => {
            if (!webUrl(x)) return "`home` is an https address";
            row.home = x;
        },
        .release => {
            if (x.len > 32) return "a release is at most 32 bytes";
            for (x) |c| if (!std.ascii.isAlphanumeric(c) and c != '.' and c != '_') {
                return "a release is letters, digits, `.` and `_`";
            };
            if (x[0] == '.') return "a release starts with a letter or a digit";
            row.release = x;
        },
        .program => {
            if (!plainWord(x)) return "`program` is a word looked up on PATH";
            row.program = x;
        },
        .summary => row.summary = x,
        .about => row.about = x,
        .publisher => row.publisher = x,
        .license => row.license = x,
        .probe => row.probe = x,
        .here => row.here = x,
        .bring => row.bring = x,
        .note => row.note = x,
        .chips, .analyses, .also => unreachable, // above
    }
    return null;
}

/// `https://…` without a user name in it.
fn webUrl(x: []const u8) bool {
    if (!store.url(x) or !std.mem.startsWith(u8, x, "https://")) return false;
    const rest = x["https://".len..];
    const host = rest[0 .. std.mem.indexOfAny(u8, rest, "/?#") orelse rest.len];
    return host.len > 0 and std.mem.indexOfScalar(u8, host, '@') == null;
}

/// The values after a method word: `<os> <arch> [<url> [<sha256>]]`, then named ones.
fn wayOf(m: Method, v: []const []const u8) union(enum) { ok: Way, err: []const u8 } {
    if (v.len < 2) return .{ .err = "expected `<method> <os> <arch> ...`" };
    var w: Way = .{
        .method = m,
        .os = std.meta.stringToEnum(Os, v[0]) orelse
            return .{ .err = "the system is linux, macos or windows" },
        .arch = std.meta.stringToEnum(Arch, v[1]) orelse
            return .{ .err = "the architecture is x86_64, aarch64 or any" },
    };
    var i: usize = 2;
    if (!m.locked()) {
        if (v.len < 3) return .{ .err = "it needs an address" };
        w.url = v[2];
        i = 3;
        // ponytail: `file://` is for a package author's own trial; its sha256 is checked the same.
        const own = m != .page and std.mem.startsWith(u8, w.url, "file:///");
        if (!own and !webUrl(w.url)) return .{ .err = "the address must be https" };
    }
    if (!m.locked() and m != .page) {
        if (v.len < 4 or !hex64(v[3])) {
            return .{ .err = "it needs the file's sha256, 64 hex digits" };
        }
        w.sha256 = v[3];
        i = 4;
    }
    while (i < v.len) : (i += 2) {
        const needs = eql(u8, v[i], "needs") and m == .build;
        if (needs or (eql(u8, v[i], "with") and m == .conda)) {
            const names = v[i + 1 ..];
            if (names.len == 0 or names.len > store.NEEDS_MAX) {
                return .{ .err = "`needs` and `with` name 1 to 16 programs" };
            }
            for (names) |p| if (!plainWord(p)) {
                return .{ .err = "`needs` and `with` name programs, not paths" };
            };
            if (needs) w.needs = names else w.with = names;
            break;
        }
        if (i + 1 == v.len) return .{ .err = "a word without its value" };
        const x = v[i + 1];
        if (eql(u8, v[i], "bytes") and m != .page and m != .pip) {
            w.bytes = std.fmt.parseInt(u40, x, 10) catch
                return .{ .err = "`bytes` is the file's size" };
        } else if (eql(u8, v[i], "bin") and m == .archive) {
            if (!inside(x, true)) return .{ .err = "`bin` is a folder inside the archive" };
            w.bin = x;
        } else if (eql(u8, v[i], "script") and (m == .build or m.locked())) {
            if (!inside(x, false)) return .{ .err = "`script` is a file of the package" };
            w.script = x;
        } else return .{ .err = "an unknown word in a platform line" };
    }
    const scripted = m == .build or m.locked();
    if (scripted and w.script.len == 0) return .{ .err = "it needs a `script` of the package" };
    return .{ .ok = w };
}

fn hex64(s: []const u8) bool {
    if (s.len != 64) return false;
    for (s) |c| if (!std.ascii.isDigit(c) and !(c >= 'a' and c <= 'f')) return false;
    return true;
}

/// Whether `p` can be a program's name on PATH: no path, no option, no hidden file.
fn plainWord(p: []const u8) bool {
    return p.len > 0 and p[0] != '-' and p[0] != '.' and
        std.mem.indexOfAny(u8, p, "/\\ :") == null;
}
