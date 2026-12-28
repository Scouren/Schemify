//! Two flat graphs → their joint stable colouring (1-WL colour refinement on
//! the disjoint union), when the two sides' colour multisets agree.
//!
//! Cites: Cardon and Crochemore, "Partitioning a graph in O(|A| log2 |V|)"
//! (TCS 1982), and Berkholz, Bonsall and Grohe, "Tight lower and upper bounds
//! for the complexity of canonical colour refinement" (ESA 2013): a class that
//! splits keeps its colour for its largest part, so a vertex changes colour
//! O(log V) times, and each change updates its neighbours' signatures in O(1)
//! per terminal through a commutative (wrapping-sum) multiset hash.
//!
//! Cost: O((V + T) log V) hash-map operations plus the per-round sort of the
//! dirty vertices, for V devices and nets and T terminals over both sides. The
//! round-by-round refinement in `lib.rs` costs O(T log T) per round and needs
//! one round per stage of an RC ladder: O(N·T log T), quadratic on a ladder.
//!
//! A device's signature is the sum over its terminals of `edge(net colour,
//! terminal index)`, so terminal order stays significant; a net's is the sum
//! over its incident terminals of `edge(device colour, terminal index)`. The
//! stable partition is the one the round-by-round refinement reaches, so the
//! verdict is the same (the differential test in this file checks it).
//!
//! Contents:
//! - crate-only: `type Colours`, `fn stable(fa: &Flat, fb: &Flat) -> Option<Colours>`

use std::collections::HashMap;

use crate::flat::Flat;

/// Final colours `(devices, nets)` of both sides, when they match.
pub(crate) type Colours = [(Vec<u64>, Vec<u64>); 2];

/// One colour class: its members and the signature they share.
#[derive(Default)]
struct Class {
    members: Vec<u32>,
    /// The signature every member had when the class was last homogeneous;
    /// `None` before the first round.
    sum: Option<u64>,
}

/// Both sides as one vertex table: side a's devices, a's nets, b's devices,
/// b's nets. `adj[start[v]..start[v + 1]]` lists `(neighbour, terminal)`.
struct Union {
    start: Vec<u32>,
    adj: Vec<(u32, u32)>,
    /// First vertex of each block: `[a dev, a net, b dev, b net, end]`.
    blocks: [u32; 5],
}

/// Tags that keep a device and a net from ever sharing a starting colour.
const DEVICE_TAG: u64 = 0x6465_7669_6365_0001;

const NET_TAG: u64 = 0x6e65_7400_0000_0002;

