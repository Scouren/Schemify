//! Dialog commands: close, enter text, the header fields, the context menu, the edit-file text, the
//! open chooser and the recovery answers.
//!
//! An OK closes its dialog first, so its payload is copied out of the dialog's strings
//! before. The chooser lists the project index (`file.open` opens it for `.open`; insert,
//! merge, delete and compare list the cells they can use, waves the project's `.raw` files)
//! and a pick acts by purpose (`choose_pick.zig`). An object's properties are
//! no dialog (`props_cmd.zig`); the search dialog's OK is `search_cmd.zig`. Allocation failure
//! is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const commands = @import("../../entity/commands/cmd.zig");
const doc = @import("../../entity/doc/doc.zig");
const tool_mod = @import("../../entity/tool/tool.zig");
const router = @import("../../router/dialog.zig");
const ed = @import("editor.zig");
const node_id = @import("node_id.zig");
const apply = @import("apply.zig");
const asks = @import("asks.zig");
const browse = @import("browse.zig");
const import_cmd = @import("import_cmd.zig");
const view = @import("view.zig");
const files = @import("files.zig");
const shell = @import("shell.zig");
const opening = @import("opening.zig");
const layout_cmd = @import("layout_cmd.zig");
const saving = @import("saving.zig");
const rename = @import("rename.zig");
const choose_pick = @import("choose_pick.zig");
const theme_cmd = @import("theme_cmd.zig");
const search_cmd = @import("search_cmd.zig");
const transfer_cmd = @import("transfer_cmd.zig");
const export_cmd = @import("export_cmd.zig");
const disk = @import("disk.zig");
const docs_cmd = @import("docs_cmd.zig");
const props_cmd = @import("props_cmd.zig");
const queue = @import("queue.zig");
const script_cmd = @import("script_cmd.zig");
const subckt_cmd = @import("subckt_cmd.zig");
const Cmd = commands.Cmd;
const Editor = ed.Editor;
const Reqs = apply.Reqs;
const DocHandle = doc.open.DocHandle;

/// Runs dialog command `cmd`. Returns whether anything visible changed.
pub fn run(
    e: *Editor,
    reqs: *Reqs,
    cmd: Cmd,
    arg: []const u8,
    node: []const u8,
) Allocator.Error!bool {
    const h, _ = e.active().?;
    switch (cmd) {
        .dialog_close => try dismiss(e),
        .props_field => propsField(e, node, arg) catch return error.OutOfMemory,
        .props_ok => return propsOk(e, reqs, h, node),
        .props_apply => return props_cmd.commit(e, reqs, node, arg),
        .props_close => return props_cmd.close(e),
        .props_pick => return props_cmd.pick(e, node),
        .props_scope => return props_cmd.scopeTo(e, reqs, arg),
        .props_step => return props_cmd.step(e, reqs, arg),
        .enter_text_ok => try enterTextOk(e, arg),
        .edit_file => {
            script_cmd.forget(e); // a cell's text, not a script's
            const d = e.project.doc(h) orelse return true;
            const canonical = try d.canonical(e.dialogs.strings());
            e.showDialog(.{ .file = canonical }, "dialog.edit_file");
            e.dialogs.focus_next = "dialog.edit_file.text";
        },
        .edit_header => try openHeader(e, h),
        .context_menu => {
            const selected = e.selected().len > 0;
            e.g.tool = .idle;
            e.dialogs.showAt(.{ .ctx = .{ .selected = selected } }, "dialog.ctx", e.g.pointer);
            e.flags.ui_stale = true;
        },
        .recover, .discard_recovery => return decideRecovery(e, cmd == .recover),
        .ask_yes, .ask_no => return asks.answer(e, cmd == .ask_yes),
        .edit_file_ok => return editFileOk(e, reqs, h, arg),
        .props, .props_editor, .props_view => return props_cmd.open(e, reqs, h),
        .choose_filter => return chooseFilter(e, arg),
        .choose_pick => return choosePick(e, node_id.suffixIndex(node, "dialog.choose.row.")),
        else => unreachable, // `family` routes only dialog commands here
    }
    assert(e.dialogs.open != .text or e.dialogs.shown != null);
    return true;
}

