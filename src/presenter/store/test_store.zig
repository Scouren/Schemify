//! The store presenter against the texts: the install buckets, initials; the list's sections, tiles
//! and strip; the permission rows with `NEW` marks; the records parse as the UI reads them.
// tidy: allow-file(missing-assertion) tests: expect* are the checks

const std = @import("std");
const t = std.testing;
const doc = @import("../../entity/doc/doc.zig");
const format = @import("../../entity/format/format.zig");
const session_mod = @import("../../entity/session/session.zig");
const store = @import("../../entity/store/store.zig");
const editor = @import("../../interactor/commands/editor.zig");
const ui = @import("../../entity/ui/ui.zig");
const toolcenter = @import("../../entity/toolcenter/toolcenter.zig");
const p = @import("store.zig");
const Editor = editor.Editor;
const gpa = t.allocator;

const SIZER =
    \\entry sizer
    \\publisher openfat
    \\kind plugin
    \\license MIT
    \\categories sizing docs
    \\summary gm/Id lookup tables, sizing and design-centering.
    \\readme https://example.org/sizer/README.md
    \\release 0.5.0 url https://example.org/sizer-0.5.0.wasm 1111111111111111111111111111111111111111111111111111111111111111
    \\grant read_project Needed to read_project for the sizing tables
    \\grant write_project Needed to write_project for the sizing tables
    \\grant read:PDK_ROOT Needed to read:PDK_ROOT for the sizing tables
    \\release 0.4.1 url https://example.org/sizer-0.4.1.wasm 2222222222222222222222222222222222222222222222222222222222222222
    \\grant read_project Needed to read_project for the sizing tables
    \\
;
const NETLIST_IMPORT =
    \\entry netlist-import
    \\publisher openfat
    \\kind plugin
    \\license Apache-2.0
    \\categories interop
    \\summary Draw schematics from SPICE netlists.
    \\readme
    \\release 0.9.2 url https://example.org/netlist-import.wasm 4444444444444444444444444444444444444444444444444444444444444444
    \\grant read_project Reads the netlists it draws
    \\
;

fn editorOf() !Editor {
    var diags: std.ArrayList(format.Diagnostic) = .empty;
    defer diags.deinit(gpa);
    const pr = try doc.project.Project.init(gpa, null, null, 7, &diags);
    const s = try session_mod.Session.init(gpa, "/p", &.{"/p"});
    return .init(gpa, pr, s);
}

fn listing(a: std.mem.Allocator, packs: []const store.items.Pack) ![]store.items.Item {
    var err: store.Error = undefined;
    const entries = try a.alloc(store.Entry, 2);
    entries[0] = try store.entryFile(a, NETLIST_IMPORT, &err);
    entries[1] = try store.entryFile(a, SIZER, &err);
    const index = try a.create(store.Index);
    index.* = .{
        .serial = 1,
        .published_day = 0,
        .expires_day = 1,
        .entries = entries,
        .revoked = &.{},
        .key = 1,
    };
    return store.items.items(a, .{ .index = index, .packs = packs, .bundled = &.{"modern"} });
}

/// The records `contribute` writes for `e`, and whether they parse with no rejection.
fn records(a: std.mem.Allocator, e: *const Editor) ![]const u8 {
    var out: std.Io.Writer.Allocating = .init(a);
    const shown: p.Shown = switch (e.dialogs.open) {
        .store => .store,
        .grants => .grants,
        else => .none,
    };
    try p.contribute(&out.writer, .{ .s = &e.store, .shown = shown }, a);
    var strings: ui.Strings = .{};
    defer strings.deinit(gpa);
    var c: ui.Contribution = .{};
    defer c.deinit(gpa);
    var rej: std.ArrayList(ui.Reject) = .empty;
    defer rej.deinit(gpa);
    try ui.records.parse(gpa, &strings, out.written(), &c, &rej);
    try t.expectEqual(@as(usize, 0), rej.items.len);
    return out.written();
}

fn has(hay: []const u8, needle: []const u8) bool {
    return std.mem.indexOf(u8, hay, needle) != null;
}

test "install buckets round down; initials and colours" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const cases = [_]struct { u32, []const u8 }{
        .{ 0, "0" },        .{ 999, "999" },    .{ 1_000, "1.0k" },   .{ 4_199, "4.1k" },
        .{ 9_999, "9.9k" }, .{ 10_000, "10k" }, .{ 999_999, "999k" }, .{ 1_250_000, "1.2M" },
    };
    for (cases) |c| try t.expectEqualStrings(c[1], try p.installs(a, c[0]));
    try t.expectEqualStrings("LB", &p.initials("layout-bridge"));
    try t.expectEqualStrings("gm", &p.initials("gmid"));
    try t.expectEqual(p.iconColor("gmid"), p.iconColor("gmid"));
}

