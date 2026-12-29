//! The PDK families as data: one `Recipe` row per family in `RECIPES`, the version and path checks
//! of `pdk.install`, and the exact argv of every external program an install, a listing or an
//! export runs. Adding a family is adding a row and its map under `maps/`.
//!
//! Every argv is a fresh slice in the caller's arena; the words are the table's static
//! strings or texts built in that arena. Nothing here does I/O.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const json = @import("../../entity/json/json.zig");

/// Where a family's kit comes from.
pub const Source = union(enum) {
    /// `schemify-interop ciel enable` of an open_pdks build; any ciel version id installs.
    ciel: struct {
        /// ciel's `--pdk-family` (`ihp-sg13` for `ihp-sg13g2`).
        family: []const u8,
        /// The variant directory under ciel's PDK root (`sky130A`, `set PDK`).
        variant: []const u8,
        /// ciel `-l` libraries; empty = ciel's default set.
        libs: []const []const u8,
    },
    /// `git clone` + `git checkout <rev>` into `root/`; only the pinned rev installs.
    git: struct { url: []const u8, rev: []const u8 },
    /// A `.tar.gz` fetched with curl, refused unless its sha256 matches; the version is
    /// `URL_VERSION_HEX` digits of it.
    url: struct { url: []const u8, sha256: []const u8 },
};

/// A pinned git checkout a recipe needs besides the kit (ASAP7's BSIM-CMG source).
pub const Checkout = struct {
    url: []const u8,
    rev: []const u8,
    /// Directory under the version directory it is checked out into.
    dir: []const u8,
    /// The Verilog-A file the cells compile, relative to `dir`.
    source: []const u8,
};

/// One generated device cell.
pub const Device = struct {
    /// Cell name in the generated library (`nmos_vtl`).
    cell: []const u8,
    /// The kit's `.model` name (`NMOS_VTL`).
    model: []const u8,
    /// P-channel: the `core:pmos4` pins and drawing; else `core:nmos4`'s.
    pmos: bool,
};

/// Where a family's device cells come from.
pub const Devices = union(enum) {
    /// `schemify-interop xschem-import` of the kit's xschem symbols.
    import,
    /// Generated M-element cells sized by `w`, `l` and `m` (BSIM4 cards).
    mos: struct { cells: []const Device, w: []const u8, l: []const u8 },
    /// Generated N-element (OSDI) cells sized by `nfin` and `m`; the kit's level-72 cards
    /// are derived for that module at install.
    fin_osdi: struct { cells: []const Device, va: Checkout },

    /// The generated cells, or null for an imported family.
    pub fn cells(d: Devices) ?[]const Device {
        return switch (d) {
            .import => null,
            .mos => |m| m.cells,
            .fin_osdi => |f| f.cells,
        };
    }
};

/// One corner of a `files` model layout: its name and its files under the kit root.
pub const Corner = struct { name: []const u8, files: []const []const u8 };

/// How a family's model files are organised.
pub const Models = union(enum) {
    /// One file with `.lib` sections: `set PDK_MODELS ${PDK_ROOT}/<variant>/<file>`.
    sections: struct { file: []const u8, corners: [5][]const u8 },
    /// Files per corner under the kit root: the install writes `models/corners.lib`.
    files: []const Corner,
};

/// One PDK family.
pub const Recipe = struct {
    family: []const u8,
    source: Source,
    devices: Devices,
    models: Models,
    /// How the PDKs page says it: its name, its maker and licence, a sentence.
    title: []const u8,
    maker: []const u8,
    about: []const u8,
    /// The shipped `tech.map`, written into the store at install.
    map: []const u8,
};

/// Hex digits of a `url` source's sha256 that name its version.
const URL_VERSION_HEX = 12;
/// Most bytes of a `local` kit path.
pub const LOCAL_PATH_MAX = 1024;
/// The simulator dialects `pdk.export` converts a local install's models to.
pub const MODEL_DIALECTS = [_][]const u8{ "spice", "hspice", "spectre", "vacask", "xyce" };
/// The schematic tools `pdk.export` writes an install's cells for.
pub const LIBRARY_EXPORTS = [_][]const u8{ "xschem", "virtuoso" };

