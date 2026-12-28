//! One device or subckt-call line → an [`Inst`] row: which tokens are
//! nodes, which the model, which values, params and source spec.
//!
//! No spec clause: ngspice's device letters as xschem and CDL write them,
//! plus CDL's `$[model]`, `$SUB=` and `/`; B/E/G control nodes become
//! terminals so they compare by graph position.
//!
//! Contents:
//! - crate-only: `fn instance(name: String, kind: u8, rest: &[String]) -> Inst`

use crate::eval::{parse_number, take_v_nodes};
use crate::parse::Inst;
use crate::tokens::{key_of, lower_outside_dquotes, split_kv};

/// Functions whose argument `N` is followed by `2·N` control nodes
/// (`E1 o 0 and(2) a 0 b 0 …`, `poly(1)`, `pwl(1)`).
const CONTROLLED: [&str; 6] = ["poly", "pwl", "and", "nand", "or", "nor"];

/// Splits one device or subckt-call line (`name` lowercased, its first
/// letter `kind`, the tokens after the name) into nodes, model, values,
/// params and spec, by the device letter's rules.
pub(crate) fn instance(name: String, kind: u8, rest: &[String]) -> Inst {
    assert_eq!(
        name.as_bytes().first(),
        Some(&kind),
        "`kind` is the name's letter"
    );
    assert!(kind.is_ascii_lowercase());
    let mut inst = Inst {
        name,
        kind,
        nodes: Vec::new(),
        model: String::new(),
        values: Vec::new(),
        params: Vec::new(),
        spec: Vec::new(),
        shape: String::new(),
    };
    let lowered: Vec<String> = rest.iter().map(|t| lower_outside_dquotes(t)).collect();

    // Sources and behavioural devices: nodes, then an opaque spec.
    let spec_kind = matches!(
        kind,
        b'v' | b'i' | b'e' | b'g' | b'f' | b'h' | b'b' | b'k' | b'w'
    );
    if spec_kind {
        let mut n = fixed_nodes(kind).unwrap_or(2);
        if matches!(kind, b'e' | b'g') && !is_behavioural(lowered.get(2)) {
            n = 4;
        }
        let n = n.min(lowered.len());
        inst.nodes = lowered[..n].to_vec();
        if kind == b'b' {
            // One expression; words stay apart (`v(f)*isc m=1` is not `iscm=1`).
            inst.spec.push(lowered[n..].join(" "));
        } else {
            for t in &lowered[n..] {
                if t.starts_with(['\'', '{']) || key_of(t).is_some() {
                    inst.spec.push(t.clone()); // expression or k=v: one unit
                } else {
                    let parts =
                        t.split(|c: char| c == '(' || c == ')' || c == ',' || c.is_whitespace());
                    inst.spec
                        .extend(parts.filter(|s| !s.is_empty()).map(str::to_string));
                }
            }
        }
        if matches!(kind, b'b' | b'e' | b'g') {
            control_nodes(&mut inst);
        }
        synonyms(&mut inst);
        return inst;
    }

    if kind == b'a' {
        xspice(&mut inst, &lowered);
        return inst;
    }

    let mut bare: Vec<String> = Vec::new();
    let mut sub: Vec<String> = Vec::new();
    for t in &lowered {
        if t == "/" || t == "params:" {
            continue; // CDL `X1 a b / cell`, HSPICE-style `params:`
        }
        if let Some(model) = t.strip_prefix("$[").and_then(|m| m.strip_suffix(']')) {
            inst.model = model.to_string(); // CDL `$[model]`
            continue;
        }
        match split_kv(t) {
            Some((k, v)) if k == "$sub" => sub.push(v), // CDL substrate is a connection
            Some(kv) => inst.params.push(kv),
            None => bare.push(t.clone()),
        }
    }

    match fixed_nodes(kind) {
        Some(n) => {
            // CDL multi-terminal R/C/D (`C1 a b n3 sub! cvar`, `D1 a b n3 dmod`): bare
            // names before the model, past the fixed two, are terminals too. A single
            // trailing name stays the model (`R1 a b rout`, `D1 a b dmod`).
            let word = |t: &String| parse_number(t).is_none() && !t.starts_with(['\'', '{']);
            let names = bare.iter().skip(n).take_while(|t| word(t)).count();
            let n = if names >= 2 && matches!(kind, b'r' | b'c' | b'd') && inst.model.is_empty() {
                n + names - 1
            } else {
                n
            };
            let n = n.min(bare.len());
            inst.nodes = bare[..n].to_vec();
            for t in &bare[n..] {
                if inst.model.is_empty() && parse_number(t).is_none() && !t.starts_with(['\'', '{'])
                {
                    inst.model = t.clone();
                } else {
                    inst.values.push(t.clone());
                }
            }
        }
        None => {
            let model_at = bare.iter().rposition(|t| parse_number(t).is_none());
            match model_at {
                Some(m) if inst.model.is_empty() => {
                    inst.nodes = bare[..m].to_vec();
                    inst.model = bare[m].clone();
                    inst.values = bare[m + 1..].to_vec();
                }
                _ => inst.nodes = bare,
            }
        }
    }
    inst.nodes.extend(sub);
    synonyms(&mut inst);
    inst
}

// ---- private ----

/// Source spec words that start a part of the spec; any other first word is a bare DC value.
const SOURCE_WORDS: [&str; 12] = [
    "dc", "ac", "pulse", "sin", "sine", "exp", "pwl", "sffm", "am", "distof1", "distof2", "trnoise",
];