/// Typing in a dialog field (`field.typed`): allowed in every dialog and tab, edits no
/// document. Returns true when the chooser's rows or the properties form changed.
pub fn fieldTyped(e: *Editor, node: []const u8, text: []const u8) Allocator.Error!bool {
    assert(node.len < 1 << 16);
    if (try docs_cmd.typed(e, node, text)) return false; // the docs page's text editor
    if (try props_cmd.typed(e, node, text)) return true; // its worth and its problem
    const s = e.dialogs.strings();
    switch (e.dialogs.open) {
        .props => |p| {
            const i = node_id.suffixIndex(node, "dialog.props.val.") orelse return false;
            if (i >= p.fields.len) return false;
            p.fields[i].value = try s.dupe(u8, std.mem.trim(u8, text, " \t\r\n"));
            e.flags.ui_stale = true; // the field shows it when the keyboard has left it
            return false;
        },
        .choose => |c| {
            if (!std.mem.eql(u8, node, "dialog.choose.filter")) return false;
            if (std.mem.eql(u8, c.filter, text)) return false;
            try refill(e, text);
            return true;
        },
        .text => |*t| if (std.mem.eql(u8, node, "dialog.enter_text.input")) {
            t.typed = try s.dupe(u8, text);
        },
        .file => |*f| if (std.mem.eql(u8, node, "dialog.edit_file.text")) {
            f.* = try s.dupe(u8, text);
        },
        else => {},
    }
    return false;
}

/// The recovery dialog's answer: replays the journal's unsaved edits of its document (`recover`) or
/// drops them, and says how it went; of a change on disk that meets unsaved edits, whose stand.
fn decideRecovery(e: *Editor, recover: bool) Allocator.Error!bool {
    const h = switch (e.dialogs.open) {
        .recover => |r| r.doc,
        else => return false,
    };
    e.closeDialog();
    _ = e.session.takeOffer(h);
    if (e.project.doc(h) == null) return true; // closed meanwhile
    if (e.project.conflicts(h) != null) {
        try disk.settle(e, h, recover);
        return true;
    }
    const name = e.session.docs.name(h);
    if (recover) {
        if (e.project.recover(e.gpa, h)) |n| {
            try e.sayf("{s}: recovered {d} unsaved edit(s) from the journal ({d} dropped)", .{
                name, n[0], n[1],
            });
        } else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => |c| try e.sayf("{s}: recovery failed ({s})", .{
                name, doc.Code.fromError(c).asStr(),
            }),
        }
    } else {
        if (e.project.discardRecovery(e.gpa, h)) {
            try e.sayf("{s}: unsaved edits from the journal discarded", .{name});
        } else |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => |c| try e.sayf("{s}: discard failed ({s})", .{
                name, doc.Code.fromError(c).asStr(),
            }),
        }
    }
    e.changed(h);
    try saving.flushJournal(e, h);
    assert(e.session.takeOffer(h) == null);
    return true;
}

/// Edit file's OK: the typed text (or `arg`) replaces the document in one transaction, as the ops
/// that turn the canonical text into it.
fn editFileOk(e: *Editor, reqs: *Reqs, h: DocHandle, arg: []const u8) Allocator.Error!bool {
    assert(arg.len < 1 << 24);
    const typed = switch (e.dialogs.open) {
        .file => |t| t,
        else => return false,
    };
    if (script_cmd.editing(e)) return script_cmd.saveEdit(e, if (arg.len == 0) typed else arg);
    const a = e.frame.allocator();
    const text = try a.dupe(u8, if (arg.len == 0) typed else arg);
    e.closeDialog();
    const cur = e.project.doc(h) orelse return true;
    var why: std.ArrayList(u8) = .empty;
    defer why.deinit(e.gpa);
    const origin = e.project.origins.take();
    var new = doc.load.fromText(e.gpa, text, origin, &why) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.Invalid => {
            try e.sayf("edit file: {s}", .{why.items});
            return true;
        },
    };
    defer new.deinit(e.gpa);
    if (new.kind != cur.kind) {
        try e.say("edit file: the file kind cannot change");
        return true;
    }
    const ops = try doc.diff.diffOps(a, cur, &new);
    if (ops.len == 0) try e.say("edit file: no change");
    try apply.commit(e, reqs, h, "edit file", ops);
    assert(!e.dialogs.modal());
    return true;
}

