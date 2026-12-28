//! The random-circuit generator behind the metamorphic tests: a seed → a
//! hierarchical circuit, rendered as SPICE text in any spelling, and the two
//! mutations that must change the verdict.
//!
//! Contents:
//! - `struct Rng` (`Rng::next`, `Rng::below`, `Rng::shuffle`, `Rng::perm`), `enum Kind`,
//!   `struct Dev`, `struct Cell`, `struct Ckt`, `struct Style`, `const PLAIN`
//! - `fn arity`, `fn gen_devs`, `fn gen_ckt(seed: u64) -> Ckt`,
//!   `fn render(ckt: &Ckt, style: Style) -> String`, `fn dev_lines`,
//!   `fn mutate_connection(ckt: &mut Ckt, pick: u64) -> bool`,
//!   `fn mutate_value(ckt: &mut Ckt, pick: u64) -> bool`

/// splitmix64: tiny deterministic PRNG so a failing seed replays exactly.
pub struct Rng(pub u64);

impl Rng {
    pub fn next(&mut self) -> u64 {
        self.0 = self.0.wrapping_add(0x9e37_79b9_7f4a_7c15);
        let mut z = self.0;
        z = (z ^ (z >> 30)).wrapping_mul(0xbf58_476d_1ce4_e5b9);
        z = (z ^ (z >> 27)).wrapping_mul(0x94d0_49bb_1331_11eb);
        z ^ (z >> 31)
    }
    pub fn below(&mut self, n: usize) -> usize {
        (self.next() % n.max(1) as u64) as usize
    }
    pub fn shuffle<T>(&mut self, v: &mut [T]) {
        for i in (1..v.len()).rev() {
            v.swap(i, self.below(i + 1));
        }
    }
    pub fn perm(&mut self, n: usize) -> Vec<usize> {
        let mut p: Vec<usize> = (0..n).collect();
        self.shuffle(&mut p);
        p
    }
}

#[derive(Clone, Copy, Debug, PartialEq)]
pub enum Kind {
    R,
    C,
    M,
    D,
    V,
    X(usize),
}

#[derive(Clone, Debug)]
pub struct Dev {
    pub kind: Kind,
    pub nets: Vec<usize>,
    pub value: u32,
}

/// A cell's nets `0..ports` are its ports; top has no ports and net 0 is ground.
#[derive(Clone, Debug)]
pub struct Cell {
    pub ports: usize,
    pub nets: usize,
    pub devs: Vec<Dev>,
}

#[derive(Clone, Debug)]
pub struct Ckt {
    pub cells: Vec<Cell>,
    pub top: Cell,
}

pub fn arity(kind: Kind, cells: &[Cell]) -> usize {
    match kind {
        Kind::M => 4,
        Kind::X(j) => cells[j].ports,
        _ => 2,
    }
}

pub fn gen_devs(
    rng: &mut Rng,
    nets: usize,
    callable: std::ops::Range<usize>,
    cells: &[Cell],
    count: usize,
) -> Vec<Dev> {
    (0..count)
        .map(|_| {
            let mut kind = [Kind::R, Kind::C, Kind::M, Kind::D, Kind::V, Kind::X(0)][rng.below(6)];
            if kind == Kind::X(0) {
                kind = if callable.is_empty() {
                    Kind::R
                } else {
                    Kind::X(callable.start + rng.below(callable.len()))
                };
            }
            let n = arity(kind, cells);
            Dev {
                kind,
                nets: (0..n).map(|_| rng.below(nets)).collect(),
                value: 1 + rng.below(50) as u32,
            }
        })
        .collect()
}

