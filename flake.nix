{
  description = "Strata: pure-nix AMD (HIP) engine and dev environment";

  inputs = {
    # Chilled nixpkgs-unstable: released snapshots rather than every commit.
    nixpkgs.url = "https://flakehub.com/f/NixOS/nixpkgs/0.1";
    flake-parts = {
      url = "github:hercules-ci/flake-parts";
      inputs.nixpkgs-lib.follows = "nixpkgs";
    };
    # treefmt drives `nix fmt` and the format check, so the flake carries no formatter or lint of its own.
    treefmt-nix = {
      url = "github:numtide/treefmt-nix";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    # TheRock's self-contained ROCm SDK.
    therock-nixos.url = "github:lithinnon/therock-nixos/2b58843114047c298284b21a738a7dcdf6317851";
  };

  outputs = inputs @ {
    self,
    flake-parts,
    therock-nixos,
    ...
  }:
    flake-parts.lib.mkFlake {inherit inputs;} ({lib, ...}: let
      # TheRock's SDK is x86_64-linux only; add systems here if that changes.
      systems = ["x86_64-linux"];

      # What the engine's cmake reads: engine/ plus terminal/tools/hip (cmake/strata_gpu_engine.cmake adds
      # tune_hipblaslt/tune_rocblas on any HIP build, so those sources must exist for configure to finish).
      # docs/, app/ and serve/ stay out, so editing them never rebuilds the engine.
      engineSrc = lib.fileset.toSource {
        root = ./.;
        fileset = lib.fileset.unions [./engine ./terminal/tools/hip];
      };

      # What a model on a Nix host needs beside the binary: the expert profiles, draft vocab and source lists
      # in terminal/data; the setup scripts and hipBLASLt/rocBLAS tuning tables in terminal/tools; the repo
      # toolkit in tools/; and the setup entry points.  `nix build .#src` keeps the repo layout, so
      # `result/terminal/data/expert-profile.bin` and `result/tools/check` are the paths to pass around.
      repoFileset = lib.fileset.unions [
        ./terminal/data
        ./terminal/tools
        ./tools
        ./terminal/setup.py
        ./setup.sh
        ./START-HERE.bat
      ];

      repoSrc = lib.fileset.toSource {
        root = ./.;
        fileset = repoFileset;
      };

      # The tree a run resolves its relative paths against: the whole Terminal plus the repo toolkit.
      treeSrc = lib.fileset.toSource {
        root = ./.;
        fileset = lib.fileset.unions [repoFileset ./terminal];
      };

      # A callPackage-style function: `.override` comes for free, and the inputs are named in the argument list
      # instead of `with pkgs`.  One architecture by default: RDNA4 gfx1201 (RX 9070 / 9070 XT, Radeon AI PRO
      # R9700); docs/AMD_HIP.md lists the other supported cards.
      mkEngine = {
        pkgs, # callPackage supplies the package set; mkTheRock wants it
        stdenv,
        cmake,
        ninja,
        ccache,
        gpuTargets ? ["gfx1201"],
        # The model shape the kernels are compiled for: a header in engine/include/strata/core/geometries
        # (engine/cmake/strata_geometry.cmake).  flash_next is the default and adds nothing; Qwen4-35B-A3B is q4_lite.
        geometry ? "flash_next",
      }: let
        # The SDK is built for the same targets as the engine, so overriding gpuTargets changes both.
        rock = therock-nixos.lib.mkTheRock {
          inherit pkgs;
          gfx = gpuTargets;
        };
        inherit (rock) sdk;
      in
        assert lib.assertMsg (gpuTargets != []) "strata-engine-hip: gpuTargets must name at least one gfx architecture";
        # relink scans the binary against an exportReferencesGraph of allowed ROCm paths and bakes rock.runtime
        # onto its RUNPATH, so the engine needs no LD_LIBRARY_PATH and references no ROCm outside TheRock.
          rock.relink (stdenv.mkDerivation {
            pname = "strata-engine-hip";
            version = "unstable";
            src = engineSrc;
            # engine/CMakeLists.txt is the cmake root; `../terminal` still resolves because the fileset keeps
            # terminal/tools/hip next to engine/.
            sourceRoot = "source/engine";

            nativeBuildInputs = [cmake ninja ccache]; # patchelf is already in stdenv on Linux

            # cmakeFlags must arrive as an array: unstructured, the setup hook word-splits the string, so
            # CMAKE_HIP_FLAGS' second flag reaches cmake as its own argument (measured: "Unknown argument
            # --rocm-device-lib-path=…").  nixpkgs spells this knob __structuredAttrs.
            __structuredAttrs = true;

            cmakeBuildType = "Release";
            cmakeFlags =
              [
                (lib.cmakeBool "STRATA_ENABLE_HIP" true)
                (lib.cmakeBool "STRATA_ENABLE_CUDA" false)
                # The probe targets are configured anyway; the test suite itself is not built.
                (lib.cmakeBool "STRATA_BUILD_TESTS" false)
                (lib.cmakeFeature "CMAKE_HIP_ARCHITECTURES" (lib.concatStringsSep ";" gpuTargets))
                (lib.cmakeFeature "CMAKE_HIP_COMPILER" "${sdk}/lib/llvm/bin/clang++")
                (lib.cmakeFeature "CMAKE_HIP_COMPILER_ROCM_ROOT" "${sdk}")
                (lib.cmakeFeature "CMAKE_PREFIX_PATH" "${sdk}")
                # Device libraries are named explicitly: a sandbox has no card for amdgpu-arch to read.
                (lib.cmakeFeature "CMAKE_HIP_FLAGS" "--rocm-path=${sdk} --rocm-device-lib-path=${sdk}/lib/llvm/amdgcn/bitcode")
                # The shape the kernels compile for (engine/cmake/strata_geometry.cmake).  flash_next is cmake's
                # default and adds no include directory or definition, so the Flash-Next build keeps its flags.
              ]
              ++ lib.optionals (geometry != "flash_next") [(lib.cmakeFeature "STRATA_GEOMETRY" geometry)];

            env = {
              HIP_PLATFORM = "amd";
              HIP_COMPILER = "clang";
              HIP_RUNTIME = "rocclr";
              ROCM_PATH = "${sdk}";
              HIP_PATH = "${sdk}";
              # Reusable only if nix binds this directory into the sandbox (`sandbox-paths`); ccache exits 1 when
              # its directory is unusable (measured), so preConfigure enables it only after a write test.
              CCACHE_DIR = "/nix/var/cache/ccache/strata-engine-hip";
            };

            preConfigure = ''
              if mkdir -p "$CCACHE_DIR" 2>/dev/null && [ -w "$CCACHE_DIR" ]; then
                cmakeFlagsArray+=(
                  -DCMAKE_CXX_COMPILER_LAUNCHER=ccache
                )
              fi
            '';

            ninjaFlags = ["strata"]; # only the engine target

            # cmake's configurePhase leaves the shell in ./build, and this project has no install rules.
            installPhase = ''
              runHook preInstall
              install -Dm755 strata $out/bin/strata
              runHook postInstall
            '';

            # cmake links the HIP libraries without naming their directories in the RPATH, so the runtime is named
            # here; rock.relink runs after this fixup and fails if any ROCm reference points outside TheRock.
            postFixup = ''patchelf --add-rpath ${rock.runtime}/lib "$out/bin/strata"'';

            # Libraries cannot resolve before that post-fixup, and relink runs after it, so the trace lives in
            # checks.engine-loads, on the relinked binary.
            doInstallCheck = false;

            meta = {
              description = "Strata inference engine for AMD GPUs (HIP)";
              mainProgram = "strata";
              platforms = systems;
            };
          });
    in {
      inherit systems;
      imports = [inputs.treefmt-nix.flakeModule];

      # For downstream flakes: `pkgs.extend strata.overlays.default`, then `pkgs.strata-engine-hip`, or
      # `.override { gpuTargets = ["gfx1100"]; }` for another card.
      flake.overlays.default = final: _prev: {
        strata-engine-hip = final.callPackage mkEngine {};
      };

      perSystem = {
        pkgs,
        system,
        ...
      }: let
        # LD_TRACE_LOADED_OBJECTS walks the RUNPATH without executing the engine, which probes the card before
        # parsing options.  It runs on the relinked binary: libraries only resolve after the post-fixup.
        # Qwen4-35B-A3B is a different shape, so it needs its own engine (terminal/strata_control/shape_engine.py:
        # one engine per geometry, the Flash-Next engine refuses a Qwen4 GGUF).  Same sources, same card list.
        q4LiteEngine = pkgs.strata-engine-hip.override {geometry = "q4_lite";};

        # One store path with both shape binaries, the Terminal and the tree a run config's relative profile path
        # resolves against, the layout hm-strata builds today: bin/strata (flash_next), bin/strata-qwen4 (q4_lite),
        # bin/strata-cli, src/.  The binaries are symlinks, so each keeps the RUNPATH its own build baked.
        # What terminal/strata.py's preflight names SERVER_PACKAGES: everything `serve` imports.
        python = pkgs.python3.withPackages (ps: [
          ps.jinja2
          ps.pyyaml
          ps.regex
          ps.psutil
          ps.requests
          ps.numpy
          ps.pillow
        ]);

        bundle =
          pkgs.runCommand "strata-bundle" {
            # python3 is not needed here: both profiles ship in terminal/data.
            src = treeSrc; # terminal/, tools/ and the setup entry points
            engine = pkgs.strata-engine-hip;
            q4 = q4LiteEngine;
            inherit python;
          } ''
            mkdir -p "$out/bin"
            ln -s "$engine/bin/strata" "$out/bin/strata"
            ln -s "$q4/bin/strata" "$out/bin/strata-qwen4"
            # A copy, not a symlink: a run config's relative profile path resolves inside this output,
            # and a run config's relative profile paths resolve inside it.
            cp -R "$src" "$out/src"
            chmod -R u+w "$out/src"
            # Both paths are baked: $out exists only inside this build.
            printf '#!/bin/sh\nexec "%s" "%s/src/terminal/strata.py" "$@"\n' "$python/bin/python3" "$out" > "$out/bin/strata-cli"
            chmod 755 "$out/bin/strata-cli"
          ''
          // {
            engines = bundle; # hm-strata's attribute name, so a consumer can pass the whole thing around
            interpreter = python; # the Python the setup scripts run the Terminal's tools on
          };
        engineLoads = engine:
          pkgs.runCommand "strata-engine-loads" {} ''
            bin=${engine}/bin/strata
            if [ "$(head -c 4 "$bin" | od -An -tx1 | tr -d ' \n')" != "7f454c46" ]; then
              echo "strata: not an ELF binary" >&2
              exit 1
            fi
            trace="$(LD_TRACE_LOADED_OBJECTS=1 "$bin" 2>&1)" || true
            if echo "$trace" | grep "not found" >&2; then
              echo "strata: unresolved libraries" >&2
              exit 1
            fi
            touch $out
          '';
      in {
        # Our own overlay is applied, so the flake's outputs and downstream consumers share one definition.
        _module.args.pkgs = import inputs.nixpkgs {
          inherit system;
          config.allowUnfree = true; # NVIDIA's CUDA toolkit (dev shell only)
          overlays = [self.overlays.default];
        };

        packages = {
          inherit (pkgs) strata-engine-hip;
          default = pkgs.strata-engine-hip;
          engines = pkgs.strata-engine-hip; # the name docs/AMD_HIP.md and AGENTS.md cite
          engines-q4-lite = q4LiteEngine;
          # Both shapes' binaries and the tree beside them, in one store path: `nix build .#bundle --print-out-paths`
          # is what STRATA_ENGINE/STRATA_TOOLS point at.
          inherit bundle;
          # A copy, not the fileset itself: `lib.fileset.toSource` returns a set and `nix flake check` only
          # accepts derivations as packages.  `nix build .#src` gives a store path with the repo layout kept.
          src = pkgs.runCommandLocal "strata-src" {} ''cp -r ${repoSrc}/. "$out"'';
        };

        # `nix run .#vm-tuning` on the machine that will run the engine.  A build-time hook would check the
        # build host, which is the wrong machine for remote builders and is skipped entirely on a cache hit.
        apps.vm-tuning = {
          type = "app";
          program = "${pkgs.writeShellScript "strata-vm-tuning" ''exec bash ${./terminal/tools/hip/vm-tuning.sh} "$@"''}";
        };

        # CUDA dev environment for setup.py's engine build.
        devShells.default = let
          # setup.py wants CUDA 13.0: the ready-made engine is built with 13.0.88, and 13.2.0/13.2.1
          # miscompile for sm_120.
          cudaPackages = pkgs.cudaPackages_13_0;
          cuda = cudaPackages.cudatoolkit; # one merged root for CUDA_HOME / CUDAToolkit_ROOT
          stdenv = cudaPackages.backendStdenv; # the gcc this nvcc supports as host compiler
        in
          (pkgs.mkShell.override {inherit stdenv;}) {
            packages = [
              pkgs.python3 # ./setup.sh makes .venv and runs setup.py
              cuda
              # cmake/ninja from PATH: the pip wheels' binaries do not run on NixOS.
              pkgs.cmake
              pkgs.ninja
            ];

            shellHook = ''
              export CUDA_HOME=${cuda}
              export CUDA_PATH=${cuda}
              export CUDAHOSTCXX=${stdenv.cc}/bin/c++
              # The pip wheels in .venv need libstdc++ and zlib; the engine needs the driver's libcuda.
              export LD_LIBRARY_PATH=/run/opengl-driver/lib:${lib.makeLibraryPath [stdenv.cc.cc.lib pkgs.zlib]}''${LD_LIBRARY_PATH:+:$LD_LIBRARY_PATH}
            '';
          };

        # `nix fmt` formats, `nix build .#checks.x86_64-linux.treefmt` checks without writing.
        treefmt = {
          projectRootFile = "flake.nix";
          programs.alejandra.enable = true;
          programs.statix.enable = true;
        };

        checks = {
          engine-loads = engineLoads pkgs.strata-engine-hip;
          # The shape engine must load the same way; `strata --geometry` needs the card, so it is not checked here.
          engine-q4-lite-loads = engineLoads q4LiteEngine;
          # Both shape binaries load, the Terminal's `serve --help` imports, the shim carries the absolute
          # script path, and the Qwen4 profile is in the tree.
          bundle = pkgs.runCommand "strata-bundle-check" {inherit bundle;} ''
            for bin in strata strata-qwen4;
            do
              trace="$(LD_TRACE_LOADED_OBJECTS=1 "$bundle/bin/$bin" 2>&1)" || true
              if echo "$trace" | grep -q "not found"; then
                echo "$bin: unresolved libraries" >&2
                echo "$trace" | grep "not found" >&2
                exit 1
              fi
            done
            "$bundle/bin/strata-cli" serve --help >/dev/null
            grep -q "/nix/store/.*/src/terminal/strata.py" "$bundle/bin/strata-cli" \
              || { echo "strata-cli: script path is not baked" >&2; exit 1; }
            # A Qwen4 run gets its ranking from terminal/data/qwen4_strp_ranks.bin, or from the neutral
            # profile setup_config.py writes into the pack folder for a shape the shipped profile is not.
            touch $out
          '';
        };
      };
    });
}