/// Closes the open dialog as its Cancel does: a deck's chooser and a package's go back to the
/// settings and the Marketplace they were opened from.
pub fn dismiss(e: *Editor) Allocator.Error!void {
    if (e.dialogs.open == .choose) switch (e.dialogs.open.choose.purpose) {
        .deck => return @import("settings_tools.zig").back(e),
        .package => return @import("store_cmd.zig").open(e, true),
        else => {},
    };
    e.closeDialog();
}

/// Opens the chooser for `purpose` listing the project's cells (the tool goes idle); the
/// waves chooser asks the pump to list the `.raw` files.
pub fn openChooser(e: *Editor, purpose: router.ChooseFor) Allocator.Error!void {
    e.showDialog(.{ .choose = .{ .purpose = purpose } }, "dialog.choose");
    e.dialogs.focus_next = "dialog.choose.filter";
    if (purpose == .waves or purpose == .deck) e.saves.pending.list_raw = true;
    try refill(e, "");
    assert(e.dialogs.open == .choose);
}

/// A row as it is gathered (`refill`): what it shows and picks, and how well it matches.
pub const Row = struct {
    label: []const u8,
    about: []const u8 = "",
    pick: router.Pick,
    match: Match = .name,

    fn less(_: void, a: Row, b: Row) bool {
        return @backingInt(a.match) < @backingInt(b.match);
    }
};

/// How a row matches what was typed, the best first.
pub const Match = enum(u8) {
    /// It is the row's name, whole.
    exact,
    /// The name starts with it.
    start,
    /// Every word of it is in the name.
    name,
    /// Some word of it is only in what the cell says about itself.
    about,

    /// How `filter` matches the row `label` of the cell `stem`; null: it does not.
    pub fn of(filter: []const u8, label: []const u8, stem: []const u8, about: []const u8) ?Match {
        const eql = std.ascii.eqlIgnoreCase;
        const bare = std.fs.path.stem(label);
        const typed = std.mem.trim(u8, filter, " ");
        if (eql(typed, stem) or eql(typed, label) or eql(typed, bare)) return .exact;
        if (std.ascii.startsWithIgnoreCase(stem, typed)) return .start;
        var best: Match = .name;
        var words = std.mem.tokenizeScalar(u8, typed, ' ');
        while (words.next()) |x| {
            if (std.ascii.findIgnoreCase(label, x) != null) continue;
            if (std.ascii.findIgnoreCase(about, x) == null) return null;
            best = .about;
        }
        return best;
    }
};

/// Sets the chooser's filter to `filter` (copied) and lists the rows whose label (`lib:file`, or
/// the file in the project library; for Insert the reference it goes in by; a `.raw` file's path
/// for waves) or description contains each of its words, ignoring case, the best match first
/// (`Match`); at most `CHOOSER_ROWS` (the chooser's list is windowed). The dialog's strings are
/// rebuilt, so `filter` must not be one of them.
pub fn refill(e: *Editor, filter: []const u8) Allocator.Error!void {
    assert(e.dialogs.open == .choose);
    const purpose = e.dialogs.open.choose.purpose;
    _ = e.dialogs.arena.reset(.retain_capacity);
    const s = e.dialogs.strings();
    const c = &e.dialogs.open.choose;
    var all: std.ArrayList(Row) = .empty;
    var cells: Cells = .{ .e = e, .purpose = purpose, .filter = filter };
    if (browse.browses(purpose, filter)) {
        try browse.rows(e, purpose, filter, s, &all);
    } else if (purpose == .waves or purpose == .deck) {
        try rawRows(e, filter, &all);
    } else if (purpose == .theme) {
        try theme_cmd.rows(e, filter, &all);
    } else try cells.list(&all);
    std.mem.sort(Row, all.items, {}, Row.less); // stable: near cells stay before far ones
    const rows = all.items[0..@min(all.items.len, router.CHOOSER_ROWS)];
    c.filter = try s.dupe(u8, filter);
    if (purpose == .insert) c.note = if (cells.away and rows.len == 0) AWAY else "";
    c.labels = try s.alloc([]const u8, rows.len);
    c.abouts = try s.alloc([]const u8, rows.len);
    c.picks = try s.alloc(router.Pick, rows.len);
    for (rows, c.labels, c.abouts, c.picks) |r, *l, *x, *p| {
        l.* = r.label;
        x.* = r.about;
        p.* = r.pick;
    }
    e.flags.ui_stale = true;
    assert(c.labels.len == c.picks.len);
    assert(c.labels.len == c.abouts.len);
}