/// Rewrites spellings that mean the same device in every dialect we compare to one form, so
/// two writers that pick different ones compare equal (true synonyms only):
/// - D/Q/J/Z `area=<v>` with no positional value → the positional area (`D1 a b dm 2`);
/// - V/I spec starting with a bare value → `dc <value>` (`V1 a 0 1.8` = `V1 a 0 dc 1.8`);
/// - V/I `sine(…)` (LTspice) → `sin(…)`;
/// - T `zo=` (LTspice's spelling) → `z0=`.
fn synonyms(inst: &mut Inst) {
    let (values, params) = (inst.values.len(), inst.params.len());
    match inst.kind {
        b'd' | b'q' | b'j' | b'z' if inst.values.is_empty() => {
            if let Some(k) = inst.params.iter().position(|(key, _)| key == "area") {
                let (_, v) = inst.params.remove(k);
                inst.values.push(v);
            }
        }
        b'v' | b'i' => {
            for t in &mut inst.spec {
                if t == "sine" {
                    *t = "sin".to_string();
                }
            }
            let bare = inst.spec.first().is_some_and(|t| {
                key_of(t).is_none() && !SOURCE_WORDS.contains(&t.as_str())
            });
            if bare {
                inst.spec.insert(0, "dc".to_string());
            }
        }
        b't' => {
            for (key, _) in &mut inst.params {
                if key == "zo" {
                    *key = "z0".to_string();
                }
            }
        }
        _ => {}
    }
    // A rewrite moves a value between two places; it never adds or drops one.
    assert_eq!(inst.values.len() + inst.params.len(), values + params);
}

/// Node counts by device letter; `None` means "nodes are the bare tokens
/// before the model name, which is the last non-numeric bare token".
fn fixed_nodes(kind: u8) -> Option<usize> {
    assert!(
        kind.is_ascii_lowercase(),
        "letters are folded before lookup"
    );
    match kind {
        b'r' | b'c' | b'l' | b'd' | b'v' | b'i' | b'f' | b'h' | b'b' | b'w' => Some(2),
        b's' | b't' => Some(4),
        b'k' => Some(0),
        _ => None,
    }
}

fn is_behavioural(third: Option<&String>) -> bool {
    let Some(t) = third else { return true };
    assert!(!t.is_empty(), "tokens are never empty");
    let call = |f: &&str| t.strip_prefix(f).is_some_and(|r| r.starts_with('('));
    key_of(t).is_some()
        || t == "vcr"
        || CONTROLLED.iter().any(call)
        || ["value", "vol", "cur", "table", "laplace", "freq", "{"]
            .iter()
            .any(|p| t.starts_with(p))
}

/// Moves the control nodes of a B/E/G source out of its spec into its
/// terminals, leaving `#` in their place: the `2·N` nodes after one of
/// [`CONTROLLED`]`(N)`, and the arguments of every `v(…)` in an expression.
/// They are connections, so they compare by graph position like every other
/// terminal instead of by net name.
fn control_nodes(inst: &mut Inst) {
    let (spec_len, nodes_before) = (inst.spec.len(), inst.nodes.len());
    let mut k = 0;
    while k < inst.spec.len() {
        let dims = CONTROLLED
            .contains(&inst.spec[k].as_str())
            .then(|| inst.spec.get(k + 1)?.parse::<usize>().ok())
            .flatten();
        if let Some(n) = dims {
            let end = (k + 2 + 2 * n).min(inst.spec.len());
            for t in &mut inst.spec[k + 2..end] {
                inst.nodes.push(std::mem::replace(t, "#".to_string()));
            }
            k = end;
            continue;
        }
        let t = std::mem::take(&mut inst.spec[k]);
        inst.spec[k] = take_v_nodes(&t, &mut inst.nodes);
        k += 1;
    }
    // Nodes move out of the spec in place: its length stays, the terminals grow.
    assert_eq!(inst.spec.len(), spec_len);
    assert!(inst.nodes.len() >= nodes_before);
}

/// `A1 [a b] %v c model k=v`: brackets and `%` modifiers become the shape,
/// the last bare token is the model.
fn xspice(inst: &mut Inst, lowered: &[String]) {
    let mut toks: Vec<String> = Vec::new();
    for t in lowered {
        if let Some(kv) = split_kv(t) {
            inst.params.push(kv);
            continue;
        }
        let mut cur = String::new();
        for c in t.chars() {
            if c == '[' || c == ']' {
                if !cur.is_empty() {
                    toks.push(std::mem::take(&mut cur));
                }
                toks.push(c.to_string());
            } else {
                cur.push(c);
            }
        }
        if !cur.is_empty() {
            toks.push(cur);
        }
    }
    let Some(model_at) = toks
        .iter()
        .rposition(|t| t != "[" && t != "]" && !t.starts_with('%'))
    else {
        inst.shape = toks.concat();
        assert!(inst.model.is_empty());
        assert!(inst.nodes.is_empty(), "no token named a node");
        return;
    };
    inst.model = toks[model_at].clone();
    assert!(!inst.model.is_empty(), "bracket tokens are never the model");
    for t in &toks[..model_at] {
        if t == "[" || t == "]" || t.starts_with('%') {
            inst.shape.push_str(t);
        } else {
            inst.shape.push('n');
            inst.nodes.push(t.clone());
        }
    }
    inst.values = toks[model_at + 1..].to_vec();
    assert!(inst.nodes.len() < toks.len());
}
