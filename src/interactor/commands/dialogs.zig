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
const choose_pick = @import("choose_pick.zig");
const search_cmd = @import("search_cmd.zig");
const export_cmd = @import("export_cmd.zig");
const disk = @import("disk.zig");
const docs_cmd = @import("docs_cmd.zig");
const props_cmd = @import("props_cmd.zig");
const script_cmd = @import("script_cmd.zig");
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
        .dialog_close => e.closeDialog(),
        .props_field => propsField(e, node, arg) catch return error.OutOfMemory,
        .props_ok => return propsOk(e, reqs, h),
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
            if (i < p.fields.len) {
                p.fields[i].value = try s.dupe(u8, std.mem.trim(u8, text, " \t\r\n"));
            }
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

/// Opens the chooser for `purpose` listing the project's cells (the tool goes idle); the
/// waves chooser asks the pump to list the `.raw` files.
pub fn openChooser(e: *Editor, purpose: router.ChooseFor) Allocator.Error!void {
    return openChooserFor(e, purpose, "");
}

/// `openChooser` with `note` (`waves.load.<analysis>`: the analysis the file is for).
pub fn openChooserFor(
    e: *Editor,
    purpose: router.ChooseFor,
    note: []const u8,
) Allocator.Error!void {
    e.showDialog(.{ .choose = .{ .purpose = purpose } }, "dialog.choose");
    e.dialogs.focus_next = "dialog.choose.filter";
    if (purpose == .waves or purpose == .deck) e.saves.pending.list_raw = true;
    e.dialogs.open.choose.note = try e.dialogs.strings().dupe(u8, note);
    try refill(e, "");
    assert(e.dialogs.open == .choose);
}

/// The rows' storage: what each shows and picks, in the dialog's arena (`refill` rebuilds it).
pub const Rows = struct {
    s: Allocator,
    labels: std.ArrayList([]const u8) = .empty,
    abouts: std.ArrayList([]const u8) = .empty,
    picks: std.ArrayList(router.Pick) = .empty,

    fn full(r: *const Rows) bool {
        return r.labels.items.len == router.CHOOSER_ROWS;
    }

    pub fn insert(
        r: *Rows,
        at: usize,
        label: []const u8,
        about: []const u8,
        pick: router.Pick,
    ) Allocator.Error!void {
        if (r.full()) return;
        try r.labels.insert(r.s, at, label);
        try r.abouts.insert(r.s, at, about);
        try r.picks.insert(r.s, at, pick);
    }
};

/// Whether every word of `filter` is in `label` or `about`, ignoring case.
fn hasWords(filter: []const u8, label: []const u8, about: []const u8) bool {
    var words = std.mem.tokenizeScalar(u8, filter, ' ');
    while (words.next()) |x| {
        if (std.ascii.findIgnoreCase(label, x) != null) continue;
        if (std.ascii.findIgnoreCase(about, x) == null) return false;
    }
    return true;
}

/// Sets the chooser's filter to `filter` (copied) and lists the rows whose label (`lib:file`, or
/// the file in the project library; a `.raw` file's path for waves) or description contains each of
/// its words, ignoring case, a cell whose name starts with it first; at most `CHOOSER_ROWS` (the
/// chooser's list is windowed). The dialog's strings are rebuilt, so `filter` must not be one of
/// them.
pub fn refill(e: *Editor, filter: []const u8) Allocator.Error!void {
    assert(e.dialogs.open == .choose);
    const purpose = e.dialogs.open.choose.purpose;
    var note_buf: [64]u8 = undefined;
    const old = e.dialogs.open.choose.note;
    const note = note_buf[0..@min(old.len, note_buf.len)];
    @memcpy(note, old[0..note.len]);
    _ = e.dialogs.arena.reset(.retain_capacity);
    const s = e.dialogs.strings();
    var r: Rows = .{ .s = s };
    if (browse.browses(purpose, filter)) {
        try browse.rows(e, purpose, filter, &r);
    } else if (purpose == .waves or purpose == .deck) {
        try rawRows(e, filter, &r);
    } else try cellRows(e, purpose, filter, &r);
    const c = &e.dialogs.open.choose;
    c.filter = try s.dupe(u8, filter);
    c.note = try s.dupe(u8, note);
    c.labels = r.labels.items;
    c.abouts = r.abouts.items;
    c.picks = r.picks.items;
    e.flags.ui_stale = true;
    assert(c.labels.len == c.picks.len);
    assert(c.labels.len == c.abouts.len);
}