fn fp45(comptime dir: []const u8) [8][]const u8 {
    const base = "FreePDK45/ncsu_basekit/models/hspice/tran_models/" ++ dir ++ "/";
    return .{
        base ++ "NMOS_VTL.inc",   base ++ "PMOS_VTL.inc",
        base ++ "NMOS_VTG.inc",   base ++ "PMOS_VTG.inc",
        base ++ "NMOS_VTH.inc",   base ++ "PMOS_VTH.inc",
        base ++ "NMOS_THKOX.inc", base ++ "PMOS_THKOX.inc",
    };
}

const FREEPDK45_TT = fp45("models_nom");
const FREEPDK45_FF = fp45("models_ff");
const FREEPDK45_SS = fp45("models_ss");

const FREEPDK45_CELLS = [_]Device{
    .{ .cell = "nmos_vtl", .model = "NMOS_VTL", .pmos = false },
    .{ .cell = "pmos_vtl", .model = "PMOS_VTL", .pmos = true },
    .{ .cell = "nmos_vtg", .model = "NMOS_VTG", .pmos = false },
    .{ .cell = "pmos_vtg", .model = "PMOS_VTG", .pmos = true },
    .{ .cell = "nmos_vth", .model = "NMOS_VTH", .pmos = false },
    .{ .cell = "pmos_vth", .model = "PMOS_VTH", .pmos = true },
    .{ .cell = "nmos_thkox", .model = "NMOS_THKOX", .pmos = false },
    .{ .cell = "pmos_thkox", .model = "PMOS_THKOX", .pmos = true },
};

const ASAP7_CELLS = [_]Device{
    .{ .cell = "nmos_rvt", .model = "nmos_rvt", .pmos = false },
    .{ .cell = "pmos_rvt", .model = "pmos_rvt", .pmos = true },
    .{ .cell = "nmos_lvt", .model = "nmos_lvt", .pmos = false },
    .{ .cell = "pmos_lvt", .model = "pmos_lvt", .pmos = true },
    .{ .cell = "nmos_slvt", .model = "nmos_slvt", .pmos = false },
    .{ .cell = "pmos_slvt", .model = "pmos_slvt", .pmos = true },
    .{ .cell = "nmos_sram", .model = "nmos_sram", .pmos = false },
    .{ .cell = "pmos_sram", .model = "pmos_sram", .pmos = true },
};

