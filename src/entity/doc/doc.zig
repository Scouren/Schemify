//! The document tables, the only writer of design data. Everything else changes design data by
//! sending edit requests to `applyEdits`.
//!
//! Pure: bytes in, bytes and requests out. No file system, clock, threads or globals; the app
//! passes file contents, listings, timestamps and seeds. Allocators are parameters. Normative
//! specs: format spec (records), edits spec (transactions, undo, journal, external changes, saves)
//! (cell resolution).

const std = @import("std");

pub const code = @import("code.zig");
pub const strings = @import("strings.zig");
pub const changes = @import("changes.zig");
pub const record = @import("record.zig");
pub const pool = @import("pool.zig");
pub const tables = @import("tables.zig");
pub const schematic = @import("schematic.zig");
pub const document = @import("document.zig");
pub const load = @import("load.zig");
pub const rows = @import("rows.zig");
pub const ops = @import("ops.zig");
pub const snap = @import("snap.zig");
pub const edit = @import("edit.zig");
pub const optext = @import("optext.zig");
pub const journal = @import("journal.zig");
pub const diff = @import("diff.zig");
pub const docdiff = @import("docdiff.zig");
pub const paths = @import("paths.zig");
pub const core_lib = @import("core_lib.zig");
pub const library = @import("library.zig");
pub const index = @import("index.zig");
pub const techmap = @import("techmap.zig");
pub const project = @import("project.zig");
pub const open = @import("open.zig");
pub const undo_budget = @import("undo_budget.zig");
pub const requests = @import("requests.zig");
pub const stages = @import("stages.zig");
pub const sidecar = @import("sidecar.zig");
pub const sync = @import("sync.zig");

/// See `code.Code`.
pub const Code = code.Code;
/// See `code.Diag`.
pub const Diag = code.Diag;
/// See `code.Assignment`.
pub const Assignment = code.Assignment;
/// See `strings.Sym`.
pub const Sym = strings.Sym;
/// See `strings.ObjId`.
pub const ObjId = strings.ObjId;
/// See `strings.Strings`.
pub const Strings = strings.Strings;
/// See `changes.Change`.
pub const Change = changes.Change;
/// See `changes.Cursor`.
pub const Cursor = changes.Cursor;
/// See `changes.Write`.
pub const Write = changes.Write;
/// See `changes.Origins`.
pub const Origins = changes.Origins;
/// See `changes.LOG_MAX`.
pub const LOG_MAX = changes.LOG_MAX;
/// See `record.RecordBuf`.
pub const RecordBuf = record.RecordBuf;
/// See `record.Attr`.
pub const Attr = record.Attr;
/// See `pool.Pool`.
pub const Pool = pool.Pool;
/// See `pool.Span`.
pub const Span = pool.Span;
/// See `tables.TableId`.
pub const TableId = tables.TableId;
/// See `tables.Loc`.
pub const Loc = tables.Loc;
/// See `tables.PinDir`.
pub const PinDir = tables.PinDir;
/// See `ops.Op`.
pub const Op = ops.Op;
/// See `ops.Target`.
pub const Target = ops.Target;
/// See `ops.Mode`.
pub const Mode = ops.Mode;
/// See `ops.Transaction`.
pub const Transaction = ops.Transaction;
/// See `ops.OpError`.
pub const OpError = ops.OpError;
/// See `ops.NEW_ID`.
pub const NEW_ID = ops.NEW_ID;
/// See `document.Document`.
pub const Document = document.Document;

test {
    std.testing.refAllDecls(@This());
    inline for (.{
        code,
        strings,
        changes,
        record,
        pool,
        tables,
        schematic,
        document,
        load,
        rows,
        ops,
        snap,
        edit,
        optext,
        journal,
        diff,
        docdiff,
        paths,
        core_lib,
        library,
        index,
        techmap,
        project,
        open,
        undo_budget,
        requests,
        stages,
        sidecar,
        sync,
    }) |m| {
        std.testing.refAllDecls(m);
    }
    _ = @import("test/tests.zig");
}
