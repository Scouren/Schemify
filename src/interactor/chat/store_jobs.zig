//! The agent's store requests at the app's store door: `store.install`, `store.update`,
//! `store.remove`, and the cold `store.list`/`store.info`. Each is a row that moves over frames,
//! one `advance` per frame before the store session's own:
//!
//!   index    the index is not in: a refresh request went to the store's worker (never a fetch
//!            on the frame); the row waits until the worker is idle again
//!   consent  the store's own permission dialog is up (`core.grants`): the person's Allow
//!            there, never the agent's, queues the install
//!   running  the install, update, removal or `pdk.install` runs on the store's worker
//!   done     the answer waits for the harness's `poll`
//!
//! The harness's gate asked the person before any of this (`install` never becomes allow, Ask
//! mode refuses it), and the store asks again for what it asks a click for: this file only
//! does what a click on Install does (`store_cmd.run`, the same arm), and never runs
//! `grants_allow` (a command that needs the person, `Cmd.needsUser`). Success is read from
//! the tables the worker wrote (the listing, the PDK installs), the text from the status line.
//!
//! Memory: a row's strings are the editor's `gpa`'s; answers live in the caller's arena.
//! Capacity: `ROWS_MAX` rows; the oldest finished one makes room. Allocation failure is the
//! only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const editor = @import("../commands/editor.zig");
const harness = @import("../harness/harness.zig");
const platform = @import("../platform/platform.zig");
const store = @import("../../entity/store/store.zig");
const pdk = @import("../pdk/pdk.zig");
const packages = @import("../packages/packages.zig");

const Editor = editor.Editor;
const Verb = harness.ports.Store.Verb;

/// Requests the door holds at once.
pub const ROWS_MAX = 8;

const Phase = enum { index, consent, running, done };

/// One request.
pub const Row = struct {
    ticket: u32,
    verb: Verb,
    phase: Phase,
    kind: []u8,
    name: []u8,
    /// `store.install`'s version ("": the newest); for `pdk` the family's version once known.
    arg: []u8,
    /// A finished row: the text and whether it is an answer or a refusal.
    said: []u8 = &.{},
    failed: bool = false,
};

/// What `advance` reads of the app besides the editor.
pub const Env = struct {
    ctx: *const platform.Context,
    /// The project directory and the state directory ("" = none).
    root: []const u8,
    state: []const u8 = "",
};

/// The door's requests.
pub const Jobs = struct {
    rows: std.ArrayList(Row) = .empty,
    next: u32 = 1,

    /// Frees every row.
    pub fn deinit(j: *Jobs, gpa: Allocator) void {
        assert(j.rows.items.len <= ROWS_MAX);
        for (j.rows.items) |r| free(gpa, r);
        j.rows.deinit(gpa);
    }

    /// Whether the listing the reads answer from is the fetched index.
    pub fn loaded(e: *const Editor) bool {
        return e.store.list == .index and e.store.items.len > 0;
    }

    /// Starts `verb`; its ticket, or why the store refuses it at once.
    pub fn start(
        j: *Jobs,
        e: *Editor,
        verb: Verb,
        kind: []const u8,
        name: []const u8,
        arg: []const u8,
    ) Allocator.Error!platform.Res(u32) {
        assert(name.len < 1 << 10);
        // A built-in ships with the app: installing it is enabling it from the bundle, which
        // reads no index (a missing or untrusted one cannot stop it).
        const builtin = verb == .install and packages.builtin.byName(name) != null;
        if (j.rows.items.len == ROWS_MAX and !j.evict(e.gpa)) {
            return .{ .err = "the store is working on eight requests: wait for them (task.list)" };
        }
        const gpa = e.gpa;
        const row: Row = .{
            .ticket = j.next,
            .verb = if (builtin) .enable else verb,
            .phase = .index,
            .kind = try gpa.dupe(u8, if (builtin) "" else kind),
            .name = try gpa.dupe(u8, name),
            .arg = try gpa.dupe(u8, if (builtin) "yes" else arg),
        };
        errdefer free(gpa, row);
        try j.rows.append(gpa, row);
        j.next +%= 1;
        const r = &j.rows.items[j.rows.items.len - 1];
        const reads = verb == .list or verb == .info;
        if (r.verb == .enable) {
            // A toggle needs the listing (the built-ins are always on it), never the index.
            const rebuild: store.view.Req = .{ .refresh = .{ .outdated = false, .fetch = false } };
            if (listed(e, r)) try proceed(e, r) else try e.store.reqs.append(gpa, rebuild);
            return .{ .ok = r.ticket };
        }
        const needs_index = reads or !isPdk(kind) or versionOf(r) == null;
        if (needs_index and !loaded(e)) {
            try e.store.reqs.append(gpa, .{ .refresh = .{ .outdated = false } });
        } else try proceed(e, r);
        return .{ .ok = r.ticket };
    }

    /// One frame: moves every waiting row as far as the store has got.
    pub fn advance(j: *Jobs, e: *Editor, env: Env) Allocator.Error!void {
        assert(j.rows.items.len <= ROWS_MAX);
        for (j.rows.items) |*r| switch (r.phase) {
            .done => {},
            // A toggle waits only for the listing's rebuild, never a fetch.
            .index => if (if (r.verb == .enable) e.store.reqs.items.len == 0 else !busy(e)) {
                try proceed(e, r);
            },
            .consent => if (e.store.consent == null) {
                r.phase = .running;
                if (!busy(e)) try finish(e, env, r); // Cancel: nothing was queued
            },
            .running => if (!busy(e)) try finish(e, env, r),
        };
    }

    /// Whether a row waits for the worker (the window polls); one waiting for the person's
    /// click in the permission dialog does not.
    pub fn polling(j: *const Jobs) bool {
        for (j.rows.items) |r| if (r.phase == .index or r.phase == .running) return true;
        return false;
    }

    /// The finished row of `ticket`, removed (the caller frees it with `free`).
    pub fn take(j: *Jobs, ticket: u32) ?Row {
        for (j.rows.items, 0..) |r, i| if (r.ticket == ticket) {
            if (r.phase != .done) return null;
            return j.rows.orderedRemove(i);
        };
        return null;
    }

    /// Drops the oldest finished row; false when none is.
    fn evict(j: *Jobs, gpa: Allocator) bool {
        for (j.rows.items, 0..) |r, i| if (r.phase == .done) {
            free(gpa, j.rows.orderedRemove(i));
            return true;
        };
        return false;
    }
};

