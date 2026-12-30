//! The user config (config spec): the init file and its `lua/` modules -> the user-config `Table`
//! plus, per Lua call, a list of `Request`s. Lua is C Lua 5.4.7 built by Zig: `lua.zig` runs it
//! under the sandbox; every table lives here.
//!
//! Only this module touches the Lua state; callers read `Config.table` and drain requests.
//! No I/O: the caller pre-reads the init file and every file under `<root>/lua/` into
//! `Sources`. Memory: `Config` owns one arena for the table, the side files and their
//! strings; requests and messages go to the caller's `scratch` (the list `out` too). Every
//! failure of a script is an error request, never a Zig error; `error.OutOfMemory` only for
//! the host allocator.

const std = @import("std");
const assert = std.debug.assert;

pub const table = @import("table.zig");
pub const options = @import("options.zig");
pub const settings = @import("settings.zig");
pub const policy = @import("policy.zig");
pub const programs = @import("programs.zig");
pub const tools = @import("tools.zig");
pub const store = @import("store.zig");
pub const layout = @import("layout.zig");
pub const dirs = @import("dirs.zig");
pub const cli = @import("cli.zig");
pub const custom = @import("custom.zig");
pub const pack = @import("pack.zig");
pub const autocmd = @import("autocmd.zig");
pub const view = @import("view.zig");
pub const sheet = @import("sheet.zig");
const lua = @import("lua.zig");
const api = @import("api.zig");
const writes = @import("writes.zig");

const Allocator = std.mem.Allocator;
pub const Table = table.Table;
pub const Request = table.Request;
pub const FnId = table.FnId;
pub const Event = table.Event;
pub const File = api.File;
pub const View = view.View;
pub const Startup = cli.Startup;
const Requests = std.ArrayList(Request);

/// Lua VM instructions per call.
pub const BUDGET = lua.BUDGET;
/// Bytes the Lua state may hold.
pub const MEMORY_MAX = lua.MEMORY_MAX;

/// The pre-read files of one config (or project) root.
pub const Sources = struct {
    /// The init file's path text as named (`-u <file>`, a project's `init`); null: none
    /// named (the user directory's `init.lua`, or a project without one).
    path: ?[]const u8 = null,
    /// The init file's chunk name (its file name).
    name: []const u8 = "init.lua",
    /// The init file's bytes; null when missing or unreadable (or not UTF-8).
    init: ?[]const u8 = null,
    /// The root directory's path text; null for no root.
    root: ?[]const u8 = null,
    /// Every file under `<root>/lua/`, paths relative to the root (`lua/a/b.lua`).
    files: []const File = &.{},
};

/// What the config reads from the environment, passed in.
pub const Env = struct {
    home: ?[]const u8 = null,
    userprofile: ?[]const u8 = null,
    /// The `dev-cli` feature.
    build: options.Build = .release,
};

/// One `fire` field: `ev.<name> = value`.
pub const Field = struct { name: []const u8, value: i64 };

