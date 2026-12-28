//! Line-record codec for every Schemify text file: documents, project manifest, lockfile, user
//! config and the edit journal.
//!
//! Owns no tables. Parses bytes into a flat record model (`Document`), writes the canonical
//! form (`write`), and merges/diffs at the record level (`merge3`, `diff`, `diffText`) keyed
//! by kind + id or kind + name. `parsePrefix` reads only a symbol interface. The schema is
//! data (`records.zig`). Allocators are parameters; there is no I/O and no global state.
//! Parse failure is `error.Invalid` with diagnostics in the caller's list; every
//! allocating function returns `error.OutOfMemory` on allocation failure. Programmer errors
//! (index out of range, builder misuse) are asserts.

const std = @import("std");

const diag = @import("diag.zig");
const diff_mod = @import("diff.zig");
const document = @import("document.zig");
const id = @import("id.zig");
const merge = @import("merge.zig");
const reader = @import("reader.zig");
const scalar = @import("scalar.zig");
const schema = @import("schema.zig");
const writer = @import("writer.zig");

/// See `diag.Code`.
pub const Code = diag.Code;
/// See `diag.Diagnostic`.
pub const Diagnostic = diag.Diagnostic;
/// See `diag.NO_RECORD`.
pub const NO_RECORD = diag.NO_RECORD;
/// See `diag.has`.
pub const has = diag.has;
/// See `diag.formatAll`.
pub const formatAll = diag.formatAll;

/// See `diff.ChangeKind`.
pub const ChangeKind = diff_mod.ChangeKind;
/// See `diff.Parts`.
pub const Parts = diff_mod.Parts;
/// See `diff.Change`.
pub const Change = diff_mod.Change;
/// See `diff.Diff`.
pub const Diff = diff_mod.Diff;
/// See `diff.diff`.
pub const diff = diff_mod.diff;
/// Align old verbatim lines to their new indices for a two-way review.
pub const alignLines = @import("lines.zig").alignLines;
/// Merge two edits of one block of lines (the format's own three-way merge).
pub const mergeLines = @import("lines.zig").merge;
/// See `diff.diffText`.
pub const diffText = diff_mod.diffText;

/// See `document.Document`.
pub const Document = document.Document;
/// See `document.Texts`.
pub const Texts = document.Texts;
/// See `document.Range`.
pub const Range = document.Range;
/// See `document.Key`.
pub const Key = document.Key;
/// See `document.VERSION`.
pub const VERSION = document.VERSION;
/// See `document.NONE`.
pub const NONE = document.NONE;
/// See `document.isWord`.
pub const isWord = document.isWord;
/// See `document.eql`.
pub const eql = document.eql;

/// See `id.FNV_OFFSET`.
pub const FNV_OFFSET = id.FNV_OFFSET;
/// See `id.ID_ALPHABET`.
pub const ID_ALPHABET = id.ID_ALPHABET;
/// See `id.ID_LEN_NEW`.
pub const ID_LEN_NEW = id.ID_LEN_NEW;
/// See `id.IdRng`.
pub const IdRng = id.IdRng;
/// See `id.NewId`.
pub const NewId = id.NewId;
/// See `id.fnv1a64`.
pub const fnv1a64 = id.fnv1a64;
/// See `id.freshId`.
pub const freshId = id.freshId;
/// See `id.isId`.
pub const isId = id.isId;

/// See `merge.merge3`.
pub const merge3 = merge.merge3;

/// See `reader.Error`.
pub const ParseError = reader.Error;
/// See `reader.parse`.
pub const parse = reader.parse;
/// See `reader.parsePrefix`.
pub const parsePrefix = reader.parsePrefix;

/// See `scalar.CoordError`.
pub const CoordError = scalar.CoordError;
/// See `scalar.Orient`.
pub const Orient = scalar.Orient;
/// See `scalar.formatCoord`.
pub const formatCoord = scalar.formatCoord;
/// See `scalar.appendCoord`.
pub const appendCoord = scalar.appendCoord;
/// See `scalar.isNumber`.
pub const isNumber = scalar.isNumber;
/// See `scalar.parseCoord`.
pub const parseCoord = scalar.parseCoord;

/// See `schema.AttrSchema`.
pub const AttrSchema = schema.AttrSchema;
/// See `schema.FileKind`.
pub const FileKind = schema.FileKind;
/// See `schema.KeyRule`.
pub const KeyRule = schema.KeyRule;
/// See `schema.RANK_INHERIT`.
pub const RANK_INHERIT = schema.RANK_INHERIT;
/// See `schema.RANK_POSITIONAL`.
pub const RANK_POSITIONAL = schema.RANK_POSITIONAL;
/// See `schema.RecordKind`.
pub const RecordKind = schema.RecordKind;
/// See `schema.RecordSchema`.
pub const RecordSchema = schema.RecordSchema;
/// See `schema.Rest`.
pub const Rest = schema.Rest;
/// See `schema.SHAPE_FORMS`.
pub const SHAPE_FORMS = schema.SHAPE_FORMS;
/// See `schema.Shape`.
pub const Shape = schema.Shape;
/// See `schema.Ty`.
pub const Ty = schema.Ty;
/// See `schema.shapeArity`.
pub const shapeArity = schema.shapeArity;

/// See `writer.write`.
pub const write = writer.write;
/// See `writer.writeInto`.
pub const writeInto = writer.writeInto;

test {
    std.testing.refAllDecls(@This());
    inline for (.{ diag, diff_mod, document, id, merge, reader, scalar, schema, writer }) |m| {
        std.testing.refAllDecls(m);
    }
    _ = @import("records.zig");
    _ = @import("builder.zig");
    _ = @import("lex.zig");
    _ = @import("lines.zig");
    _ = @import("identity.zig");
    _ = @import("assemble.zig");
    _ = @import("test/tests.zig");
}