/// Cells only call higher-numbered cells (no recursion); every cell is
/// called at least once so none becomes a root with name-anchored ports.
pub fn gen_ckt(seed: u64) -> Ckt {
    let mut rng = Rng(seed);
    let n_cells = rng.below(4);
    let mut cells = vec![
        Cell {
            ports: 0,
            nets: 0,
            devs: vec![]
        };
        n_cells
    ];
    // Build from the last cell back so callees exist when callers are made.
    for i in (0..n_cells).rev() {
        let ports = 1 + rng.below(4);
        let nets = ports + rng.below(4);
        let count = 1 + rng.below(6);
        let devs = gen_devs(&mut rng, nets, i + 1..n_cells, &cells, count);
        cells[i] = Cell { ports, nets, devs };
    }
    let nets = 2 + rng.below(8);
    let count = 1 + rng.below(8);
    let mut top = Cell {
        ports: 0,
        nets,
        devs: gen_devs(&mut rng, nets, 0..n_cells, &cells, count),
    };
    let called: Vec<bool> = (0..n_cells)
        .map(|j| {
            top.devs
                .iter()
                .chain(cells.iter().flat_map(|c| &c.devs))
                .any(|d| d.kind == Kind::X(j))
        })
        .collect();
    for (j, was_called) in called.iter().enumerate() {
        if !was_called {
            let nets = (0..cells[j].ports).map(|_| rng.below(top.nets)).collect();
            top.devs.push(Dev {
                kind: Kind::X(j),
                nets,
                value: 1,
            });
        }
    }
    Ckt { cells, top }
}

/// How to spell a circuit. `seed` drives every permutation.
#[derive(Clone, Copy)]
pub struct Style {
    pub seed: u64,
    pub rename: bool,
    pub shuffle: bool,
    pub upper: bool,
    pub numbers: usize,
}

pub const PLAIN: Style = Style {
    seed: 0,
    rename: false,
    shuffle: false,
    upper: false,
    numbers: 0,
};

pub fn render(ckt: &Ckt, style: Style) -> String {
    let mut rng = Rng(style.seed);
    let cell_perm = rng.perm(ckt.cells.len());
    let cell_name = |j: usize| {
        if style.rename {
            format!("blk{}x", cell_perm[j])
        } else {
            format!("s{j}")
        }
    };
    let mut out = String::from("* generated\n");
    let mut blocks: Vec<String> = Vec::new();
    for (j, cell) in ckt.cells.iter().enumerate() {
        let net_perm = rng.perm(cell.nets);
        let net = |n: usize| match (style.rename, n < cell.ports) {
            (false, true) => format!("p{n}"),
            (false, false) => format!("n{n}"),
            (true, true) => format!("pin_{}", net_perm[n]),
            (true, false) => format!("int{}_w", net_perm[n]),
        };
        let ports: Vec<String> = (0..cell.ports).map(net).collect();
        let mut lines = dev_lines(cell, &net, &cell_name, style, &mut rng);
        if style.shuffle {
            rng.shuffle(&mut lines);
        }
        blocks.push(format!(
            ".subckt {} {} w=1\n{}.ends {}\n",
            cell_name(j),
            ports.join(" "),
            lines.concat(),
            cell_name(j)
        ));
    }
    let top = &ckt.top;
    let net_perm = rng.perm(top.nets);
    let net = |n: usize| match (n, style.rename) {
        (0, _) => "0".to_string(),
        (_, false) => format!("t{n}"),
        (_, true) => format!("node{}", net_perm[n]),
    };
    let mut lines = dev_lines(top, &net, &cell_name, style, &mut rng);
    lines.push(".param vdd=1.8 w=2\n".to_string());
    lines.push(".lib /pdk/models.lib tt\n".to_string());
    lines.push(".tran 1n 10n\n".to_string());
    if style.shuffle {
        rng.shuffle(&mut blocks);
        lines.extend(blocks);
        rng.shuffle(&mut lines);
    } else {
        lines.extend(blocks);
    }
    out.push_str(&lines.concat());
    if style.upper {
        // Paths stay case-sensitive.
        let mut upper = String::with_capacity(out.len());
        for line in out.lines() {
            if line.starts_with(".lib") {
                upper.push_str(line);
            } else {
                upper.push_str(&line.to_uppercase());
            }
            upper.push('\n');
        }
        out = upper;
    }
    out.push_str(".control\nrun\nwrite out.raw\n.endc\n.end\n");
    out
}

