//! SPICE/CDL text → statement tables (no evaluation, no flattening).
//!
//! Rules (the practical subset ngspice and xschem/CDL output use):
//! - `*` lines are comments; inline comments start at `;` or at a `$` with
//!   whitespace on both sides (CDL `$SUB=`/`$[model]` are not comments).
//! - `+` lines continue the previous statement; comments may sit in between.
//! - `.control` … `.endc` is kept as opaque text (blank and `*` lines
//!   dropped, whitespace collapsed); `.end` stops parsing.
//! - Case is folded everywhere except inside `"…"` strings, `.include`/`.lib`
//!   paths and control text.
//! - The first line is *not* a title: xschem and Schemify both start with a comment.
//!
//! The `interop` plugin has its own SPICE scanner (model cards, `.lib` sections,
//! `.if`); this one stays separate on purpose: an oracle that shared the
//! tokenizer of the code under test would agree with that code's bugs.
//!
//! Tokens come from `tokens`, device lines from `inst`.
//!
//! Contents:
//! - crate-only: `struct Netlist`, `struct Subckt`, `struct Body`, `struct Model`,
//!   `struct Inst`, `fn parse(text: &str) -> Netlist`

use crate::inst::instance;
use crate::tokens::{
    first_word_lower, lower_outside_dquotes, split_kv, strip_inline_comment, tokenize,
};

/// Statement tables of one netlist. Bodies own their instances; subckts are
/// referenced by name (resolution happens in `flat`).
#[derive(Default)]
pub(crate) struct Netlist {
    pub subckts: Vec<Subckt>,
    pub top: Body,
    /// `include <path>` / `lib <path> <section>`, paths case-preserved.
    pub includes: Vec<String>,
    pub models: Vec<Model>,
    /// Other dot-cards and unclassifiable lines, normalized text.
    pub directives: Vec<String>,
    /// One entry per `.control` block: trimmed lines joined by `\n`.
    pub controls: Vec<String>,
    pub globals: Vec<String>,
    pub warnings: Vec<String>,
    /// `.save` vectors as `(enclosing subckt or "", vector)`, whitespace
    /// removed, one per vector (ngspice saves the union of all `.save` lines).
    pub saves: Vec<(String, String)>,
}

/// One `.subckt` definition: name and ports lowercased, its `params:`
/// defaults as written (`flat` evaluates them per call, after the overrides).
pub(crate) struct Subckt {
    pub name: String,
    pub ports: Vec<String>,
    pub defaults: Vec<(String, String)>,
    pub body: Body,
}

/// One scope's statements: its `.param` pairs in line order (siblings may
/// name each other in any order) and its device and call lines.
#[derive(Default)]
pub(crate) struct Body {
    pub params: Vec<(String, String)>,
    pub insts: Vec<Inst>,
}

/// One `.model` card as written, lowercased outside `"…"` strings;
/// `flat` evaluates its values against the top-level `.param`s.
pub(crate) struct Model {
    /// Enclosing subckt name, empty at top level.
    pub scope: String,
    pub name: String,
    pub kind: String,
    pub values: Vec<String>,
    pub params: Vec<(String, String)>,
}

/// One device or subckt call line.
pub(crate) struct Inst {
    pub name: String,
    /// Lowercase first letter of `name`.
    pub kind: u8,
    pub nodes: Vec<String>,
    /// Model or subckt name; empty for value-only devices (`R1 a b 1k`).
    pub model: String,
    /// Positional, non-node tokens after the model (`area`, `R` value).
    pub values: Vec<String>,
    pub params: Vec<(String, String)>,
    /// Source/behavioural spec tokens (V I E G F H B K W); evaluated in `flat`.
    pub spec: Vec<String>,
    /// XSPICE port grouping (`[n][nn]`), empty for other kinds.
    pub shape: String,
}

/// Parses `text`; never fails: lines it cannot classify become directives
/// plus a warning, so nothing is silently dropped.
pub(crate) fn parse(text: &str) -> Netlist {
    let mut nl = Netlist::default();
    let mut open: Vec<usize> = Vec::new(); // stack of subckts being defined
    let mut control: Option<Vec<String>> = None;
    let mut pending: Option<(usize, String)> = None;

    for (index, raw) in text.lines().enumerate() {
        let line_no = index + 1;
        let line = raw.trim();
        if let Some(block) = control.as_mut() {
            let word = first_word_lower(line);
            if word == ".endc" {
                nl.controls.push(block.join("\n"));
                control = None;
            } else if word == ".end" {
                break; // `.end` ends the netlist even inside an open block
            } else if !line.is_empty() && !line.starts_with('*') {
                block.push(line.split_whitespace().collect::<Vec<_>>().join(" "));
            }
            continue;
        }
        if line.is_empty() || line.starts_with('*') {
            continue;
        }
        if let Some(rest) = line.strip_prefix('+') {
            match pending.as_mut() {
                Some((_, text)) => {
                    text.push(' ');
                    text.push_str(strip_inline_comment(rest));
                }
                None => nl
                    .warnings
                    .push(format!("line {line_no}: continuation without a statement")),
            }
            continue;
        }
        if let Some((n, text)) = pending.take() {
            statement(&mut nl, &mut open, n, &text);
        }
        match first_word_lower(line).as_str() {
            ".control" => control = Some(Vec::new()),
            ".end" => break,
            _ => pending = Some((line_no, strip_inline_comment(line).to_string())),
        }
    }
    if let Some((n, text)) = pending.take() {
        statement(&mut nl, &mut open, n, &text);
    }
    if let Some(block) = control {
        nl.warnings.push("unterminated .control block".to_string());
        nl.controls.push(block.join("\n"));
    }
    if !open.is_empty() {
        nl.warnings
            .push(format!("{} unterminated .subckt", open.len()));
    }
    // The open stack names subckts that exist, each at most once.
    assert!(open.len() <= nl.subckts.len());
    assert!(open.iter().all(|&i| i < nl.subckts.len()));
    nl
}