/// Frees a row's text, which `gpa` owns.
pub fn free(gpa: Allocator, r: Row) void {
    gpa.free(r.kind);
    gpa.free(r.name);
    gpa.free(r.arg);
    gpa.free(r.said);
}

/// A worker runs or a request waits for it (the session takes requests each frame).
fn busy(e: *const Editor) bool {
    return e.store.busy or e.store.reqs.items.len > 0;
}

/// The listing has `r`'s package and no request waits to rebuild it.
fn listed(e: *const Editor, r: *const Row) bool {
    return e.store.reqs.items.len == 0 and store.items.byNameIn(e.store.items, r.name) != null;
}

fn isPdk(kind: []const u8) bool {
    return std.mem.eql(u8, kind, "pdk");
}

/// The version a PDK request names, or its family's pinned one (null: the index knows).
fn versionOf(r: *const Row) ?[]const u8 {
    if (r.arg.len > 0) return r.arg;
    const rec = pdk.recipe.recipe(r.name) orelse return null;
    return pdk.recipe.pinnedVersion(rec);
}

fn fail(e: *Editor, r: *Row, comptime fmt: []const u8, args: anytype) Allocator.Error!void {
    const text = try std.fmt.allocPrint(e.gpa, fmt, args);
    e.gpa.free(r.said);
    r.said = text;
    r.failed = true;
    r.phase = .done;
}

fn succeed(e: *Editor, r: *Row, text: []const u8) Allocator.Error!void {
    e.gpa.free(r.said);
    r.said = try e.gpa.dupe(u8, text);
    r.phase = .done;
}

/// The index is as loaded as it will get: answer a read, or do what a click does.
fn proceed(e: *Editor, r: *Row) Allocator.Error!void {
    assert(r.phase == .index);
    if (r.verb == .list or r.verb == .info) return succeed(e, r, "");
    if (isPdk(r.kind)) return pdkRun(e, r);
    if (r.verb != .enable and !Jobs.loaded(e)) {
        return fail(e, r, "the store has no index to install from: {s}", .{e.store.note});
    }
    const it = store.items.byNameIn(e.store.items, r.name) orelse
        return fail(e, r, "no {s} `{s}` in the store index (store.list)", .{ r.kind, r.name });
    if (!kindIs(r.kind, it)) {
        return fail(e, r, "`{s}` is a {s} in the store, not a {s}", .{
            r.name, wordOf(it), r.kind,
        });
    }
    if (r.verb == .enable) if (try enableRefusal(e, r, it)) return;
    if (r.arg.len > 0 and r.verb != .remove and r.verb != .enable) {
        const known = if (it.entry) |en| en.release(r.arg) != null else false;
        if (!known) return fail(e, r, "`{s}` has no release {s} (store.info lists them)", .{
            r.name, r.arg,
        });
    }
    if (e.dialogs.modal() and e.dialogs.open != .store) {
        return fail(e, r, "a dialog is open: the person closes it, then asks again", .{});
    }
    if (e.dialogs.open != .store) e.showDialog(.store, "dialog.store");
    try setPick(e, r.name);
    const cmd: editor.Cmd = switch (r.verb) {
        .install => .store_install,
        .update => .store_update,
        .remove => .store_uninstall,
        .enable => if (std.mem.eql(u8, r.arg, "yes")) .store_enable else .store_disable,
        else => unreachable,
    };
    const before = e.store.reqs.items.len;
    const pick: []const u8 = if (r.verb == .remove or r.verb == .enable) "" else r.arg;
    _ = try editor.store_cmd.run(e, cmd, pick, cmd.name());
    if (e.dialogs.open == .grants and e.store.consent != null) {
        r.phase = .consent;
    } else if (e.store.reqs.items.len > before) {
        r.phase = .running;
    } else {
        try fail(e, r, "{s}", .{e.status()});
    }
}

