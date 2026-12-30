//! The plugin over one [`Backend`] row (wasm only): events in → the pane, the Explorer's marks,
//! diff and revision tabs and annotate files out. Every program run is a `spawn` answered later
//! by `IoDone`; nothing blocks.
//!
//! - The status is read on `Load`, on `Saved` (an open only reads, so it runs nothing) and on
//!   `<name>.show`/`<name>.refresh`: [`Backend::root`], then [`Backend::status`]. One read at
//!   a time; a request meanwhile reads once more after it.
//! - An open design file that changed is compared with its text at the base revision
//!   ([`Backend::base`]): the editor draws what differs over it ([`compare_open`]).
//! - `<name>.diff <k>`: row `k`'s diff: a design file is opened, its changes drawn on it;
//!   another file's [`Backend::diff`] is a text tab. One diff at a time; a newer click
//!   replaces it.
//! - `vcs.show <rev> <path>`: the file at a revision in a text tab ([`Backend::show`]).
//! - `vcs.annotate <path>`: [`Backend::annotate`], [`Backend::log`] and the working file, then
//!   the annotate file ([`crate::annotate`]), written whole (`fs_write` is atomic). One at a time.
//!
//! The `vcs.*` names are the convention every VCS plugin declares (docs/plugins/vcs.md); the
//! last one loaded owns them.
//!
//! Contents: `pub fn on_event`, `pub fn commands`

use std::borrow::Cow;
use std::cell::RefCell;

use schemify_abi::guest::Host;
use schemify_abi::{Event, Kind, Level, Out, Table, col, text};
use schemify_format as format;

use crate::{Backend, annotate, fill, pane};

/// File extensions of the files the editor draws.
const DESIGN: [&str; 3] = [".shcomp", ".shprim", ".shbench"];

/// The status as last read, and what is in flight.
#[derive(Default)]
struct State {
    /// The project root inside the working copy ([`Backend::parse_root`]).
    prefix: String,
    /// `(marker, path relative to the project root)`, in the VCS's order.
    rows: Vec<(char, String)>,
    /// Why there are no rows (not a working copy, the program missing), else empty.
    note: String,
    /// The status read's step.
    read: Read,
    /// A read was asked for while one ran.
    again: bool,
    /// The diff or revision tab in flight: its title and parts.
    tab: Option<Tab>,
    /// The annotate in flight.
    blame: Option<Blame>,
    /// The open design files that changed.
    open: Vec<Compared>,
}

/// An open design file and its text at the base revision.
struct Compared {
    doc: u32,
    /// The read in flight.
    base: Option<u32>,
    /// The hash of the text the editor was told last.
    told: Option<u64>,
}

/// Bytes of a file compared at most: an event's output holds 1 MiB.
const BASE_MAX: usize = 900 << 10;

/// The status read's step.
#[derive(Default, Clone, Copy, PartialEq, Eq)]
enum Read {
    #[default]
    Idle,
    Root(u32),
    Status(u32),
}

/// A tab in flight.
struct Tab {
    rel: String,
    title: String,
    /// What the body is made of.
    kind: Body,
    head: Part,
}

/// A tab's body.
#[derive(Clone, Copy, PartialEq, Eq)]
enum Body {
    /// `head` as it is (a text diff, a revision).
    Text,
    /// An added or untracked file: its working text (`head`) after a note.
    Added,
}

/// An annotate in flight.
struct Blame {
    rel: String,
    revs: Part,
    log: Part,
    work: Part,
}

/// One awaited I/O result.
enum Part {
    None,
    Wait(u32),
    Got(i32, Vec<u8>),
}

thread_local! {
    /// The guest is single-threaded; the state outlives events.
    static STATE: RefCell<State> = RefCell::new(State::default());
}

/// The `commands` set of backend `b`: its pane's and the `vcs.*` convention's.
///
/// # Panics
///
/// Never: the assert counts the five lines written.
#[must_use]
pub fn commands(b: &Backend) -> String {
    let (n, t) = (b.name, b.title);
    let set = format!(
        "command {n}.show \"Source control\"\ncommand {n}.refresh \"Read the {t} status again\"\n\
         command {n}.diff \"Show a changed file's diff\"\n\
         command vcs.show \"Show a file at a revision ({t})\"\n\
         command vcs.annotate \"Write who changed each line of a file ({t})\"\n"
    );
    assert_eq!(set.lines().count(), 5);
    set
}

