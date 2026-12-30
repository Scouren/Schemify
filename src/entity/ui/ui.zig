//! Schemify's UI as data: ui records (node, style, set, remove, pane, key, color, size) in,
//! composed tables out. No I/O: bytes in, tables out. The view (`src/view/gui/ui.zig`, later) walks
//! the composed node table each frame.
//!
//! ```text
//! records.parse(text)               -> Contribution  (per contribution, on change)
//! compose(base, plugins, light)     -> UiTables      (nodes, styles, keymap, panes, health)
//! records.parseLive + patchLast     -> UiTables      (the state contribution, per frame)
//! ```
//!
//! Owners: `compose` and `patchLast` alone write `UiTables`; `Strings` is written by the parsers.
//! The `DEFAULT_UI` (ui.records + keymap.records) is not embedded here: the module root cannot
//! reach `assets/ui/`, and the app loads the default-ui plugin itself; the tests read the files
//! (`test/common.zig`).

const std = @import("std");

pub const kinds = @import("kinds.zig");
pub const records = @import("records.zig");
pub const strings = @import("strings.zig");
pub const tables = @import("tables.zig");
const compose_mod = @import("compose.zig");

pub const Kind = kinds.Kind;
pub const Prop = kinds.Prop;
pub const StyleProp = kinds.StyleProp;
pub const Dock = kinds.Dock;
pub const LENGTH_MAX = kinds.LENGTH_MAX;
pub const FIELD_MAX = kinds.FIELD_MAX;
pub const Sym = strings.Sym;
pub const Strings = strings.Strings;
pub const Edit = tables.Edit;
pub const Contribution = tables.Contribution;
pub const HealthKind = tables.HealthKind;
pub const Health = tables.Health;
pub const UiNodes = tables.UiNodes;
pub const UiStyles = tables.UiStyles;
pub const Panes = tables.Panes;
pub const UiTables = tables.UiTables;
pub const NodeIx = tables.NodeIx;
pub const NO_NODE = tables.NO_NODE;
pub const NO_STYLE = tables.NO_STYLE;
pub const Reject = records.Reject;
pub const RejectReason = records.RejectReason;
pub const From = compose_mod.From;
pub const Plugin = compose_mod.Plugin;
pub const Refusal = compose_mod.Refusal;
pub const refusal = compose_mod.refusal;
pub const compose = compose_mod.compose;
pub const Set = compose_mod.Set;
pub const Layers = compose_mod.Layers;
pub const composeSets = compose_mod.composeSets;
pub const patchLast = compose_mod.patchLast;
pub const patchOne = compose_mod.patchOne;

test {
    std.testing.refAllDecls(@This());
    std.testing.refAllDecls(kinds);
    std.testing.refAllDecls(records);
    std.testing.refAllDecls(strings);
    std.testing.refAllDecls(tables);
    std.testing.refAllDecls(compose_mod);
    _ = @import("test/golden_test.zig");
    _ = @import("test/guard_test.zig");
}
