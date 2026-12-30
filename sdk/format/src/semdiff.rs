//! The semantic diff as text: two parsed files → one line per changed record (spec §8
//! "Diff"). `schemify diff` prints it; a plugin (a version-control plugin's Source control
//! pane) links it to show a design file's change against a revision.
//!
//! Contents: `pub fn diff_text`

use crate::diff::{Change, ChangeKind, Parts, diff};
use crate::document::{Document, NONE};
use crate::identity;

/// The semantic diff of `a` (old) and `b` (new), a line a change: `+`, `-` or `~`, the
/// record's word and key, its `name`, and after a colon what it holds (its other fields) or,
/// for a changed one, each field run and attribute as `old -> new` (`(none)`: not there), and
/// `text` or `comments` where those differ. Empty when they are equal. Cost: one [`diff`].
///
/// # Examples
///
/// ```
/// use schemify_format as format;
///
/// let cell = "schemify 1 shcomp\n\nimpl sch schematic\n\ninst m1 dev:nfet\n  at 0 0 R0\n  name M1\n";
/// let (old, new) = (format!("{cell}  W 4u\n"), format!("{cell}  W 6u\n"));
/// let (a, b) = (format::parse(old.as_bytes())?, format::parse(new.as_bytes())?);
/// assert_eq!(format::diff_text(&a, &a), "");
/// assert_eq!(format::diff_text(&a, &b), "~ inst m1 M1: W 4u -> 6u\n");
/// # Ok::<(), format::ParseError>(())
/// ```
///
/// # Panics
///
/// If [`diff`] breaks its contract (a change without its record, a changed record
/// with no differing part).
#[must_use]
pub fn diff_text(a: &Document<'_>, b: &Document<'_>) -> String {
    let d = diff(a, b);
    let mut out = String::new();
    for c in &d.changes {
        let (sign, doc, r) = match c.kind {
            ChangeKind::Added => ('+', b, c.b),
            ChangeKind::Removed => ('-', a, c.a),
            ChangeKind::Changed => ('~', b, c.b),
        };
        assert_ne!(r, NONE, "{sign} change without its record");
        let (k1, k2) = doc.record_key(r);
        out.push(sign);
        out.push(' ');
        out.push_str(doc.record_word(r));
        let words = [k1, k2, name_of(doc, r)];
        for k in words.into_iter().filter(|k| !k.is_empty()) {
            out.push(' ');
            push_text(&mut out, k);
        }
        let parts = if c.kind == ChangeKind::Changed {
            changes(a, b, c)
        } else {
            let rest: Vec<&str> = doc.fields(r).skip(key_len(doc, r)).collect();
            if rest.is_empty() {
                Vec::new()
            } else {
                vec![joined(rest.into_iter())]
            }
        };
        if !parts.is_empty() {
            out.push_str(": ");
            out.push_str(&parts.join(", "));
        }
        out.push('\n');
    }
    assert_eq!(out.is_empty(), d.changes.is_empty(), "one line per change");
    out
}

// ---- private ----

/// What differs in changed record `c`, a text each.
fn changes(a: &Document<'_>, b: &Document<'_>, c: &Change) -> Vec<String> {
    let mut parts = Vec::new();
    if c.parts.contains(Parts::FIELDS) {
        let old = joined(a.fields(c.a).skip(key_len(a, c.a)));
        let new = joined(b.fields(c.b).skip(key_len(b, c.b)));
        parts.push(format!("{old} -> {new}"));
    }
    if c.parts.contains(Parts::ATTRS) {
        for ids in identity::join_attrs(&[a, b], [c.a, c.b, NONE]) {
            let side = |d: &Document<'_>, id: u32| (id != NONE).then(|| joined(d.attr_values(id)));
            let (old, new) = (side(a, ids[0]), side(b, ids[1]));
            if old == new && ids[0] != NONE && a.attr_values(ids[0]).eq(b.attr_values(ids[1])) {
                continue;
            }
            let key = if ids[0] == NONE {
                b.attr_key(ids[1])
            } else {
                a.attr_key(ids[0])
            };
            let none = || "(none)".to_owned();
            let (old, new) = (old.unwrap_or_else(none), new.unwrap_or_else(none));
            parts.push(format!("{key} {old} -> {new}"));
        }
    }
    for (part, name) in [(Parts::VERBATIM, "text"), (Parts::COMMENTS, "comments")] {
        if c.parts.contains(part) {
            parts.push(name.to_owned());
        }
    }
    assert!(!parts.is_empty(), "a changed record differs somewhere");
    parts
}

/// The `name` of record `r`, as an instance has one; "" none.
fn name_of<'d>(doc: &'d Document<'_>, r: u32) -> &'d str {
    let named = doc.attrs(r).find(|&i| doc.attr_key(i) == "name");
    named.and_then(|i| doc.attr_value(i, 0)).unwrap_or("")
}

/// How many of record `r`'s first fields are its key.
fn key_len(doc: &Document<'_>, r: u32) -> usize {
    let (k1, k2) = doc.record_key(r);
    usize::from(!k1.is_empty()) + usize::from(!k2.is_empty())
}

/// `texts` on one line, a space between two; `(none)` for none.
fn joined<'t>(texts: impl Iterator<Item = &'t str>) -> String {
    let mut out = String::new();
    for (i, t) in texts.enumerate() {
        if i > 0 {
            out.push(' ');
        }
        push_text(&mut out, t);
    }
    if out.is_empty() {
        out.push_str("(none)");
    }
    out
}

/// Appends `s` on the line: a control character is a space, an empty text `""`.
fn push_text(out: &mut String, s: &str) {
    if s.is_empty() {
        out.push_str("\"\"");
    }
    out.extend(
        s.chars()
            .map(|c| if c.is_ascii_control() { ' ' } else { c }),
    );
}

#[cfg(test)]
mod tests {
    #[test]
    fn equal_files_have_no_lines_and_a_changed_attr_has_one() {
        let a = b"schemify 1 shcomp\n\nimpl sch schematic\n\ninst m1 dev:nfet\n  at 0 0 R0\n  name M1\n  W 4u\n";
        let b = b"schemify 1 shcomp\n\nimpl sch schematic\n\ninst m1 dev:nfet\n  at 0 0 R0\n  name M1\n  W 6u\n";
        let (da, db) = (
            crate::parse(a).expect("parses"),
            crate::parse(b).expect("parses"),
        );
        assert_eq!(super::diff_text(&da, &da), "");
        let t = super::diff_text(&da, &db);
        assert_eq!(t, "~ inst m1 M1: W 4u -> 6u\n");
    }
}