/// `pdk.install <family> <version>` on the store's worker (the PDKs tab's request).
fn pdkRun(e: *Editor, r: *Row) Allocator.Error!void {
    const version = versionOf(r) orelse blk: {
        const it = store.items.byNameIn(e.store.items, r.name);
        break :blk (if (it) |x| x.latest else null) orelse return fail(e, r, "name the " ++
            "version of {s}: pdk.list_remote lists them", .{r.name});
    };
    if (pdk.recipe.recipe(r.name) == null) {
        return fail(e, r, "`{s}` is not a PDK family (pdk.list names them)", .{r.name});
    }
    const a = e.store.req_arena.allocator();
    const name: []const u8 = if (r.verb == .remove) "pdk.remove" else "pdk.install";
    const args = try std.fmt.allocPrint(a, "{s} {s}", .{ r.name, version });
    try e.store.reqs.append(e.gpa, .{ .pdk = .{ .name = try a.dupe(u8, name), .args = args } });
    e.gpa.free(r.arg);
    r.arg = try e.gpa.dupe(u8, version);
    r.phase = .running;
}

/// The worker is idle: the outcome, from the tables it wrote and the status line it set.
fn finish(e: *Editor, env: Env, r: *Row) Allocator.Error!void {
    assert(r.phase == .running);
    if (isPdk(r.kind)) {
        var arena: std.heap.ArenaAllocator = .init(e.gpa);
        defer arena.deinit();
        const state: ?[]const u8 = if (env.state.len > 0) env.state else null;
        const st = try pdk.status(env.ctx, arena.allocator(), env.root, state);
        const fv: pdk.Fv = .{ .family = r.name, .version = r.arg };
        const have = st.isComplete(fv);
        if (have == (r.verb != .remove)) return succeed(e, r, e.status());
        return fail(e, r, "{s}", .{e.status()});
    }
    const it = store.items.byNameIn(e.store.items, r.name);
    if (r.verb == .enable) return finishEnable(e, r, it);
    const stored = it != null and it.?.have == .store;
    if (r.verb == .remove) {
        if (it == null or it.?.have == .no) return succeed(e, r, e.status());
    } else if (stored) return succeed(e, r, e.status());
    if (std.mem.startsWith(u8, e.status(), "nothing installed")) {
        return fail(e, r, "the person cancelled the permission dialog: nothing installed", .{});
    }
    return fail(e, r, "{s}", .{e.status()});
}

/// Settles a toggle that needs no store command: a package that is no built-in, or one already
/// as asked. True when the row is done.
fn enableRefusal(e: *Editor, r: *Row, it: *const store.items.Item) Allocator.Error!bool {
    const want = std.mem.eql(u8, r.arg, "yes");
    if (it.have == .builtin and it.kind != .theme) {
        if (it.have.builtin != want) return false;
        try succeed(e, r, if (want) "already on" else "already off");
        return true;
    }
    try fail(e, r, "`{s}` is not a built-in (store.remove uninstalls an installed package)", .{
        r.name,
    });
    return true;
}

/// A built-in's toggle ran: it holds when the listing shows it on or off as asked.
fn finishEnable(e: *Editor, r: *Row, it: ?*const store.items.Item) Allocator.Error!void {
    const want = std.mem.eql(u8, r.arg, "yes");
    if (it) |x| if (x.have == .builtin and x.have.builtin == want) {
        const said = try std.fmt.allocPrint(e.gpa, "{s} {s}{s}", .{
            if (want) "Enabled" else "Disabled",
            r.name,
            if (want) "; reopen the project to load it" else "; reopen the project to unload it",
        });
        defer e.gpa.free(said);
        return succeed(e, r, said);
    };
    if (std.mem.startsWith(u8, e.status(), "nothing installed")) {
        return fail(e, r, "the person cancelled the permission dialog: nothing changed", .{});
    }
    return fail(e, r, "{s}", .{e.status()});
}

/// Sets the Store's pick (the item its Install button acts on) without a README fetch.
fn setPick(e: *Editor, name: []const u8) Allocator.Error!void {
    const next = try e.gpa.dupe(u8, name);
    e.gpa.free(e.store.view.pick);
    e.store.view.pick = next;
    e.store.view.page = "";
}

/// The word the tools spell `it`'s kind with: a `tool` package is a simulator, or a layout
/// tool when its newest release asks for `run_tools` (as the Store's Layout tab sorts them).
pub fn wordOf(it: *const store.items.Item) []const u8 {
    if (it.kind != .tool) return @tagName(it.kind);
    const en = it.entry orelse return "sim";
    if (en.releases.len == 0) return "sim";
    for (en.releases[0].grants) |g| if (std.mem.eql(u8, g.word, "run_tools")) return "layout";
    return "sim";
}

/// Whether `word` (a tool's `kind` argument; "" = any) names `it`'s kind.
pub fn kindIs(word: []const u8, it: *const store.items.Item) bool {
    return word.len == 0 or std.mem.eql(u8, word, wordOf(it));
}