/// What Insert says when only cells match that no reference of the schematic reaches.
const AWAY = "It is in a folder this cell cannot place from: " ++
    "name that folder a library in schemify.lua";

/// The index rows a chooser lists, as they are gathered.
const Cells = struct {
    e: *Editor,
    purpose: router.ChooseFor,
    filter: []const u8,
    /// The files listed: one that two libraries hold is listed once.
    seen: std.StringHashMapUnmanaged(void) = .empty,
    /// Insert left out a match, which it cannot place.
    away: bool = false,

    /// Appends the rows to `out`: the project's own cells and the built-in parts before what a kit
    /// or another library brings, which may be thousands.
    fn list(c: *Cells, out: *std.ArrayList(Row)) Allocator.Error!void {
        const n = c.e.project.cells.rows.len;
        for (0..2 * n) |i| {
            const row: u32 = @intCast(i % n);
            if (c.near(row) != (i < n)) continue;
            try out.append(c.e.dialogs.strings(), try c.match(row) orelse continue);
        }
    }

    /// Whether index row `row` is a built-in part or a cell of the project's own.
    fn near(c: *const Cells, row: u32) bool {
        const cells = c.e.project.cells.rows.slice();
        const lib = cells.items(.lib)[row];
        if (c.e.session.libDir(lib) == null) return true; // bundled, or the kit's map
        const dir = c.e.project.strings.get(cells.items(.dir)[row]);
        return lib == 0 and c.e.explorer.kitOf(dir) == null;
    }

    /// Index row `row` as the chooser lists it; null when it does not match or cannot be used.
    fn match(c: *Cells, row: u32) Allocator.Error!?Row {
        const p = &c.e.project;
        const s = c.e.dialogs.strings();
        const cell = p.cells.rows.get(row);
        const skip = switch (c.purpose) {
            .insert => cell.kind == .shbench,
            .merge, .compare => cell.kind == .shprim, // only files with a schematic
            .delete => c.e.session.libDir(cell.lib) == null, // the bundled library
            .open => false,
            .waves, .deck => unreachable, // they list no cell
            .project, .import, .package, .virtuoso, .theme => unreachable, // nor do these
        };
        // A name of the kit's map stands for a cell of the kit, which is listed itself: only Insert
        // tells them apart.
        const mapped = p.libs.rows.items(.source)[cell.lib] == .map;
        if (skip or (mapped and c.purpose != .insert)) return null;
        const ref = if (c.purpose == .insert) try choose_pick.refOf(c.e, s, row) else null;
        const label = if (ref) |x| std.mem.cutPrefix(u8, x, "./") orelse x else try c.named(row);
        // Of a cell the first clause: the rest is how it netlists.
        const text = cell.text(&p.strings);
        const clause = if (cell.kind == .shbench) text else std.mem.sliceTo(text, ':');
        const about = if (p.techSource(row)) |x|
            std.fs.path.stem(try c.named(x))
        else
            try s.dupe(u8, clause);
        const how = Match.of(c.filter, label, p.strings.get(cell.stem), about) orelse return null;
        if (c.purpose == .insert and ref == null) {
            c.away = true;
            return null;
        }
        // Null: a name of the map, or built in.
        const file = (try opening.cellFile(c.e, s, row)).path;
        if (file) |x| if ((try c.seen.getOrPut(s, x)).found_existing) return null;
        return .{ .label = label, .about = about, .pick = .{ .cell = row }, .match = how };
    }

    /// Index row `row` as `lib:file`, or the file in the project's own library.
    fn named(c: *Cells, row: u32) Allocator.Error![]const u8 {
        const p = &c.e.project;
        var w: std.Io.Writer.Allocating = .init(c.e.dialogs.strings());
        const lib = p.libs.rows.items(.name)[p.cells.rows.items(.lib)[row]];
        if (lib.len > 0) w.writer.print("{s}:", .{lib}) catch return error.OutOfMemory;
        shell.cellRel(&w.writer, p, row) catch return error.OutOfMemory;
        return w.written();
    }
};