test "the list: sections, tiles, the picked page and its strip" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var e = try editorOf();
    defer e.deinit();
    e.showDialog(.store, "dialog.store");
    e.store.items = try listing(a, &.{});
    e.store.list = .index;
    e.store.note = "Index serial 1, valid through 1970-01-02";
    var text = try records(a, &e);
    try t.expect(has(text, "node core.store.tab.plugin tab\n  parent core.store.tabs\n" ++
        "  label \"Plugins\"\n  command \"store.tab.plugin\"\n  checked 1\n"));
    try t.expect(!has(text, "core.store.tab.theme") and !has(text, "core.store.back"));
    try t.expect(has(text, "set dialog.store.n.installed label \"Installed 1\"\n"));
    try t.expect(has(text, "label \"AVAILABLE\""));
    try t.expect(has(text, "node dialog.store.item.1 panel\n  parent dialog.store.list\n"));
    try t.expect(has(text, "  command store.pick.2\n")); // sizer, after modern and netlist-import
    try t.expect(has(text, "label \"Pick a package to see its page\""));
    try t.expect(!has(text, "dialog.store.preview"));
    e.store.view.pick = try gpa.dupe(u8, "sizer");
    text = try records(a, &e);
    try t.expect(has(text, "node core.store.install button\n  parent core.store.strip\n  label \"Install\"\n"));
    try t.expectEqual(@as(usize, 3), std.mem.count(u8, text, "node dialog.store.f.perm."));
    try t.expect(has(text, "node dialog.store.d.readme prose"));
    try t.expect(has(text, "*Loading the README…*"));
    // The list of themes, the bundled one by its title in words: a page with a way back, no tab.
    e.store.view.tab = .theme;
    text = try records(a, &e);
    try t.expect(has(text, "node core.store.back tab"));
    try t.expect(!has(text, "core.store.tab."));
    try t.expect(has(text, "label \"Modern Dark\""));
}

test "a package page says who answers for a shared capability and offers the other one" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var e = try editorOf();
    defer e.deinit();
    e.showDialog(.store, "dialog.store");
    e.store.items = try listing(a, &.{.{ .name = "sizer", .have = .{ .store = "0.5.0" } }});
    e.store.view.pick = try gpa.dupe(u8, "sizer");
    const rows = "schemify 1 tools\ntool x.run\n  effect read\n  runs plugin\n" ++
        "  provides layout.check\n  doc \"d\"\n  example \"{}\"\n";
    var d: toolcenter.Dynamic = .empty;
    defer d.deinit(gpa);
    _ = (try d.addOf(gpa, 4, .{ .name = "sizer" }, rows, .read)).ok;
    var out: std.Io.Writer.Allocating = .init(a);
    const in: p.Inputs = .{ .s = &e.store, .shown = .store, .dyn = &d };
    try p.contribute(&out.writer, in, a);
    try t.expect(!has(out.written(), "core.store.provide")); // alone: nothing to choose
    const other = try std.mem.replaceOwned(u8, a, rows, "x.run", "checks.run");
    _ = (try d.addOf(gpa, 5, .{ .name = "checks", .shipped = true }, other, .read)).ok;
    out = .init(a);
    try p.contribute(&out.writer, in, a);
    try t.expect(has(out.written(), "\"checks runs the layout checks; this one can too\""));
    try t.expect(has(out.written(), "node core.store.provide.layout-check button\n"));
    try t.expect(d.choose("layout.check", "sizer"));
    out = .init(a);
    try p.contribute(&out.writer, in, a);
    try t.expect(has(out.written(), "This plugin runs the layout checks; 2 plugins can"));
    try t.expect(!has(out.written(), "node core.store.provide.layout-check button\n"));
}

test "a previewed listing's banner and greyed strip" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var e = try editorOf();
    defer e.deinit();
    e.showDialog(.store, "dialog.store");
    e.store.items = try listing(a, &.{});
    e.store.view.pick = try gpa.dupe(u8, "sizer");
    try t.expect(!has(try records(a, &e), "dialog.store.preview"));
    e.store.list = .preview;
    const text = try records(a, &e);
    try t.expect(has(text, "node dialog.store.preview label"));
    const why = "  tooltip \"this is a preview: publish the listing first\"\n";
    try t.expect(has(text, "  disabled 1\n" ++ why));
}

