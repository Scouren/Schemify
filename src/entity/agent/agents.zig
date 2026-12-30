//! The agent programs a person can use in the pane, and the one shape their drivers have: the
//! words a program is started with, the messages written to it, its lines read into `Event`s.
//! The person installs and signs in to a program themselves; Schemify keeps no credential.
//!
//! A driver has: `argv`; `hello`, written first; `open`, written when the program says `opens`;
//! `say` and `stop`; `ready`, whether it can be spoken to; `read`, its lines; `steers`, whether
//! words written during a turn reach it. Another program is a row of `ALL` and, unless it speaks
//! ACP, a driver.

const std = @import("std");
const assert = std.debug.assert;
const Allocator = std.mem.Allocator;
const json = @import("../json/json.zig");
const event = @import("event.zig");
const acp = @import("acp.zig");
const claude = @import("claude.zig");
const codex = @import("codex.zig");
pub const Event = event.Event;
pub const Model = event.Model;
pub const Command = event.Command;
pub const Limit = event.Limit;
pub const How = event.How;
pub const Ask = event.Ask;
pub const Say = event.Say;

/// What a conversation is started or gone on with.
pub const Start = struct {
    /// This program's own path: the agent starts `<exe> mcp --pane <root>` for the tools ("" it
    /// has none: it only says what it offers).
    exe: []const u8,
    root: []const u8,
    /// Where the window's socket is found (`XDG_RUNTIME_DIR`); "" not set.
    runtime_dir: []const u8 = "",
    /// A model's `id` ("" the program's choice), an index of `Agent.efforts`, and the program's
    /// id of the conversation to go on with ("" a new one).
    model: []const u8 = "",
    effort: usize = 0,
    session: []const u8 = "",
    /// What its own tools may do: everything the person allows, only read, or nothing.
    reach: Reach = .all,
    /// The project's own settings for the agent count: they can run commands, so only those of
    /// a project the person trusts.
    trusted: bool = false,
    /// What Claude Code's own settings say about signing in (`interactor/agent/sign_in.zig`):
    /// members of a JSON object, each with a comma before it.
    sign_in: []const u8 = "",
};

pub const Reach = enum { all, reads, none };

pub const Which = enum { claude, codex, opencode, antigravity };

/// One program: how it is called, found and signed in to.
pub const Agent = struct {
    which: Which,
    name: []const u8,
    program: []const u8,
    /// Where to get it.
    site: []const u8,
    /// The words that sign a person in, in their browser; none: they do it in a terminal, with
    /// `login_words`.
    login: []const []const u8 = &.{},
    login_words: []const u8,
    /// The words that sign a person in with an API key, in their browser (none: `key_words`, in a
    /// terminal).
    login_key: []const []const u8 = &.{},
    key_words: []const u8 = "",
    /// It says which models it offers without a conversation (`Driver.list`).
    lists: bool = false,
    /// How hard it can be told to think, the first being its own choice.
    efforts: []const []const u8,
    /// It can be kept from its own tools, as a private project asks.
    closes: bool,
    /// Files of a project that make it run commands with no question of its own: with one of them
    /// there, the person trusts the project first. `[1]`: the file as `mcp --setup` writes it,
    /// which runs nothing but Schemify.
    runs: []const [2][]const u8 = &.{},
};

const SETUP_OPENCODE = @embedFile("setup/opencode.json");
const SETUP_ANTIGRAVITY = @embedFile("setup/antigravity.json");

/// What a project needs for each program to find Schemify's tools from a terminal: the file and
/// its text (`mcp --setup`).
// ponytail: Codex and Antigravity have no rule that denies edits by file name.
pub const SETUP = [_][2][]const u8{
    .{ ".mcp.json", @embedFile("setup/mcp.json") },
    .{ ".claude/settings.json", @embedFile("setup/claude.json") },
    .{ ".codex/config.toml", @embedFile("setup/codex.toml") },
    .{ "opencode.json", SETUP_OPENCODE },
    .{ ".agents/mcp_config.json", SETUP_ANTIGRAVITY },
};

