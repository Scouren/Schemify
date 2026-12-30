//! # The harness's effects: the tool door and what its tools store
//!
//! `tools` is the one tool door over the tool center (find, check, gate, run, cap, log). The
//! person's own agent program calls it (`interactor/agent/`). Start there. The pure records live
//! in `src/entity/harness/`; this module re-exports those its callers name.
//!
//! All mutable tables have one owner. Workers receive immutable job inputs and return
//! observations; what a model reads is a projection of the records, not their storage.

const std = @import("std");
const entity = @import("../../entity/harness/harness.zig");

pub const transcript = entity.transcript;
pub const checkpoint = entity.checkpoint;
pub const tasks = entity.tasks;
/// The names and commands of a message's words: `@file`, `/skill`, `/clear`.
pub const compose = @import("agent/compose.zig");
/// Plan mode, and the plan its card shows.
pub const plan = @import("agent/plan.zig");
/// The skills the person keeps as files.
pub const skills = @import("agent/skills.zig");
/// The one tool door: find, check, gate, run, cap, log.
pub const tools = @import("tools/call.zig");
pub const Harness = tools.Harness;
pub const Reply = tools.Reply;
pub const Ports = tools.Ports;
/// The app's glue (the chat interactor builds its `Ports` with these): the editor's command
/// and stage doors.
pub const ports = @import("tools/ports.zig");
pub const command = @import("tools/command.zig");
pub const editor_stage = @import("tools/editor_stage.zig");
pub const editor_ui = @import("tools/editor_ui.zig");
pub const gate_state = @import("tools/gate_state.zig");
/// The design flow's blocks and their gates.
pub const gates = @import("tools/gates.zig");
/// The project as it is on disk, and its privacy.
pub const design = @import("tools/design.zig");
/// Paths of the project the agent may read.
pub const reads = @import("tools/reads.zig");
/// The pictures a call drew.
pub const images = @import("tools/images.zig");
pub const away = @import("tools/away.zig");
/// Whether the model may call a tool row itself (one that provides a capability it may not).
pub const callable = @import("tools/local.zig").callable;
/// The org, project and person rules files read into a `toolcenter.Policy`.
pub const rules = @import("tools/rules.zig");
/// The journal Restore reverts settings and accepted files from.
pub const undo = @import("tools/undo.zig");
/// Tasks and artifacts.
pub const state = @import("tools/state.zig");

// A passing test writes nothing to stderr: `zig build` reports any stderr of a passing run as
// "failed command: …" with exit 0. A print is allowed on a failure path only: its line or the line
// before holds `if (` or `catch`; or it is a budget line (`budget …`, in a test that skips without
// SCHEMIFY_BUDGET).
test "no test of the harness prints on success" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    for ([_][]const u8{ "src/interactor/harness", "src/entity/harness" }) |root| {
        var dir = try std.Io.Dir.cwd().openDir(io, root, .{ .iterate = true });
        defer dir.close(io);
        var walk = try dir.walk(gpa);
        defer walk.deinit(io);
        while (try walk.next(io)) |e| {
            if (e.kind != .file or !std.mem.endsWith(u8, e.path, ".zig")) continue;
            const text = try dir.readFileAlloc(io, e.path, gpa, .limited(1 << 22));
            defer gpa.free(text);
            var prev: []const u8 = "";
            var it = std.mem.splitScalar(u8, text, '\n');
            // Bounded by the file: one line a pass.
            while (it.next()) |line| : (prev = line) {
                if (std.mem.indexOf(u8, line, "std.debug.print(") == null) continue;
                const timing = std.mem.indexOf(u8, line, "print(\"budget ") != null;
                const guarded = timing or for ([_][]const u8{ line, prev }) |l| {
                    if (std.mem.indexOf(u8, l, "if (") != null) break true;
                    if (std.mem.indexOf(u8, l, "catch") != null) break true;
                } else false;
                if (!guarded) std.debug.print(
                    "{s}/{s}: prints on success: {s}\n",
                    .{ root, e.path, line },
                );
                try std.testing.expect(guarded);
            }
        }
    }
}