/// Handles one event for backend `b`; `extra` is the plugin's own `command` records, added to
/// the `commands` set. Returns whether it was this driver's (the plugin handles the rest: git's
/// `git.setup`).
pub fn on_event(b: &Backend, extra: &str, ev: Event<'_>, host: &Host, out: &mut Out) -> bool {
    STATE.with_borrow_mut(|s| {
        let n = b.name;
        match ev {
            Event::Load => {
                let mut set = commands(b);
                set.push_str(extra);
                out.contribute_commands(&set);
                show(b, s, out);
                start_read(b, s, host);
            }
            Event::Saved { .. } => start_read(b, s, host),
            Event::DocOpened { .. } | Event::DocClosed { .. } => {
                compare_open(b, s, host, out, false);
            }
            Event::Command { name, args } => {
                match name.strip_prefix(n).and_then(|c| c.strip_prefix('.')) {
                    Some("show") => {
                        out.command("view.pane.scm", "");
                        start_read(b, s, host);
                    }
                    Some("refresh") => start_read(b, s, host),
                    Some("diff") => start_diff(b, s, host, out, args.trim()),
                    _ => match name {
                        "vcs.show" => start_show(b, s, host, out, args),
                        "vcs.annotate" => start_blame(b, s, host, out, args),
                        _ => return false,
                    },
                }
            }
            Event::IoDone {
                handle,
                status,
                bytes,
            } => return io_done(b, s, host, out, handle, status, bytes),
            _ => return false,
        }
        true
    })
}

// ---- private ----

/// Re-declares the pane and the Explorer's marks from the rows (immediate mode).
fn show(b: &Backend, s: &State, out: &mut Out) {
    out.contribute_ui(&pane::pane(b, &s.rows, &s.note));
    out.contribute_scoped(Kind::Annotations, "explorer", &pane::marks(&s.rows));
}

/// Runs `argv` (a filled template), its handle as an awaited part.
fn run(host: &Host, argv: &[String]) -> Part {
    let argv: Vec<&str> = argv.iter().map(String::as_str).collect();
    host.spawn(&argv, b"").map_or(Part::None, Part::Wait)
}

/// Starts a status read, or asks for one more after the read in flight.
fn start_read(b: &Backend, s: &mut State, host: &Host) {
    if s.read != Read::Idle {
        s.again = true;
        return;
    }
    s.read = match run(host, &fill(b.root, "", "", "")) {
        Part::Wait(h) => Read::Root(h),
        Part::None | Part::Got(..) => Read::Idle, // no grant (a policy dropped it)
    };
}

/// Takes one I/O result; `false` when the handle is none of this driver's.
fn io_done(
    b: &Backend,
    s: &mut State,
    host: &Host,
    out: &mut Out,
    h: u32,
    status: i32,
    bytes: &[u8],
) -> bool {
    match s.read {
        Read::Root(r) if r == h => {
            s.read = Read::Idle;
            match (status, (b.parse_root)(bytes)) {
                (0, Some(prefix)) => {
                    s.prefix = prefix;
                    if let Part::Wait(st) = run(host, &fill(b.status, "", "", "")) {
                        s.read = Read::Status(st);
                    }
                }
                _ => set_rows(b, s, host, out, Vec::new(), b.none_note),
            }
            return true;
        }
        Read::Status(r) if r == h => {
            s.read = Read::Idle;
            let (rows, note) = match status {
                0 => ((b.parse_status)(bytes, &s.prefix), String::new()),
                _ => (Vec::new(), format!("{} status failed", b.program)),
            };
            set_rows(b, s, host, out, rows, &note);
            return true;
        }
        Read::Idle | Read::Root(_) | Read::Status(_) => {}
    }
    if let Some(c) = s.open.iter_mut().find(|c| c.base == Some(h)) {
        c.base = None;
        let told = format::fnv1a64(format::FNV_OFFSET, bytes);
        if status == 0 && bytes.len() <= BASE_MAX && c.told != Some(told) {
            let label = format!("since the last commit ({})", b.title);
            out.compare(c.doc, &label, &lossy(bytes));
            c.told = Some(told);
        }
        return true;
    }
    let mut taken = false;
    for part in (s.tab.iter_mut().map(|t| &mut t.head)).chain(
        s.blame
            .iter_mut()
            .flat_map(|a| [&mut a.revs, &mut a.log, &mut a.work]),
    ) {
        if matches!(part, Part::Wait(w) if *w == h) {
            *part = Part::Got(status, bytes.to_vec());
            taken = true;
        }
    }
    finish_tab(b, s, out);
    finish_blame(b, s, host, out);
    taken
}