// ---- private ----

fn body_mut<'a>(nl: &'a mut Netlist, open: &[usize]) -> &'a mut Body {
    assert!(open.len() <= nl.subckts.len());
    match open.last() {
        Some(&i) => &mut nl.subckts[i].body,
        None => &mut nl.top,
    }
}

fn scope_name(nl: &Netlist, open: &[usize]) -> String {
    assert!(open.len() <= nl.subckts.len());
    open.last()
        .map(|&i| nl.subckts[i].name.clone())
        .unwrap_or_default()
}

fn statement(nl: &mut Netlist, open: &mut Vec<usize>, line_no: usize, text: &str) {
    let tokens = tokenize(text, false);
    let Some(first) = tokens.first() else { return };
    let head = first.to_ascii_lowercase();
    assert!(!head.is_empty(), "`tokenize` never yields an empty token");
    if head.starts_with('.') {
        dot_card(nl, open, line_no, &head, text, &tokens);
        return;
    }
    let kind = head.as_bytes()[0];
    if !kind.is_ascii_alphabetic() {
        nl.warnings.push(format!(
            "line {line_no}: unrecognized line kept as text: {text}"
        ));
        let scope = scope_name(nl, open);
        nl.directives.push(format!(
            "{scope}? {}",
            lower_outside_dquotes(&tokens.join(" "))
        ));
        return;
    }
    let inst = instance(head, kind, &tokens[1..]);
    assert_eq!(inst.kind, kind);
    body_mut(nl, open).insts.push(inst);
}

/// A token a card cannot place: warned about and kept as a directive so it
/// still takes part in the comparison.
fn stray_token(nl: &mut Netlist, line_no: usize, scope: &str, card: &str, t: &str) {
    assert!(card.starts_with('.'));
    let before = nl.directives.len();
    nl.warnings
        .push(format!("line {line_no}: stray token {t} in {card}"));
    nl.directives.push(format!(
        "{scope}: stray {card} {}",
        lower_outside_dquotes(t)
    ));
    assert_eq!(
        nl.directives.len(),
        before + 1,
        "nothing is silently dropped"
    );
}