/// The `.raw` files the pump listed (`chores.listRaw`) that have each word of `filter`. The labels
/// borrow the listing, which `refill` rebuilds before it changes.
fn rawRows(e: *Editor, filter: []const u8, out: *std.ArrayList(Row)) Allocator.Error!void {
    for (e.saves.pending.raw.items) |f| {
        const m = Match.of(filter, f.path, std.fs.path.stem(f.path), f.about) orelse continue;
        const pick: router.Pick = .{ .file = f.path };
        const row: Row = .{ .label = f.path, .about = f.about, .match = m, .pick = pick };
        try out.append(e.dialogs.strings(), row);
    }
}

/// `choose.filter` (Enter): the typed text filters the rows, and the first is picked. In the waves
/// chooser a path typed with no row matching is read.
fn chooseFilter(e: *Editor, arg: []const u8) Allocator.Error!bool {
    const purpose = switch (e.dialogs.open) {
        .choose => |c| c.purpose,
        else => return false,
    };
    try refill(e, arg);
    const rows = e.dialogs.open.choose.picks.len;
    if (purpose == .waves and rows == 0 and std.mem.endsWith(u8, arg, ".raw")) {
        const typed = try e.frame.allocator().dupe(u8, arg);
        e.closeDialog();
        try opening.openWaves(e, typed);
    } else if (rows > 0) _ = try choosePick(e, 0);
    return true;
}

/// `choose.pick` of row `i` (null: not a row node): closes the chooser and acts on the row
/// for the chooser's purpose.
fn choosePick(e: *Editor, i: ?usize) Allocator.Error!bool {
    const c = switch (e.dialogs.open) {
        .choose => |c| c,
        else => return false,
    };
    const k = i orelse return false;
    if (k >= c.picks.len) return false;
    var pick = c.picks[k];
    const purpose = c.purpose;
    switch (pick) {
        .cell => |row| assert(row < e.project.cells.rows.len),
        .folder => |f| {
            try browse.enter(e, try e.frame.allocator().dupe(u8, f));
            return true;
        },
        // The next one is tried from the same list.
        .theme => |n| {
            const typed = try e.frame.allocator().dupe(u8, c.filter);
            if (try theme_cmd.pick(e, e.theme.nth(n).?)) try theme_cmd.saveView(e);
            try refill(e, typed);
            return true;
        },
        // The chooser's strings go with the close.
        .file => |f| pick = .{ .file = try e.frame.allocator().dupe(u8, f) },
    }
    e.closeDialog();
    return choose_pick.run(e, purpose, pick);
}

/// A fields dialog's value `node` (`dialog.props.val.<i>`) set to `arg`, trimmed; a check box
/// turned; or word `k` of a dropdown (`dialog.props.val.<i>.<k>`) taken.
fn propsField(e: *Editor, node: []const u8, arg: []const u8) !void {
    const p = switch (e.dialogs.open) {
        .props => |p| p,
        else => return,
    };
    const val = "dialog.props.val.";
    if (!std.mem.startsWith(u8, node, val)) return;
    const row, const word = std.mem.cutScalar(u8, node[val.len..], '.') orelse
        .{ node[val.len..], "" };
    const i = std.fmt.parseInt(usize, row, 10) catch return;
    if (i >= p.fields.len) return;
    const f = &p.fields[i];
    const text = std.mem.trim(u8, arg, " \t\r\n");
    if (word.len > 0) {
        const k = std.fmt.parseInt(usize, word, 10) catch return;
        if (k < f.choices.len) f.value = f.choices[k].value;
    } else if (f.control == .flag and text.len == 0) {
        f.value = if (std.mem.eql(u8, f.value, "true")) "false" else "true";
    } else f.value = try e.dialogs.strings().dupe(u8, text);
}

