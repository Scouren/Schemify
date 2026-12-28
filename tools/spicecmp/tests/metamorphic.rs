//! Metamorphic and robustness tests for `compare`.
//!
//! Circuits are generated from a seed (replayable: proptest prints it), then
//! rendered twice. Renderings that differ only in line order, subckt order,
//! instance names, internal net names, subckt names, number spelling and
//! letter case must compare equal; one moved connection or one changed value
//! must compare different.

mod common;

use common::{PLAIN, Rng, Style, gen_ckt, mutate_connection, mutate_value, render};
use proptest::prelude::*;
use schemify_spicecmp::{Options, Section, compare};

proptest! {
    #[test]
    fn spelling_changes_compare_equal(seed in any::<u64>(), style_seed in any::<u64>(), numbers in 0usize..6, upper in any::<bool>()) {
        let ckt = gen_ckt(seed);
        let a = render(&ckt, PLAIN);
        let b = render(&ckt, Style { seed: style_seed, rename: true, shuffle: true, upper, numbers });
        let report = compare(&a, &b, &Options::default());
        prop_assert!(report.is_equal(), "{report}\n--- a\n{a}\n--- b\n{b}");
    }

    #[test]
    fn one_moved_connection_compares_different(seed in any::<u64>(), pick in any::<u64>(), style_seed in any::<u64>()) {
        let ckt = gen_ckt(seed);
        let mut mutated = ckt.clone();
        prop_assume!(mutate_connection(&mut mutated, pick));
        let a = render(&ckt, PLAIN);
        let b = render(&mutated, Style { seed: style_seed, rename: true, shuffle: true, upper: false, numbers: 1 });
        let report = compare(&a, &b, &Options::default());
        prop_assert!(!report.is_equal(), "--- a\n{a}\n--- b\n{b}");
        prop_assert!(report.diffs.iter().all(|d| d.section == Section::Connectivity), "{report}");
    }

    #[test]
    fn one_changed_value_compares_different(seed in any::<u64>(), pick in any::<u64>(), style_seed in any::<u64>()) {
        let ckt = gen_ckt(seed);
        let mut mutated = ckt.clone();
        prop_assume!(mutate_value(&mut mutated, pick));
        let a = render(&ckt, PLAIN);
        let b = render(&mutated, Style { seed: style_seed, rename: true, shuffle: true, upper: false, numbers: 0 });
        let report = compare(&a, &b, &Options::default());
        prop_assert!(!report.is_equal(), "--- a\n{a}\n--- b\n{b}");
    }

    /// Fuzz-ish: arbitrary text never panics, and comparison is reflexive and symmetric.
    #[test]
    fn arbitrary_text_is_reflexive_and_symmetric(a in ".{0,300}", b in ".{0,300}") {
        prop_assert!(compare(&a, &a, &Options::default()).is_equal());
        let ab = compare(&a, &b, &Options::default()).is_equal();
        let ba = compare(&b, &a, &Options::default()).is_equal();
        prop_assert_eq!(ab, ba);
    }

    /// Same, over lines built from SPICE fragments so the parser's deeper
    /// paths (subckt nesting, continuations, quotes, blocks) are reached.
    #[test]
    fn spice_shaped_text_is_reflexive_and_symmetric(
        a in prop::collection::vec(fragment_line(), 0..40),
        b in prop::collection::vec(fragment_line(), 0..40),
    ) {
        let (a, b) = (a.join("\n"), b.join("\n"));
        prop_assert!(compare(&a, &a, &Options::default()).is_equal(), "{a}");
        let ab = compare(&a, &b, &Options::default()).is_equal();
        let ba = compare(&b, &a, &Options::default()).is_equal();
        prop_assert_eq!(ab, ba);
    }
}

fn fragment_line() -> impl Strategy<Value = String> {
    let frag = prop::sample::select(vec![
        ".subckt", ".ends", ".param", ".include", ".lib", ".model", ".control", ".endc", ".end",
        ".global", "+", "*", "X1", "Xa", "M1", "R1", "C2", "V1", "E1", "B1", "A1", "Q1", "D1",
        "K1", "s1", "inv", "a", "b", "0", "gnd", "vdd!", "w=1u", "l = 2", "=", "'", "\"", "{", "}",
        "(", ")", "[", "]", "1k", "2meg", "-1e-3", "w*2", "$", ";", "/", "params:", "$SUB=x",
        "$[m]", "pulse(0", "1)", "é", "\t",
    ]);
    prop::collection::vec(frag, 0..10).prop_map(|v| v.join(" "))
}

