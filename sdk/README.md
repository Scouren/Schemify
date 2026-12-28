# Schemify SDK

What a plugin is built on. The contract is [the ABI](../docs/plugins/abi.md); these make it short to use.
[languages.md](../docs/plugins/languages.md) shows a plugin in each language, and `schemify plugin new` writes one
with the parts it needs copied beside it.

| | |
|---|---|
| `zig/` | The library, and the binding for Zig |
| `lib/` | The library, built: an archive to link, and a module for languages that cannot link one (`merge.sh` joins it) |
| `c/schemify.h` | Its C interface, for C, C++, D, Nim and any other language |
| `rust/`, `go/`, `odin/`, `assemblyscript/` | Bindings |
| `format/` | The file format, in Rust: reads, writes and merges `.shcomp`, `.shbench` and project files |
| `vcs/` | What version-control plugins share, in Rust ([vcs.md](../docs/plugins/vcs.md)) |

[CONFORMANCE.md](CONFORMANCE.md) says what every binding must do; each has a `conformance` plugin that the
editor's tests run.

```sh
./build.sh             # lib/, after a change in zig/ (needs Zig 0.17.1)
cargo test --workspace # the Rust crates
```