/// The families. ciel rows: section names checked against the upstream model files. freepdk45 and
/// asap7: paths, model names and an inverter DC sweep in ngspice checked at the pinned revisions.
pub const RECIPES = [5]Recipe{
    .{
        .family = "sky130",
        .title = "SkyWater SKY130",
        .maker = "SkyWater, Google · Apache-2.0",
        .about = "The first open foundry kit, and the one most open analog work uses: " ++
            "1.8 V and 5 V devices, precision resistors and MIM capacitors, with " ++
            "rules for KLayout and Magic.",
        .source = .{
            .ciel = .{ .family = "sky130", .variant = "sky130A", .libs = &.{"sky130_fd_pr"} },
        },
        .devices = .import,
        .models = .{ .sections = .{
            .file = "libs.tech/combined/sky130.lib.spice",
            .corners = .{ "tt", "ff", "ss", "sf", "fs" },
        } },
        .map = @embedFile("maps/sky130.map"),
    },
    .{
        .family = "gf180mcu",
        .title = "GlobalFoundries 180MCU",
        .maker = "GlobalFoundries, Google · Apache-2.0",
        .about = "A 180 nm process for higher voltages: 3.3 V, 5 V and 6 V devices.",
        .source = .{ .ciel = .{
            .family = "gf180mcu",
            .variant = "gf180mcuD",
            .libs = &.{"gf180mcu_fd_pr"},
        } },
        .devices = .import,
        .models = .{ .sections = .{
            .file = "libs.tech/ngspice/sm141064.ngspice",
            .corners = .{ "typical", "ff", "ss", "sf", "fs" },
        } },
        .map = @embedFile("maps/gf180mcu.map"),
    },
    .{
        .family = "ihp-sg13g2",
        .title = "IHP SG13G2",
        .maker = "IHP · Apache-2.0",
        .about = "A SiGe BiCMOS process: fast bipolars beside 1.2 V and 3.3 V MOS, for " ++
            "RF and mixed-signal circuits.",
        .source = .{ .ciel = .{ .family = "ihp-sg13", .variant = "ihp-sg13g2", .libs = &.{} } },
        .devices = .import,
        .models = .{ .sections = .{
            .file = "libs.tech/ngspice/models/cornerMOSlv.lib",
            .corners = .{ "mos_tt", "mos_ff", "mos_ss", "mos_sf", "mos_fs" },
        } },
        .map = @embedFile("maps/ihp-sg13g2.map"),
    },
    // A mirror of NCSU's v1.4 release (Apache-2.0) as GitHub's archive of a pinned commit; a
    // registered copy installs in place with `pdk.install freepdk45 <name> <path>`.
    .{
        .family = "freepdk45",
        .title = "FreePDK45",
        .maker = "NC State University · Apache-2.0",
        .about = "A predictive 45 nm kit for teaching and research: no foundry makes it. " ++
            "Its cells here are the plain transistors, in four threshold flavours.",
        .source = .{ .url = .{
            .url = "https://codeload.github.com/baichen318/FreePDK45/tar.gz/" ++
                "a75cb116a3efd1d3ae05b695285452e6ffbc7ca5",
            .sha256 = "5b93a0b1e12d30ae1fba27e86ac0fb61a3e61f8129813e2503824429d05a532e",
        } },
        .devices = .{ .mos = .{ .cells = &FREEPDK45_CELLS, .w = "90n", .l = "50n" } },
        .models = .{ .files = &.{
            .{ .name = "tt", .files = &FREEPDK45_TT },
            .{ .name = "ff", .files = &FREEPDK45_FF },
            .{ .name = "ss", .files = &FREEPDK45_SS },
        } },
        .map = @embedFile("maps/freepdk45.map"),
    },
    .{
        .family = "asap7",
        .title = "ASAP7",
        .maker = "Arizona State University, ARM · BSD-3-Clause",
        .about = "A predictive 7 nm FinFET kit for teaching and research: no foundry " ++
            "makes it. Its BSIM-CMG models are compiled with OpenVAF.",
        .source = .{ .git = .{
            .url = "https://github.com/The-OpenROAD-Project/asap7_pdk_r1p7",
            .rev = "58d72c9d291e186a77468586ab0c43d8a21eda6a",
        } },
        // BSIM-CMG 111.2.1 (ECL-2.0); ngspice has no built-in level 72.
        .devices = .{ .fin_osdi = .{ .cells = &ASAP7_CELLS, .va = .{
            .url = "https://github.com/dwarning/VA-Models",
            .rev = "6099b4e12e6f66ff530f59b8d01fb909094be85a",
            .dir = "va",
            .source = "code/bsimcmg/vacode/bsimcmg.va",
        } } },
        // The dated files: `7nm_TT.pm` and its siblings are symlinks.
        .models = .{ .files = &.{
            .{ .name = "tt", .files = &.{"models/hspice/7nm_TT_160803.pm"} },
            .{ .name = "ff", .files = &.{"models/hspice/7nm_FF_160803.pm"} },
            .{ .name = "ss", .files = &.{"models/hspice/7nm_SS_160803.pm"} },
        } },
        .map = @embedFile("maps/asap7.map"),
    },
};

/// The corner names of `r`'s model library, its typical one first.
pub fn corners(a: Allocator, r: *const Recipe) Allocator.Error![]const []const u8 {
    switch (r.models) {
        .sections => |*s| return a.dupe([]const u8, &s.corners),
        .files => |cs| {
            const names = try a.alloc([]const u8, cs.len);
            for (names, cs) |*n, c| n.* = c.name;
            return names;
        },
    }
}

/// The recipe of `family`, or null.
pub fn recipe(family: []const u8) ?*const Recipe {
    for (&RECIPES) |*r| if (std.mem.eql(u8, r.family, family)) return r;
    return null;
}

/// The one version a `git` or `url` recipe installs (its rev, or its sha256 prefix); null
/// for ciel, which installs any version ciel lists.
pub fn pinnedVersion(r: *const Recipe) ?[]const u8 {
    const v: ?[]const u8 = switch (r.source) {
        .ciel => null,
        .git => |g| g.rev,
        .url => |u| u.sha256[0..URL_VERSION_HEX],
    };
    assert(v == null or validVersion(v.?));
    return v;
}

/// Whether `v` may name a version: `[A-Za-z0-9._-]`, 1..64 bytes, never `latest`, never
/// starting with `.` or `-`, so never a path or an option.
pub fn validVersion(v: []const u8) bool {
    if (v.len == 0 or v.len > 64 or std.mem.eql(u8, v, "latest")) return false;
    if (v[0] == '.' or v[0] == '-') return false;
    for (v) |b| if (!std.ascii.isAlphanumeric(b) and std.mem.indexOfScalar(u8, "._-", b) == null)
        return false;
    assert(std.mem.indexOfScalar(u8, v, '/') == null);
    return true;
}