/// Runs colour refinement on both graphs jointly and returns each side's
/// final `(device, net)` colours when every colour occurs equally often on
/// both sides; `None` when they differ (the caller then reports where).
pub(crate) fn stable(fa: &Flat, fb: &Flat) -> Option<Colours> {
    let g = union(fa, fb);
    let v_count = g.blocks[4] as usize;
    let mut colour: Vec<u64> = Vec::with_capacity(v_count);
    for f in [fa, fb] {
        colour.extend(f.dev_sig.iter().map(|&s| mix(s ^ DEVICE_TAG)));
        colour.extend(f.net_anchor.iter().map(|&s| mix(s ^ NET_TAG)));
    }
    assert_eq!(colour.len(), v_count);
    let mut sum: Vec<u64> = g
        .start
        .windows(2)
        .map(|w| {
            let edges = &g.adj[w[0] as usize..w[1] as usize];
            edges.iter().fold(0u64, |s, &(u, t)| {
                s.wrapping_add(edge(colour[u as usize], t))
            })
        })
        .collect();
    assert_eq!(sum.len(), v_count);
    let mut classes: HashMap<u64, Class> = HashMap::new();
    let mut pos = vec![0u32; v_count];
    for (v, &c) in colour.iter().enumerate() {
        let class = classes.entry(c).or_default();
        pos[v] = class.members.len() as u32;
        class.members.push(v as u32);
    }

    let mut dirty: Vec<u32> = (0..v_count as u32).collect();
    let mut is_dirty = vec![true; v_count];
    // Moves of one round: (vertex, new colour, its signature at the split).
    let mut moves: Vec<(u32, u64, u64)> = Vec::new();
    // Every round with a move adds a class, and there are at most V classes.
    for round in 0..=v_count {
        if dirty.is_empty() {
            break;
        }
        debug_assert!(round <= v_count, "refinement stabilizes within V rounds");
        dirty.sort_unstable_by_key(|&v| (colour[v as usize], sum[v as usize]));
        moves.clear();
        for run in dirty.chunk_by(|&x, &y| colour[x as usize] == colour[y as usize]) {
            let k = colour[run[0] as usize];
            let class = classes.get_mut(&k).expect("every colour has its class");
            split(class, k, run, &sum, &mut pos, &mut moves);
        }
        for &v in &dirty {
            is_dirty[v as usize] = false;
        }
        dirty.clear();
        for &(v, to, at_split) in &moves {
            let from = colour[v as usize];
            colour[v as usize] = to;
            let class = classes.entry(to).or_default();
            class.sum = Some(at_split);
            pos[v as usize] = class.members.len() as u32;
            class.members.push(v);
            let (lo, hi) = (
                g.start[v as usize] as usize,
                g.start[v as usize + 1] as usize,
            );
            for &(u, t) in &g.adj[lo..hi] {
                let s = &mut sum[u as usize];
                *s = s.wrapping_sub(edge(from, t)).wrapping_add(edge(to, t));
                if !is_dirty[u as usize] {
                    is_dirty[u as usize] = true;
                    dirty.push(u);
                }
            }
        }
    }
    assert!(dirty.is_empty(), "refinement ended with work left");

    let [a_dev, a_net, b_dev, b_net, end] = g.blocks.map(|b| b as usize);
    let same = |x: &[u64], y: &[u64]| {
        let (mut x, mut y) = (x.to_vec(), y.to_vec());
        x.sort_unstable();
        y.sort_unstable();
        x == y
    };
    let equal = same(&colour[a_dev..a_net], &colour[b_dev..b_net])
        && same(&colour[a_net..b_dev], &colour[b_net..end]);
    equal.then(|| {
        [
            (colour[a_dev..a_net].to_vec(), colour[a_net..b_dev].to_vec()),
            (colour[b_dev..b_net].to_vec(), colour[b_net..end].to_vec()),
        ]
    })
}

// ---- private ----

/// Builds the joint adjacency: a device lists its nets in terminal order, a
/// net lists its device terminals in device order.
fn union(fa: &Flat, fb: &Flat) -> Union {
    let (da, na) = (fa.dev_sig.len() as u32, fa.net_name.len() as u32);
    let (db, nb) = (fb.dev_sig.len() as u32, fb.net_name.len() as u32);
    let blocks = [0, da, da + na, da + na + db, da + na + db + nb];
    let v_count = blocks[4] as usize;
    let mut deg = vec![0u32; v_count + 1];
    for (f, dev0, net0) in [(fa, blocks[0], blocks[1]), (fb, blocks[2], blocks[3])] {
        assert_eq!(f.term_start.len(), f.dev_sig.len() + 1);
        for d in 0..f.dev_sig.len() {
            let (lo, hi) = (f.term_start[d] as usize, f.term_start[d + 1] as usize);
            deg[(dev0 + d as u32) as usize + 1] = (hi - lo) as u32;
            for &n in &f.term_net[lo..hi] {
                deg[(net0 + n) as usize + 1] += 1;
            }
        }
    }
    for v in 0..v_count {
        deg[v + 1] += deg[v];
    }
    let start = deg;
    let mut fill: Vec<u32> = start[..v_count].to_vec();
    let mut adj = vec![(0u32, 0u32); start[v_count] as usize];
    for (f, dev0, net0) in [(fa, blocks[0], blocks[1]), (fb, blocks[2], blocks[3])] {
        for d in 0..f.dev_sig.len() {
            let dv = dev0 + d as u32;
            let (lo, hi) = (f.term_start[d] as usize, f.term_start[d + 1] as usize);
            for (t, &n) in f.term_net[lo..hi].iter().enumerate() {
                let nv = net0 + n;
                adj[fill[dv as usize] as usize] = (nv, t as u32);
                fill[dv as usize] += 1;
                adj[fill[nv as usize] as usize] = (dv, t as u32);
                fill[nv as usize] += 1;
            }
        }
    }
    debug_assert!((0..v_count).all(|v| fill[v] == start[v + 1]));
    Union { start, adj, blocks }
}

