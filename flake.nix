{
  description = "Schemify";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";
    flake-utils.url = "github:numtide/flake-utils";
    zig-overlay.url = "github:mitchellh/zig-overlay";
    zig-overlay.inputs.nixpkgs.follows = "nixpkgs";
    # SPRack (deps/) is a submodule; the plugins are build.zig.zon's. `zig build install` lays them
    # out in share/schemify/python.
    self.submodules = true;
    # The native CLI `schemify-interop` (PDK installs through ciel, xschem import/export; the
    # app finds it on PATH only), pinned to Interoperate's `main`.
    interop.url = "github:Scouren/Interoperate/7a531a150ccfbc3372c57a3a37b25fc35affe455";
    interop.inputs.nixpkgs.follows = "nixpkgs";
    # SPRack's own flake (the submodule): VACASK and openvaf-r for the dev shell.
    sprack.url = "path:./deps/sprack";
  };

  outputs =
    {
      self,
      nixpkgs,
      flake-utils,
      zig-overlay,
      interop,
      sprack,
      ...
    }:
    flake-utils.lib.eachDefaultSystem (
      system:
      let
        pkgs = import nixpkgs { inherit system; };
        # 0.18.0-dev.1151+8dfb7a7cc: LCGF's pin (its flake.nix). Zig 0.18.0 is not released;
        # move both together, LCGF does not build on a later dev Zig untested.
        zig = zig-overlay.packages.${system}."master-2026-11-14";
        lib = pkgs.lib;
        schemify-interop = interop.packages.${system}.schemify-interop;
        # VACASK and openvaf-r are x86_64-linux only (SPRack's flake).
        simulators = lib.optionals (sprack.packages.${system} ? vacask) [
          sprack.packages.${system}.vacask
          sprack.inputs.conformance.packages.${system}.openvaf-r
        ];
        version = builtins.head (
          builtins.match ''.*[.]version = "([^"]+)".*'' (builtins.readFile ./build.zig.zon)
        );
        zigTarget = "${pkgs.stdenv.hostPlatform.parsed.cpu.name}-linux-gnu.2.28";
        # The Zig packages build.zig.zon pins, as `zig-pkg/` (what `zig build` fetches into),
        # so the sandboxed build needs no network. Update `outputHash` whenever a dependency of
        # build.zig.zon (or LCGF's) changes: nix prints the new one.
        zigDeps = pkgs.stdenvNoCC.mkDerivation {
          pname = "schemify-zig-deps";
          inherit version;
          src = lib.fileset.toSource {
            root = ./.;
            fileset = lib.fileset.unions [
              ./build.zig
              ./build.zig.zon
              ./src
              ./deps
              ./tools
            ];
          };
          nativeBuildInputs = [ zig ];
          SSL_CERT_FILE = "${pkgs.cacert}/etc/ssl/certs/ca-bundle.crt";
          # Configuring fetches every package the graph needs, lazy ones included, and no more.
          buildPhase = ''
            export ZIG_GLOBAL_CACHE_DIR=$TMPDIR/zig-global
            zig build --help > /dev/null
          '';
          installPhase = "cp -r zig-pkg $out";
          dontFixup = true;
          outputHashMode = "recursive";
          outputHashAlgo = "sha256";
          outputHash = "sha256-0DJdHZT/eY0vQlTQS39OVuXiRBhPMaq5bywnYgjLMn8=";
        };

        # The wasmi shim's crates (src/interactor/plugin/build.zig runs cargo on it).
        shimDeps = pkgs.rustPlatform.importCargoLock {
          lockFile = ./src/interactor/plugin/shim/Cargo.lock;
        };

        # What the wrapped binary finds on PATH after the user's own: python3 runs every
        # deck.py (and the agent's draw.py); git and curl for `schemify pack`; schemify-interop
        # (PDK installs and imports run it by name: the app searches PATH only).
        helpers = lib.makeBinPath [
          pkgs.python3
          pkgs.git
          pkgs.curl
          schemify-interop
        ];

        # `schemify` (src/main.zig, decision 7): the window and the headless mode in one binary.
        # It speaks the Wayland and X11 protocols over their sockets and links libc only.
        # `dev` adds the dev verbs (netlist run tree annotate cmd rpc mcp; build option dev-cli).
        # Libraries LCGF opens at run time (dlopen), which NixOS's loader cannot find on its
        # own: fontconfig finds the system's faces (else the ASCII-only bitmap font), and the
        # Vulkan loader (which reads the system's drivers from /run/opengl-driver) draws on
        # the GPU, on X11 with libxcb (else every frame is rasterised on the CPU). A binary run
        # outside this shell and its wrapper finds the driver without the loader (LCGF's
        # src/render/vk/icd.zig).
        uiLibs = lib.makeLibraryPath [
          pkgs.fontconfig
          pkgs.vulkan-loader
          pkgs.libxcb
        ];

        schemifyBuild =
          dev:
          pkgs.stdenv.mkDerivation {
            pname = if dev then "schemify-dev" else "schemify";
            inherit version;
            src = ./.;
            nativeBuildInputs = [
              zig
              # Points the glibc-2.28 binary at nixpkgs' loader and libc.
              pkgs.autoPatchelfHook
              pkgs.cargo
              pkgs.rustc
              pkgs.makeWrapper
            ];
            dontConfigure = true;
            buildPhase = ''
              runHook preBuild
              export HOME=$TMPDIR ZIG_GLOBAL_CACHE_DIR=$TMPDIR/zig-global CARGO_HOME=$TMPDIR/cargo
              mkdir -p $CARGO_HOME
              cat > $CARGO_HOME/config.toml <<EOF
              [source.crates-io]
              replace-with = "vendored"
              [source.vendored]
              directory = "${shimDeps}"
              [net]
              offline = true
              EOF
              rm -rf zig-pkg && cp -r --no-preserve=mode ${zigDeps} zig-pkg
              # An explicit target: the sandbox has no /usr/bin/env, so Zig's native detection
              # guesses musl. glibc 2.28 as main's manylinux_2_28 releases; baseline CPU.
              zig build install --release=safe -Dtarget=${zigTarget} \
                -Ddev-cli=${lib.boolToString dev} --prefix $out -j$NIX_BUILD_CORES
              runHook postBuild
            '';
            dontInstall = true;
            # `zig build install` put the Python bundle (sprack, cktimg, gmidw, rla) beside the binary,
            # `<exe>/../share/schemify/python`, which the binary looks for itself (run_cmd.zig);
            # SCHEMIFY_SPRACK names it for the agent's Python too. cktimg draws in process.
            postFixup = ''
              mkdir -p $out/share/licenses/schemify
              cp LICENSE $out/share/licenses/schemify/
              wrapProgram $out/bin/schemify \
                --set-default SCHEMIFY_SPRACK $out/share/schemify/python \
                --suffix PATH : ${helpers} \
                --prefix LD_LIBRARY_PATH : ${uiLibs}
            '';
            meta = {
              description = "Schematic capture with simulation, docs pages and WASM plugins";
              license = lib.licenses.mit;
              mainProgram = "schemify";
              platforms = lib.platforms.linux;
            };
          };
      in
      {
        packages = {
          default = schemifyBuild false;
          schemify = schemifyBuild false;
          schemify-dev = schemifyBuild true;
          inherit schemify-interop;
        };

        devShells.default = pkgs.mkShell {
          packages = [
            zig
            pkgs.python3
            # The wasmi shim (src/interactor/plugin/shim) and the Rust oracles on main.
            pkgs.cargo
            pkgs.rustc
            # wast2json for the wasm spec suite; wasm-objdump for guests.
            pkgs.wabt
            pkgs.ngspice
            schemify-interop
          ]
          ++ simulators;
          # One global cache per Zig store path: two Zig builds sharing ~/.cache/zig evict each other.
          shellHook = ''
            export ZIG_GLOBAL_CACHE_DIR="''${XDG_CACHE_HOME:-$HOME/.cache}/zig-${builtins.baseNameOf zig}"
            # `zig build` (install) lays out SPRack's and the plugins' Python here.
            export SCHEMIFY_SPRACK="$PWD/zig-out/share/schemify/python"
            export LD_LIBRARY_PATH="${uiLibs}''${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}"
          '';
        };
      }
    )
    ;
}