/// Takes a finished status read, then the next read if one was asked for.
fn set_rows(
    b: &Backend,
    s: &mut State,
    host: &Host,
    out: &mut Out,
    rows: Vec<(char, String)>,
    note: &str,
) {
    assert!(rows.len() <= pane::ROWS_MAX);
    if rows != s.rows || note != s.note {
        s.rows = rows;
        s.note = note.to_owned();
        show(b, s, out);
    }
    compare_open(b, s, host, out, true);
    if std::mem::take(&mut s.again) {
        start_read(b, s, host);
    }
}

/// `bytes` as text. A sound one costs a check: the lossy walk takes some 200 instructions a byte,
/// and an event has 100 million (a 400 KB file ran out).
fn lossy(bytes: &[u8]) -> Cow<'_, str> {
    std::str::from_utf8(bytes).map_or_else(|_| String::from_utf8_lossy(bytes), Cow::Borrowed)
}

/// Whether the editor draws the file at `rel`.
fn is_design(rel: &str) -> bool {
    DESIGN.iter().any(|e| rel.ends_with(e))
}

/// Has the editor compare every open design file that changed with its base text, and no other.
/// `again`: the base of those it compares already may be another now (a commit), so it is read
/// once more.
fn compare_open(b: &Backend, s: &mut State, host: &Host, out: &mut Out, again: bool) {
    let docs = host.len(Table::Docs).and_then(|n| {
        let ids = host.column::<u32>(Table::Docs, col::docs::HANDLE, 0..n)?;
        Ok(ids
            .into_iter()
            .zip(host.strings(Table::Docs, col::docs::PATH, 0..n)?))
    });
    let Ok(docs) = docs else { return };
    let mut had = std::mem::take(&mut s.open);
    for (doc, rel) in docs {
        let was = had.iter().position(|c| c.doc == doc);
        let was = was.map(|i| had.swap_remove(i));
        if !is_design(&rel) || !s.rows.iter().any(|(m, r)| *m == 'M' && *r == rel) {
            if was.is_some_and(|c| c.told.is_some()) {
                out.compare(doc, "", "");
            }
            continue;
        }
        let read = again || was.is_none();
        let mut c = was.unwrap_or(Compared {
            doc,
            base: None,
            told: None,
        });
        if read && let Part::Wait(h) = run(host, &fill(b.base, &rel, &s.prefix, "")) {
            c.base = Some(h);
        }
        s.open.push(c);
    }
}

/// Starts row `arg`'s diff: a deleted file's at once; a design file on its own drawing; an added
/// or untracked file's working text; another file's text diff.
fn start_diff(b: &Backend, s: &mut State, host: &Host, out: &mut Out, arg: &str) {
    let Some((mark, rel)) = arg
        .parse::<usize>()
        .ok()
        .and_then(|k| s.rows.get(k))
        .cloned()
    else {
        out.log_at(
            Level::Warn,
            &format!("{}.diff: no changed file {arg:?}", b.name),
        );
        return;
    };
    if mark != 'D' && is_design(&rel) {
        out.command("file.open", &rel);
        if mark == 'M' {
            out.command("view.changes", "show");
        }
        return;
    }
    let title = format!("{rel} (diff)");
    let (kind, head) = match mark {
        'D' => {
            out.text_tab(&title, "deleted from the working copy\n");
            return;
        }
        'U' | 'A' => (
            Body::Added,
            host.fs_read(&rel).map_or(Part::None, Part::Wait),
        ),
        _ => (Body::Text, run(host, &fill(b.diff, &rel, &s.prefix, ""))),
    };
    s.tab = Some(Tab {
        rel,
        title,
        kind,
        head,
    });
    finish_tab(b, s, out);
}