pub const ALL = [_]Agent{
    .{
        .which = .claude,
        .name = "Claude Code",
        .program = "claude",
        .site = "https://claude.com/claude-code",
        .login = &.{ "claude", "auth", "login" },
        .login_words = "claude auth login",
        .login_key = &.{ "claude", "auth", "login", "--console" },
        .lists = true,
        .efforts = &claude.EFFORTS,
        .closes = true,
    },
    .{
        .which = .codex,
        .name = "Codex",
        .program = "codex",
        .site = "https://developers.openai.com/codex",
        .login = &.{ "codex", "login" },
        .login_words = "codex login",
        .key_words = "printenv OPENAI_API_KEY | codex login --with-api-key",
        .lists = true,
        .efforts = &codex.EFFORTS,
        .closes = false,
    },
    .{
        .which = .opencode,
        .name = "OpenCode",
        .program = "opencode",
        .site = "https://opencode.ai",
        .login_words = "opencode auth login",
        .efforts = &acp.EFFORTS,
        .closes = true,
        .runs = &.{
            .{ "opencode.json", SETUP_OPENCODE },
            .{ "opencode.jsonc", "" },
            .{ ".opencode", "" },
        },
    },
    .{
        .which = .antigravity,
        .name = "Antigravity",
        .program = "agy",
        .site = "https://antigravity.google",
        .login = &.{ "agy", "login" },
        .login_words = "agy login",
        .efforts = &acp.EFFORTS,
        .closes = false,
        .runs = &.{
            .{ ".agents/hooks.json", "" },
            .{ ".agents/mcp_config.json", SETUP_ANTIGRAVITY },
        },
    },
};

comptime {
    assert(ALL.len == std.enums.values(Which).len);
    for (ALL, 0..) |x, i| {
        assert(@backingInt(x.which) == i);
        assert(x.efforts.len <= 8); // the pane keeps three bits of it
    }
}

pub fn of(w: Which) *const Agent {
    return &ALL[@backingInt(w)];
}

/// OpenCode's rules (`OPENCODE_CONFIG_CONTENT`), the last match winning: Schemify's tools run (the
/// window asks), shown as they are and not behind a script; what writes asks the person; design
/// files are changed through the tools.
const OPENCODE = "{\"permissions\":[" ++
    "{\"action\":\"execute\",\"resource\":\"*\",\"effect\":\"deny\"},";
const OPENCODE_ALL = OPENCODE ++ "{\"action\":\"shell\",\"resource\":\"*\",\"effect\":\"ask\"}," ++
    "{\"action\":\"edit\",\"resource\":\"*\",\"effect\":\"ask\"}," ++
    "{\"action\":\"edit\",\"resource\":\"*.shcomp\",\"effect\":\"deny\"}," ++
    "{\"action\":\"edit\",\"resource\":\"*.shprim\",\"effect\":\"deny\"}," ++
    "{\"action\":\"edit\",\"resource\":\"*.shbench\",\"effect\":\"deny\"}," ++
    "{\"action\":\"edit\",\"resource\":\".schemify/*\",\"effect\":\"deny\"}," ++ OPENCODE_END;
const OPENCODE_READS = OPENCODE ++
    "{\"action\":\"shell\",\"resource\":\"*\",\"effect\":\"deny\"}," ++
    "{\"action\":\"edit\",\"resource\":\"*\",\"effect\":\"deny\"}," ++ OPENCODE_END;
const OPENCODE_NONE = OPENCODE ++ "{\"action\":\"*\",\"resource\":\"*\",\"effect\":\"deny\"}," ++
    OPENCODE_END;
const OPENCODE_END = "{\"action\":\"schemify_*\",\"resource\":\"*\",\"effect\":\"allow\"}]}";

/// What is set in the environment of program `w` beside the person's own; none when `[0]` is "".
pub fn envOf(w: Which, reach: Reach) [2][]const u8 {
    if (w != .opencode) return .{ "", "" };
    return .{ "OPENCODE_CONFIG_CONTENT", switch (reach) {
        .all => OPENCODE_ALL,
        .reads => OPENCODE_READS,
        .none => OPENCODE_NONE,
    } };
}

