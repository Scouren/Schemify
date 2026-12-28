//! The wasmi shim (shim/, Rust) as the `wasmi_c` module: cargo builds its static library, and
//! `shim.h` is translated for `engine.zig`. libc++ because Rust's std needs libunwind.
const std = @import("std");

const dir = "src/interactor/plugin/shim";

pub fn module(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) *std.Build.Module {
    // ponytail: no cross build; `--target` here when a release needs one.
    // Host arch and OS; any CPU and ABI (flake.nix builds x86_64-linux-gnu.2.28).
    std.debug.assert(target.result.cpu.arch == b.graph.host.result.cpu.arch);
    std.debug.assert(target.result.os.tag == b.graph.host.result.os.tag);
    const cargo = b.addSystemCommand(&.{ "cargo", "build", "--release", "--locked", "--quiet" });
    cargo.setEnvironmentVariable("CARGO_BUILD_JOBS", "4");
    cargo.addArg("--manifest-path");
    cargo.addFileArg(b.path(dir ++ "/Cargo.toml"));
    const out = cargo.addPrefixedOutputDirectoryArg("--target-dir=", "cargo-target");
    cargo.addFileInput(b.path(dir ++ "/src/lib.rs"));
    cargo.addFileInput(b.path(dir ++ "/Cargo.lock"));

    const header = b.addTranslateC(.{
        .root_source_file = b.path(dir ++ "/shim.h"),
        .target = target,
        .optimize = optimize,
    });
    const m = header.createModule();
    m.addObjectFile(out.path(b, "release/libwasmi_shim.a"));
    m.link_libc = true;
    m.link_libcpp = true;
    return m;
}
