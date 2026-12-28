//! Installing and removing a program a package offers (`programs.records`): the core's own Install
//! and Remove. Install opens core's dialog first, which says the site, the file and its size and
//! sha256, the licence, and what a build needs; nothing downloads before the person allows it
//! there. A program that only its maker hands out opens the maker's page instead. The session
//! (`interactor/store/installs.zig`) does the work.
//!
//! The editor does no I/O. Request texts live in the store's request arena, the dialog's in the
//! dialog arena. Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const store = @import("../../entity/store/store.zig");
const ed = @import("editor.zig");
const store_cmd = @import("store_cmd.zig");

const Editor = ed.Editor;
const Offer = store.view.Offer;
const Row = store.view.Row;

/// Install: program `id` of the package that offers it, or the same name from the index when its
/// release there is newer than the pinned one. False when nobody offers it.
pub fn install(e: *Editor, id: []const u8) Allocator.Error!bool {
    assert(id.len > 0);
    const o = offer(e, id) orelse return false;
    const it = if (e.store.list == .index) store.items.byNameIn(e.store.items, id) else null;
    if (it) |x| if (x.entry) |en| {
        const newer = en.kind == .tool and en.releases[0].isProgram() and
            after(x.latest orelse "", o.row.release);
        if (newer and o.shipped and e.dialogs.open == .store) {
            _ = try store_cmd.run(e, .store_pick, id, "");
            return store_cmd.run(e, .store_install, "", "core.store.install");
        }
    };
    const way = o.way orelse {
        const home = if (o.row.home.len > 0) o.row.home else {
            try e.sayf("{s}: there is no build for this system", .{o.row.title});
            return true;
        };
        return openPage(e, o, home);
    };
    if (way.method == .page) return openPage(e, o, way.url);
    try ask(e, o, way);
    return true;
}

/// Remove: what the store installed of program `id`.
pub fn remove(e: *Editor, id: []const u8) Allocator.Error!bool {
    const o = offer(e, id) orelse return false;
    if (o.installed.len == 0) {
        try e.sayf("{s}: the store did not install it", .{o.row.title});
        return true;
    }
    try push(e, .{ .id = o.row.id, .sha256 = "", .remove = true });
    return true;
}

/// The maker's page of program `id`, where its Install does something else.
pub fn page(e: *Editor, id: []const u8) Allocator.Error!void {
    const o = offer(e, id) orelse return;
    const p = o.page() orelse return;
    _ = try openPage(e, o, p.url);
}

/// The other of the two copies of program `id`: the one that was here before runs (the person's row
/// names it), or Schemify's again (the row goes). Neither copy changes.
pub fn use(e: *Editor, id: []const u8) Allocator.Error!void {
    const o = offer(e, id) orelse return;
    if (o.theirs.len == 0 or o.installed.len == 0) return;
    if (o.own.len > 0 and !o.runsTheirs()) return; // a third one the person named: theirs to change
    const a = e.store.req_arena.allocator();
    const kind = try a.dupe(u8, id);
    try e.store.reqs.append(e.gpa, if (o.runsTheirs())
        .{ .sim_forget = .{ .kind = kind, .host = "" } }
    else
        .{ .sim_save = .{
            .kind = kind,
            .path = try a.dupe(u8, o.theirs),
            .args = &.{},
            .env = &.{},
            .host = "",
        } });
    e.flags.ui_stale = true;
    assert(e.store.reqs.items.len > 0);
}

/// What the person allowed in the dialog: the program and the very file it showed.
pub fn allowed(e: *Editor, c: store.view.Consent) Allocator.Error!void {
    assert(c.program.len > 0);
    try push(e, .{ .id = c.name, .sha256 = c.program, .remove = false });
}

// ---- private ----

fn offer(e: *const Editor, id: []const u8) ?*const Offer {
    for (e.store.offers) |*o| if (std.mem.eql(u8, o.row.id, id)) return o;
    return null;
}

fn openPage(e: *Editor, o: *const Offer, url: []const u8) Allocator.Error!bool {
    assert(std.mem.startsWith(u8, url, "https://"));
    try e.out.urls.append(e.gpa, try e.gpa.dupe(u8, url));
    try e.sayf("Opened {s}'s page: install it there, then set its path here", .{o.row.title});
    return true;
}