/// OK of a fields dialog: the header's set or removed attributes as one transaction. Of the search
/// dialog, `node` tells Find from Replace all, which Enter in the replacement's field also is.
fn propsOk(e: *Editor, reqs: *Reqs, h: DocHandle, node: []const u8) Allocator.Error!bool {
    const p = switch (e.dialogs.open) {
        .props => |p| p,
        else => {
            e.closeDialog();
            return true;
        },
    };
    if (p.of == .search) {
        // The dialog's strings go with the close: the values are copied out first.
        const a = e.frame.allocator();
        const fields = try a.dupe(router.Field, p.fields);
        for (fields) |*f| f.value = try a.dupe(u8, f.value);
        e.closeDialog();
        const replace = std.mem.eql(u8, node, "dialog.props.replace") or
            std.mem.eql(u8, node, "dialog.props.val.2");
        return search_cmd.ok(e, reqs, h, fields, if (replace) .replace else .find);
    }
    if (p.of == .pull) {
        _ = try transfer_cmd.pull(e, p.fields);
        return true;
    }
    assert(p.of == .header); // the others returned above
    // The ops live in the frame's arena; the dialog's strings go with the close.
    const a = e.frame.allocator();
    var ops: std.ArrayList(doc.Op) = .empty;
    for (p.fields) |f| {
        if (std.mem.eql(u8, f.value, f.original)) continue;
        const key = try a.dupe(u8, f.key);
        if (f.value.len == 0) {
            try ops.append(a, .{ .remove_attr = .{ .target = .header, .key = key } });
        } else {
            const values = try a.alloc([]const u8, 1);
            values[0] = try a.dupe(u8, f.value);
            try ops.append(a, .{ .set_attr = .{
                .target = .header,
                .key = key,
                .values = values,
            } });
        }
    }
    e.closeDialog();
    try apply.commit(e, reqs, h, "edit header", ops.items);
    assert(ops.items.len <= p.fields.len);
    return true;
}

/// The header dialog: `doc`, `prefix` and `category`, valued from the header.
fn openHeader(e: *Editor, h: DocHandle) Allocator.Error!void {
    const d = e.project.doc(h) orelse return;
    const s = e.dialogs.strings();
    const keys = [_][]const u8{ "doc", "prefix", "category" };
    const fields = try s.alloc(router.Field, keys.len);
    for (fields, keys) |*f, k| {
        const v = try s.dupe(u8, d.headerValue(k) orelse "");
        f.* = .{ .key = k, .label = k, .value = v, .original = v };
    }
    const props: router.Props = .{ .of = .header, .title = "Header", .fields = fields };
    const dialog: router.Dialog = .{ .props = props };
    e.showDialog(dialog, "dialog.props");
    e.dialogs.focus_next = "dialog.props.val.0";
    assert(fields.len == 3);
}

/// OK of the enter-text dialog: Enter submits the field's text as `arg`; the button
/// submits none, and the typing already reached the dialog. Empty text places nothing.
fn enterTextOk(e: *Editor, arg: []const u8) Allocator.Error!void {
    const t = switch (e.dialogs.open) {
        .text => |t| t,
        else => return e.closeDialog(),
    };
    const a = e.toolArena();
    const txt = try a.dupe(u8, std.mem.trim(u8, if (arg.len == 0) t.typed else arg, " \t\r\n"));
    var purpose = t.purpose;
    if (purpose == .path) purpose.path.from = try a.dupe(u8, purpose.path.from); // it goes with it
    const refused: ?[]const u8 = switch (purpose) {
        .save_as => |as| try files.saveAs(e, as, txt, false),
        .import_to => |src| try import_cmd.start(e, src, txt),
        .export_to => if (txt.len == 0) "Type a name" else null,
        .new_cell => if (e.active()) |x| try subckt_cmd.wrongName(e, x[0], txt) else null,
        else => null,
    };
    if (refused) |why| { // the dialog stays, and says why
        const s = e.dialogs.strings();
        e.dialogs.open.text.note = try s.dupe(u8, why);
        e.dialogs.open.text.typed = try s.dupe(u8, txt);
        e.flags.ui_stale = true;
        return;
    }
    if (e.dialogs.open == .ask) return; // about a file that is there
    e.closeDialog();
    if (txt.len == 0) return; // xschem: empty text places nothing
    const what: tool_mod.Placement = switch (purpose) {
        .label => .{ .label = txt },
        .port => |p| .{ .port = .{ .name = txt, .output = p.output } },
        .text => .{ .text = txt },
        .sym_pin => .{ .sym_pin = txt },
        .setting => |c| return view.setting(e, c, txt),
        .layer_color => {
            _ = try view.run(e, .layer_color, txt);
            return;
        },
        .path => |x| return rename.want(e, x.from, txt, x.copy),
        .save_as, .import_to => return, // above
        .export_to => |c| return export_cmd.to(e, c, txt),
        .layout_name => {
            return layout_cmd.save(e, txt);
        },
        .new_cell => return queue.command(e, Cmd.make_subcircuit.name(), txt),
    };
    e.g.tool = .{ .place = .{ .what = what, .at = e.pointerWorld(), .lin = .identity } };
    assert(!e.dialogs.modal());
}
