//! The tool center's row types: one `Tool` per agent tool (core, command or package), one `Verb`
//! per CLI verb listing row, and the column enums.
//!
//! Invariants: every enum is as narrow as its value count; `Tool.fields.len ≤ FIELDS_MAX`;
//! slices borrow the embedded rows of `tools.lua` (core rows), the command table (command rows)
//! or a package's arena (`dynamic.zig`). Pure data: nothing here fails.

const std = @import("std");
const assert = std.debug.assert;
const commands = @import("../commands/cmd.zig");

/// Core tool rows the table holds (110 now).
pub const TOOLS_MAX = 256;
/// Argument fields one tool takes.
pub const FIELDS_MAX = 8;
/// Bytes of a tool's doc (the gateway's cap).
pub const DOC_MAX = 2048;
/// Bytes of a tool's JSON Schema (the gateway's cap).
pub const SCHEMA_MAX = 8192;
/// Essential rows in the frozen catalogue (the gateway caps it at 128).
pub const CATALOGUE_MAX = 96;
/// Package rows in all, and per package.
pub const PACKAGE_TOOLS_MAX = 1024;
pub const PACKAGE_TOOLS_PER = 64;
/// Bytes of a tool or field name.
pub const NAME_MAX = 64;
/// Items of a `str_list` argument.
pub const LIST_MAX = 64;

/// The consent class. `commands.Effect`'s seven values plus `read`, `stage`, `install` and `exec`,
/// ordered so that `@max` of two is the stricter (the package floor).
pub const Effect = enum(u4) {
    read,
    view,
    stage,
    spawn,
    writes,
    leaves,
    settings,
    install,
    exec,
    commit,
    consent,

    /// A command's effect in the tool center's terms.
    pub fn of(e: commands.Effect) Effect {
        const out: Effect = switch (e) {
            .view => .view,
            .spawn => .spawn,
            .writes => .writes,
            .leaves => .leaves,
            .commit => .commit,
            .settings => .settings,
            .consent => .consent,
        };
        assert(out != .read);
        assert(out != .stage);
        return out;
    }

    /// The stricter of two effects (a package row's floor).
    pub fn stricter(a: Effect, b: Effect) Effect {
        const out: Effect = if (@backingInt(a) >= @backingInt(b)) a else b;
        assert(@backingInt(out) >= @backingInt(a));
        return out;
    }

    /// The gateway's `risk` word, so its wire keeps four words; `commit` and `consent` are
    /// never in a catalogue and answer `leaves`.
    pub fn risk(e: Effect) []const u8 {
        return switch (e) {
            .read, .view => "read",
            .stage => "stage",
            .spawn => "spawn",
            else => "leaves",
        };
    }
};

/// The docs section and page filter, then `command` for the computed command rows and `package` for
/// a package row that names no group.
pub const Group = enum(u5) {
    discovery,
    design,
    edit,
    elab,
    netlist,
    sim,
    waves,
    layout,
    pdk,
    packages,
    ui,
    settings,
    files,
    python,
    web,
    flow,
    sizing,
    command,
    package,

    /// The section title the listings print.
    pub fn title(g: Group) []const u8 {
        const t: []const u8 = switch (g) {
            .discovery => "Discovery",
            .design => "Design and documents",
            .edit => "Selection and editing",
            .elab => "Elaboration and checks",
            .netlist => "Netlist",
            .sim => "Simulation and runs",
            .waves => "Waves and measurements",
            .layout => "Layout, DRC, LVS, PEX",
            .pdk => "PDKs",
            .packages => "Packages",
            .ui => "Themes and the UI",
            .settings => "Settings and init.lua",
            .files => "Files and projects",
            .python => "Python",
            .web => "Web",
            .flow => "Flow, tasks, memory",
            .sizing => "Sizing",
            .command => "Commands",
            .package => "Package tools",
        };
        assert(t.len > 0);
        return t;
    }
};

/// What the harness's executor drives; one `switch (row.runs)` in the harness.
pub const Runner = enum(u4) {
    command,
    reads,
    edit,
    job,
    python,
    plugin,
    net,
    packages,
    config,
    harness,
    cli,
};