/// `vcs.show <rev> <path>`: the file at revision `rev` in a text tab.
fn start_show(b: &Backend, s: &mut State, host: &Host, out: &mut Out, args: &str) {
    let mut v = text::values(args);
    let (Some(Ok(rev)), Some(Ok(rel))) = (v.next(), v.next()) else {
        out.log_at(Level::Warn, "vcs.show: needs a revision and a path");
        return;
    };
    let head = run(host, &fill(b.show, &rel, &s.prefix, &rev));
    let title = format!("{rel} @ {rev}");
    s.tab = Some(Tab {
        rel,
        title,
        kind: Body::Text,
        head,
    });
    finish_tab(b, s, out);
}

/// Opens the tab in flight once its text landed.
fn finish_tab(b: &Backend, s: &mut State, out: &mut Out) {
    let Some(t) = &s.tab else { return };
    if matches!(t.head, Part::Wait(_)) {
        return;
    }
    let Some(t) = s.tab.take() else { return };
    let body = match &t.head {
        Part::Got(0, text) if t.kind == Body::Added => {
            format!("new file, not in the last revision\n\n{}", lossy(text))
        }
        _ if t.kind == Body::Added => format!("new file\n\n{}: not readable\n", t.rel),
        Part::Got(0, text) if text.is_empty() => "no change\n".to_owned(),
        Part::Got(0, text) => lossy(text).into_owned(),
        Part::Got(_, err) => {
            format!("{} failed: {}\n", b.program, lossy(err))
        }
        Part::None | Part::Wait(_) => format!("{} is not available\n", b.program),
    };
    assert!(!body.is_empty(), "a tab has a body");
    out.text_tab(&t.title, &body.replace('\0', ""));
}

/// `vcs.annotate <path>`: the per-line revisions, the log and the working file.
fn start_blame(b: &Backend, s: &mut State, host: &Host, out: &mut Out, args: &str) {
    let Some(Ok(rel)) = text::values(args).next() else {
        out.log_at(Level::Warn, "vcs.annotate: needs a path");
        return;
    };
    if b.annotate.is_empty() {
        out.log_at(
            Level::Warn,
            &format!("vcs.annotate: {} has no per-line annotate", b.title),
        );
        return;
    }
    let revs = run(host, &fill(b.annotate, &rel, &s.prefix, ""));
    let log = run(host, &fill(b.log, &rel, &s.prefix, ""));
    let work = host.fs_read(&rel).map_or(Part::None, Part::Wait);
    s.blame = Some(Blame {
        rel,
        revs,
        log,
        work,
    }); // replaces one in flight
    finish_blame(b, s, host, out);
}

/// Writes the annotate file once every part landed; a failed run is one log line.
fn finish_blame(b: &Backend, s: &mut State, host: &Host, out: &mut Out) {
    let Some(a) = &s.blame else { return };
    if [&a.revs, &a.log, &a.work]
        .iter()
        .any(|p| matches!(p, Part::Wait(_)))
    {
        return;
    }
    let Some(a) = s.blame.take() else { return };
    let (Part::Got(0, revs), Part::Got(0, log), Part::Got(0, work)) = (&a.revs, &a.log, &a.work)
    else {
        out.log_at(
            Level::Warn,
            &format!("vcs.annotate: {} could not annotate {}", b.title, a.rel),
        );
        return;
    };
    let rows = annotate::join(&(b.parse_annotate)(revs), &(b.parse_log)(log));
    let file = annotate::text(work, b.name, &rows);
    if host
        .fs_write(&annotate::path(&a.rel), file.as_bytes())
        .is_err()
    {
        out.log_at(Level::Error, "vcs.annotate: needs the write_project grant");
    }
}