/// The index rows `purpose` can use whose label has `filter`: the project's own cells and the
/// built-in parts before what a kit or another library brings, which may be thousands.
fn cellRows(
    e: *const Editor,
    purpose: router.ChooseFor,
    filter: []const u8,
    r: *Rows,
) Allocator.Error!void {
    const p = &e.project;
    var first: usize = 0; // rows at the front whose cell's name starts with what was typed
    const n = p.cells.rows.len;
    for (0..2 * n) |i| {
        if (r.full()) break; // the chooser's list is windowed: later rows are not shown
        const row = i % n;
        const c = p.cells.rows.get(row);
        const near = c.lib == 0 or e.session.libDir(c.lib) == null; // null: the core library
        if (near != (i < n)) continue;
        const skip = switch (purpose) {
            .insert => c.kind == .shbench,
            .merge, .compare => c.kind == .shprim, // only files with a schematic
            .delete => e.session.libDir(c.lib) == null, // not the bundled core library
            .open => false,
            .waves, .deck, .project, .import => unreachable, // they list no cell
        };
        if (skip) continue;
        var w: std.Io.Writer.Allocating = .init(r.s);
        const lib = p.libs.rows.items(.name)[c.lib];
        if (lib.len > 0) w.writer.print("{s}:", .{lib}) catch return error.OutOfMemory;
        shell.cellRel(&w.writer, p, @intCast(row)) catch return error.OutOfMemory;
        // A cell goes in by its name: which file holds it is no part of it.
        const label = if (purpose == .insert) std.fs.path.stem(w.written()) else w.written();
        const doc_text = if (c.iface) |*x| x.headerValue("doc") orelse "" else "";
        if (!hasWords(filter, label, doc_text)) {
            w.deinit();
            continue;
        }
        // The first clause: the rest is how it netlists.
        const about = std.mem.sliceTo(doc_text, ':');
        const named = std.ascii.startsWithIgnoreCase(p.strings.get(c.stem), filter);
        const at = if (named) first else r.labels.items.len;
        try r.insert(at, label, try r.s.dupe(u8, about), .{ .cell = @intCast(row) });
        first += @intFromBool(named);
    }
}

/// The `.raw` files the pump listed (`chores.listRaw`) whose path has `filter`. The labels
/// borrow the listing, which `refill` rebuilds before it changes.
fn rawRows(e: *const Editor, filter: []const u8, r: *Rows) Allocator.Error!void {
    for (e.saves.pending.raw.items) |f| {
        if (r.full()) break;
        if (std.ascii.findIgnoreCase(f, filter) == null) continue;
        try r.insert(r.labels.items.len, f, "", .{ .file = f });
    }
}

/// `choose.filter` (Enter): the typed text filters the rows, and the first is picked; to delete a
/// file it must be the only one. In the waves chooser a path typed with no row matching is read.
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
    } else if (rows == 1 or (rows > 1 and arg.len > 0)) {
        _ = try choosePick(e, 0);
    }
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
        // The chooser's strings go with the close.
        .file => |f| pick = .{ .file = try e.frame.allocator().dupe(u8, f) },
    }
    e.closeDialog();
    return choose_pick.run(e, purpose, pick);
}

/// A fields dialog's value `node` (`…<i>`) set to `arg`, trimmed.
fn propsField(e: *Editor, node: []const u8, arg: []const u8) !void {
    const p = switch (e.dialogs.open) {
        .props => |p| p,
        else => return,
    };
    const i = std.fmt.parseInt(usize, node_id.afterLast(node, '.'), 10) catch return;
    if (i >= p.fields.len) return;
    p.fields[i].value = try e.dialogs.strings().dupe(u8, std.mem.trim(u8, arg, " \t\r\n"));
    assert(p.fields[i].value.len <= arg.len);
}

/// OK of a fields dialog: the header's set or removed attributes as one transaction.
fn propsOk(e: *Editor, reqs: *Reqs, h: DocHandle) Allocator.Error!bool {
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
        return search_cmd.ok(e, reqs, h, fields);
    }
    assert(p.of == .header); // the search dialog returned above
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
    const purpose = t.purpose;
    const refused: ?[]const u8 = switch (purpose) {
        .save_as => |as| try files.saveAs(e, as, txt, false),
        .import_to => |src| try import_cmd.start(e, src, txt),
        .export_to => if (txt.len == 0) "Type a name" else null,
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
        .save_as, .import_to => return, // above
        .export_to => |c| return export_cmd.to(e, c, txt),
        .layout_name => {
            return layout_cmd.save(e, txt);
        },
    };
    e.g.tool = .{ .place = .{ .what = what, .at = e.pointerWorld(), .lin = .identity } };
    assert(!e.dialogs.modal());
}