/// The resource template admission fills in.
pub const Admit = enum(u4) {
    none,
    doc_read,
    doc_stage,
    run,
    layout,
    python,
    packages,
    pdk,
    settings,
    net,
};

/// In the frozen catalogue, or reached through `tools.call`.
pub const Tier = enum(u1) { essential, deferred };

/// Who declared a row; a package row keeps its package id.
pub const Source = union(enum(u2)) {
    core,
    command,
    package: u32,

    /// The listing word.
    pub fn word(s: Source) []const u8 {
        return switch (s) {
            .core => "core",
            .command => "command",
            .package => "package",
        };
    }
};

/// An argument's type. `@"enum"` holds its words separated by single spaces (a slice of
/// the declaration, so a package row needs no word array).
pub const Ty = union(enum(u3)) {
    str,
    int: struct { lo: i64, hi: i64 },
    num,
    @"enum": []const u8,
    str_list,
    obj,
};

/// One argument field. An optional field is typed `T | null` in the schema.
pub const Field = struct {
    name: []const u8,
    ty: Ty,
    required: bool,
    doc: []const u8,
};

/// The capabilities a package tool may provide: what core rows call through the plugin door
/// without naming a plugin. `layout.check`: run a check on a GDS (DRC, ERC, LVS or an
/// extraction) and read it back; `layout.view`: open the viewer on a GDS with markers.
/// `pdk.fetch`: ciel for a kit family (list versions, download, enable); `pdk.models`: a kit's
/// model files in another simulator's dialect; `pdk.scan`: the local half of a remote kit's
/// scan (its script, the scan of its frames); `pdk.remote_models`: a remote kit's models for
/// the project's simulator. The PDK store calls those, and `pdk.import_kit` (a kit's xschem
/// symbols as Schemify cells), `pdk.export_xschem` and `pdk.export_virtuoso` (a kit's library
/// out). Several packages may provide one; `Dynamic.provider` says which answers.
/// `netlist.emit`: run a job's `deck.py` and write its `netlist.cir` (the runner's deck step);
/// `netlist.translate` and `netlist.to_script`: a SPICE file in another dialect, or as a builder
/// script; `sim.catalogue`: the dialects, runnable simulators and grammars of the netlist engine;
/// `sim.run`: plan, run and collect one simulation through it. `draw`: place one prepared
/// drawing deck (`netlist.stage`'s redraw, `netlist.draw`). `netlist.read`: a SPICE file read
/// into statements as JSON (`netlist.import`). `script.run`: run a project Python script
/// warm and answer its exit, log and new files (`script.run`, the agent's `sprack.script`).
pub const CAPABILITIES = [_][]const u8{
    "layout.check",      "layout.view",         "layout.compare",    "pdk.fetch",
    "pdk.models",        "pdk.scan",            "pdk.remote_models", "pdk.import_kit",
    "pdk.export_xschem", "pdk.export_virtuoso", "netlist.emit",      "netlist.translate",
    "netlist.to_script", "sim.catalogue",       "sim.run",           "draw",
    "netlist.read",      "script.run",
};

/// Whether `name` is one of the `CAPABILITIES`.
pub fn isCapability(name: []const u8) bool {
    for (CAPABILITIES) |c| if (std.mem.eql(u8, c, name)) return true;
    return false;
}

/// What the chat says of a call whose row declares no words (a plugin's tool, a command).
pub const PLAIN_VERBS = [2][]const u8{ "Running", "Ran" };
/// Bytes of one such word or two.
pub const VERB_MAX = 32;

/// How the chat draws a call's result under its line (`ui show`). `none`: the row declares
/// nothing, and the result is drawn from its shape.
pub const Show = enum(u4) { none, table, kv, diff, list, code, image, progress, sum };
/// Columns one `ui show` names.
pub const COLUMNS_MAX = 12;
/// Bytes of a `ui sum` template, and of the line it makes.
pub const SUM_MAX = 160;

