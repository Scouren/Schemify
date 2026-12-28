//! The properties form's data: the object it edits, its rows with what is typed in them, and what
//! the presenter writes of it. It is no dialog (`Dialogs` is modal, this is not): it stands at a
//! side of the canvas while its document and view are shown, and commands run beside it.
//!
//! The interactor (`commands/props_cmd.zig`) is the only writer. Every text lives in `arena`,
//! which is reset when the rows are read again, or is static.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const doc = @import("../entity/doc/doc.zig");
const selection = @import("../entity/selection/selection.zig");
const DocHandle = doc.open.DocHandle;
const ObjKey = selection.ObjKey;

/// What a row is edited with.
pub const Control = enum(u8) { text, choice, flag, fixed };
/// The section a row stands in: the object's own fields, its cell's parameters, and what is
/// stored that the cell does not declare.
pub const Group = enum(u8) { object, params, unknown };
/// How a row's problem is said: `bad` keeps Apply from writing, `warn` does not.
pub const Tone = enum(u8) { warn, bad };

/// What a typed text must be.
pub const Syntax = enum(u8) {
    /// What the record's own schema takes.
    record,
    /// An instance's name: no other has it.
    name,
    /// A reference to a cell of the project.
    cell,
    expr,
    template,
    /// A listed word, or anything: nothing to check.
    any,
};

/// Where Apply writes a row: the record's attribute, or its positional field.
pub const Slot = union(enum(u8)) {
    attr: []const u8,
    field: u32,

    /// Whether both are the same place of a record.
    pub fn eql(a: Slot, b: Slot) bool {
        return switch (a) {
            .attr => |k| b == .attr and std.mem.eql(u8, k, b.attr),
            .field => |i| b == .field and i == b.field,
        };
    }
};

/// One word of a choice: what is stored ("": nothing, the default) and how it reads.
pub const Choice = struct { value: []const u8, label: []const u8 };

/// One row of the form.
pub const Row = struct {
    group: Group,
    control: Control = .text,
    syntax: Syntax = .any,
    to: Slot,
    label: []const u8,
    /// The parameter's `kind` in its cell.
    kind: []const u8 = "",
    unit: []const u8 = "",
    /// The tooltip of the label: the parameter's `doc`.
    tip: []const u8 = "",
    /// Shown grey in an empty field.
    hint: []const u8 = "",
    /// What an unset row is: typing it stores nothing. "" when it has none.
    default: []const u8 = "",
    choices: []const Choice = &.{},
    /// What every object stores ("": nothing), and what is typed.
    original: []const u8 = "",
    value: []const u8 = "",
    /// What they store where that differs (`mixed: 4u, 8u`): then nothing is written until the row
    /// is `touched`, which a text typed and taken out again is not.
    mixed: []const u8 = "",
    touched: bool = false,
    /// What an expression is worth, beside the field.
    worth: []const u8 = "",
    /// What is wrong with the value, under the field ("": nothing).
    problem: []const u8 = "",
    tone: Tone = .warn,

    /// What Apply stores: a typed default is no override.
    pub fn want(r: *const Row) []const u8 {
        assert(r.to == .field or r.to.attr.len > 0);
        if (r.mixed.len == 0 and std.mem.eql(u8, r.value, r.original)) return r.original;
        return if (std.mem.eql(u8, r.value, r.default)) "" else r.value;
    }

    /// Whether Apply writes it.
    pub fn changed(r: *const Row) bool {
        if (r.control == .fixed) return false;
        return if (r.mixed.len > 0) r.touched else !std.mem.eql(u8, r.want(), r.original);
    }

    /// Whether a flag is on.
    pub fn on(r: *const Row) bool {
        assert(r.control == .flag);
        assert(r.choices.len == 0);
        return std.mem.eql(u8, if (r.value.len > 0) r.value else r.default, "true");
    }
};

/// A line of what the form shows and nobody types: a pin and its net, a value of the operating
/// point.
pub const Line = struct {
    name: []const u8,
    value: []const u8,
    /// Said beside it.
    extra: []const u8 = "",
    tone: ?Tone = null,
};

/// Which job of which run an operating point is of: the run's number in this session, the job, and
/// whether it is done.
pub const OpKey = struct { run: u32 = 0, job: u32 = 0, done: bool = false };

/// What Apply writes to: the one object of the list the form is at, all that were selected, or all
/// of its kind (the instances of one cell).
pub const Scope = enum(u8) { one, selected, alike };

/// What happens once an applied edit is in the document: nothing to wait for, the form stays, it
/// closes, or it goes to other objects (keys of the frame), another scope, or the next or the
/// previous object.
pub const After = union(enum(u8)) {
    none,
    stay,
    close,
    to: []const ObjKey,
    scope: Scope,
    step: i8,
};

/// The side of the canvas the form stands at.
pub const Side = enum(u8) { left, right };