test "the permission dialog lists each grant with its reason, NEW marks growth" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var e = try editorOf();
    defer e.deinit();
    e.store.consent = .{
        .name = "sizer",
        .version = "0.5.0",
        .verb = "Update",
        .rows = &.{
            .{ .word = "read_project", .reason = "Needed to read_project for the sizing tables", .new = false },
            .{ .word = "read:PDK_ROOT", .reason = "Needed to read:PDK_ROOT for the sizing tables", .new = true },
            .{ .word = "run_python", .reason = "Writes the deck", .new = true },
        },
        .grant = &.{},
    };
    e.showDialog(.grants, "core.grants");
    const text = try records(a, &e);
    try t.expect(has(text, "set core.grants.title label \"Update sizer 0.5.0: it asks for\"\n"));
    try t.expect(has(text, "set core.grants.ok label \"Allow & update\"\n"));
    try t.expect(has(text, "node core.grants.row.0 label\n  parent core.grants.list\n" ++
        "  label \"read_project: Needed to read_project for the sizing tables\"\n"));
    try t.expect(has(text, "label \"NEW  read:PDK_ROOT: Needed to read:PDK_ROOT for the sizing\""));
    try t.expect(has(text, "label \"      tables\""));
    try t.expect(has(text, "label \"NEW  run_python: Writes the deck\""));
    try t.expect(has(text, "label \"       (runs Python on this computer)\""));
    // A long reason is there to its last word, whatever the dialog's width.
    e.store.consent.?.rows = &.{.{
        .word = "Built here",
        .reason = "with a script of Schemify's, in a sandbox without a network; it can take " ++
            "several minutes. Needs gcc, make",
        .new = false,
    }};
    const long = try records(a, &e);
    try t.expect(has(long, "label \"Built here: with a script of Schemify's, in a sandbox " ++
        "without\""));
    try t.expect(has(long, "node core.grants.row.0.0 label\n  parent core.grants.list\n" ++
        "  label \"      a network; it can take several minutes. Needs gcc, make\"\n"));
}

test "a search ranks and filters the list" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var e = try editorOf();
    defer e.deinit();
    e.showDialog(.store, "dialog.store");
    e.store.items = try listing(a, &.{.{ .name = "sizer", .have = .{ .store = "0.4.1" } }});
    e.store.view.query = try gpa.dupe(u8, "draw schematics");
    const text = try records(a, &e);
    try t.expectEqual(@as(usize, 1), std.mem.count(u8, text, "node dialog.store.item."));
    try t.expect(has(text, "store.pick.1")); // netlist-import, after modern
}

test "the PDKs page: the kit in use and what runs with it, the picked one, one's own" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var e = try editorOf();
    defer e.deinit();
    e.showDialog(.store, "dialog.store");
    e.store.view.tab = .pdk;
    var text = try records(a, &e);
    try t.expect(has(text, "label \"Reading the project's PDKs…\""));
    const V = "1111111111111111111111111111111111111111";
    var vs: [24][]const u8 = undefined;
    for (&vs, 0..) |*v, i| v.* = try std.fmt.allocPrint(a, "{d:0>2}aabbccddeeff", .{i});
    const families = [_]@TypeOf(e.store.pdks.families[0]){
        .{ .family = "sky130", .title = "SKY130", .source = "ciel", .versions = &vs },
        .{ .family = "asap7", .title = "ASAP7", .source = "git", .pinned = "58d72c9d291e" },
    };
    e.store.pdks = .{
        .families = &families,
        .installs = &.{
            .{ .family = "sky130", .version = V, .flags = .{ .complete = true, .active = true } },
            .{ .family = "sky130", .version = "2.0.1", .flags = .{ .complete = true } },
        },
        .remotes = &.{.{
            .family = "tsmc28",
            .dest = "me@cad:/pdk",
            .models = "m.scs",
            .dialect = "spectre",
            .trusted = false,
            .active = false,
        }},
        .loaded = true,
    };
    e.store.chosen = .{ .runs = "ngspice", .why = "sky130 is made for it" };
    // Nothing is picked: the page is the kit's in use.
    text = try records(a, &e);
    try t.expect(has(text, "label \"This project uses SKY130 111111111111\""));
    try t.expect(has(text, "label \"Simulates with ngspice: sky130 is made for it\""));
    try t.expect(has(text, "node dialog.store.pdk.pick.sky130 panel\n"));
    try t.expect(!has(text, "node dialog.store.pdk.use.sky130." ++ V)); // it is
    try t.expect(has(text, "node dialog.store.pdk.use.sky130.2.0.1 button\n"));
    try t.expect(has(text, "node dialog.store.pdk.export.sky130.2.0.1.xschem button\n"));
    for (vs) |v| {
        const id = try std.fmt.allocPrint(a, "node dialog.store.pdk.pick.sky130.{s} button\n", .{v});
        try t.expect(has(text, id));
    }
    e.store.pdk_pick = try gpa.dupe(u8, "asap7"); // pinned: one version, nothing to look for
    text = try records(a, &e);
    try t.expect(has(text, "node dialog.store.pdk.install.asap7.58d72c9d291e button\n"));
    try t.expect(!has(text, "node dialog.store.pdk.list.asap7"));
    gpa.free(e.store.pdk_pick);
    e.store.pdk_pick = try gpa.dupe(u8, "remote");
    text = try records(a, &e);
    try t.expect(has(text, "node dialog.store.pdk.trust.tsmc28 button\n"));
    try t.expect(has(text, "node dialog.store.pdk.far-add button\n"));
    e.store.pdks.progress = "sky130 " ++ V ++ ": ciel enable";
    text = try records(a, &e);
    try t.expect(has(text, "label \"Working: sky130 " ++ V ++ ": ciel enable\""));
}