fn dot_card(
    nl: &mut Netlist,
    open: &mut Vec<usize>,
    line_no: usize,
    head: &str,
    text: &str,
    tokens: &[String],
) {
    assert!(
        head.starts_with('.'),
        "`statement` routes only dot-cards here"
    );
    assert_eq!(
        tokens.first().map(|t| t.to_ascii_lowercase()).as_deref(),
        Some(head)
    );
    match head {
        ".subckt" => {
            let Some(name) = tokens.get(1) else {
                nl.warnings
                    .push(format!("line {line_no}: .subckt without a name"));
                return;
            };
            let mut ports = Vec::new();
            let mut defaults = Vec::new();
            let mut stray = Vec::new();
            for t in &tokens[2..] {
                if t.eq_ignore_ascii_case("params:") {
                    continue;
                }
                match split_kv(t) {
                    Some(kv) => defaults.push(kv),
                    None if defaults.is_empty() => ports.push(t.to_ascii_lowercase()),
                    None => stray.push(t),
                }
            }
            let name = name.to_ascii_lowercase();
            // ngspice 45 ignores a bare word after the parameters (`delay=200 ps` keeps
            // `delay=200`), so it is no difference: warned about, not compared.
            for t in stray {
                nl.warnings.push(format!(
                    "line {line_no}: stray token {t} in .subckt {name} (ignored, as ngspice does)"
                ));
            }
            nl.subckts.push(Subckt {
                name,
                ports,
                defaults,
                body: Body::default(),
            });
            open.push(nl.subckts.len() - 1);
        }
        ".ends" => {
            if open.pop().is_none() {
                nl.warnings
                    .push(format!("line {line_no}: .ends without .subckt"));
            }
        }
        ".param" | ".params" => {
            for t in &tokens[1..] {
                match split_kv(t) {
                    Some(kv) => body_mut(nl, open).params.push(kv),
                    None => stray_token(nl, line_no, &scope_name(nl, open), ".param", t),
                }
            }
        }
        ".global" => nl
            .globals
            .extend(tokens[1..].iter().map(|t| t.to_ascii_lowercase())),
        ".include" | ".inc" => {
            let rest = text
                .trim()
                .split_once(char::is_whitespace)
                .map_or("", |(_, r)| r);
            let path = rest.trim().trim_matches(['"', '\'']);
            nl.includes.push(format!("include {path}"));
        }
        ".lib" if tokens.len() >= 3 => {
            let path = tokens[1].trim_matches(['"', '\'']);
            let section = tokens[2..].join(" ").to_ascii_lowercase();
            nl.includes.push(format!("lib {path} {section}"));
        }
        ".model" => {
            let toks = tokenize(text, true);
            if toks.len() < 3 {
                nl.warnings
                    .push(format!("line {line_no}: short .model card"));
            }
            let mut model = Model {
                scope: scope_name(nl, open),
                name: toks
                    .get(1)
                    .map(|t| t.to_ascii_lowercase())
                    .unwrap_or_default(),
                kind: toks
                    .get(2)
                    .map(|t| t.to_ascii_lowercase())
                    .unwrap_or_default(),
                values: Vec::new(),
                params: Vec::new(),
            };
            for t in toks.iter().skip(3) {
                match split_kv(t) {
                    Some(kv) => model.params.push(kv),
                    None => model.values.push(lower_outside_dquotes(t)),
                }
            }
            nl.models.push(model);
        }
        ".save" => {
            // Spacing inside `v( x )` is not significant; the set semantics and
            // net/device resolution are applied in `compare`.
            let scope = scope_name(nl, open);
            for t in &tokens[1..] {
                let v: String = lower_outside_dquotes(t)
                    .chars()
                    .filter(|c| !c.is_whitespace())
                    .collect();
                nl.saves.push((scope.clone(), v));
            }
        }
        _ => {
            let scope = scope_name(nl, open);
            let text = lower_outside_dquotes(&tokens.join(" "));
            nl.directives.push(if scope.is_empty() {
                text
            } else {
                format!("{scope}: {text}")
            });
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn instance_kinds_split_nodes_from_model() {
        let nl = parse(
            "* c\nXM1 d g s b sky130_fd_pr__nfet_01v8 L=0.15 W=1\n+ nf=1\nR1 a b 10 m=1\nQ1 c b e s npn 2\n\
             E1 o 0 i 0 2\nE2 o 0 vol='v(a)*2'\nA1 [ clk ] [q0 q1] counter\nXI0 a y / inv\n\
             RR1 a b 123 $SUB=sub! $[rppd] w=1u\n",
        );
        let i = &nl.top.insts;
        assert_eq!(
            (i[0].nodes.len(), i[0].model.as_str(), i[0].params.len()),
            (4, "sky130_fd_pr__nfet_01v8", 3)
        );
        assert_eq!(
            (
                i[1].nodes.len(),
                i[1].model.as_str(),
                i[1].values.as_slice()
            ),
            (2, "", &["10".to_string()][..])
        );
        assert_eq!((i[2].nodes.len(), i[2].model.as_str()), (4, "npn"));
        assert_eq!(i[3].nodes.len(), 4);
        // `v(a)` in a behavioural expression is a third terminal.
        assert_eq!(
            (i[4].nodes.as_slice(), i[4].spec.as_slice()),
            (
                &["o".to_string(), "0".into(), "a".into()][..],
                &["vol='v(#)*2'".to_string()][..]
            )
        );
        assert_eq!(
            (
                i[5].nodes.as_slice(),
                i[5].shape.as_str(),
                i[5].model.as_str()
            ),
            (
                &["clk".to_string(), "q0".into(), "q1".into()][..],
                "[n][nn]",
                "counter"
            )
        );
        assert_eq!((i[6].nodes.len(), i[6].model.as_str()), (2, "inv"));
        assert_eq!(
            (i[7].nodes.as_slice(), i[7].model.as_str()),
            (&["a".to_string(), "b".into(), "sub!".into()][..], "rppd")
        );
        assert!(nl.warnings.is_empty(), "{:?}", nl.warnings);
    }

    #[test]
    fn blocks_includes_and_end() {
        let nl = parse(
            ".subckt inv a y vdd params: w=1\nM1 y a vdd vdd p w=w\n.ends\n.include /A/B.lib\n.lib \"/X/Y.lib\" TT\n\
             .control\n  save   all\nrun\n.endc\n.end\nR9 x y 1\n",
        );
        assert_eq!(nl.subckts.len(), 1);
        assert_eq!(nl.subckts[0].ports, ["a", "y", "vdd"]);
        assert_eq!(nl.subckts[0].defaults, [("w".to_string(), "1".to_string())]);
        assert_eq!(nl.includes, ["include /A/B.lib", "lib /X/Y.lib tt"]);
        assert_eq!(nl.controls, ["save all\nrun"]);
        assert!(nl.top.insts.is_empty(), "nothing after .end");
    }
}