/// Opens the dialog for `o`'s file of this platform.
fn ask(e: *Editor, o: *const Offer, way: *const store.programs.Way) Allocator.Error!void {
    if (e.store.progress.id.len > 0) return e.say("the store is busy with another install");
    if (way.method == .build and !o.shipped and e.store.box == .open) {
        const f = "{s}: its build needs a sandbox, which this system does not have";
        return e.sayf(f, .{o.row.title});
    }
    const a = e.dialogs.strings();
    var rows: std.ArrayList(Row) = .empty;
    const put = struct {
        fn f(al: Allocator, out: *std.ArrayList(Row), word: []const u8, text: []const u8) !void {
            try out.append(al, .{ .word = word, .reason = try al.dupe(u8, text), .new = false });
        }
    }.f;
    if (!o.shipped) try put(a, &rows, "Offered by", try std.fmt.allocPrint(a, "the package {s}, " ++
        "which is not part of Schemify", .{o.package}));
    if (way.method.index()) |from| {
        if (o.lock_why.len > 0) return e.sayf("{s}: {s}", .{ o.row.title, o.lock_why });
        const each = "{s}, each file checked by its sha256";
        try put(a, &rows, "From", try std.fmt.allocPrint(a, each, .{from}));
        const f = "{d} in {s}, sha256 {s}…{s}";
        try put(a, &rows, "Packages", try std.fmt.allocPrint(a, f, .{
            o.lock_rows, way.script, o.lock[0..8], o.lock[56..],
        }));
    } else {
        try put(a, &rows, "From", site(way.url));
        try put(a, &rows, "File", try std.fmt.allocPrint(a, "{s}, {s}, sha256 {s}…{s}", .{
            std.fs.path.basenamePosix(way.url), try size(a, way.bytes),
            way.sha256[0..8],                   way.sha256[56..],
        }));
    }
    try put(a, &rows, "Licence", if (o.row.license.len > 0) o.row.license else "not stated");
    if (way.method == .build) {
        const none = way.needs.len == 0;
        const needs = if (none) "nothing more" else try std.mem.join(a, ", ", way.needs);
        const who = if (o.shipped) "Schemify's" else o.package;
        const f = "with a script of {s}, {s}; it can take several minutes. Needs {s}";
        try put(a, &rows, "Built here", try std.fmt.allocPrint(a, f, .{
            who, boxText(e.store.box), needs,
        }));
    }
    if (o.row.note.len > 0) try put(a, &rows, "Note", o.row.note);
    e.store.consent = .{
        .name = try a.dupe(u8, o.row.id),
        .version = try a.dupe(u8, o.row.release),
        .verb = "Install",
        .rows = rows.items,
        .grant = &.{},
        .program = try a.dupe(u8, if (way.method.locked()) o.lock else way.sha256),
    };
    e.showDialog(.grants, "core.grants");
    assert(e.store.consent.?.rows.len >= 2);
}

/// What the build may touch, as the dialog says it: true of this system.
fn boxText(box: store.view.Box) []const u8 {
    return switch (box) {
        .closed => "in a sandbox: it writes its own folders only and has no network",
        .files => "in a sandbox: it writes its own folders only",
        .open => "run as you, without a sandbox, which this system does not have",
    };
}

fn push(e: *Editor, r: @FieldType(store.view.Req, "program")) Allocator.Error!void {
    const a = e.store.req_arena.allocator();
    try e.store.reqs.append(e.gpa, .{ .program = .{
        .id = try a.dupe(u8, r.id),
        .sha256 = try a.dupe(u8, r.sha256),
        .remove = r.remove,
    } });
    e.flags.ui_stale = true;
}

/// The host of `url`.
fn site(url: []const u8) []const u8 {
    const at = if (std.mem.indexOf(u8, url, "://")) |i| i + 3 else 0;
    const rest = url[at..];
    const host = rest[0 .. std.mem.indexOfScalar(u8, rest, '/') orelse rest.len];
    return if (host.len > 0) host else "a file on this computer";
}

/// `12.5 MB`, or that it is not known.
pub fn size(a: Allocator, bytes: u64) Allocator.Error![]const u8 {
    if (bytes == 0) return "size not stated";
    const tenths = (bytes + 50_000) / 100_000;
    return std.fmt.allocPrint(a, "{d}.{d} MB", .{ tenths / 10, tenths % 10 });
}

/// Whether version `x` is above `y`, both numbers between dots (`47` and `48.1`); false when
/// either is anything else.
fn after(x: []const u8, y: []const u8) bool {
    var xs = std.mem.splitScalar(u8, x, '.');
    var ys = std.mem.splitScalar(u8, y, '.');
    // Bounded by the longer version: a part of each a pass.
    while (true) {
        const a = xs.next();
        const b = ys.next();
        if (a == null and b == null) return false;
        const m = std.fmt.parseInt(u32, a orelse "0", 10) catch return false;
        const n = std.fmt.parseInt(u32, b orelse "0", 10) catch return false;
        if (m != n) return m > n;
    }
}

test "a newer version, a site and a size as the dialog says them" {
    const t = std.testing;
    try t.expect(after("48.0.0", "47"));
    try t.expect(!after("47.0.0", "47"));
    try t.expect(after("0.3.10", "0.3.9"));
    try t.expect(!after("osdi_0.5", "osdi_0.4"));
    try t.expectEqualStrings("example.org", site("https://example.org/a/b.tgz"));
    try t.expectEqualStrings("a file on this computer", site("file:///tmp/x"));
    const s = try size(t.allocator, 13_105_136);
    defer t.allocator.free(s);
    try t.expectEqualStrings("13.1 MB", s);
}