/// Real-data metamorphic check over the xschem goldens: shuffling statements
/// and subckt order never changes the verdict. `SCHEMIFY_GOLDEN` names the goldens directory
/// that the interop plugin's corpus scripts write (github.com/OpenFAT/Interoperate,
/// `tests/corpus/golden.sh`: `tests/corpus/.cache/golden`).
#[test]
#[ignore = "needs SCHEMIFY_GOLDEN (Interoperate: corpus/fetch.sh && corpus/golden.sh)"]
fn goldens_survive_shuffling() {
    let dir =
        std::path::PathBuf::from(std::env::var_os("SCHEMIFY_GOLDEN").expect("SCHEMIFY_GOLDEN set"));
    let mut checked = 0;
    for entry in std::fs::read_dir(&dir).expect("golden dir exists") {
        let path = entry.expect("dir entry").path();
        let ext = path.extension().and_then(|e| e.to_str());
        if !matches!(ext, Some("spice" | "cdl")) {
            continue;
        }
        let text = std::fs::read_to_string(&path).expect("utf-8 golden");
        for seed in 0..3 {
            let shuffled = shuffle_statements(&text, seed);
            let r = compare(&text, &shuffled, &Options::default());
            assert!(r.is_equal(), "{}: seed {seed}\n{r}", path.display());
        }
        // Negative space: dropping one device line is always noticed.
        if let Some(dropped) = drop_first_device(&text) {
            let r = compare(&text, &dropped, &Options::default());
            assert!(
                !r.is_equal(),
                "{}: dropped device not detected",
                path.display()
            );
        }
        checked += 1;
    }
    assert!(checked > 0, "no goldens in {}", dir.display());
}

/// Removes the first device statement (and its `+` lines) outside `.control`.
fn drop_first_device(text: &str) -> Option<String> {
    let lines: Vec<&str> = text.lines().collect();
    let mut in_control = false;
    for (i, line) in lines.iter().enumerate() {
        let t = line.trim_start();
        let head = t
            .split_whitespace()
            .next()
            .unwrap_or("")
            .to_ascii_lowercase();
        in_control = (in_control || head == ".control") && head != ".endc";
        if head == ".end" {
            return None;
        }
        if in_control || !t.starts_with(|c: char| c.is_ascii_alphabetic()) {
            continue;
        }
        let end = i
            + 1
            + lines[i + 1..]
                .iter()
                .take_while(|l| l.trim_start().starts_with('+'))
                .count();
        let kept: Vec<&str> = lines[..i].iter().chain(&lines[end..]).copied().collect();
        return Some(kept.join("\n"));
    }
    None
}

/// Test-only statement shuffler: groups continuation lines, keeps
/// `.control` blocks whole, shuffles top-level items and every subckt body.
/// Comments and everything after `.end` are dropped.
fn shuffle_statements(text: &str, seed: u64) -> String {
    let mut stmts: Vec<String> = Vec::new();
    let mut in_control = false;
    for line in text.lines() {
        let t = line.trim_start();
        let head = t
            .split_whitespace()
            .next()
            .unwrap_or("")
            .to_ascii_lowercase();
        if !in_control && head == ".end" {
            break;
        }
        in_control = (in_control || head == ".control") && head != ".endc";
        if t.is_empty() || (t.starts_with('*') && !in_control) {
            continue;
        }
        match stmts.last_mut() {
            Some(last) if t.starts_with('+') && !in_control => {
                last.push('\n');
                last.push_str(line);
            }
            _ => stmts.push(line.to_string()),
        }
    }
    let mut rng = Rng(seed);
    let mut i = 0;
    let items = group(&stmts, &mut i, &mut rng);
    let mut out = String::from("* shuffled\n");
    for s in items {
        out.push_str(&s);
        out.push('\n');
    }
    out.push_str(".end\n");
    out
}

/// Items from `stmts[*i..]` up to (not including) a closing `.ends`, shuffled.
fn group(stmts: &[String], i: &mut usize, rng: &mut Rng) -> Vec<String> {
    let head = |s: &str| {
        s.split_whitespace()
            .next()
            .unwrap_or("")
            .to_ascii_lowercase()
    };
    let mut items = Vec::new();
    let mut unterminated = None; // swallows the rest of the file: stays last
    while *i < stmts.len() {
        let h = head(&stmts[*i]);
        if h == ".ends" {
            break;
        }
        let start = *i;
        *i += 1;
        match h.as_str() {
            ".control" => {
                while *i < stmts.len() && head(&stmts[*i - 1]) != ".endc" {
                    *i += 1;
                }
                let block = stmts[start..*i].join("\n");
                if head(&stmts[*i - 1]) == ".endc" {
                    items.push(block);
                } else {
                    unterminated = Some(block);
                }
            }
            ".subckt" => {
                let mut block = vec![stmts[start].clone()];
                block.extend(group(stmts, i, rng));
                if *i < stmts.len() {
                    block.push(stmts[*i].clone()); // .ends
                    *i += 1;
                }
                items.push(block.join("\n"));
            }
            _ => items.push(stmts[start].clone()),
        }
    }
    rng.shuffle(&mut items);
    items.extend(unterminated);
    items
}
