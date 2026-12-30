//! The agent pane's interactor. Each frame, after the editor's step, it takes the person's clicks
//! the editor queued (`ChatPort.clicks`: intents, never callbacks), applies them to the pane and
//! the conversation (`interactor/agent/thread.zig`: the person's own agent program), follows the
//! agent's staged changes as cards, and hands the pane's records to the editor
//! (`ChatPort.setPane`). An idle chat does no work: no clicks, no turn, no change.
//!
//! Spine: `frame` = clicks → tick → asks → cards → present. The ports are the app's real modules:
//! the editor's command and stage doors over the editor, the simulator pick, the loaded config.
//!
//! Pinned (`create`/`destroy`): the doors, the harness and the conversation point into it.
//! Allocation failure is the only error.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const editor = @import("../commands/editor.zig");
const harness = @import("../harness/harness.zig");
const chat = @import("../../entity/chat/port.zig");
const doc = @import("../../entity/doc/doc.zig");
const platform = @import("../platform/platform.zig");
const presenter = @import("../../presenter/chat/chat.zig");
pub const setup = @import("setup.zig");
const doors = @import("doors.zig");
const store_jobs = @import("store_jobs.zig");
const offers = @import("offers.zig");
const programs = @import("programs.zig");
const history = @import("history.zig");
const menu = @import("menu.zig");
const activity = @import("activity.zig");
const picker = @import("picker.zig");
const staged = @import("staged.zig");
const stacks = @import("stacks.zig");
const danger = @import("danger.zig");
const picks = @import("picks.zig");
const answers = @import("answers.zig");
const chats = @import("chats.zig");
const look = @import("look.zig");
const plan = @import("plan.zig");
const rewind = @import("rewind.zig");
const skills_menu = @import("skills_menu.zig");
const sim_door = @import("sim_door.zig");
const agent_session = @import("../agent/session.zig");
const agents = @import("../../entity/agent/agents.zig");
const thread = @import("../agent/thread.zig");
const Thread = thread.Thread;
const recap = @import("../agent/recap.zig").of;
const queue = @import("../agent/queue.zig");

const Editor = editor.Editor;
const Checkpoint = harness.checkpoint.Checkpoint;
const Setup = setup.Setup;

/// What a message past the queue's room is told.
pub const FULL = "16 messages wait for this turn already.";
const UNSAVED = "This chat could not be saved: {s}";
/// Turns whose checkpoint is kept for Restore.
pub const CHECKPOINTS_MAX = 64;
/// The hash of no draft (`Chat.draft_key`).
const NO_DRAFT = std.hash.Wyhash.hash(0, "");