/// The loaded user config: the table plus the Lua state that filled it.
pub const Config = struct {
    gpa: Allocator,
    arena_state: std.heap.ArenaAllocator,
    table: Table = .{},
    root: ?[]const u8 = null,
    /// The user root's `lua/` files (copied), which `require` reads in every later call.
    files: []const File = &.{},
    /// Null with no init file, or when the state could not be built.
    vm: ?lua.Vm = null,
    /// The user's and the project's settings files, by `Scope`.
    settings: [2]settings.Settings = .{ .{}, .{} },
    tools: tools.Tools = .{},
    /// The project's tools file: its checks' `schemify.step` rows (Settings, Project scope).
    project_tools: tools.Tools = .{},
    store: store.StoreFile = .{},
    saved_layouts: std.ArrayList(layout.Layout) = .empty,
    /// The options after the user's init file, before the project's.
    user_opts: options.Options = .{},
    /// What the user's layers alone set, which a project run starts from again (a second
    /// project in one session does not keep the first one's values).
    user_layer: struct {
        opts_set: u64 = 0,
        opts_src: [4]u64 = @splat(0),
        steps: [4]?programs.Step = @splat(null),
        steps_src: [4]settings.Layer = @splat(.default),
    } = .{},
    /// A project ran over this config (`runProject`).
    project_ran: bool = false,
    autocmds: u32 = 0,
    keymap_rows: api.KeymapIndex = .empty,
    env: Env = .{},

    fn empty(gpa: Allocator, env: Env) Config {
        var c: Config = .{ .gpa = gpa, .arena_state = .init(gpa), .env = env };
        c.table.opts = .defaults(env.build);
        c.user_opts = c.table.opts;
        return c;
    }

    /// Frees the Lua state and every row.
    pub fn deinit(c: *Config) void {
        if (c.vm) |*vm| vm.deinit();
        c.keymap_rows.deinit(c.gpa);
        c.arena_state.deinit();
        c.* = undefined;
    }

    fn arena(c: *Config) Allocator {
        return c.arena_state.allocator();
    }

    /// Runs the init file `start` names over `src` and returns the config; the requests the
    /// run queued are appended to `out` (in `scratch`). `.user`: a missing init file is no
    /// error. `.file`: a missing one is `"{path}: cannot read the file"`.
    pub fn load(
        gpa: Allocator,
        start: Startup,
        src: *const Sources,
        env: Env,
        scratch: Allocator,
        out: *Requests,
    ) !Config {
        const base = out.items.len;
        var c = empty(gpa, env);
        errdefer c.deinit();
        if (start == .clean) return c;
        if (src.init) |text| {
            try c.run(text, src, scratch, out);
        } else if (start == .user and src.root != null) {
            const side = [_][]const u8{ settings.FILE, tools.FILE, store.FILE, layout.FILE };
            const any = for (side) |f| {
                if (api.fileOf(src.files, f) != null) break true;
            } else for (src.files) |f| {
                if (store.isPluginFile(f.path)) break true;
            } else false;
            if (any) try c.run(
                "",
                src,
                scratch,
                out,
            ) else c.root = try c.arena().dupe(u8, src.root.?);
        } else {
            const p = src.path orelse "init.lua";
            try out.append(
                scratch,
                err(try std.fmt.allocPrint(scratch, "{s}: cannot read the file", .{p})),
            );
        }
        assert(out.items.len - base <= 4 * table.REQUESTS_MAX + 1);
        return c;
    }

    /// Runs `source` as `init.lua` of root `root` (null: no modules): tests and embedders.
    pub fn fromSource(
        gpa: Allocator,
        source: []const u8,
        root: ?[]const u8,
        files: []const File,
        scratch: Allocator,
        out: *Requests,
    ) !Config {
        const src: Sources = .{ .init = source, .root = root, .files = files };
        return load(gpa, .user, &src, .{}, scratch, out);
    }

    /// The `Config::run`: settings and tools under the init file, the plugins' files, the init
    /// file, then what they and the store file of before add to it, and the layouts file.
    // tidy: allow-fn(allocation-in-loop) rows own their texts in the arena
    fn run(
        c: *Config,
        source: []const u8,
        src: *const Sources,
        scratch: Allocator,
        out: *Requests,
    ) !void {
        const a = c.arena();
        c.root = if (src.root) |r| if (r.len == 0) null else try a.dupe(u8, r) else null;
        const files = try a.alloc(File, src.files.len);
        for (src.files, files) |f, *d| d.* = .{
            .path = try a.dupe(u8, f.path),
            .bytes = try a.dupe(u8, f.bytes),
        };
        c.files = files;
        var notes: std.ArrayList([]const u8) = .empty;
        c.settings[0] = try settings.Settings.parse(
            a,
            api.fileOf(src.files, settings.FILE) orelse "",
            c.env.build,
            &notes,
        );
        var refused: std.ArrayList([]const u8) = .empty;
        try settings.apply(a, &c.settings[0], &c.table, .user, c.env.build, &refused);
        assert(refused.items.len == 0);
        const tools_text = if (c.root != null) api.fileOf(src.files, tools.FILE) orelse "" else "";
        c.tools = try tools.Tools.parse(a, tools_text, &notes);
        try tools.apply(a, &c.tools, &c.table, c.home());
        var why: [256]u8 = undefined;
        c.vm = switch (lua.Vm.start(c.gpa, api.hostFn, &why)) {
            .ok => |vm| vm,
            .err => |e| {
                const root = c.root;
                c.table = .{ .opts = .defaults(c.env.build) };
                c.settings = .{ .{}, .{} };
                c.tools = .{};
                c.root = root;
                return out.append(
                    scratch,
                    err(
                        try std.fmt.allocPrint(
                            scratch,
                            "{s}: cannot start Lua: {s}",
                            .{ src.name, e },
                        ),
                    ),
                );
            },
        };
        c.store = .{};
        if (c.root != null) try c.runPlugins(src, scratch, out);
        const chunk: Chunk = .{ .source = source, .name = src.name, .user_init = true };
        try c.runChunk(chunk, src, scratch, out);
        try warnAll(scratch, out, notes.items);
        notes.clearRetainingCapacity();
        const store_text = if (c.root != null) api.fileOf(src.files, store.FILE) orelse "" else "";
        try store.addOld(a, &c.store, store_text, &notes);
        try warnAll(scratch, out, notes.items);
        try c.store.lay(a, &c.table);
        notes.clearRetainingCapacity();
        const layouts_text = if (c.root != null) api.fileOf(
            src.files,
            layout.FILE,
        ) orelse "" else "";
        try c.addLayouts(try layout.parse(a, layouts_text, &notes));
        try warnAll(scratch, out, notes.items);
        c.user_opts = c.table.opts;
    }

    /// Runs every file of `lua/plugins/`, by name; what each returns goes to `c.store`. One that
    /// fails is an error of its own, and the others run. They run before the init file, whose
    /// options, keys and specs therefore win.
    // tidy: allow-fn(allocation-in-loop) one chunk a file, in the scratch
    fn runPlugins(c: *Config, src: *const Sources, scratch: Allocator, out: *Requests) !void {
        const paths = try scratch.alloc([]const u8, c.files.len);
        for (paths, c.files) |*p, f| p.* = f.path;
        for (try store.pluginFiles(scratch, paths)) |path| {
            const chunk: Chunk = .{
                .source = try store.asks(scratch, path),
                .name = path,
                .user_init = true,
                .plugin = path,
            };
            const from = out.items.len;
            try c.runChunk(chunk, src, scratch, out);
            for (out.items[from..]) |*r| if (r.* == .notify) {
                r.notify.text = store.unasked(path, r.notify.text);
            };
        }
    }

    /// The saved layouts after the init file: a layout of the same name in init.lua wins.
    fn addLayouts(c: *Config, saved: std.ArrayList(layout.Layout)) !void {
        const t = &c.table;
        c.saved_layouts = .empty;
        for (saved.items) |l| {
            var shadowed = false;
            for (t.layouts.items) |r| shadowed = shadowed or std.mem.eql(u8, r.name, l.name);
            if (!shadowed) try c.saved_layouts.append(c.arena(), l);
        }
        const room = layout.LAYOUTS_MAX - t.layouts.items.len;
        if (c.saved_layouts.items.len > room) c.saved_layouts.shrinkRetainingCapacity(room);
        try t.layouts.appendSlice(c.arena(), c.saved_layouts.items);
        assert(t.layouts.items.len <= layout.LAYOUTS_MAX);
    }

    fn home(c: *const Config) tools.Home {
        return .{ .home = c.env.home, .userprofile = c.env.userprofile };
    }

    /// One chunk to run: its text, its name and who runs it.
    const Chunk = struct {
        source: []const u8,
        name: []const u8,
        user_init: bool = false,
        project: bool = false,
        /// The file of `lua/plugins/` this runs; "": none.
        plugin: []const u8 = "",
    };

    /// One Lua run: `source` as chunk `@name` with `src`'s root and files.
    fn runChunk(
        c: *Config,
        chunk: Chunk,
        src: *const Sources,
        scratch: Allocator,
        out: *Requests,
    ) !void {
        var h = c.host(scratch, out, null);
        h.user_init = chunk.user_init;
        h.project = chunk.project;
        h.file = chunk.plugin;
        if (chunk.plugin.len > 0) h.store = &c.store;
        h.root = if (src.root) |r| if (r.len == 0) null else r else null;
        h.files = src.files;
        const failed = c.vm.?.run(&h, chunk.name, chunk.source);
        try c.after(&h, failed, scratch, out);
    }

    fn host(c: *Config, scratch: Allocator, out: *Requests, v: ?*const View) api.Host {
        assert(c.vm != null);
        c.keymap_rows.clearRetainingCapacity();
        return .{
            .gpa = c.gpa,
            .arena = c.arena(),
            .scratch = scratch,
            .t = &c.table,
            .out = out,
            .base = out.items.len,
            .root = c.root,
            .files = c.files,
            .home = c.home(),
            .build = c.env.build,
            .autocmds = &c.autocmds,
            .keymap_rows = &c.keymap_rows,
            .view = v,
        };
    }

    /// The `with_state` tail: the error request, epochs, invariants, handle bounds.
    fn after(
        c: *Config,
        h: *api.Host,
        failed: ?[]const u8,
        scratch: Allocator,
        out: *Requests,
    ) !void {
        c.keymap_rows.clearRetainingCapacity();
        if (h.oom) return error.OutOfMemory;
        if (failed) |text| try out.append(scratch, err(try scratch.dupe(u8, text)));
        assert(out.items.len - h.base <= table.REQUESTS_MAX + 1);
        c.table.epoch +%= 1;
        if (h.keymaps_changed) c.table.keymaps_epoch +%= 1;
        c.table.assertInvariants();
        const kept = c.vm.?.kept();
        for (c.table.keymaps.items(.target)) |t| if (t == .function) assert(t.function < kept);
        for (c.table.hooks.items) |hk| assert(hk.function < kept);
        for (c.table.commands.items) |cm| assert(cm.function < kept);
    }

    /// The project's settings file, then its init file, in the same Lua state.
    pub fn runProject(c: *Config, src: *const Sources, scratch: Allocator, out: *Requests) !void {
        const base = out.items.len;
        if (src.path != null and src.init == null) {
            return out.append(
                scratch,
                err(try std.fmt.allocPrint(scratch, "{s}: cannot read the file", .{src.path.?})),
            );
        }
        const name = if (src.path != null) src.name else "project.lua";
        if (c.vm == null) {
            var why: [256]u8 = undefined;
            c.vm = switch (lua.Vm.start(c.gpa, api.hostFn, &why)) {
                .ok => |vm| vm,
                .err => |e| return out.append(
                    scratch,
                    err(
                        try std.fmt.allocPrint(scratch, "{s}: cannot start Lua: {s}", .{ name, e }),
                    ),
                ),
            };
            const none: Sources = .{};
            try c.runChunk(.{ .source = "", .name = name, .user_init = true }, &none, scratch, out);
            assert(out.items.len == base);
        }
        c.startProject();
        const a = c.arena();
        var notes: std.ArrayList([]const u8) = .empty;
        c.settings[1] = try settings.Settings.parse(
            a,
            api.fileOf(src.files, settings.FILE) orelse "",
            c.env.build,
            &notes,
        );
        try settings.apply(a, &c.settings[1], &c.table, .project, c.env.build, &notes);
        const steps = api.fileOf(src.files, tools.FILE) orelse "";
        c.project_tools = try custom.projectRows(a, steps, &notes);
        for (c.project_tools.rows.items) |*row| {
            try tools.setIn(a, &c.table, row, c.home());
            c.table.steps_src[row.step.role.checkIndex().?] = .project_settings;
        }
        const users = c.table.packs.items.len;
        const chunk: Chunk = .{ .source = src.init orelse "", .name = name, .project = true };
        try c.runChunk(chunk, src, scratch, out);
        try warnAll(scratch, out, notes.items);
        notes.clearRetainingCapacity();
        const p = c.table.policy;
        try p.impose(a, &c.table, &notes);
        try warnAll(scratch, out, notes.items);
        assert(out.items.len - base <= 3 * table.REQUESTS_MAX + 1);
        assert(c.table.packs.items.len >= users);
    }

    /// Keeps the user's layers before the first project runs; puts them back before a later
    /// one, so only the running project's values lie over them.
    pub fn startProject(c: *Config) void {
        const u = &c.user_layer;
        if (c.project_ran) {
            c.table.opts = c.user_opts;
            c.table.opts_set = u.opts_set;
            c.table.opts_src = u.opts_src;
            c.table.steps = u.steps;
            c.table.steps_src = u.steps_src;
            c.project_tools = .{};
            const all = &c.table.plugin_opts;
            var i = all.items.len;
            while (i > 0) {
                i -= 1;
                const l = all.items[i].layer;
                if (l == .project or l == .project_settings) _ = all.orderedRemove(i);
            }
        } else {
            c.user_opts = c.table.opts;
            u.* = .{
                .opts_set = c.table.opts_set,
                .opts_src = c.table.opts_src,
                .steps = c.table.steps,
                .steps_src = c.table.steps_src,
            };
        }
        c.project_ran = true;
        assert(u.opts_src[2] == 0 and u.opts_src[3] == 0); // the user's layers only
    }

    /// Calls kept function `f` (a keymap target) under a fresh budget, reads answering from
    /// `v`. A failure, or an `f` this config never kept, is one error request.
    pub fn call(c: *Config, f: FnId, v: *const View, scratch: Allocator, out: *Requests) !void {
        try c.invoke(f, null, v, scratch, out);
    }

    /// Runs every hook of `event` whose pattern matches, in registration order, each under a
    /// fresh budget with `ev = { event, id, match, <fields> }`. A `once` hook is deleted
    /// before it runs; one an earlier hook deleted does not run.
    pub fn fire(
        c: *Config,
        event: Event,
        fields: []const Field,
        v: *const View,
        scratch: Allocator,
        out: *Requests,
    ) !void {
        for (fields) |f| for ([_][]const u8{ "event", "id", "match" }) |r| assert(
            !std.mem.eql(u8, f.name, r),
        );
        var doc: ?u32 = v.current;
        for (fields) |f| if (std.mem.eql(u8, f.name, "doc")) {
            doc = std.math.cast(u32, f.value) orelse v.current;
            break;
        };
        const cell = if (doc) |d| view.docCell(v, d) else null;
        var due: std.ArrayList(autocmd.Due) = .empty;
        try autocmd.due(scratch, c.table.hooks.items, event, cell, &due);
        assert(due.items.len <= table.HOOKS_MAX);
        const entries = try scratch.alloc(lua.Entry, fields.len + 3);
        for (due.items) |d| {
            const hooks = &c.table.hooks;
            const at = for (hooks.items, 0..) |hk, i| {
                if (hk.id == d.id and hk.event == event) break i;
            } else continue;
            if (hooks.items[at].once) {
                var i: usize = 0;
                while (i < hooks.items.len) {
                    if (hooks.items[i].id == d.id) _ = hooks.orderedRemove(i) else i += 1;
                }
            }
            var n: usize = 0;
            entries[n] = lua.entryStr("event", event.word());
            entries[n + 1] = lua.entryInt("id", d.id);
            n += 2;
            if (cell) |m| {
                entries[n] = lua.entryStr("match", m);
                n += 1;
            }
            for (fields) |f| {
                entries[n] = lua.entryInt(f.name, f.value);
                n += 1;
            }
            try c.invoke(d.function, entries[0..n], v, scratch, out);
        }
    }

    /// Runs user command `name` with argument string `args`; false when there is no such
    /// command. `args` not fitting its `nargs` is one error request.
    pub fn runCommand(
        c: *Config,
        name: []const u8,
        args: []const u8,
        v: *const View,
        scratch: Allocator,
        out: *Requests,
    ) !bool {
        const cmd = for (c.table.commands.items) |cm| {
            if (std.mem.eql(u8, cm.name, name)) break cm;
        } else return false;
        assert(autocmd.validCommandName(name));
        if (!autocmd.nargsOk(cmd.nargs, args)) {
            const f = "{s}: arguments `{s}` do not fit its nargs ({s})";
            try out.append(
                scratch,
                err(try std.fmt.allocPrint(scratch, f, .{ name, args, cmd.nargs.debugName() })),
            );
            return true;
        }
        var words: std.ArrayList(lua.Bytes) = .empty;
        if (args.len != 0) {
            if (cmd.nargs == .one or cmd.nargs == .optional) {
                try words.append(scratch, lua.bytes(args));
            } else {
                var it: autocmd.Words = .{ .s = args };
                while (it.next()) |w| try words.append(scratch, lua.bytes(w));
            }
        }
        const entries = [_]lua.Entry{ lua.entryStr(
            "name",
            name,
        ), lua.entryStr("args", args), lua.entryList(
            "fargs",
            words.items,
        ) };
        try c.invoke(cmd.function, &entries, v, scratch, out);
        return true;
    }

    fn invoke(
        c: *Config,
        f: FnId,
        arg: ?[]const lua.Entry,
        v: *const View,
        scratch: Allocator,
        out: *Requests,
    ) !void {
        if (c.vm == null) {
            const msg = try std.fmt.allocPrint(
                scratch,
                "function {d} called without a config",
                .{f},
            );
            return out.append(scratch, err(msg));
        }
        var h = c.host(scratch, out, v);
        const failed = c.vm.?.call(&h, f, arg);
        try c.after(&h, failed, scratch, out);
    }

    /// The editor's writes outside Lua (writes.zig).
    pub const setSetting = writes.setSetting;
    pub const setTool = writes.setTool;
    pub const setStep = writes.setStep;
    pub const removeTool = writes.removeTool;
    pub const saveLayout = writes.saveLayout;
    pub const removeLayout = writes.removeLayout;
    pub const impose = writes.impose;
};

fn err(text: []const u8) Request {
    assert(text.len != 0);
    return .{ .notify = .{ .level = .err, .text = text } };
}

/// Appends at most `REQUESTS_MAX` of `notes` as warnings.
fn warnAll(scratch: Allocator, out: *Requests, notes: []const []const u8) !void {
    const n = @min(notes.len, table.REQUESTS_MAX);
    for (notes[0..n]) |t| {
        assert(t.len != 0);
        try out.append(scratch, .{ .notify = .{ .level = .warn, .text = t } });
    }
}

test {
    _ = @import("test_config.zig");
    std.testing.refAllDecls(@This());
}