/// Why `path` cannot be the root of a `local` kit of `r`, or null.
pub fn localRefusal(r: *const Recipe, path: []const u8) ?[]const u8 {
    if (path.len == 0 or path.len > LOCAL_PATH_MAX) return "a local kit path is 1 to 1024 bytes";
    if (hasControl(path)) return "a local kit path has no control characters";
    var segs = std.mem.splitAny(u8, path, "/\\");
    while (segs.next()) |s| if (std.mem.eql(u8, s, ".schemify"))
        return "a local kit is never inside .schemify (pdk.remove would delete it)";
    if (r.devices == .fin_osdi and !projectRelative(path))
        return "its models are read from inside the project: put the kit, or a link to it, in " ++
            "the project's folder and give its path from there";
    assert(path.len > 0);
    return null;
}

/// Rust `char::is_control` over UTF-8 text: C0, DEL and C1 (U+0080..U+009F, `C2 80..9F`).
fn hasControl(s: []const u8) bool {
    for (s, 0..) |b, i| {
        if (b < 0x20 or b == 0x7f) return true;
        if (b == 0xc2 and i + 1 < s.len and s[i + 1] >= 0x80 and s[i + 1] <= 0x9f) return true;
    }
    return false;
}

fn projectRelative(path: []const u8) bool {
    assert(path.len > 0);
    if (path[0] == '/' or std.mem.indexOfAny(u8, path, "\\:") != null) return false;
    var segs = std.mem.splitScalar(u8, path, '/');
    while (segs.next()) |s| {
        if (s.len == 0 or std.mem.eql(u8, s, ".") or std.mem.eql(u8, s, "..")) return false;
    }
    return true;
}

/// The plugin job that lists a ciel family's versions: `pdk.fetch` with
/// `{"action":"ls-remote","family":F}` (the plugin runs `ciel ls-remote --pdk-family F`).
pub fn lsRemoteArgs(a: Allocator, r: *const Recipe) Allocator.Error![]const u8 {
    const c = r.source.ciel;
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "{\"action\":\"ls-remote\",\"family\":");
    try json.writeStr(c.family, a, &out);
    try out.append(a, '}');
    assert(out.items.len > 30);
    return out.items;
}

/// The plugin job that installs a ciel version: `pdk.fetch` with `{"action":"enable","family":F,
/// "root":"<dir>/root","libs":[…],"version":V}` (the plugin runs `ciel enable --pdk-family F
/// --pdk-root <dir>/root [-l LIB]… V`; `root` is the project's relative path).
pub fn fetchArgs(
    a: Allocator,
    r: *const Recipe,
    dir: []const u8,
    version: []const u8,
) Allocator.Error![]const u8 {
    const c = r.source.ciel;
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "{\"action\":\"enable\",\"family\":");
    try json.writeStr(c.family, a, &out);
    try out.appendSlice(a, ",\"root\":");
    try json.writeStr(try std.fmt.allocPrint(a, "{s}/root", .{dir}), a, &out);
    try out.appendSlice(a, ",\"libs\":[");
    for (c.libs, 0..) |l, i| {
        if (i > 0) try out.append(a, ',');
        try json.writeStr(l, a, &out);
    }
    try out.appendSlice(a, "],\"version\":");
    try json.writeStr(version, a, &out);
    try out.append(a, '}');
    assert(out.items[out.items.len - 1] == '}');
    return out.items;
}

/// The `pdk.import_kit` arguments of the kit's xschem symbols: `{"libs":[<root>/<variant>/
/// libs.tech/xschem],"out":"<dir>/lib","xschemrc":[…/xschemrc]}`; `root` is the version's `root/`
/// or a `local` kit's path.
pub fn importArgs(
    a: Allocator,
    r: *const Recipe,
    dir: []const u8,
    root: []const u8,
) Allocator.Error![]const u8 {
    const c = r.source.ciel;
    const xschem = try std.fmt.allocPrint(a, "{s}/{s}/libs.tech/xschem", .{ root, c.variant });
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "{\"libs\":[");
    try json.writeStr(xschem, a, &out);
    try out.appendSlice(a, "],\"out\":");
    try json.writeStr(try std.fmt.allocPrint(a, "{s}/lib", .{dir}), a, &out);
    try out.appendSlice(a, ",\"xschemrc\":[");
    try json.writeStr(try std.fmt.allocPrint(a, "{s}/xschemrc", .{xschem}), a, &out);
    try out.appendSlice(a, "]}");
    return out.items;
}