/// What the chat shows of a row's calls beside its verb (`ui target`, `ui sum`, `ui show`;
///.1). Data only: `harness/agent/show.zig` reads it.
pub const Ui = struct {
    /// The argument a call is about, or "" (the chat guesses).
    target: []const u8 = "",
    /// The collapsed line's summary, or "". Parts are separated by ` · `; a part whose field the
    /// result lacks is left out. `{f}`: the value (an array: its length); `{f?}`: the part only
    /// when `f` is true, non-zero or non-empty; `{f?words}`, `{f!words}`: the words when it is,
    /// or is there and is not; `(s)`: an `s` unless the part's last number is 1.
    sum: []const u8 = "",
    show: Show = .none,
    /// The value drawn: names joined by dots, `.` the whole result, `args.` first for the
    /// call's arguments.
    path: []const u8 = ".",
    /// Members drawn, dotted names separated by spaces; "" takes them from the value.
    columns: []const u8 = "",
};

/// No `Cmd` behind the row.
pub const NO_TARGET: u16 = std.math.maxInt(u16);

/// One tool row. `doc` is the unfolded text the model reads; `target` the `Cmd` the
/// executor drives, or `NO_TARGET`.
pub const Tool = struct {
    name: []const u8,
    doc: []const u8,
    example: []const u8,
    fields: []const Field,
    source: Source,
    target: u16 = NO_TARGET,
    /// The script of a package row that `runs python`, relative to its package; else "".
    script: []const u8 = "",
    group: Group,
    effect: Effect,
    runs: Runner,
    admit: Admit = .none,
    tier: Tier = .deferred,
    /// Answers `{task, state: "running"}` at once.
    long: bool = false,
    /// A package row that provides one of the `CAPABILITIES` (`provides <name>` in its
    /// record); else "". Only the core row of that capability calls it.
    provides: []const u8 = "",
    /// What the chat says of a call while it runs and once it ended (`ui verb`).
    verbs: [2][]const u8 = PLAIN_VERBS,
    /// What it shows of the call's result.
    ui: Ui = .{},

    /// The `Cmd` behind the row, if any.
    pub fn cmd(t: *const Tool) ?commands.Cmd {
        if (t.target == NO_TARGET) return null;
        assert(t.target < commands.ROWS.len);
        return @fromBackingInt(t.target);
    }

    /// The doc's first sentence (through its first `. `), for one-line listings.
    pub fn line(t: *const Tool) []const u8 {
        assert(t.doc.len > 0);
        const end = std.mem.indexOf(u8, t.doc, ". ") orelse return t.doc;
        assert(end + 1 <= t.doc.len);
        return t.doc[0 .. end + 1];
    }

    /// The row's arguments as `{f}` prints them in a one-line listing: `{bench, at?}`.
    pub fn args(t: *const Tool) Names {
        return .{ .fields = t.fields };
    }

    /// The names of `fields`, the optional ones with a `?`.
    pub const Names = struct {
        fields: []const Field,

        /// Writes them.
        pub fn format(n: Names, w: *std.Io.Writer) std.Io.Writer.Error!void {
            try w.writeByte('{');
            for (n.fields, 0..) |f, i| {
                if (i > 0) try w.writeAll(", ");
                try w.writeAll(f.name);
                if (!f.required) try w.writeByte('?');
            }
            try w.writeByte('}');
        }
    };
};

/// One CLI verb as a listing row: never callable as a tool.
pub const Verb = struct {
    name: []const u8,
    doc: []const u8,
    argv: []const u8,
    /// The tool that shares its spine, or "".
    same: []const u8,
    group: Group,
};

comptime {
    assert(@sizeOf(Effect) == 1);
    assert(@bitSizeOf(Effect) == 4);
    assert(@bitSizeOf(Group) == 5);
    assert(@typeInfo(Group).@"enum".field_names.len <= 32);
    assert(@bitSizeOf(Runner) == 4);
    assert(@bitSizeOf(Admit) == 4);
    assert(@sizeOf(Show) == 1);
    assert(@sizeOf(Field) <= 64);
    assert(commands.CORE_MAX < NO_TARGET);
}

test "effects map from commands and order by strictness" {
    try std.testing.expectEqual(Effect.view, Effect.of(.view));
    try std.testing.expectEqual(Effect.consent, Effect.of(.consent));
    try std.testing.expectEqual(Effect.leaves, Effect.writes.stricter(.leaves));
    try std.testing.expectEqualStrings("leaves", Effect.install.risk());
    try std.testing.expectEqualStrings("read", Effect.view.risk());
}
