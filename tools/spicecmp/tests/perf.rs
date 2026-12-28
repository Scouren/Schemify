//! Pathological inputs for `compare`'s three superlinear spots, timed (nightly tier):
//! a long RC ladder (colour refinement: one round per stage), a reversed `.param`
//! dependency chain (fixpoint evaluation) and a wide free-name `bind_free` pair.
//!
//! The verdicts are checked in every build; the timings print only under
//! `cargo test -p schemify-spicecmp --release --test perf -- --ignored --nocapture`.

use std::fmt::Write as _;
use std::time::Instant;

use schemify_spicecmp::{Options, compare};

/// An `n`-stage RC ladder, its instance and internal net names salted by `salt`
/// and its lines reversed when `reverse`: equal for every salt and order.
fn ladder(n: usize, salt: &str, reverse: bool) -> String {
    let mut lines: Vec<String> = Vec::with_capacity(2 * n);
    for i in 0..n {
        let a = if i == 0 {
            "in".to_string()
        } else {
            format!("{salt}n{i}")
        };
        let b = format!("{salt}n{}", i + 1);
        lines.push(format!("R{salt}{i} {a} {b} 1k"));
        lines.push(format!("C{salt}{i} {b} 0 1p"));
    }
    if reverse {
        lines.reverse();
    }
    let mut text = String::from("* ladder\n.global in\n");
    for l in lines {
        writeln!(text, "{l}").expect("String writes never fail");
    }
    text
}

/// `.param p0='p1+1' p1='p2+1' … p{n-1}=1`: every pass of an in-order fixpoint
/// resolves one parameter, the last one first.
fn reversed_chain(n: usize) -> String {
    let mut text = String::from("* chain\n.param");
    for i in 0..n - 1 {
        write!(text, " p{i}='p{}+1'", i + 1).expect("String writes never fail");
    }
    writeln!(text, " p{}=1\nR1 a 0 'p0'", n - 1).expect("String writes never fail");
    text
}

/// `n` resistors whose values are free names in `a` and numbers in `b`.
fn free_names(n: usize) -> (String, String) {
    let (mut a, mut b) = (String::from("* a\n"), String::from("* b\n"));
    for i in 0..n {
        writeln!(a, "R{i} n{i} 0 'w{i}'").expect("String writes never fail");
        writeln!(b, "R{i} n{i} 0 {}", i + 1).expect("String writes never fail");
    }
    (a, b)
}

#[test]
fn ladder_compares_equal_under_renaming_and_reordering() {
    let r = compare(
        &ladder(300, "a", false),
        &ladder(300, "b", true),
        &Options::default(),
    );
    assert!(r.is_equal(), "{r}");
    assert_eq!(r.devices, [600, 600]);
    // One stage's capacitor moved one node down the ladder: a wiring difference.
    let moved = ladder(300, "b", false).replace("Cb150 bn151 0", "Cb150 bn152 0");
    assert!(!compare(&ladder(300, "a", false), &moved, &Options::default()).is_equal());
}

#[test]
fn reversed_chain_evaluates_every_parameter() {
    let text = reversed_chain(200);
    let r = compare(
        &text,
        &text.replace("R1 a 0 'p0'", "R1 a 0 200"),
        &Options::default(),
    );
    assert!(r.is_equal(), "{r}");
    let wrong = text.replace("R1 a 0 'p0'", "R1 a 0 199");
    assert!(!compare(&text, &wrong, &Options::default()).is_equal());
}

#[test]
fn free_names_bind_one_value_each() {
    let (a, b) = free_names(200);
    let opts = Options {
        bind_free: true,
        ..Options::default()
    };
    let r = compare(&a, &b, &opts);
    assert!(r.is_equal(), "{r}");
    assert_eq!(r.bindings.len(), 200);
    assert!(!compare(&a, &b, &Options::default()).is_equal());
}

#[test]
#[ignore = "timing: run with --release -- --ignored --nocapture"]
fn perf_pathological_inputs() {
    let opts = Options::default();
    for n in [1_000, 4_000, 16_000] {
        let (a, b) = (ladder(n, "a", false), ladder(n, "b", true));
        let t = Instant::now();
        let r = compare(&a, &b, &opts);
        let ms = t.elapsed().as_secs_f64() * 1e3;
        assert!(r.is_equal());
        println!("PERF spicecmp.ladder_{n}_ms {ms:.1}");
    }
    for n in [250, 1_000, 4_000] {
        let a = reversed_chain(n);
        let b = a.replace("R1 a 0 'p0'", &format!("R1 a 0 {n}"));
        let t = Instant::now();
        let r = compare(&a, &b, &opts);
        let ms = t.elapsed().as_secs_f64() * 1e3;
        assert!(r.is_equal(), "{r}");
        println!("PERF spicecmp.param_chain_{n}_ms {ms:.1}");
    }
    let bind = Options {
        bind_free: true,
        ..Options::default()
    };
    for n in [1_000, 10_000] {
        let (a, b) = free_names(n);
        let t = Instant::now();
        let r = compare(&a, &b, &bind);
        let ms = t.elapsed().as_secs_f64() * 1e3;
        assert!(r.is_equal());
        println!("PERF spicecmp.bind_free_{n}_ms {ms:.1}");
    }
}