test "a page's simulator slots: the choice, the menu, the person's own and their form" {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var e = try editorOf();
    defer e.deinit();
    const page = "slot menu choose simulator\n  parent menu.simulation\n" ++
        "slot pick choose simulator\nslot own add simulator\n";
    const body = (try store.tab.confine(a, "simulators", page, &.{})).ok;
    const tabs = [_]store.view.PackTab{.{
        .package = "simulators",
        .key = "simulators",
        .title = "Simulators",
        .shipped = true,
        .item = "simulators",
        .body = body,
    }};
    e.store.choices = &.{
        .{ .name = "ngspice", .title = "ngspice", .state = "Installed 47", .usable = true },
        .{ .name = "xyce", .title = "Xyce", .state = "Not installed", .usable = false },
        .{ .name = "lab", .title = "lab", .state = "On me@lab", .usable = true, .own = true },
    };
    e.store.chosen = .{ .runs = "lab", .why = "this project's choice", .project = "lab" };
    try t.expect(!has(try records(a, &e), "core.choose")); // no package asks for it
    e.store.tabs = &tabs;
    var text = try records(a, &e); // the store is closed: the menu is there all the same
    try t.expect(has(text, "node core.choose menu\n  parent menu.simulation\n" ++
        "  label \"Simulator (lab)\""));
    try t.expect(has(text, "node core.choose.menu.lab item\n  parent core.choose\n" ++
        "  label \"lab\"\n  command pkg.use_sim\n  checked 1\n"));
    try t.expect(!has(text, "core.choose.menu.xyce")); // it cannot run yet
    e.showDialog(.store, "dialog.store");
    e.store.view.tab = .sim;
    e.store.sims = .{ .rows = &.{
        .{ .name = "ngspice", .origin = "built-in", .program = "ngspice" },
        .{
            .name = "lab",
            .origin = "grammar",
            .program = "/h/lab",
            .path = "/h/lab",
            .host = "me@lab",
            .grammar = "/g/lab.spgrammar",
        },
    }, .refused = &.{"espice: not consented"}, .loaded = true };
    text = try records(a, &e);
    try t.expect(has(text, "node core.choose.default dropdown\n"));
    try t.expect(has(text, "label \"Simulate uses lab: this project's choice\""));
    try t.expect(has(text, "label \"/h/lab. Reads lab.spgrammar\""));
    try t.expect(has(text, "label \"Off: espice: not consented\""));
    try t.expect(!has(text, "core.program.f.path")); // no form before it is asked for
    e.store.form_for = .own;
    e.store.form[@backingInt(store.view.Field.kind)] = try gpa.dupe(u8, "lab");
    e.store.form[@backingInt(store.view.Field.grammar)] = try gpa.dupe(u8, "/g/lab.spgrammar");
    e.store.checked = .{ .name = "lab", .text = "It works", .result = .works };
    text = try records(a, &e);
    try t.expect(has(text, "node core.program.f.grammar text_input\n"));
    try t.expect(!has(text, "core.program.f.kind")); // its name stays
    try t.expect(has(text, "label \"It works\"\n  style \"core.slot-ok\"\n"));
}