pub fn dev_lines(
    cell: &Cell,
    net: &impl Fn(usize) -> String,
    cell_name: &impl Fn(usize) -> String,
    style: Style,
    rng: &mut Rng,
) -> Vec<String> {
    let inst_perm = rng.perm(cell.devs.len());
    cell.devs
        .iter()
        .enumerate()
        .map(|(i, d)| {
            let letter = match d.kind {
                Kind::R => 'R',
                Kind::C => 'C',
                Kind::M => 'M',
                Kind::D => 'D',
                Kind::V => 'V',
                Kind::X(_) => 'X',
            };
            let name = if style.rename {
                format!("{letter}q{}", inst_perm[i])
            } else {
                format!("{letter}{i}")
            };
            let nets: Vec<String> = d.nets.iter().map(|&n| net(n)).collect();
            let nets = nets.join(" ");
            let v = d.value;
            let body = match d.kind {
                Kind::R => match style.numbers % 3 {
                    0 => format!("{v}k"),
                    1 => format!("{}", v * 1000),
                    _ => format!("{v}e3"),
                },
                Kind::C => match style.numbers % 2 {
                    0 => format!("{v}p"),
                    _ => format!("{v}e-12 m=1"),
                },
                Kind::M => {
                    let model = if v % 2 == 0 { "nch" } else { "pch" };
                    match style.numbers % 2 {
                        0 => format!("{model} W='w*{v}u' L=0.15u"),
                        _ => format!("{model} l = 150n w={{{v}e-6 * w}}"),
                    }
                }
                Kind::D => format!("dmod area={v}"),
                Kind::V => format!("dc {v}"),
                Kind::X(j) => format!("{} w={}", cell_name(j), 1 + v % 3),
            };
            format!("{name} {nets} {body}\n")
        })
        .collect()
}

/// Moves one leaf-device terminal on a net with ≥ 2 leaf terminals in its
/// cell to a fresh net: every flat copy keeps the old net and gains one, so
/// the flat net count grows and no renaming can make it equal. (Subckt-call
/// terminals are not counted: an unused port carries no flat terminal.)
pub fn mutate_connection(ckt: &mut Ckt, pick: u64) -> bool {
    let mut rng = Rng(pick);
    let cell_count = ckt.cells.len() + 1;
    for attempt in 0..cell_count * 8 {
        let c = (rng.below(cell_count) + attempt) % cell_count;
        let cell = if c == ckt.cells.len() {
            &mut ckt.top
        } else {
            &mut ckt.cells[c]
        };
        let leaf = |d: &Dev| !matches!(d.kind, Kind::X(_));
        let mut degree = vec![0usize; cell.nets];
        for d in cell.devs.iter().filter(|d| leaf(d)) {
            for &n in &d.nets {
                degree[n] += 1;
            }
        }
        let terms: Vec<(usize, usize)> = cell
            .devs
            .iter()
            .enumerate()
            .filter(|(_, d)| leaf(d))
            .flat_map(|(i, d)| d.nets.iter().enumerate().map(move |(t, &n)| (i, t, n)))
            .filter(|&(_, _, n)| degree[n] >= 2)
            .map(|(i, t, _)| (i, t))
            .collect();
        if terms.is_empty() {
            continue;
        }
        let (i, t) = terms[rng.below(terms.len())];
        cell.devs[i].nets[t] = cell.nets;
        cell.nets += 1;
        return true;
    }
    false
}

/// Gives one non-X device a value no other device has.
pub fn mutate_value(ckt: &mut Ckt, pick: u64) -> bool {
    let mut rng = Rng(pick);
    let mut slots: Vec<(usize, usize)> = Vec::new();
    for (c, cell) in ckt
        .cells
        .iter()
        .chain(std::iter::once(&ckt.top))
        .enumerate()
    {
        for (i, d) in cell.devs.iter().enumerate() {
            if !matches!(d.kind, Kind::X(_)) {
                slots.push((c, i));
            }
        }
    }
    if slots.is_empty() {
        return false;
    }
    let (c, i) = slots[rng.below(slots.len())];
    let cell = if c == ckt.cells.len() {
        &mut ckt.top
    } else {
        &mut ckt.cells[c]
    };
    cell.devs[i].value = 977;
    true
}