/// The chat of one editor screen: its pane state, its harness and conversation, the doors
/// into the editor, and each turn's checkpoint.
pub const Chat = struct {
    gpa: Allocator,
    ctx: *const platform.Context,
    setup: Setup,
    pane: chat.Pane = .{},
    door: harness.command.EditorDoor(editor) = undefined,
    stage: harness.editor_stage.EditorStage(editor) = undefined,
    ui: harness.editor_ui.EditorUi(editor) = undefined,
    store: doors.StoreDoor = undefined,
    reqs: editor.apply.Reqs = .empty,
    h: harness.Harness = undefined,
    /// The person's own agent at `h`'s tools, once `serve` ran.
    agent: ?*agent_session.Session = null,
    /// The texts of each simulator choice the agent ran with, and the newest one's key.
    sims: std.ArrayList(std.heap.ArenaAllocator) = .empty,
    sim_key: u64 = 0,
    /// The conversation with the person's agent program.
    conv: Thread = undefined,
    programs: programs.State = .{},
    /// Each turn's checkpoint, keyed by the person's row it started at.
    checkpoints: std.ArrayList(struct { row: u32, cp: Checkpoint }) = .empty,
    cp_arena: std.heap.ArenaAllocator,
    out: std.Io.Writer.Allocating,
    /// The log's records as written last (`presenter.Log`).
    log: presenter.Log,
    /// Past conversations (`history.list`), the one used last first; strings in `past_arena`.
    past: []const history.Past = &.{},
    past_arena: std.heap.ArenaAllocator,
    /// The shown conversation's file (its ms; 0: none yet) and the rows it holds.
    file_ms: u64 = 0,
    saved: u32 = 0,
    /// The name the person gave it ("" its first words), the draft its file has (a hash), and the
    /// draft of the new chat while another is shown (`chats.zig`).
    name: std.ArrayList(u8) = .empty,
    draft_key: u64 = NO_DRAFT,
    fresh: std.ArrayList(u8) = .empty,
    /// Another one for each conversation shown.
    chat_no: u32 = 0,
    /// What the pane says of the person's last click ("" nothing).
    notice: std.ArrayList(u8) = .empty,
    /// The composer's `@` and `/` menu.
    menu: menu.Menu,
    /// The file as it was written last (`history.Enc`), and what writes it.
    enc: history.Enc = .{},
    writer: ?*platform.Writer = null,
    /// The past conversations' overlay.
    picker: picker.Picker,
    /// What waits in the shown conversation, as `present` lends it to the pane.
    waits: [queue.MAX]chat.pane.Queued = undefined,
    /// The person's own turn ran last frame (`stamp`).
    ran: bool = false,
    /// Find in the shown conversation.
    look: look.Look = .{},
    activity: activity.Drawer = .{},
    /// The rows' epoch when it last moved, and the wall clock then: how long a turn is silent.
    heard: struct { epoch: u32 = 0, ms: u64 = 0 } = .{},
    /// Bumped by every click and card change; with the rows' epoch it keys `present`.
    key: u64 = 0,
    /// The key the pane was last presented from; the same key presents nothing.
    last: ?u64 = null,
    /// The composer's node id, lent to `dialogs.focus_next`.
    input_name: [32]u8 = undefined,
    /// The key `setup.dev_log` was last written from.
    dev_logged: ?u64 = null,

    /// A chat over editor `e` from `s` (its strings must outlive the chat).
    pub fn create(gpa: Allocator, ctx: *const platform.Context, e: *Editor, s: Setup) !*Chat {
        assert(std.fs.path.isAbsolute(s.root));
        const c = try gpa.create(Chat);
        errdefer gpa.destroy(c);
        c.* = .{
            .gpa = gpa,
            .ctx = ctx,
            .setup = s,
            .cp_arena = .init(gpa),
            .past_arena = .init(gpa),
            .menu = .init(gpa),
            .picker = .init(gpa),
            .out = .init(gpa),
            .log = .{ .gpa = gpa },
        };
        c.door = .{ .e = e, .reqs = &c.reqs };
        c.stage = .{ .e = e, .reqs = &c.reqs, .root = s.root, .io = ctx.io };
        c.ui = .{ .e = e, .cfg = s.config };
        c.store = .{ .e = e, .ctx = ctx, .root = s.root, .state = s.state };
        c.store.plugins = s.plugins;
        c.store.dyn = s.dyn;
        c.h = .init(gpa, c.ports(), s.policy);
        _ = e.chat.setFlow(true);
        c.conv = .init(ctx, &c.h, .{
            .exe = s.exe,
            .root = s.root,
            .runtime_dir = ctx.environ.get("XDG_RUNTIME_DIR") orelse "",
        });
        try programs.look(c, e.frame.allocator());
        try chats.load(c);
        try c.listPast();
        try c.present(e);
        return c;
    }

    /// Ends the agent program and frees everything the chat holds.
    pub fn destroy(c: *Chat) void {
        assert(c.reqs.items.len <= editor.REQUESTS_MAX);
        const gpa = c.gpa;
        assert(c.checkpoints.items.len <= CHECKPOINTS_MAX);
        // A window closed mid-turn still keeps what was said. Nothing is left to tell.
        chats.quit(c) catch {};
        c.enc.deinit(gpa);
        if (c.writer) |w| {
            w.deinit(); // what was queued lands first
            gpa.destroy(w);
        }
        c.past_arena.deinit();
        c.menu.deinit();
        c.picker.deinit(gpa);
        c.activity.query.deinit(gpa);
        for ([_]*std.ArrayList(u8){ &c.name, &c.fresh, &c.notice }) |x| x.deinit(gpa);
        c.conv.deinit();
        c.programs.deinit();
        if (c.agent) |s| s.destroy();
        c.h.deinit();
        for (c.sims.items) |x| x.deinit();
        c.sims.deinit(gpa);
        c.store.jobs.deinit(gpa);
        c.reqs.deinit(gpa);
        c.pane.deinit(gpa);
        c.checkpoints.deinit(gpa);
        c.cp_arena.deinit();
        c.out.deinit();
        c.log.deinit();
        if (c.setup.config) |cfg| cfg.deinit();
        gpa.destroy(c);
    }

    /// Lets the person's own agent (`schemify mcp`) call this window's tools, unless their
    /// organisation keeps agents off. Without a socket the window works as before.
    pub fn serve(c: *Chat, version: []const u8) void {
        assert(c.agent == null);
        if (!c.setup.org_allows) return;
        c.agent = agent_session.Session.create(c.ctx, &c.h, c.setup.root, version) catch |e| {
            std.log.warn("no agent can reach this window's tools: {s}", .{platform.osText(e)});
            return;
        };
        c.conv.door = c.agent;
        if (c.agent == null) std.log.warn("another window serves this project's tools", .{});
    }

    /// One frame after the editor's step. Returns whether the chat wants another frame
    /// soon (a turn or a job runs, a sign-in is open).
    pub fn frame(c: *Chat, e: *Editor) !bool {
        assert(c.stage.e == e);
        assert(c.pane.cards.items.len <= chat.pane.CARDS_MAX);
        const clicks = try e.chat.takeClicks(c.gpa);
        defer {
            for (clicks) |k| c.gpa.free(k.arg);
            c.gpa.free(clicks);
        }
        // The chat stays with the project it opened on: another one's trust is not this one's.
        const here = std.mem.eql(u8, e.session.root, c.setup.root);
        c.h.ports.trusted = e.trust.granted and here; // its skills are the agent's too
        c.h.policy.all_private = if (e.cfg) |x| x.table.opts.privacy_mode else false;
        // A turn, or an earlier one shown again: what is typed from here on may be the model's.
        const env: store_jobs.Env = .{ .ctx = c.ctx, .root = c.setup.root, .state = c.setup.state };
        try c.store.jobs.advance(e, env);
        try c.clicked(e, clicks);
        if (e.chat.opened) try c.focusInput(e);
        e.chat.opened = false;
        try plan.frame(c);
        try picker.poll(c, e);
        try programs.poll(c);
        const listing = try offers.frame(c, e.docks.isOpen("agent"));
        c.conv.lent = c.programs.offers[@backingInt(c.conv.cfg.which)].commands;
        const v = &c.conv;
        if (c.setup.dev_prompt.len > 0 and programs.gate(c) == .open) {
            try c.send(e, c.setup.dev_prompt);
            c.setup.dev_prompt = "";
        }
        try c.h.tick(); // a job outlives the turn that started it
        if (c.agent) |s| try s.frame(&c.h);
        v.cfg.trusted = c.h.ports.trusted;
        c.lend(); // whether the model takes an effort is known once the program said it
        try v.tick();
        try c.stamp();
        try c.giveBack(e);
        try danger.asks(c);
        if (e.told.items.len > 0) { // of the person's clicks, here or under the canvas
            try c.h.told.appendSlice(c.gpa, e.told.items);
            e.told.clearRetainingCapacity();
        }
        try staged.follow(c, e);
        try danger.cards(c, e);
        try rewind.follow(c, e);
        try c.save();
        c.seen(e);
        try c.present(e);
        try c.devLog();
        assert(c.reqs.items.len == 0); // every door call applied its requests
        const out = c.programs.login != null or c.picker.reading != null or c.writing() or listing;
        return v.busy or c.h.jobs.items.len > 0 or out or c.store.jobs.polling();
    }

    /// The person's clicks. What one has to say is said in the pane, where the click was, and stays
    /// until the next, or until they type; what the status bar says stands.
    fn clicked(c: *Chat, e: *Editor, clicks: []const chat.Click) !void {
        if (clicks.len == 0) return;
        try c.tell("");
        // The Simulation menu's: the status bar answers it.
        for (clicks) |k| if (k.cmd == .gate_add_block) try c.click(e, k.cmd, k.arg);
        const tabs = &e.session.tabs;
        const was, const said, const refused = .{ tabs.status, tabs.said, tabs.refused };
        tabs.status = .empty;
        defer { // as it was, and as old: a key typed presents nothing
            tabs.status.deinit(e.gpa);
            tabs.status, tabs.said, tabs.refused = .{ was, said, refused };
        }
        for (clicks) |k| if (k.cmd != .gate_add_block) try c.click(e, k.cmd, k.arg);
        if (e.status().len > 0) try c.tell(e.status());
    }

    /// Says `text` over the message box ("" nothing) until the next click, or the end of the turn.
    pub fn tell(c: *Chat, text: []const u8) !void {
        if (std.mem.eql(u8, c.notice.items, text)) return;
        c.notice.clearRetainingCapacity();
        try c.notice.appendSlice(c.gpa, std.mem.trim(u8, text, "\n"));
        c.key +%= 1;
    }

    /// `tell`, formatted.
    pub fn tellf(c: *Chat, comptime f: []const u8, args: anytype) !void {
        const text = try std.fmt.allocPrint(c.gpa, f, args);
        defer c.gpa.free(text);
        try c.tell(text);
    }

    /// What the status bar says of the agent while its pane is shut.
    fn seen(c: *Chat, e: *Editor) void {
        const v = &c.conv;
        const was = e.chat.unseen;
        e.chat.unseen = if (e.docks.isOpen("agent"))
            .nothing
        else if (v.busy)
            if (presenter.log_rows.waiting(&v.rows) != null) .waits else .works
        else if (was == .nothing) .nothing else .done;
        if (e.chat.unseen != was) e.flags.ui_stale = true;
    }

    /// The times of messages and answers the rows do not have yet (`answers.stamp`).
    fn stamp(c: *Chat) !void {
        const v = &c.conv;
        const ended = c.ran and !v.busy;
        if (ended) try c.tell(""); // that it runs is no reason any more
        c.ran = v.busy;
        if (v.busy or ended) try answers.stamp(v, c.wallMs(), ended, c.pane.past);
    }

    /// After the person's Accept: saves every document with no file yet (a new cell the agent
    /// staged) through the editor's save path. Says what it queued in the status line; the
    /// saves land in the editor's frame.
    pub fn land(c: *Chat, e: *Editor) !void {
        assert(c.stage.e == e);
        const a = e.frame.allocator();
        var said: std.ArrayList(u8) = .empty;
        var hs: std.ArrayList(doc.open.DocHandle) = .empty;
        try doc.open.handles(&e.project, a, &hs);
        for (hs.items) |h| {
            const path = e.session.docs.pathOf(h) orelse continue;
            if (std.Io.Dir.cwd().access(c.ctx.io, path, .{})) |_| continue else |_| {}
            // A new file the spine settles (`saving.markCreated`) saves itself.
            const settled = for (e.saves.created.items) |n| {
                if (n.eql(h)) break true;
            } else false;
            if (settled) continue;
            if (try editor.saving.save(e, h) == .queued) {
                try said.print(a, "{s}: saving\n", .{path});
            }
        }
        if (said.items.len > 0) try e.say(std.mem.trimEnd(u8, said.items, "\n"));
    }

    // ---- private ----

    fn ports(c: *Chat) harness.Ports {
        assert(std.fs.path.isAbsolute(c.setup.root));
        assert(c.setup.root.len > 0);
        return .{
            .root = c.setup.root,
            .ctx = c.ctx,
            .door = c.door.door(),
            .stage = c.stage.port(),
            .ui = c.ui.port(),
            .store = c.store.port(),
            .funcs = c.setup.funcs,
            .dyn = c.setup.dyn,
            .plugins = c.setup.plugins,
            .plugin = c.setup.plugin,
            .package_dir = c.setup.package_dir,
            .ask_mode = c.pane.mode == .ask,
            .pick_sim = .{ .ctx = c, .run = sim_door.pick },
            .sims = c.setup.sims,
            .choices = &c.door.e.store.choices,
            .chosen = &c.door.e.store.chosen,
            .config = c.setup.config,
            .config_dirs = c.setup.config_dirs,
            .skills_root = c.setup.skills_root,
            .state = c.setup.state,
        };
    }

    /// What the conversation runs with; the texts are the pane's and the thread's.
    pub fn pick(c: *const Chat) picks.Pick {
        return .{
            .which = c.conv.cfg.which,
            .model = c.pane.model(),
            .effort = c.pane.effort,
            .session = c.conv.id.items,
        };
    }

    /// Takes up `p`: the program, its model and effort. The session is `openPast`'s to go on with.
    pub fn take(c: *Chat, p: picks.Pick) !void {
        try c.conv.use(p.which);
        c.pane.pick(p.model);
        c.pane.effort = p.effort;
        c.lend();
    }

    /// The person picked something: the conversation runs with it from its next message, and so
    /// does the next conversation.
    pub fn picked(c: *Chat, a: Allocator) !void {
        c.lend();
        c.saved = c.conv.rows.epoch -% 1; // the file keeps the pick
        try programs.keep(c, a);
    }

    fn lend(c: *Chat) void {
        c.conv.cfg.model = c.pane.model();
        c.conv.cfg.effort = if (c.thinks()) c.pane.effort else 0;
    }

    /// Whether the picked model can be told how hard to think, as far as is known.
    fn thinks(c: *const Chat) bool {
        for (offers.of(c, c.conv.cfg.which)) |*m| {
            if (std.mem.eql(u8, m.id, c.pane.model())) return m.thinks;
        }
        return true;
    }

    /// Writes the person's conversation to its file if it changed since; null, or why it could
    /// not (said once: the same rows are not tried again).
    pub fn keep(c: *Chat) !?[]const u8 {
        const v = &c.conv;
        if (v.rows.epoch == c.saved) return null;
        c.saved = v.rows.epoch;
        const asked_something = for (0..v.rows.len()) |i| {
            if (v.rows.kindOf(@intCast(i)) == .user) break true;
        } else false;
        if (!asked_something or c.h.policy.private) return null;
        if (c.file_ms == 0) {
            c.file_ms = c.wallMs();
            for (c.past) |p| c.file_ms = @max(c.file_ms, p.ms + 1); // one file each
            try chats.sent(c);
        }
        var arena: std.heap.ArenaAllocator = .init(c.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const path = try history.pathOf(a, c.setup.root, c.file_ms);
        const title = c.titled();
        var with = c.pick();
        with.draft = c.pane.draft.items;
        c.draft_key = std.hash.Wyhash.hash(0, with.draft);
        const bytes = try picks.write(c.ctx.gpa, with, try c.enc.update(c.gpa, &v.rows, title));
        try history.listed(c, title);
        const w = try c.writerOf() orelse {
            defer c.ctx.gpa.free(bytes);
            const why = try platform.fs.writeAtomic(c.ctx.io, a, path, bytes) orelse return null;
            return try c.past_arena.allocator().dupe(u8, why);
        };
        _ = try w.save(path, bytes);
        return null;
    }

    /// What the shown conversation is called.
    fn titled(c: *const Chat) []const u8 {
        return if (c.name.items.len > 0) c.name.items else harness.transcript.title(&c.conv.rows);
    }

    /// One frame: the file is written when a turn ends, and what failed since is said.
    fn save(c: *Chat) !void {
        if (c.writer) |w| while (w.takeSaved()) |x| { // bounded: the saves queued
            c.ctx.gpa.free(x.bytes);
            const why = x.err orelse continue;
            defer c.ctx.gpa.free(why);
            try c.tellf(UNSAVED, .{why});
        };
        if (c.conv.busy) return;
        if (try c.keep()) |why| try c.tellf(UNSAVED, .{why});
    }

    fn writing(c: *const Chat) bool {
        const w = c.writer orelse return false;
        return w.saving > 0;
    }

    /// The writer of the chat's files; null where there is no thread for one.
    fn writerOf(c: *Chat) Allocator.Error!?*platform.Writer {
        if (c.writer != null) return c.writer;
        const w = try c.gpa.create(platform.Writer);
        w.init(c.ctx) catch {
            c.gpa.destroy(w);
            return null;
        };
        c.writer = w;
        return w;
    }

    /// Waits for what was queued: the person asks for what may be in it.
    pub fn flush(c: *Chat) Allocator.Error!void {
        const w = c.writer orelse return;
        if (try w.flush()) |why| {
            std.log.warn("chat history: {s}", .{why});
            c.ctx.gpa.free(why);
        }
    }

    pub fn wallMs(c: *const Chat) u64 {
        return @intCast(@max(std.Io.Timestamp.now(c.ctx.io, .real).toMilliseconds(), 1));
    }

    pub fn listPast(c: *Chat) !void {
        try c.flush(); // what is queued is on the list
        _ = c.past_arena.reset(.retain_capacity);
        c.past = &.{};
        c.past = try history.list(c.ctx.io, c.past_arena.allocator(), c.setup.root);
        c.key +%= 1;
    }

    /// Leaves the shown conversation for an empty one; false (said) while a turn runs.
    pub fn leave(c: *Chat, e: *Editor) !bool {
        const v = &c.conv;
        if (v.busy) {
            try e.say("The agent is still working in this chat. Stop it first, then open another.");
            return false;
        }
        try chats.putDown(c);
        if (try c.keep()) |why| try e.sayf(UNSAVED, .{why});
        c.menu.close();
        v.clear();
        staged.leave(c);
        c.pane.reset(c.gpa);
        c.pane.sent +%= 1;
        c.checkpoints.clearRetainingCapacity();
        _ = c.cp_arena.reset(.retain_capacity);
        c.file_ms = 0;
        c.chat_no +%= 1;
        c.name.clearRetainingCapacity();
        try chats.takeUp(c);
        c.enc.clear();
        c.saved = v.rows.epoch;
        try c.focusInput(e);
        return true;
    }

    /// The editor is about to show another project: what waits is rejected,
    /// the cards go, and Dangerously Allow with them.
    pub fn dropStaged(c: *Chat) !void {
        try danger.off(c);
        c.h.grants.clear(c.h.gpa);
        staged.leave(c);
        const past = c.pane.past;
        c.pane.reset(c.gpa);
        c.pane.past = past;
        c.key +%= 1;
        assert(c.pane.allow == .off);
    }

    /// Opens past conversation `n` of the list: its rows as they were. The program goes on with its
    /// own conversation, or is given a recap. Its next turn is kept in the same file.
    pub fn openPast(c: *Chat, e: *Editor, n: u32) !void {
        if (n >= c.past.len) return;
        const ms = c.past[n].ms;
        if (ms == c.file_ms) return;
        var arena: std.heap.ArenaAllocator = .init(c.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        try c.flush();
        const path = try history.pathOf(a, c.setup.root, ms);
        const limit: std.Io.Limit = .limited(history.FILE_MAX);
        const bytes = std.Io.Dir.cwd().readFileAlloc(c.ctx.io, path, a, limit) catch |err| {
            return e.sayf("This chat could not be opened: {t}", .{err});
        };
        var rows: harness.transcript.Transcript = .{};
        defer rows.deinit(c.gpa);
        if (!try history.decode(c.gpa, bytes, &rows)) {
            return e.say("This chat could not be opened: its file is damaged.");
        }
        if (!try c.leave(e)) return;
        const v = &c.conv;
        for (0..rows.len()) |i| try history.copy(c.gpa, &v.rows, &rows, @intCast(i));
        c.pane.past = v.rows.len();
        const p = try picks.of(a, bytes);
        try c.take(p);
        try c.pane.setDraft(c.gpa, p.draft);
        c.draft_key = std.hash.Wyhash.hash(0, p.draft);
        const title = try history.titleIn(a, bytes) orelse "";
        const own = harness.transcript.title(&v.rows);
        if (!std.mem.eql(u8, title, own)) try c.name.appendSlice(c.gpa, title);
        v.prelude.clearRetainingCapacity(); // `use` may have written one of the rows it saw
        if (!try v.resumeWith(p.session)) try recap(&v.rows, c.gpa, &v.prelude);
        c.file_ms = ms;
        c.saved = v.rows.epoch;
    }

    /// The keyboard goes to the composer the next present shows.
    pub fn focusInput(c: *Chat, e: *Editor) !void {
        c.input_name = undefined;
        const name = try std.fmt.bufPrint(&c.input_name, "agent.input.{d}", .{c.pane.sent});
        e.dialogs.focus_next = name;
        c.key +%= 1;
    }

    fn click(c: *Chat, e: *Editor, cmd: @FieldType(chat.Click, "cmd"), arg: []const u8) !void {
        assert(chat.isChatCmd(cmd));
        assert(arg.len < 1 << 24);
        // Typing shows nothing new (the field draws its own text) but the menu: no present
        // (`key`) unless that changed.
        if (cmd == .agent_draft) {
            const first = c.pane.draft.items.len == 0 and arg.len > 0;
            if (first and programs.gate(c) == .open) try c.conv.warm(); // it is there when they send
            return menu.draft(c, arg);
        }
        switch (cmd) {
            .agent_send => {
                const now = std.mem.startsWith(u8, arg, chat.NOW);
                const text = if (now) arg[chat.NOW.len..] else arg;
                try c.say(e, if (text.len > 0) text else c.pane.draft.items, now);
            },
            .agent_edit, .agent_drop => try answers.edit(c, e, cmd == .agent_drop, arg),
            .agent_cancel => {
                try c.conv.cancel();
                try c.focusInput(e); // Escape stops, and the person writes on
            },
            .agent_toggle => if (!try answers.toggle(c, e, arg)) {
                c.pane.toggle(num(arg) orelse return);
            },
            .agent_allow, .agent_deny, .agent_approve, .agent_accept_all, .agent_reject_all => {
                try c.consent(e, cmd, arg);
            },
            .agent_copy => try answers.copyRow(c, e, num(arg) orelse return),
            .agent_restore => try rewind.click(c, e, arg),
            .agent_prompt => return plan.edit(c, arg), // typing presents nothing
            .agent_new => if (try c.leave(e) and e.dialogs.open == .chats) e.closeDialog(),
            .agent_history => try c.historyClick(e, arg),
            .agent_pick => {
                if (std.mem.eql(u8, arg, "chat")) return picker.first(c, e);
                if (std.mem.eql(u8, arg, "activity_first")) return activity.first(c, e);
                if (std.mem.eql(u8, arg, "model")) return menu.write(c, e, "/model ");
                if (try answers.pick(c, e, arg)) return;
                const k = num(arg) orelse return menu.pick(c, e, arg);
                if (k >= presenter.SUGGESTIONS.len) return;
                try c.pane.setDraft(c.gpa, presenter.SUGGESTIONS[k]);
                c.pane.sent +%= 1;
                try c.focusInput(e);
            },
            .agent_mode => {
                try danger.off(c); // whatever is picked here, it is not that
                c.pane.mode = plan.mode(arg);
                c.h.ports.ask_mode = c.pane.mode == .ask;
                c.h.plan.on = c.pane.mode == .plan; // an Allow of this frame is judged by it
                try c.focusInput(e); // Shift+Tab: the person writes on
            },
            .agent_model => try c.modelClick(e, arg),
            .gate_add_block => try answers.addBlock(c, e, arg),
            else => {},
        }
        // A button that has nothing to do with the canvas does not leave the keyboard to it.
        const box = switch (cmd) {
            .agent_new, .agent_copy, .agent_model, .agent_drop, .agent_edit, .agent_toggle => true,
            else => false,
        };
        if (box and e.dialogs.focus_next == null and !e.dialogs.modal()) try c.focusInput(e);
        c.key +%= 1;
        assert(c.pane.cards.items.len <= chat.pane.CARDS_MAX);
    }

    /// Navigate among project conversations, the activity drawer and child threads.
    fn historyClick(c: *Chat, e: *Editor, arg: []const u8) !void {
        if (try activity.click(c, e, arg) or try chats.click(c, e, arg)) return;
        if (std.mem.eql(u8, arg, "list")) return picker.open(c, e, false);
        if (std.mem.eql(u8, arg, "search")) return picker.open(c, e, true);
        if (std.mem.startsWith(u8, arg, "?")) return c.picker.search(c.gpa, arg[1..]);
        return picker.pick(c, e, num(arg) orelse return);
    }

    /// `agent.model.p<i>m<k>`: the k-th model program i offers (0: its own choice), and the program
    /// with it; `<k>`: of the program used; `e<k>` how hard it thinks, `a<k>` another program,
    /// `login` its sign-in and `key` the one with an API key.
    fn modelClick(c: *Chat, e: *Editor, arg: []const u8) !void {
        if (std.mem.eql(u8, arg, "login")) return programs.signIn(c, e, .plan);
        if (std.mem.eql(u8, arg, "key")) return programs.signIn(c, e, .key);
        if (std.mem.eql(u8, arg, "account")) return programs.account(c, e, true);
        if (std.mem.eql(u8, arg, "back")) return programs.account(c, e, false);
        if (std.mem.startsWith(u8, arg, "p")) {
            const i, const k = std.mem.cutScalar(u8, arg[1..], 'm') orelse return;
            return programs.pick(c, e, num(i) orelse return, num(k) orelse return);
        }
        if (std.mem.startsWith(u8, arg, "a")) {
            return programs.use(c, e, num(arg[1..]) orelse return);
        }
        if (std.mem.startsWith(u8, arg, "e")) {
            const k = num(arg[1..]) orelse 0;
            const n = agents.of(c.conv.cfg.which).efforts.len;
            c.pane.effort = if (k < n) @intCast(k) else 0;
        } else {
            const k = num(arg) orelse 0;
            const all = offers.of(c, c.conv.cfg.which);
            c.pane.pick(if (k > 0 and k <= all.len) all[k - 1].id else "");
        }
        try c.picked(e.frame.allocator());
    }

    /// The click on a consent button, answered only if the chat drew that button: a plugin's
    /// records may hold a node of any name, and a click on one means nothing here.
    fn consent(c: *Chat, e: *Editor, cmd: @FieldType(chat.Click, "cmd"), arg: []const u8) !void {
        assert(cmd.needsUser());
        if (!drew(e, cmd, arg)) return e.sayf("{s}: not a button of this chat", .{cmd.name()});
        const yes = cmd == .agent_allow or cmd == .agent_approve or cmd == .agent_accept_all;
        if (cmd == .agent_approve and try plan.build(c, e, arg)) return;
        try plan.settle(c, e);
        if (cmd == .agent_accept_all or cmd == .agent_reject_all) {
            return staged.decideAll(c, e, yes);
        }
        if (std.mem.startsWith(u8, arg, "f")) return staged.decide(c, e, arg, yes);
        if (std.mem.startsWith(u8, arg, "s")) return stacks.decide(c, e, arg, yes);
        if (cmd == .agent_approve) return;
        if (cmd == .agent_allow and try danger.click(c, arg)) return c.focusInput(e);
        return answers.decide(c, e, arg, yes);
    }

    /// The words that were not sent return to the composer.
    fn giveBack(c: *Chat, e: *Editor) !void {
        const words = c.conv.takeReturned() orelse return;
        defer c.gpa.free(words);
        try c.compose(e, words);
    }

    /// Puts `words` in the composer, before what is there.
    pub fn compose(c: *Chat, e: *Editor, words: []const u8) !void {
        assert(words.len > 0);
        const draft = c.pane.draft.items;
        const text = try std.mem.concat(c.gpa, u8, &.{ words, if (draft.len > 0) "\n" else "", draft });
        defer c.gpa.free(text);
        try c.pane.setDraft(c.gpa, text);
        c.pane.sent +%= 1;
        try c.focusInput(e);
    }

    /// Sends the person's words (the draft, a chat command they picked).
    pub fn send(c: *Chat, e: *Editor, text: []const u8) !void {
        return c.say(e, text, false);
    }

    /// `send`, or with `now` into the running turn: the model reads it at its next step.
    pub fn say(c: *Chat, e: *Editor, text0: []const u8, now: bool) !void {
        assert(text0.len < 1 << 24);
        assert(c.checkpoints.items.len <= CHECKPOINTS_MAX);
        const text = std.mem.trim(u8, text0, " \t\r\n");
        if (text.len == 0) return;
        if (programs.gate(c) != .open) return;
        const v = &c.conv;
        // `/clear`, whatever follows it, is New chat: the conversation stays in the history.
        const what = harness.compose.parse(text);
        if (what == .clear) {
            c.pane.draft.clearRetainingCapacity();
            _ = try c.leave(e);
            return;
        }
        c.menu.close();
        if (v.busy and v.queue.full()) return e.say(FULL); // it stays in the field
        if (!v.busy and what == .plain and c.checkpoints.items.len < CHECKPOINTS_MAX) {
            const docs = try c.docsNow(e, c.cp_arena.allocator());
            var cp = try Checkpoint.take(c.cp_arena.allocator(), docs);
            cp.mark = harness.undo.mark(&c.h);
            try c.checkpoints.append(c.gpa, .{ .row = v.rows.len(), .cp = cp });
        }
        if (skills_menu.is(text)) {
            try skills_menu.said(c, e, text);
        } else if (what == .help) {
            _ = try v.rows.push(c.gpa, .note, .ok, what.help, "");
        } else if (now) try v.steer(text) else try v.send(text);
        c.pane.sent +%= 1;
        c.pane.draft.clearRetainingCapacity();
        try c.focusInput(e);
        assert(c.pane.draft.items.len == 0);
    }

    /// Dev builds: the transcript to `setup.dev_log` when it changed: a `# busy=<bool>` line, then
    /// per row `## <index> <kind> <state>`, its text and its detail. An `ask … running` row waits
    /// for the person's Allow or Deny in the pane.
    fn devLog(c: *Chat) !void {
        if (c.setup.dev_log.len == 0) return;
        const v = &c.conv;
        const key = @as(u64, v.rows.epoch) * 2 + @intFromBool(v.busy);
        if (c.dev_logged == key) return;
        c.dev_logged = key;
        var arena: std.heap.ArenaAllocator = .init(c.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var out: std.ArrayList(u8) = .empty;
        try out.print(a, "# busy={}\n", .{v.busy});
        for (0..v.rows.len()) |i| {
            const r = v.rows.rows.get(i);
            try out.print(a, "## {d} {t} {t}\n{s}\n", .{ i, r.kind, r.state, v.rows.at(r.text) });
            if (r.detail.len > 0) try out.print(a, "{s}\n", .{v.rows.at(r.detail)});
        }
        // ponytail: whole-file rewrite per change, O(rows) each streamed delta; dev only
        if (try platform.fs.writeAtomic(c.ctx.io, a, c.setup.dev_log, out.items)) |err|
            std.log.warn("SCHEMIFY_DEV_LOG: {s}", .{err});
    }

    /// Restore at the person's row `row`: the reverts of the turns from that message on.
    pub fn restore(c: *Chat, e: *Editor, row: u32) !void {
        assert(c.checkpoints.items.len <= CHECKPOINTS_MAX);
        if (c.conv.busy) return e.say("The agent is still working. Stop it first.");
        const cp = for (c.checkpoints.items) |k| {
            if (k.row == row) break k.cp;
        } else return e.say("The design as it was at that message is no longer kept.");
        const a = e.frame.allocator();
        const handles = e.session.docs.handle.items;
        const r = try cp.restore(a, try c.docsNow(e, a));
        for (r.requests) |q| {
            const h = handles[q.doc];
            try editor.apply.pushReq(e, &c.reqs, h, switch (q.edit) {
                .undo => .undo,
                .reject => |id| .{ .reject = id },
            });
        }
        _ = try editor.apply.applyReqs(e, &c.reqs);
        assert(c.reqs.items.len == 0);
        var said: std.ArrayList(u8) = .empty;
        try harness.undo.restoreTo(&c.h, a, cp.mark, &said);
        try staged.undone(c, e);
        const n = r.requests.len;
        try e.sayf("{d} change{s} of the design taken back.{s}{s}", .{
            n, if (n == 1) "" else "s", if (said.items.len > 0) "\n" else "", said.items,
        });
    }

    /// The editor's open documents as checkpoint rows (`handle` = the session row).
    pub fn docsNow(c: *const Chat, e: *const Editor, a: Allocator) ![]harness.checkpoint.Doc {
        assert(e.session.docs.handle.items.len == e.session.docs.path.items.len);
        assert(e.session.docs.handle.items.len <= harness.checkpoint.DOCS_MAX);
        _ = c;
        const handles = e.session.docs.handle.items;
        var out: std.ArrayList(harness.checkpoint.Doc) = .empty;
        for (handles, 0..) |h, i| {
            const o = e.project.openRef(h) orelse continue;
            const labels = try a.alloc([]const u8, o.undo.len);
            for (labels, 0..) |*l, k| l.* = o.undo.at(k).label;
            const st = doc.requests.stages(&e.project, h);
            const ids = try a.alloc(u16, st.len);
            for (ids, st) |*d, s| d.* = s.id;
            try out.append(a, .{ .handle = @intCast(i), .labels = labels, .stages = ids });
        }
        return out.items;
    }

    /// What of the conversation the pane shows besides its rows: what waits, and the plan.
    fn lendPane(c: *Chat) void {
        c.pane.plan = plan.shown(c);
        const q = c.conv.queue.items.items;
        assert(q.len <= c.waits.len);
        for (q, c.waits[0..q.len]) |i, *o| o.* = .{ .id = i.id, .text = i.text, .now = i.now };
        c.pane.queued = c.waits[0..q.len];
    }

    /// A number that changes with anything `present` reads.
    fn keyOf(c: *const Chat, e: *const Editor) u64 {
        const v = &c.conv;
        var key = c.key;
        key = key *% 31 +% v.rows.epoch *% 2 +% @intFromBool(v.busy) +%
            (@as(u64, v.queue.epoch) << 32) +% c.h.grants.list().len;
        key = key *% 31 +% v.models.len *% 8 +% @backingInt(v.lack);
        const usage = offers.usageOf(c, v.cfg.which);
        for (usage) |x| key = key *% 31 +% x.used;
        if (usage.len > 0) key = key *% 31 +% c.wallMs() / USAGE_SAID_MS;
        key = key *% 31 +% @backingInt(std.meta.activeTag(e.dialogs.open));
        key = key *% 31 +% @intFromBool(wide(e)) +% v.grants.items.len;
        key = key *% 31 +% @intFromBool(low(e));
        for (c.h.tasks.rows.items) |*k| {
            key = key *% 31 +% @intFromBool(k.state == .running); // the line that counts them
        }
        if (e.dialogs.open == .chat_activity) key = activity.taskKey(&c.h.tasks, key);
        // A running call's line counts its seconds, and so does a turn that says nothing: only
        // then is the clock part of the key.
        const ticks = v.busy or presenter.ticking(&v.rows);
        if (ticks) key = key *% 31 +% c.wallMs() / 1000;
        return key;
    }

    /// Hands the pane's records to the editor when anything they read changed.
    fn present(c: *Chat, e: *Editor) !void {
        const v = &c.conv;
        const key = c.keyOf(e);
        if (c.last == key) return;
        c.out.clearRetainingCapacity();
        var past: [history.LISTED]presenter.Past = undefined;
        var whens: [history.LISTED][16]u8 = undefined;
        var open_past: ?u32 = null;
        const at = c.wallMs();
        const picking = e.dialogs.open == .chats;
        var n: usize = 0;
        for (c.past, 0..) |p, i| {
            if (p.ms == c.file_ms) open_past = @intCast(i);
            if (!picking or !c.picker.has(i)) continue;
            const when = presenter.log_rows.ago(&whens[n], at, p.used);
            past[n] = .{ .title = p.title, .when = when, .n = @intCast(i), .ms = p.ms };
            n += 1;
        }
        defer c.pane.queued = &.{};
        defer c.pane.plan = null;
        c.lendPane();
        const a = e.frame.allocator();
        var rows: [agents.ALL.len]presenter.Program = undefined;
        const models = offers.of(c, v.cfg.which);
        try presenter.records(&c.out.writer, .{
            .pane = &c.pane,
            .gate = programs.gate(c),
            .rows = &v.rows,
            .busy = v.busy,
            .models = models,
            .usage = offers.usageOf(c, v.cfg.which),
            .thinks = c.thinks(),
            .efforts = agents.of(v.cfg.which).efforts,
            .programs = programs.rows(c, &rows),
            .login_back = c.programs.asked,
            .login_said = if (c.programs.said.len > 0) c.programs.said else v.lack_why.items,
            .activity_drawer = activity.shown(c, e),
            .picking = picking,
            .seeking = c.picker.seek,
            .past = past[0..n],
            .chats_all = c.past.len,
            .project = if (picking) std.fs.path.basename(c.setup.root) else "",
            .find = c.picker.query.items,
            .open_past = open_past,
            .menu = c.menu.rows(),
            .menu_at = c.menu.hl,
            .menu_more = if (c.menu.open) c.menu.more else 0,
            .title = c.titled(),
            .chat_no = c.chat_no,
            .notice = c.notice.items,
            .naming = if (picking) c.picker.naming else null,
            .wide = wide(e),
            .low = low(e),
            .now_ms = @intCast(at),
            .tasks = &c.h.tasks,
            .ask = try answers.askOf(a, v),
            .quiet_s = answers.quiet(c, v, at),
            .look = look.view(c),
            .granted = try answers.granted(a, c),
            .log = &c.log,
            .key = c.key,
        });
        c.last = key;
        assert(c.out.written().len > 0);
        if (try e.chat.setPane(c.gpa, c.out.written())) e.flags.ui_stale = true;
    }
};

/// How often the words of when a limit of the plan starts anew are written again, ms.
const USAGE_SAID_MS = 600_000;

/// Whether the pane lies under the canvas, where it is wide and low.
fn wide(e: *const Editor) bool {
    return e.docks.dockOf(e.panes, "agent") == .bottom;
}

/// Px under which such a pane has no room for what waits beside the agent's question.
const LOW = 360;

fn low(e: *const Editor) bool {
    return wide(e) and e.chat.high > 0 and e.chat.high < LOW;
}

/// Whether the pane as the editor shows it holds the chat's own node `<cmd>.<arg>` (`<cmd>` for
/// no argument). The pane's texts are quoted on one line each, so none can look like a node.
pub fn drew(e: *const Editor, cmd: editor.Cmd, arg: []const u8) bool {
    assert(std.mem.startsWith(u8, cmd.name(), "core."));
    var buf: [128]u8 = undefined;
    const name = .{ cmd.name(), if (arg.len > 0) "." else "", arg };
    // Longer than any of the chat's own: it drew none of that name.
    const line = std.fmt.bufPrint(&buf, "\nnode {s}{s}{s} ", name) catch return false;
    return std.mem.indexOf(u8, e.chat.pane.items, line) != null;
}

/// A decimal number of at most 32 bits; null for any other text.
pub fn num(arg: []const u8) ?u32 {
    assert(arg.len < 1 << 24);
    return std.fmt.parseInt(u32, arg, 10) catch null;
}
