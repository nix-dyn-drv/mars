{
  description = "MARS - Massive Assortment of Rust Stuff";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";
    rust-overlay = {
      url = "github:oxalica/rust-overlay";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    cargo-dyndrv = {
      url = "github:obsidiansystems/cargo-dyndrv/refs/pull/4/head";
      inputs.nixpkgs.follows = "nixpkgs";
    };
  };

  outputs =
    {
      self,
      nixpkgs,
      rust-overlay,
      cargo-dyndrv,
      ...
    }:
    let
      # Fixes for cargo-dyndrv (PR 4 head) found while building the shards, carried as a patch until they
      # land upstream: `--cap-lints allow` for registry crates, one crate type per unit,
      # CARGO_MANIFEST_LINKS for build scripts, extern entries matched by bare crate name.
      marsOverlay = final: prev: {
        cargo-dyndrv = prev.cargo-dyndrv.overrideAttrs (o: {
          patches = (o.patches or [ ]) ++ [ ./patches/cargo-dyndrv-mars.patch ];
        });
      };

      # Default extern map: system libraries for the -sys crates seen so far, found through pkg-config
      # inside the sandbox. Keys are bare crate names (extern-by-name fix above), so one entry covers
      # every version in a lock file; per-shard `overrides` (exact package ids) are merged on top.
      externFor =
        pkgs:
        let
          lib = pkgs.lib;
          # nixpkgs puts .pc files in lib/pkgconfig or share/pkgconfig (zlib uses the latter)
          pcDirs = lib.concatMapStringsSep ":" (p: "${lib.getDev p}/lib/pkgconfig:${lib.getDev p}/share/pkgconfig") (
            with pkgs;
            [
              openssl
              dbus
              sqlite
              zlib
              libgit2
              libssh2
              alsa-lib
              udev
              glib
              freetype
              expat
              fontconfig
              curl
              libusb1
              libxml2
              bzip2
              xz
              zstd
            ]
          );
          pc = {
            path = [ "${lib.getBin pkgs.buildPackages.pkg-config}/bin" ];
            env = {
              PKG_CONFIG_PATH = pcDirs;
              PKG_CONFIG = lib.getExe pkgs.buildPackages.pkg-config;
            };
          };
          # "*" applies to every unit without a more specific entry (cargo-dyndrv
          # wildcard fix): the common build-script tools and the variables their
          # crates read (protoc, libclang for bindgen, cmake, pkg-config).
          star = {
            path = map (p: "${lib.getBin p}/bin") (
              with pkgs.buildPackages;
              [
                pkg-config
                cmake
                protobuf
                python3
                gnumake
                autoconf
                automake
                libtool
                nasm
                clang
              ]
            );
            env = {
              PKG_CONFIG_PATH = pcDirs;
              PKG_CONFIG = "${pkgs.buildPackages.pkg-config}/bin/pkg-config";
              PROTOC = "${pkgs.buildPackages.protobuf}/bin/protoc";
              LIBCLANG_PATH = "${pkgs.llvmPackages.libclang.lib}/lib";
            };
          };
          # dev pkgconfig dirs of a package plus everything it propagates: pkg-config
          # resolves `Requires` transitively and needs every .pc on the path (pango.pc
          # requires harfbuzz, which requires glib, ...)
          pcClosure = p:
            let
              go = seen: queue:
                if queue == [ ] then seen
                else
                  let
                    head = builtins.head queue;
                    # attribute names may not carry store-path context, so key on the name
                    key = lib.getName head;
                  in
                  if seen ? "${key}" then go seen (builtins.tail queue)
                  else
                    go (seen // { "${key}" = head; })
                      (
                        builtins.tail queue
                        ++ builtins.filter lib.isDerivation (head.propagatedBuildInputs or [ ])
                      );
              dirs = p': "${lib.getDev p'}/lib/pkgconfig:${lib.getDev p'}/share/pkgconfig";
            in
            lib.concatMapStringsSep ":" dirs (builtins.attrValues (go { } [ p ]));
          # like `pc` but with one extra package's .pc closure searched first, for deps
          # too heavy to put in the global pcDirs (which every build script sees)
          pcWith = p: pc // {
            env = pc.env // {
              PKG_CONFIG_PATH = "${pcClosure p}:${pcDirs}";
            };
          };
          # jemalloc's build.rs drives an autotools configure+make through sh, so
          # its build script needs a shell and the coreutils the scripts call.
          jemalloc = {
            path = star.path ++ map (p: "${lib.getBin p}/bin") (
              with pkgs.buildPackages;
              [
                bash
                coreutils
                gawk
                gnused
                gnugrep
                diffutils
                findutils
                binutils
              ]
            );
            env = star.env;
          };
          # these crates' build scripts format generated code with rustfmt
          sn-rustfmt = {
            path = star.path ++ [ "${lib.getBin pkgs.rustfmt}/bin" ];
            env = star.env;
          };
          # c2rust-ast-exporter's CMakeLists clones tinycbor at a pinned commit; the sandbox
          # has no network, so serve that exact source as a local git repo (on branch `mars`)
          # and force the repo URL/tag through a cmake initial-cache file, since the crate's
          # build.rs gives no -D passthrough but honors CMAKE_TOOLCHAIN_FILE.
          tinycborGit = pkgs.runCommand "tinycbor-git-for-c2rust" {
            nativeBuildInputs = [ pkgs.git ];
          } ''
            mkdir -p $out
            tar xzf ${pkgs.fetchurl {
              url = "https://github.com/intel/tinycbor/archive/d393c16f3eb30d0c47e6f9d92db62272f0ec4dc7.tar.gz";
              sha256 = "sha256-oZ06wL3nVjVn0rzg774iwqIz87TueGEiYspGO8hCpbc=";
            }} --strip-components=1 -C $out
            cd $out
            export GIT_AUTHOR_NAME=mars GIT_AUTHOR_EMAIL=mars@invalid \
                   GIT_COMMITTER_NAME=mars GIT_COMMITTER_EMAIL=mars@invalid \
                   GIT_AUTHOR_DATE='@0 +0000' GIT_COMMITTER_DATE='@0 +0000'
            git init -q -b mars
            git add -A
            git commit -qm tinycbor
          '';
          tinycborCache = pkgs.writeText "c2rust-tinycbor-cache.cmake" ''
            set(TINYCBOR_REPO "${tinycborGit}" CACHE STRING "" FORCE)
            set(TINYCBOR_TAG "mars" CACHE STRING "" FORCE)
          '';
          # ast-exporter's build.rs emits rustc-link-search only for its LLVM_LIB_DIR, but
          # nixpkgs splits libLLVM* (llvm.lib) from the clang libs (clang-unwrapped.lib);
          # merge them so the -lclang-cpp / -lLLVM-21 it requests resolve at link time.
          clangLlvmLibs = pkgs.symlinkJoin {
            name = "c2rust-clang-llvm-libs";
            paths = [
              (lib.getLib pkgs.llvmPackages.clang-unwrapped)
              (lib.getLib pkgs.llvmPackages.llvm)
            ];
          };
        in
        lib.genAttrs [
          "openssl-sys"
          "libdbus-sys"
          "libsqlite3-sys"
          "libz-sys"
          "libgit2-sys"
          "libssh2-sys"
          "alsa-sys"
          "libudev-sys"
          "glib-sys"
          "gobject-sys"
          "gio-sys"
          "freetype-sys"
          "expat-sys"
          "servo-fontconfig-sys"
          "fontconfig-sys"
          "yeslogic-fontconfig-sys"
          "curl-sys"
          "libusb1-sys"
          "libxml"
          "bzip2-sys"
          "lzma-sys"
          "zstd-sys"
        ] (_: pc)
        // {
          "openssl-sys" = pc // {
            env = pc.env // {
              OPENSSL_NO_VENDOR = "1";
            };
          };
          "*" = star;
          "jemalloc-sys" = jemalloc;
          "tikv-jemalloc-sys" = jemalloc;
          # probes smbclient via pkg-config; samba is too heavy for the global pcDirs
          "pavao-sys" = pcWith pkgs.samba;
          # nixpkgs pcsclite ships no .pc; pcsc-sys build.rs honours PCSC_LIB_DIR instead
          "pcsc-sys" = {
            path = [ ];
            env = {
              PCSC_LIB_DIR = "${lib.getLib pkgs.pcsclite}/lib";
            };
          };
          "atk-sys" = pcWith pkgs.atk;
          "cairo-sys-rs" = pcWith pkgs.cairo;
          "gdk-pixbuf-sys" = pcWith pkgs.gdk-pixbuf;
          "gdk-sys" = pcWith pkgs.gtk3;
          "gtk-sys" = pcWith pkgs.gtk3;
          "pango-sys" = pcWith pkgs.pango;
          "soup3-sys" = pcWith pkgs.libsoup_3;
          "javascriptcore-rs-sys" = pcWith pkgs.webkitgtk_4_1;
          "webkit2gtk-sys" = pcWith pkgs.webkitgtk_4_1;
          "sn_protocol" = sn-rustfmt;
          "sn_service_management" = sn-rustfmt;
          # c2rust-ast-exporter compiles a C++ libclang exporter with cmake; its build.rs
          # wants llvm-config and the LLVM/Clang cmake packages + dev headers. nixpkgs'
          # default LLVM (21) is the newest supported by c2rust-build-paths (shard 339).
          "c2rust-ast-exporter" = {
            # jemalloc.path = star + sh/coreutils, needed by tinycbor's make steps
            path = jemalloc.path ++ [
              "${lib.getDev pkgs.llvmPackages.llvm}/bin"
              "${lib.getBin pkgs.git}/bin"
              "${lib.getBin pkgs.patch}/bin"
            ];
            env = star.env // {
              LLVM_CONFIG_PATH = "${lib.getDev pkgs.llvmPackages.llvm}/bin/llvm-config";
              LLVM_LIB_DIR = "${clangLlvmLibs}/lib";
              CMAKE_LLVM_DIR = "${lib.getDev pkgs.llvmPackages.llvm}/lib/cmake/llvm";
              CMAKE_CLANG_DIR = "${lib.getDev pkgs.llvmPackages.clang-unwrapped}/lib/cmake/clang";
              CMAKE_TOOLCHAIN_FILE = tinycborCache;
              GIT_CONFIG_NOSYSTEM = "1";
              GIT_CONFIG_COUNT = "1";
              # the store repo is root-owned; builders run as nixbld
              GIT_CONFIG_KEY_0 = "safe.directory";
              GIT_CONFIG_VALUE_0 = "*";
            };
          };
        };

      eachDefaultSystem =
        overlays: function:
        nixpkgs.lib.genAttrs
          [
            "x86_64-linux"
            "aarch64-linux"
            "aarch64-darwin"
          ]
          (
            system:
            let
              pkgs = import nixpkgs { inherit system overlays; };
            in
            function pkgs system
          );
    in
    {
      overrides = {
        "308" = pkgs: {
          extern = {
            # pbc-ffi vendors the pbc headers but its bridge includes <gmp.h>; cc-rs takes the
            # header path from CFLAGS. Only the rlib is built here, so no link flags are needed.
            "pbc-ffi" = {
              inputs = [ "${pkgs.lib.getDev pkgs.gmp}" ];
              env = {
                CFLAGS = "-I${pkgs.lib.getDev pkgs.gmp}/include";
              };
            };
          };
        };
        "700" = pkgs: {
          extern = {
            "registry+https://github.com/rust-lang/crates.io-index#libssh2-sys@0.3.4" = {
              path = [ "${pkgs.lib.getBin pkgs.buildPackages.pkg-config}/bin" ];
              env = {
                PKG_CONFIG_PATH = "${pkgs.lib.getDev pkgs.libssh2}/lib/pkgconfig";
                PKG_CONFIG = pkgs.lib.getExe pkgs.buildPackages.pkg-config;
		PROFILE = "default";
              };
            };
            "registry+https://github.com/rust-lang/crates.io-index#ring@0.17.14" = {
              env = {
                CARGO_MANIFEST_LINKS = "ring_core_0_17_14_";
              };
            };
            "registry+https://github.com/rust-lang/crates.io-index#openssl-sys@0.9.118" = {
              path = [ "${pkgs.lib.getBin pkgs.buildPackages.pkg-config}/bin" ];
              env = {
                PKG_CONFIG_PATH = "${pkgs.lib.getDev pkgs.openssl}/lib/pkgconfig";
                PKG_CONFIG = pkgs.lib.getExe pkgs.buildPackages.pkg-config;
              };
            };
          };
        };
      };

      overlays.default = nixpkgs.lib.composeManyExtensions [
        cargo-dyndrv.overlays.default
        marsOverlay
      ];

      packages = eachDefaultSystem [ (import rust-overlay) (cargo-dyndrv.overlays.default) marsOverlay ] (
        pkgs: system:
        let
          dir = builtins.readDir ./shards;
          d = builtins.mapAttrs (
            n: v:
            let
              override = (self.overrides."${n}" or (x: { })) pkgs;
            in
            pkgs.buildDynamicCrate (
              {
                pname = "shard-${n}";
                version = "unstable";
                src = builtins.path {
                  name = "src";
                  path = ./shards + "/${n}";
                };
                preBuild = ''
                  cp ${./src}/main.rs ./src
                  sed -i 's#/dev/null#./src#' Cargo.toml
                  cat Cargo.toml
                '';
                # env.RUSTFLAGS = "-D warnings -A mismatched_lifetime_syntaxes";
                cargoLock.lockFile = ./shards + "/${n}/Cargo.lock";
                outputs = [ "dummy" ];
              }
              // override
              // {
                extern = (externFor pkgs) // (override.extern or { });
              }
            )
          ) dir;
        in
        d
      );

      devShells = eachDefaultSystem [ (import rust-overlay) ] (
        pkgs: system: {
          default = pkgs.mkShell.override { stdenv = pkgs.clangStdenv; } {
            packages = with pkgs; [
              openssl
              pkg-config
              parallel
              findutils
              flock
              jq
              rust-bin.stable.latest.default
              (rustPlatform.buildRustPackage {
                pname = "index-select";
                version = "0.1.0";
                src = ./tools/index-select;
                cargoLock.lockFile = ./tools/index-select/Cargo.lock;
                # The cargo crate links these; nixpkgs disallows vendoring them.
                nativeBuildInputs = [ pkg-config ];
                buildInputs = [
                  openssl
                  libgit2
                  libssh2
                  sqlite
                  zlib
                ];
              })
              (writeShellScriptBin "gen-crates" ''
                set -euo pipefail

                # One package per shard, each with its own Cargo.lock; see tools/index-select.
                # shards/resolved.tsv caches the per-crate resolutions; delete it after updating the index.
                index-select crates.io-index shards
              '')
            ];
          };
        }
      );
    };
}
