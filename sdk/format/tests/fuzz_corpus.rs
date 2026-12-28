//! Every input of the fuzz corpora the editor's own reader is tested with
//! (`tests/fixtures/format/corpus/{parse,merge3}/`) through the fuzz targets' oracles.

include!(concat!(
    env!("CARGO_MANIFEST_DIR"),
    "/fuzz/oracles/parse.rs"
));
include!(concat!(
    env!("CARGO_MANIFEST_DIR"),
    "/fuzz/oracles/merge3.rs"
));

// ---- private ----

#[test]
fn parse_corpus_passes_the_reader_oracle() {
    replay("parse", parse_oracle);
}

#[test]
fn merge3_corpus_passes_the_merge_oracle() {
    replay("merge3", merge3_oracle);
}

/// Runs `oracle` on every input of corpus `target`, in file-name order; names the one that fails.
fn replay(target: &str, oracle: fn(&[u8])) {
    let dir = std::path::Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../tests/fixtures/format/corpus")
        .join(target);
    let mut inputs: Vec<std::path::PathBuf> = std::fs::read_dir(&dir)
        .unwrap_or_else(|e| panic!("{}: {e}", dir.display()))
        .map(|entry| entry.expect("corpus entry").path())
        .collect();
    inputs.sort();
    assert!(!inputs.is_empty(), "{}: empty corpus", dir.display());
    for input in &inputs {
        let data = std::fs::read(input).expect("corpus input");
        let run = std::panic::catch_unwind(|| oracle(&data));
        assert!(run.is_ok(), "{} fails the {target} oracle", input.display());
    }
}