/// A conversation with one program, as text. One per process.
pub const Driver = union(Which) {
    claude: claude.Driver,
    codex: codex.Driver,
    opencode: acp.Driver,
    antigravity: acp.Driver,

    const Out = std.ArrayList(u8);

    pub fn init(w: Which) Driver {
        return switch (w) {
            .claude => .{ .claude = .{} },
            .codex => .{ .codex = .{} },
            .opencode => .{ .opencode = .{ .program = "opencode" } },
            .antigravity => .{ .antigravity = .{ .program = "agy" } },
        };
    }

    /// Whether words written now reach the running turn; else they wait for its end.
    pub fn steers(d: *const Driver) bool {
        return switch (d.*) {
            inline else => |x| @TypeOf(x).steers,
        };
    }

    /// Whether it can be spoken to: a program that opens the conversation first is not yet.
    pub fn ready(d: *const Driver) bool {
        return switch (d.*) {
            inline else => |*x| x.ready(),
        };
    }

    /// The words the program is started with, in `a`.
    pub fn argv(d: *const Driver, a: Allocator, s: Start) Allocator.Error![]const []const u8 {
        return switch (d.*) {
            inline else => |*x| x.argv(a, s),
        };
    }

    /// Appends what is written first.
    pub fn hello(d: *Driver, gpa: Allocator, out: *Out) Allocator.Error!void {
        return switch (d.*) {
            inline else => |*x| x.hello(gpa, out),
        };
    }

    /// Appends what opens the conversation, once the program said `opens`.
    pub fn open(d: *Driver, gpa: Allocator, out: *Out, s: Start) Allocator.Error!void {
        return switch (d.*) {
            inline else => |*x| x.open(gpa, out, s),
        };
    }

    /// Appends what asks for the models alone, once the program said `opens`; for one that `lists`.
    pub fn list(d: *Driver, gpa: Allocator, out: *Out) Allocator.Error!void {
        switch (d.*) {
            .codex => try codex.list(gpa, out),
            .claude, .opencode, .antigravity => {}, // its greeting is answered with them
        }
    }

    /// Appends the person's words; `command`: the one of its own they begin with.
    pub fn say(
        d: *Driver,
        gpa: Allocator,
        out: *Out,
        text: []const u8,
        command: ?Command,
    ) Allocator.Error!void {
        assert(text.len > 0);
        return switch (d.*) {
            inline else => |*x| x.say(gpa, out, text, command),
        };
    }

    /// Appends the question how much of the person's plan is used, where the program can say it.
    pub fn usage(d: *Driver, gpa: Allocator, out: *Out) Allocator.Error!void {
        return switch (d.*) {
            inline else => |*x| x.usage(gpa, out),
        };
    }

    /// Appends the request to stop the turn.
    pub fn stop(d: *Driver, gpa: Allocator, out: *Out) Allocator.Error!void {
        return switch (d.*) {
            inline else => |*x| x.stop(gpa, out),
        };
    }

    /// Appends what `line` says; slices are `t`'s and `a`'s.
    pub fn read(
        d: *Driver,
        a: Allocator,
        t: *json.Tree,
        line: []const u8,
        out: *std.ArrayList(Event),
    ) Allocator.Error!void {
        return switch (d.*) {
            inline else => |*x| x.read(a, t, line, out),
        };
    }
};

/// Whether `id` may be a conversation's id among a program's arguments: a chat's file names one,
/// and the file lies in the project.
pub fn sessionId(id: []const u8) bool {
    if (id.len == 0 or id.len > 128 or id[0] == '-') return false;
    for (id) |b| if (!std.ascii.isAlphanumeric(b) and b != '-' and b != '_') return false;
    return true;
}

test "a session id is letters, digits, - and _, and no option" {
    try std.testing.expect(sessionId("8c9b70b4-4ccb-42a8-97b5-a246fa94d861"));
    for ([_][]const u8{ "", "-p", "--bare", "a b", "a/b" }) |id| {
        try std.testing.expect(!sessionId(id));
    }
}

test "OpenCode's rules are JSON, and allow Schemify's tools last" {
    for (std.enums.values(Reach)) |r| {
        const text = envOf(.opencode, r)[1];
        const got = try std.json.parseFromSlice(std.json.Value, std.testing.allocator, text, .{});
        defer got.deinit();
        const rules = got.value.object.get("permissions").?.array.items;
        const last = rules[rules.len - 1].object;
        try std.testing.expectEqualStrings("schemify_*", last.get("action").?.string);
        try std.testing.expectEqualStrings("allow", last.get("effect").?.string);
    }
    try std.testing.expectEqualStrings("", envOf(.claude, .all)[0]);
}
