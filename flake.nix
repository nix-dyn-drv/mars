{
  description = "MARS - Massive Assortment of Rust Stuff";

  inputs = {
    nixpkgs.url = "github:NixOS/nixpkgs/nixpkgs-unstable";
    rust-overlay = {
      url = "github:oxalica/rust-overlay";
      inputs.nixpkgs.follows = "nixpkgs";
    };
    cargo-dyndrv = {
      # Lisanna's fork, branch `mars`: upstream PR 4 plus the shard fixes and the `crates.drv`
      # output (`exposeCrates`); its overlay provides buildDynamicCrate.
      url = "github:lisanna-dettwyler/cargo-dyndrv/refs/pull/1/head";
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
                git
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
          # bhwi-wasm and friends use web-sys's HID/Serial/USB bindings, which are gated behind a
          # plain `#[cfg(web_sys_unstable_apis)]` on top of their features; cargo users pass that
          # in global RUSTFLAGS, dyndrv takes it from the extern entry (rustflags).
          "web-sys" = { rustflags = [ "--cfg" "web_sys_unstable_apis" ]; };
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
        "1595" = pkgs: {
          extern = {
            # xbp pulls the `libxdo`/`libxdo-sys` FFI stack; libxdo-sys just emits `-lxdo` with no
            # search path, so the final dummy bin needs -L into nixpkgs' xdotool (its Makefile
            # installs libxdo.so alongside the binary). Keyed by bare name: the root package is MARS.
            "MARS" = {
              inputs = [ "${pkgs.xdotool}" ];
              rustflags = [ "-L${pkgs.xdotool}/lib" ];
            };
          };
        };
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

      overlays.default = cargo-dyndrv.overlays.default;

      packages = eachDefaultSystem [ (import rust-overlay) cargo-dyndrv.overlays.default ] (
        pkgs: system:
        let
          dir = builtins.readDir ./shards;
          shards = nixpkgs.lib.filterAttrs (n: v: v == "directory") dir;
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
                # every registry crate of the lock file as `<shard>.crate "<name>-<version>"`
                exposeCrates = true;
              }
              // override
              // {
                extern = (externFor pkgs) // (override.extern or { });
              }
            )
          ) shards;
        in
        d
      );

      # Top-level access to every crate: `nix build .#crates.serde."1.0.228"` (legacyPackages, so
      # `nix flake show` does not walk the 460k entries). shards/index.json (tools/gen-index.py,
      # regenerated with the locks) says which shard carries a crate version; the attribute links
      # that crate's output of the shard's `crates.drv` (see exposeCrates), whatever the shard's size.
      legacyPackages = eachDefaultSystem [ ] (
        pkgs: system:
        let
          index = builtins.fromJSON (builtins.readFile ./shards/index.json);
        in
        {
          crates = builtins.mapAttrs (
            name:
            builtins.mapAttrs (
              version: shard: self.packages.${system}.${shard}.crate "${name}-${version}"
            )
          ) index;
        }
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
