//! Dangerously Allow as the person sees it: its choice in the mode picker, the confirm that choice
//! opens, and the red chip with Turn off while it is on. The choice and the confirm are `core.`
//! nodes: the mode changes only by a click on both. Pure: the pane in, records out.

const std = @import("std");
const assert = std.debug.assert;
const Writer = std.Io.Writer;
const rec = @import("../editor/contribution.zig").records;
const view = @import("chat.zig");

/// The mode picker's word for it.
pub const NAME = "Dangerously Allow";
/// The choice in the picker (`core.agent.allow.<word>`).
pub const CHOOSE = "core.agent.allow.dangerous";
/// The confirm's yes.
pub const CONFIRM = "core.agent.allow.everything";
const SAYS = "**Dangerously Allow?** Everything the agent asks for is allowed, and every change " ++
    "and file it stages is accepted and written at once, before you have looked at it. It lasts " ++
    "until you turn it off or leave this chat. What your organisation, the PDK's rules and the " ++
    "project's privacy forbid stays forbidden.";

/// The picker's choice.
pub fn item(w: *Writer, in: view.Inputs) Writer.Error!void {
    assert(in.gate == .open);
    assert(std.mem.startsWith(u8, CHOOSE, "core."));
    try view.node(w, CHOOSE, "item", "agent.mode", "chat-item");
    try rec.attr(w, "label", NAME);
    try rec.attr(w, "accel", "Accepts everything unseen");
    try rec.attr(w, "command", CHOOSE);
    try rec.attr(w, "checked", if (in.pane.allow == .on) "1" else "0");
}

/// Over the composer: the confirm while it asks, the chip while it is on.
pub fn bar(w: *Writer, in: view.Inputs) Writer.Error!void {
    assert(in.gate == .open);
    const start = w.end;
    switch (in.pane.allow) {
        .off => return,
        .asking => {
            // Core styles: a theme hides neither what the button means nor the way back.
            try view.node(w, "agent.danger", "panel", "agent.dock", "core.chat-danger");
            const says = "agent.danger.says";
            try view.node(w, says, "prose", "agent.danger", "core.chat-danger-says");
            try rec.attr(w, "value", SAYS);
            const row = "agent.danger.buttons";
            try view.node(w, row, "panel", "agent.danger", "chat-card-head");
            try view.node(w, "agent.danger.spacer", "panel", row, "spacer");
            try off(w, row, "Cancel");
            try view.button(w, row, CONFIRM, "Allow everything", CONFIRM, true);
        },
        .on => {
            const row = "agent.danger";
            try view.node(w, row, "panel", "agent.dock", "chat-danger");
            // A core style: a theme cannot hide that it is on.
            try view.label(w, "core.agent.danger.chip", row, "core.diff-del", NAME ++ " is on");
            try rec.attr(w, "tooltip", "Every ask is allowed and every change accepted, unseen");
            try view.node(w, "agent.danger.spacer", "panel", row, "spacer");
            try off(w, row, "Turn off");
        },
    }
    assert(w.end > start);
}

fn off(w: *Writer, row: []const u8, text: []const u8) Writer.Error!void {
    assert(row.len > 0);
    assert(text.len > 0);
    try view.node(w, "agent.danger.off", "button", row, "core.chat-danger-stop");
    try rec.attr(w, "label", text);
    try rec.attr(w, "command", "agent.mode.agent");
}