/// Splits class `k` by signature, given its dirty members `run` (the others
/// all have `class.sum`). The largest part keeps `k` (ties: the smallest
/// signature, so both sides decide alike); every other member is pushed to
/// `moves` with its new colour. Cost: O(run) when the kept part is the clean
/// one, else O(class), which the moved members pay for.
fn split(
    class: &mut Class,
    k: u64,
    run: &[u32],
    sum: &[u64],
    pos: &mut [u32],
    moves: &mut Vec<(u32, u64, u64)>,
) {
    debug_assert!(
        run.windows(2)
            .all(|w| sum[w[0] as usize] <= sum[w[1] as usize])
    );
    assert!(run.len() <= class.members.len());
    // Parts as (signature, size); the clean members join `class.sum`'s part.
    let clean = (class.members.len() - run.len()) as u32;
    let mut parts: Vec<(u64, u32)> = Vec::new();
    for group in run.chunk_by(|&x, &y| sum[x as usize] == sum[y as usize]) {
        parts.push((sum[group[0] as usize], group.len() as u32));
    }
    if let Some(s) = class.sum
        && clean > 0
    {
        match parts.binary_search_by_key(&s, |p| p.0) {
            Ok(i) => parts[i].1 += clean,
            Err(i) => parts.insert(i, (s, clean)),
        }
    }
    let keep = parts
        .iter()
        .copied()
        .max_by(|x, y| x.1.cmp(&y.1).then(y.0.cmp(&x.0)))
        .map(|p| p.0)
        .expect("a class has at least one part");
    let was = class.sum;
    class.sum = Some(keep);
    if parts.len() == 1 {
        return;
    }
    let before = class.members.len();
    if was == Some(keep) {
        // The clean members stay: only dirty members can move.
        for &v in run {
            if sum[v as usize] != keep {
                let at = pos[v as usize] as usize;
                class.members.swap_remove(at);
                if let Some(&w) = class.members.get(at) {
                    pos[w as usize] = at as u32;
                }
                moves.push((v, recolour(k, sum[v as usize]), sum[v as usize]));
            }
        }
    } else {
        let members = std::mem::take(&mut class.members);
        for v in members {
            if sum[v as usize] == keep {
                pos[v as usize] = class.members.len() as u32;
                class.members.push(v);
            } else {
                moves.push((v, recolour(k, sum[v as usize]), sum[v as usize]));
            }
        }
    }
    assert!(class.members.len() < before, "a split moves someone");
    assert!(!class.members.is_empty(), "the largest part stays");
}

/// The colour a member of class `k` with signature `s` moves to.
fn recolour(k: u64, s: u64) -> u64 {
    mix(k ^ mix(s ^ 0x5157_4c00_0000_0003))
}

/// One terminal's share of a signature: the colour at its other end and its
/// terminal index.
fn edge(colour: u64, terminal: u32) -> u64 {
    mix(colour.wrapping_add(
        u64::from(terminal)
            .wrapping_add(1)
            .wrapping_mul(0x9e37_79b9_7f4a_7c15),
    ))
}