/// The kit's model files relative to its root: the sectioned file, or every corner's files
/// once each, in table order.
pub fn modelEntries(a: Allocator, r: *const Recipe) Allocator.Error![]const []const u8 {
    var v: std.ArrayList([]const u8) = .empty;
    switch (r.models) {
        .sections => |s| try v.append(a, switch (r.source) {
            .ciel => |c| try std.fmt.allocPrint(a, "{s}/{s}", .{ c.variant, s.file }),
            else => s.file,
        }),
        .files => |list| for (list) |c| for (c.files) |f| {
            if (!contains(v.items, f)) try v.append(a, f);
        },
    }
    assert(v.items.len > 0);
    return v.items;
}

/// The `pdk.models` arguments: the kit's own model files (`modelEntries`) of `root` converted
/// from spice to dialect `to` into `<dir>/export/<to>`.
pub fn modelsExportArgs(
    a: Allocator,
    r: *const Recipe,
    dir: []const u8,
    root: []const u8,
    to: []const u8,
) Allocator.Error![]const u8 {
    assert(contains(&MODEL_DIALECTS, to));
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "{\"root\":");
    try json.writeStr(root, a, &out);
    try out.appendSlice(a, ",\"entries\":[");
    for (try modelEntries(a, r), 0..) |e, i| {
        if (i > 0) try out.append(a, ',');
        try json.writeStr(e, a, &out);
    }
    try out.appendSlice(a, "],\"from\":\"spice\",\"to\":");
    try json.writeStr(to, a, &out);
    try out.appendSlice(a, ",\"out\":");
    try json.writeStr(try std.fmt.allocPrint(a, "{s}/export/{s}", .{ dir, to }), a, &out);
    try out.append(a, '}');
    return out.items;
}

/// The arguments of a library export of an install: `pdk.export_xschem` (`{"project":"<dir>/lib",
/// "cells":["."],"out":"../export/xschem"}`) or `pdk.export_virtuoso` (`"bench":"."`, `out`
/// `../export/<family>.sfyx`); `.` names every cell of the install's library.
pub fn exportArgs(
    a: Allocator,
    r: *const Recipe,
    dir: []const u8,
    to: []const u8,
) Allocator.Error![]const u8 {
    assert(contains(&LIBRARY_EXPORTS, to));
    const xschem = std.mem.eql(u8, to, "xschem");
    const o = if (xschem)
        "../export/xschem"
    else
        try std.fmt.allocPrint(a, "../export/{s}.sfyx", .{r.family});
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "{\"project\":");
    try json.writeStr(try std.fmt.allocPrint(a, "{s}/lib", .{dir}), a, &out);
    const key = if (xschem) ",\"cells\":[\".\"]" else ",\"bench\":\".\"";
    try out.appendSlice(a, key);
    try out.appendSlice(a, ",\"out\":");
    try json.writeStr(o, a, &out);
    try out.append(a, '}');
    return out.items;
}

/// The capability an export of kind `to` asks for.
pub fn exportCapability(to: []const u8) []const u8 {
    assert(contains(&LIBRARY_EXPORTS, to));
    return if (std.mem.eql(u8, to, "xschem")) "pdk.export_xschem" else "pdk.export_virtuoso";
}

/// Version ids in `ciel ls-remote` output: every 40-digit hex word, lowercased, first
/// occurrence order, at most `max`.
pub fn parseVersions(a: Allocator, out: []const u8, max: usize) Allocator.Error![]const []const u8 {
    var v: std.ArrayList([]const u8) = .empty;
    var i: usize = 0;
    while (i < out.len) {
        const start = i;
        while (i < out.len and std.ascii.isHex(out[i])) i += 1;
        if (i - start == 40 and v.items.len < max) {
            const w = try std.ascii.allocLowerString(a, out[start..i]);
            if (!contains(v.items, w)) try v.append(a, w);
        }
        i += 1;
    }
    assert(v.items.len <= max);
    return v.items;
}

/// Whether `list` holds `s`.
pub fn contains(list: []const []const u8, s: []const u8) bool {
    for (list) |x| if (std.mem.eql(u8, x, s)) return true;
    return false;
}

/// The last `/`-separated segment of `path`.
pub fn basename(path: []const u8) []const u8 {
    const at = std.mem.lastIndexOfScalar(u8, path, '/') orelse return path;
    return path[at + 1 ..];
}