/// The form.
pub const Form = struct {
    arena: std.heap.ArenaAllocator,
    /// `hidden`: open on an object whose document or view is not the one shown.
    state: enum(u8) { closed, hidden, shown } = .closed,
    /// Valid while it is not closed.
    doc: DocHandle = undefined,
    /// The side of the cell its objects are on.
    view: enum(u8) { schematic, symbol } = .schematic,
    scope: Scope = .one,
    /// What Apply writes to, and what the canvas shows selected.
    targets: []const ObjKey = &.{},
    /// The objects it was opened on, and those Previous and Next go through, `at` the one it is at.
    picked: []const ObjKey = &.{},
    objs: []const ObjKey = &.{},
    at: u32 = 0,
    /// How the scopes read in the Apply to line ("": not offered).
    scopes: [3][]const u8 = @splat(""),
    /// `Selection.epoch` the selection was last looked at.
    sel_epoch: u32 = 0,
    /// The row last typed in or given the keyboard: Next keeps to it.
    hand: u32 = 0,
    /// The rows of the target's table when they were read: a symbol's pin is a row number.
    table_len: u32 = 0,
    /// The document's epoch and the editor's `generation` the rows were read at.
    epoch: u32 = 0,
    generation: u32 = 0,
    after: After = .none,
    side: Side = .right,
    /// Another object is selected, and what is typed keeps the form on this one.
    pinned: bool = false,
    /// The cell has a schematic to descend into.
    enters: bool = false,
    title: []const u8 = "",
    sub: []const u8 = "",
    /// The tooltip of `sub`: the cell's `doc`.
    about: []const u8 = "",
    /// The head of the object's own rows (`INSTANCE`).
    heading: []const u8 = "",
    /// Why nothing can be edited ("": it can).
    locked: []const u8 = "",
    rows: []Row = &.{},
    /// An instance's connections, or the net of a wire, label or port; of one object only.
    nets: []const Line = &.{},
    /// The operating point of a MOS instance in the run shown: which, what to know of it, and its
    /// values, three to a line and the region last.
    op_head: []const u8 = "",
    op_note: []const u8 = "",
    op: []const Line = &.{},
    /// The run and job `op` was read of.
    op_key: OpKey = .{},
    /// Moves when the rows are others than before: a field of the old ones gives the keyboard up.
    serial: u32 = 0,
    /// Moves when the form closes or goes to another object: its rows start at the top.
    visit: u32 = 0,
    focus_id: [32]u8 = undefined,

    /// A closed form, its texts from `gpa`.
    pub fn init(gpa: Allocator) Form {
        return .{ .arena = .init(gpa) };
    }

    /// Frees the texts.
    pub fn deinit(f: *Form) void {
        f.arena.deinit();
        f.* = undefined;
    }

    /// Closes it, with everything typed.
    pub fn close(f: *Form) void {
        const serial, const visit = .{ f.serial +% 1, f.visit +% 1 };
        _ = f.arena.reset(.retain_capacity);
        f.* = .{ .arena = f.arena, .serial = serial, .visit = visit };
        assert(f.state == .closed);
        assert(f.rows.len == 0);
        assert(f.targets.len == 0);
    }

    /// Whether something is typed that Apply would write.
    pub fn typed(f: *const Form) bool {
        assert(f.state != .closed or f.rows.len == 0);
        for (f.rows) |*r| if (r.changed()) return true;
        return false;
    }

    /// The first row Apply refuses; null when it would write them all.
    pub fn firstBad(f: *const Form) ?usize {
        assert(f.state != .closed or f.rows.len == 0);
        for (f.rows, 0..) |*r, i| {
            if (r.changed() and r.problem.len > 0 and r.tone == .bad) return i;
        }
        return null;
    }

    /// The node of row `i`'s control (valid until the next call).
    pub fn control(f: *Form, i: usize) []const u8 {
        assert(i < f.rows.len);
        // tidy: allow(swallowed-error) a u32 row fits
        const id = std.fmt.bufPrint(&f.focus_id, VAL ++ "{d}", .{i}) catch unreachable;
        assert(id.len > VAL.len);
        return id;
    }
};

/// The prefix of the rows' controls, the row's number after it.
pub const VAL = "props.form.val.";

test "a typed default stores nothing; a stored one is kept until it is typed over" {
    const t = std.testing;
    var r: Row = .{ .group = .params, .to = .{ .attr = "w" }, .label = "w", .default = "1u" };
    try t.expect(!r.changed());
    r.value = "1u";
    try t.expect(!r.changed());
    r.value = "2u";
    try t.expect(r.changed());
    r.original = "1u"; // an override that says the default
    r.value = "1u";
    try t.expect(!r.changed());
    r.value = "";
    try t.expect(r.changed() and r.want().len == 0);
}