/// splitmix64's finalizer: a bijective 64-bit mixer.
fn mix(mut z: u64) -> u64 {
    z = (z ^ (z >> 30)).wrapping_mul(0xbf58_476d_1ce4_e5b9);
    z = (z ^ (z >> 27)).wrapping_mul(0x94d0_49bb_1331_11eb);
    z ^ (z >> 31)
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{flat, parse};

    /// splitmix64 over a seed: replayable random circuits.
    fn rng(state: &mut u64) -> u64 {
        *state = state.wrapping_add(0x9e37_79b9_7f4a_7c15);
        mix(*state)
    }

    /// `devs` random R/C/M devices over `nets` nets (net 0 is ground), as
    /// rows of (kind, nets); devices of one kind share one value.
    fn circuit(seed: u64, devs: usize, nets: u64) -> Vec<(char, Vec<u64>)> {
        let mut s = seed;
        (0..devs)
            .map(|_| {
                let kind = ['r', 'c', 'm'][(rng(&mut s) % 3) as usize];
                let pins = if kind == 'm' { 4 } else { 2 };
                (kind, (0..pins).map(|_| rng(&mut s) % nets).collect())
            })
            .collect()
    }

    /// Netlist text of `rows`, net `n` spelled `{salt}{perm[n]}` (0 stays 0).
    fn text(rows: &[(char, Vec<u64>)], salt: &str, perm: &[u64]) -> String {
        let mut out = String::from("* random\n");
        for (i, (kind, nets)) in rows.iter().enumerate() {
            let names: Vec<String> = nets
                .iter()
                .map(|&n| {
                    if n == 0 {
                        "0".into()
                    } else {
                        format!("{salt}{}", perm[n as usize])
                    }
                })
                .collect();
            let model = if *kind == 'm' { " nch w=1u" } else { " 1k" };
            out.push_str(&format!("{kind}{salt}{i} {}{model}\n", names.join(" ")));
        }
        out
    }

    /// `(joint refinement equal, lockstep rounds equal)` for two texts.
    fn verdicts(a: &str, b: &str) -> (bool, bool) {
        let (na, nb) = (parse::parse(a), parse::parse(b));
        let (fa, fb) = (flat::flatten(&na, &[]), flat::flatten(&nb, &[]));
        let fast = stable(&fa, &fb).is_some();
        let slow = crate::lockstep(&fa, &fb, &mut Vec::new()).is_some();
        (fast, slow)
    }

    /// Differential: the joint refinement and the round-by-round one agree on
    /// renamed copies (equal), one moved terminal and unrelated circuits.
    #[test]
    fn joint_refinement_agrees_with_lockstep_rounds() {
        let mut different = 0;
        for seed in 0..400u64 {
            let devs = 1 + (seed % 23) as usize;
            let nets = 2 + seed % 9;
            let rows = circuit(seed, devs, nets);
            let mut s = seed ^ 0xabcd;
            let mut perm: Vec<u64> = (0..nets).collect();
            for i in (2..nets as usize).rev() {
                perm.swap(i, 1 + (rng(&mut s) % i as u64) as usize);
            }
            let ident: Vec<u64> = (0..nets).collect();
            let a = text(&rows, "a", &ident);
            let (fast, slow) = verdicts(&a, &text(&rows, "b", &perm));
            assert_eq!(fast, slow, "renamed, seed {seed}");
            assert!(fast, "a renamed copy is equal, seed {seed}");
            let mut moved = rows.clone();
            let d = (rng(&mut s) % devs as u64) as usize;
            moved[d].1[0] = (moved[d].1[0] + 1) % nets;
            let (fast, slow) = verdicts(&a, &text(&moved, "b", &perm));
            assert_eq!(fast, slow, "moved, seed {seed}");
            different += usize::from(!fast);
            let other = text(&circuit(seed + 1000, devs, nets), "b", &ident);
            let (fast, slow) = verdicts(&a, &other);
            assert_eq!(fast, slow, "unrelated, seed {seed}");
        }
        assert!(different > 300, "most moves show: {different} of 400");
    }

    /// 1-WL's known blind spot stays the same: two triangles and one hexagon
    /// of identical resistors compare equal under both refinements.
    #[test]
    fn regular_graphs_keep_the_documented_blind_spot() {
        let two = "R1 a b 1\nR2 b c 1\nR3 c a 1\nR4 d e 1\nR5 e f 1\nR6 f d 1\n";
        let hex = "R1 a b 1\nR2 b c 1\nR3 c d 1\nR4 d e 1\nR5 e f 1\nR6 f a 1\n";
        assert_eq!(verdicts(two, hex), (true, true));
    }

    #[test]
    fn empty_graphs_compare_by_device_count() {
        assert_eq!(verdicts("", "* nothing\n"), (true, true));
        assert_eq!(verdicts("R1 a 0 1\n", ""), (false, false));
    }
}
