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
      url = "github:lisanna-dettwyler/cargo-dyndrv/mars-link-search";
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
          pcWith = p: pcWithAll [ p ];
          # the same for several packages (the x11 crate probes one .pc per X extension)
          pcWithAll = ps: pc // {
            env = pc.env // {
              PKG_CONFIG_PATH = "${lib.concatMapStringsSep ":" pcClosure ps}:${pcDirs}";
            };
          };
          # star (every build-script tool, libclang for bindgen) plus extra .pc closures searched
          # first: -sys crates that both probe a library absent from pcDirs and generate bindings
          starWith = ps: star // {
            env = star.env // {
              PKG_CONFIG_PATH = "${lib.concatMapStringsSep ":" pcClosure ps}:${pcDirs}";
            };
          };
          # starWith libsodium plus the switch that makes the libsodium-sys crates take the
          # library pkg-config finds instead of configuring their vendored copy
          sodiumPc =
            let
              s = starWith [ pkgs.libsodium ];
            in
            s // { env = s.env // { SODIUM_USE_PKG_CONFIG = "1"; }; };
          # vendored C/C++ built through the cmake crate whose CMakeLists ask for a cmake version
          # CMake 4 no longer accepts ("Compatibility with CMake < 3.5 has been removed"):
          # CMAKE_POLICY_VERSION_MINIMUM lets them configure
          cmakeLegacy = star // {
            env = star.env // {
              CMAKE_POLICY_VERSION_MINIMUM = "3.5";
            };
          };
          # cc-rs and cmake-rs read the target-suffixed compiler variables before HOST_CXX, which the
          # build environment sets to g++; vendored C++ that only builds with clang gets it this way
          withClang = e: e // {
            env = e.env // {
              "CC_${pkgs.stdenv.hostPlatform.rust.rustcTarget}" = "${pkgs.clang}/bin/clang";
              "CXX_${pkgs.stdenv.hostPlatform.rust.rustcTarget}" = "${pkgs.clang}/bin/clang++";
            };
          };
          # the "*" tool set with an interpreter old enough for every pyo3 on crates.io
          pyo3Python = star // {
            env = star.env // {
              PYO3_PYTHON = "${pkgs.python312}/bin/python3";
            };
          };
          # v8 links denoland's prebuilt librusty_v8 (built from the matching V8 checkout, hours of
          # work the build script would otherwise download). RUSTY_V8_ARCHIVE hands it the archive;
          # the build script then copies it next to a cargo target dir that does not exist here, so
          # the unpacked library also goes on the unit's own link search path.
          rustyV8 =
            version: asset: sha256:
            let
              archive = pkgs.fetchurl {
                url = "https://github.com/denoland/rusty_v8/releases/download/v${version}/${asset}";
                inherit sha256;
              };
              unpacked = pkgs.runCommand "rusty-v8-${version}-lib" { } (
                if lib.hasSuffix ".gz" asset then
                  "mkdir -p $out && gzip -dc ${archive} > $out/librusty_v8.a"
                else
                  "mkdir -p $out && cp ${archive} $out/librusty_v8.a"
              );
            in
            star // {
              env = star.env // {
                RUSTY_V8_ARCHIVE = "${archive}";
              };
              linkSearch = [ "${unpacked}" ];
            };
          # utoipa-swagger-ui's build script downloads the swagger-ui release zip it was pinned to;
          # a fixed-output fetch of the same archive is handed over through a file:// URL
          swaggerUi = version: sha256: pkgs.fetchurl {
            url = "https://github.com/swagger-api/swagger-ui/archive/refs/tags/v${version}.zip";
            inherit sha256;
          };
          # build scripts that drive autotools or plain make (jemalloc, vendored Lua)
          # invoke sh and coreutils from their Makefiles; star.path has neither.
          shellScripts = {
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
          # build scripts that copy their vendored C tree out of the crate source before running
          # configure in the copy (`cp -R`/`cp -a` keep the mode bits): the source is read-only in
          # the store, so the copy is too and configure cannot write config.log. This `cp` runs
          # the real one, makes the destination (its last argument) writable and points the
          # `#!/usr/bin/env` scripts in it at a real env: the sandbox has /bin/sh only.
          cpWritable = pkgs.buildPackages.writeShellScriptBin "cp" ''
            ${pkgs.buildPackages.coreutils}/bin/cp "$@" || exit $?
            for dest; do :; done
            ${pkgs.buildPackages.coreutils}/bin/chmod -R u+w -- "$dest" 2>/dev/null || true
            if [ -d "$dest" ]; then
              ${pkgs.buildPackages.findutils}/bin/find "$dest" -type f -perm -u+x -exec \
                ${pkgs.buildPackages.gnused}/bin/sed -i \
                  '1s|^#! */usr/bin/env |#!${pkgs.buildPackages.coreutils}/bin/env |' {} + 2>/dev/null || true
            fi
          '';
          writableCopies = shellScripts // {
            path = [ "${cpWritable}/bin" ] ++ shellScripts.path;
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
            # no background maintenance: `git commit` detaches a `git maintenance run --auto`
            # whose .git/objects/maintenance.lock may or may not still exist when the output
            # is snapshotted, so two builds differed by that one file
            git -c maintenance.auto=false -c gc.auto=0 commit -qm tinycbor
            # the index records inode numbers and ctimes of the checkout, different in every
            # sandbox; a clone needs only objects and refs
            rm -f .git/index .git/objects/maintenance.lock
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
          # 1.1.32 builds the vendored zlib-ng through cmake when a shard enables that feature, so it
          # needs the tool set, not just pkg-config
          "libz-sys" = star;
          # the bundled-sqlcipher feature compiles sqlite against OpenSSL (build.rs honours the split
          # lib/include dirs) and 0.34.0 regenerates its bindings with bindgen, hence the tool set
          "libsqlite3-sys" = star // {
            env = star.env // {
              OPENSSL_LIB_DIR = "${lib.getLib pkgs.openssl}/lib";
              OPENSSL_INCLUDE_DIR = "${lib.getDev pkgs.openssl}/include";
            };
          };
          # libxml 0.3 regenerates its bindings with bindgen, so it needs the tool set (libclang)
          "libxml" = starWith [ pkgs.libxml2 ]; # libxml-2.0, bindgen
          # squire-sqlite3-sys compiles a probe against sqlite3.h, links it with -lsqlite3 from the
          # build script and regenerates its bindings with bindgen
          "squire-sqlite3-sys" =
            let
              s = starWith [ pkgs.sqlite ];
            in
            s // {
              env = s.env // {
                BINDGEN_EXTRA_CLANG_ARGS = "-I${lib.getDev pkgs.sqlite}/include";
                CFLAGS = "-I${lib.getDev pkgs.sqlite}/include";
                LIBRARY_PATH = "${lib.getLib pkgs.sqlite}/lib";
              };
              linkSearch = [ "${lib.getLib pkgs.sqlite}/lib" ];
            };
          "*" = star;
          "jemalloc-sys" = shellScripts;
          "tikv-jemalloc-sys" = shellScripts;
          # vendored Lua 5.4 built by plain make; its Makefile calls sh (shard 1422)
          "suricata-lua-sys" = shellScripts;
          # more autotools build scripts ("`sh` is required to run `configure`"): libffi-sys also
          # runs makeinfo from libffi's Makefile, protobuf-src drives protobuf's configure, mp3lame-sys
          # the vendored lame's
          "libffi-sys" = writableCopies // {
            path = writableCopies.path ++ [ "${lib.getBin pkgs.buildPackages.texinfo}/bin" ];
          };
          # rdkafka-sys copies the vendored librdkafka into OUT_DIR with `cp -a` and builds it
          # there with its configure script and make. Its optional libraries (the gssapi feature
          # wants cyrus-sasl, ...) come from the -sys crates' DEP_*_ROOT when those vendor them;
          # here they are the system ones, so their headers and libraries go on CFLAGS/LDFLAGS,
          # which the build script passes through to configure.
          "rdkafka-sys" =
            let
              libs = with pkgs; [ cyrus_sasl openssl zlib zstd lz4 curl ];
            in
            writableCopies // {
              env = writableCopies.env // {
                CFLAGS = lib.concatMapStringsSep " " (p: "-I${lib.getDev p}/include") libs;
                LDFLAGS = lib.concatMapStringsSep " " (p: "-L${lib.getLib p}/lib") libs;
              };
            };
          "protobuf-src" = shellScripts;
          "mp3lame-sys" = shellScripts;
          # libjpeg-turbo's CMakeLists reads the CPU from `uname -m`; without coreutils on the path
          # CMAKE_SYSTEM_PROCESSOR is empty and its string(TOLOWER) call has no output variable
          "turbojpeg-sys" = shellScripts;
          # mpi-sys probes MPI through mpicc; proofman-common's build script does the same
          "mpi-sys" =
            let
              s = starWith [ pkgs.mpi ];
            in
            s // {
              path = s.path ++ [ "${pkgs.mpi}/bin" ];
              env = s.env // { MPICC = "${pkgs.mpi}/bin/mpicc"; };
            };
          "proofman-common" =
            let
              s = starWith [ pkgs.mpi ];
            in
            s // { path = s.path ++ [ "${pkgs.mpi}/bin" ]; };
          # proofman-starks-lib-c runs the pil2-stark Makefile (sh, make, find), which assigns its
          # own CPPFLAGS/CXXFLAGS, so the gmp, nlohmann_json, libsodium, openssl and MPI headers go
          # through CPATH and the libraries through LIBRARY_PATH / the unit's link search path
          "proofman-starks-lib-c" = shellScripts // {
            path = shellScripts.path ++ [ "${pkgs.mpi}/bin" ];
            env = shellScripts.env // {
              CPATH = "${lib.getDev pkgs.gmp}/include:${pkgs.nlohmann_json}/include:${lib.getDev pkgs.libsodium}/include:${lib.getDev pkgs.openssl}/include:${lib.getDev pkgs.mpi}/include";
              LIBRARY_PATH = "${lib.getLib pkgs.gmp}/lib:${lib.getLib pkgs.libsodium}/lib:${lib.getLib pkgs.openssl}/lib:${lib.getLib pkgs.mpi}/lib";
            };
            linkSearch = [ "${lib.getLib pkgs.gmp}/lib" "${lib.getLib pkgs.libsodium}/lib" "${lib.getLib pkgs.openssl}/lib" "${lib.getLib pkgs.mpi}/lib" ];
          };
          # cmake projects older than CMake 4 accepts (see cmakeLegacy); audiopus_sys 0.1.8 stays red,
          # it copies opus into its output path before that exists
          "audiopus_sys" = cmakeLegacy;
          "shaderc-sys" = cmakeLegacy;
          "olm-sys" = cmakeLegacy;
          # milagro-crypto drives its vendored build with sh and make before cmake
          "milagro-crypto" = cmakeLegacy // { path = shellScripts.path; };
          # px8_plugin_lua builds its vendored lua with make before compiling the glue
          "px8_plugin_lua" = shellScripts;
          # 0.8.3 probes libzmq through pkg-config, 0.11.0 builds the vendored one through cmake
          "zmq-sys" =
            let
              s = starWith [ pkgs.zeromq ];
            in
            s // { env = s.env // { CMAKE_POLICY_VERSION_MINIMUM = "3.5"; }; };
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
          "sn_testnet" = sn-rustfmt;
          "gemachain-storage-proto" = sn-rustfmt;
          "tenebrous-rpc" = sn-rustfmt;
          "miden-node-proto" = sn-rustfmt;
          # p256k1 formats its bindgen output through rustfmt-wrapper, which only looks at RUSTFMT or a
          # rustup toolchain directory
          "p256k1" = sn-rustfmt // {
            env = sn-rustfmt.env // { RUSTFMT = "${lib.getBin pkgs.rustfmt}/bin/rustfmt"; };
          };
          # hamelin_lib generates its parsers with the ANTLR jar it ships, through java
          "hamelin_lib" = star // { path = star.path ++ [ "${lib.getBin pkgs.jre_headless}/bin" ]; };
          # c2rust-ast-exporter compiles a C++ libclang exporter with cmake; its build.rs
          # wants llvm-config and the LLVM/Clang cmake packages + dev headers. nixpkgs'
          # default LLVM (21) is the newest supported by c2rust-build-paths (shard 339).
          "c2rust-ast-exporter" = {
            # shellScripts.path = star + sh/coreutils, needed by tinycbor's make steps
            path = shellScripts.path ++ [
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
          # bhwi-wasm and friends use web-sys's HID/Serial/USB bindings, which are gated behind a
          # plain `#[cfg(web_sys_unstable_apis)]` on top of their features; cargo users pass that
          # in global RUSTFLAGS, dyndrv takes it from the extern entry (rustflags).
          "web-sys" = { rustflags = [ "--cfg" "web_sys_unstable_apis" ]; };
          # xbp -> libxdo -> libxdo-sys: its build script emits only `rustc-link-lib=xdo`, so the
          # unit that finally links needs nixpkgs' xdotool on its search path (the Makefile
          # installs libxdo.so next to the binary). linkSearch rides along to every dependent
          # unit like cargo's rustc-link-search, so one entry covers every shard that pulls the
          # stack (1595); star keeps the build script's path/env since entries do not merge.
          "libxdo-sys" = star // {
            inputs = [ "${pkgs.xdotool}" ];
            linkSearch = [ "${pkgs.xdotool}/lib" ];
          };
          # -sys crates whose build scripts probe a library that is not in the global pcDirs: each
          # entry puts that package's .pc closure on the crate's own PKG_CONFIG_PATH (pcWith) or, when
          # the crate also runs bindgen or cmake, on top of the "*" tool set (starWith).
          "gdkx11-sys" = pcWith pkgs.gtk3; # gdk-x11-3.0.pc ships with gtk3
          "wayland-sys" = pcWith pkgs.wayland; # wayland-client/-server/-cursor/-egl
          # the x11 crate probes one .pc per enabled extension (x11, xcursor, xext, xft, xi, ...)
          "x11" = pcWithAll (
            with pkgs;
            [
              libx11
              libxcursor
              libxext
              libxfixes
              libxft
              libxi
              libxinerama
              libxmu
              libxrandr
              libxrender
              libxpresent
              libxscrnsaver
              libxt
              libxtst
              libxxf86vm
              libxcb
              libglvnd
            ]
          );
          "sasl2-sys" = pcWith pkgs.cyrus_sasl; # libsasl2
          "nettle-sys" = starWith [ pkgs.nettle pkgs.gmp ]; # nettle + hogweed + gmp, then bindgen
          "libspa-sys" = starWith [ pkgs.pipewire ]; # libspa-0.2 (system-deps), bindgen
          "pipewire-sys" = starWith [ pkgs.pipewire ]; # libpipewire-0.3 (system-deps), bindgen
          "libspa" = starWith [ pkgs.pipewire ]; # the safe wrapper probes libspa-0.2 itself too
          "cros-libva" = starWith [ pkgs.libva ]; # libva, bindgen
          "smithay-client-toolkit" = pcWith pkgs.libxkbcommon; # xkbcommon
          "fuser" = pcWithAll [ pkgs.fuse pkgs.fuse3 ]; # fuse, then fuse3
          "tss-esapi-sys" = starWith [ pkgs.tpm2-tss ]; # tss2-esys/-sys/-mu/-tctildr, bindgen
          "ffmpeg-sys-next" = starWith [ pkgs.ffmpeg ]; # libavcodec/libavutil/..., bindgen
          "libheif-sys" = starWith [ pkgs.libheif ]; # libheif (system-deps), bindgen
          "alpm-sys" = starWith [ pkgs.pacman ]; # libalpm
          "pangocairo-sys" = pcWith pkgs.pango; # pangocairo.pc ships with pango
          "tectonic_bridge_icu" = pcWith pkgs.icu; # icu-uc
          "fitsio-sys" = starWith [ pkgs.cfitsio ]; # cfitsio, bindgen behind a feature
          # libnftables1-sys probes libnftables through pkg-config but hands bindgen no include path
          "libnftables1-sys" =
            let
              s = starWith [ pkgs.nftables ];
            in
            s // { env = s.env // { BINDGEN_EXTRA_CLANG_ARGS = "-I${pkgs.nftables}/include"; }; };
          "hyperscan-sys" = starWith [ pkgs.vectorscan ]; # libhs: vectorscan keeps hyperscan's .pc names
          "virt-sys" = pcWith pkgs.libvirt; # libvirt, libvirt-qemu
          "geos-sys" = pcWith pkgs.geos; # geos.pc
          # liteparse-pdfium-sys downloads a pdfium release unless PDFIUM_LIB_PATH / PDFIUM_INCLUDE_PATH
          # name existing directories; on linux it only records the library dir (loaded at runtime)
          "liteparse-pdfium-sys" = star // {
            env = star.env // {
              PDFIUM_LIB_PATH = "${pkgs.pdfium}/lib";
              PDFIUM_INCLUDE_PATH = "${pkgs.emptyDirectory}";
            };
          };
          # hidapi compiles its bundled linux/hid.c against libudev; pkg-config finds the library but
          # cc-rs gets no include path from it, so the header goes on CFLAGS
          "hidapi" = star // {
            env = star.env // {
              CFLAGS = "-I${lib.getDev pkgs.udev}/include";
            };
          };
          # sha3-asm generates its assembly with a perl script
          "sha3-asm" = star // {
            path = star.path ++ [ "${lib.getBin pkgs.buildPackages.perl}/bin" ];
          };
          # pyo3 up to 0.22 refuses the pin's python3 (3.14, "newer than PyO3's maximum supported
          # version"); its build scripts probe the interpreter PYO3_PYTHON names instead
          "pyo3-build-config" = pyo3Python;
          "pyo3-ffi" = pyo3Python;
          # libyang's CMakeLists does find_package(PCRE2) with its own module (find_path/find_library):
          # the cmake crate passes CMAKE_PREFIX_PATH through, so nixpkgs pcre2's dev and lib go there
          "libyang5-sys" = star // {
            env = star.env // {
              CMAKE_PREFIX_PATH = "${lib.getDev pkgs.pcre2}:${lib.getLib pkgs.pcre2}";
            };
          };
          # libsodium-sys, libsodium-sys-stable and rust_sodium-sys configure and compile their
          # vendored libsodium by default and fail in the sandbox ("Unable to compile or find
          # libsodium", "Failed to configure libsodium"); with *_USE_PKG_CONFIG set they link the
          # libsodium pkg-config finds
          "libsodium-sys" = sodiumPc;
          "libsodium-sys-stable" = sodiumPc;
          "rust_sodium-sys" = sodiumPc // { env = sodiumPc.env // { RUST_SODIUM_USE_PKG_CONFIG = "1"; }; };
          # ort-sys downloads a prebuilt onnxruntime unless ORT_STRATEGY=system; nixpkgs ships only the
          # shared library, so the crate is told to link dynamically and finds it through linkSearch (the
          # older build scripts symlink every file in ORT_LIB_LOCATION into a cargo target dir that does
          # not exist here, hence the empty directory)
          # gmp-mpfr-sys configures and builds its vendored gmp/mpfr/mpc: a shell plus m4 for gmp's
          # generated sources
          "gmp-mpfr-sys" = shellScripts // {
            path = shellScripts.path ++ [ "${lib.getBin pkgs.buildPackages.m4}/bin" ];
          };
          # m4ri-sys runs autoreconf on the vendored m4ri: a shell, m4 and libtool's m4 macros
          "m4ri-sys" = shellScripts // {
            path = shellScripts.path ++ [ "${lib.getBin pkgs.buildPackages.m4}/bin" ];
            env = shellScripts.env // { ACLOCAL_PATH = "${pkgs.buildPackages.libtool}/share/aclocal"; };
          };
          # leveldb hard-codes clang warning flags (-Wthread-safety) that g++ rejects; rocksdb 8.x does
          # not compile with gcc 16 and also lacks the <cstdint> include newer libstdc++ demands
          "leveldb-sys" = withClang cmakeLegacy;
          "librocksdb-sys" =
            let
              s = withClang star;
            in
            s // { env = s.env // { CXXFLAGS = "-include cstdint"; }; };
          # PROJ's CMakeLists wants the sqlite3 binary on the path and finds its libraries by path
          "proj-sys" = star // {
            path = star.path ++ [ "${pkgs.buildPackages.sqlite.bin}/bin" ];
            env = star.env // {
              CMAKE_PREFIX_PATH = lib.concatStringsSep ":" [
                "${lib.getDev pkgs.sqlite}"
                "${lib.getLib pkgs.sqlite}"
                "${lib.getDev pkgs.libtiff}"
                "${lib.getLib pkgs.libtiff}"
                "${lib.getDev pkgs.curl}"
                "${lib.getLib pkgs.curl}"
              ];
            };
          };
          "ort-sys" = star // {
            env = star.env // {
              ORT_STRATEGY = "system";
              ORT_LIB_LOCATION = "${pkgs.emptyDirectory}";
              ORT_PREFER_DYNAMIC_LINK = "1";
            };
            linkSearch = [ "${lib.getLib pkgs.onnxruntime}/lib" ];
          };
          # lgbm-sys links a prebuilt LightGBM named by LIGHTGBM_LIB_DIR; dependents link it from the
          # same directory
          "lgbm-sys" = star // {
            env = star.env // { LIGHTGBM_LIB_DIR = "${lib.getLib pkgs.lightgbm}/lib"; };
            linkSearch = [ "${lib.getLib pkgs.lightgbm}/lib" ];
          };
          # rusty_mujoco probes libmujoco and takes its directory from MUJOCO_LIB
          "rusty_mujoco" = star // {
            env = star.env // { MUJOCO_LIB = "${lib.getLib pkgs.mujoco}/lib"; };
            linkSearch = [ "${lib.getLib pkgs.mujoco}/lib" ];
          };
          # libtor-src runs tor's and libevent's autogen/configure from build.rs: a shell, m4 and
          # pkg-config entries for openssl, libevent and zlib
          "libtor-src" =
            let
              s = starWith [ pkgs.openssl pkgs.libevent pkgs.zlib ];
            in
            s // { path = shellScripts.path ++ [ "${lib.getBin pkgs.buildPackages.m4}/bin" ]; };
          # hts-sys compiles the bundled htslib with bzip2 and lzma support but only learns their
          # include paths from DEP_* metadata; the headers go on CFLAGS and the libraries on the
          # unit's link search path
          "hts-sys" = star // {
            env = star.env // { CFLAGS = "-I${lib.getDev pkgs.bzip2}/include -I${lib.getDev pkgs.xz}/include"; };
            linkSearch = [ "${lib.getLib pkgs.bzip2}/lib" "${lib.getLib pkgs.xz}/lib" ];
          };
          # tree-sitter-ggsql ships src/parser.c; without GGSQL_SKIP_GENERATE its build script wants
          # tree-sitter-cli to regenerate it into the (read-only) source tree
          "tree-sitter-ggsql" = star // { env = star.env // { GGSQL_SKIP_GENERATE = "1"; }; };
          # idntkown compiles its Cap'n Proto schema with the capnp binary (capnpc)
          "idntkown" = star // { path = star.path ++ [ "${lib.getBin pkgs.buildPackages.capnproto}/bin" ]; };
          # samael's xmlsec bindings run xmlsec1-config and bindgen over the xmlsec, libxml2 and
          # libxslt headers
          "samael" =
            let
              s = starWith [ pkgs.xmlsec pkgs.libxml2 ];
            in
            s // {
              path = s.path ++ [ "${pkgs.xmlsec.dev}/bin" "${pkgs.xmlsec}/bin" ];
              env = s.env // { BINDGEN_EXTRA_CLANG_ARGS = "-I${lib.getDev pkgs.libxml2}/include/libxml2 -I${lib.getDev pkgs.libxslt}/include"; };
            };
          # libgssapi-sys probes pkg-config for mit-krb5-gssapi (then heimdal-gssapi) and runs bindgen
          # over the headers it reports
          "libgssapi-sys" = starWith [ pkgs.krb5 ];
          # libbpf-sys builds the vendored libbpf with make and links libelf and zlib statically; the
          # vendored-libelf feature additionally needs autoreconf, autopoint, flex, bison and gawk
          "libbpf-sys" =
            let
              s = starWith [ pkgs.elfutils pkgs.zlib ];
            in
            s // {
              path = shellScripts.path ++ [
                "${lib.getBin pkgs.buildPackages.flex}/bin"
                "${lib.getBin pkgs.buildPackages.bison}/bin"
                "${lib.getBin pkgs.buildPackages.gettext}/bin"
                "${lib.getBin pkgs.buildPackages.m4}/bin"
              ];
              linkSearch = [ "${lib.getLib pkgs.elfutils}/lib" "${pkgs.zlib.static}/lib" ];
            };
          "registry+https://github.com/rust-lang/crates.io-index#utoipa-swagger-ui@9.0.2" = star // {
            env = star.env // {
              SWAGGER_UI_DOWNLOAD_URL = "file://${swaggerUi "5.17.14" "1p6cf4zf3jrswqa9b7wwgxhp3ca2v5qrzxzfp8gv35r0h78484j8"}";
            };
          };
          "registry+https://github.com/rust-lang/crates.io-index#utoipa-swagger-ui@10.0.2" = star // {
            env = star.env // {
              SWAGGER_UI_DOWNLOAD_URL = "file://${swaggerUi "5.32.6" "151km8lb7vziw99zkwg3jrpqkwhqzjqpwm367y1rmdar2l4pxh5k"}";
            };
          };
        }
        // lib.optionalAttrs pkgs.stdenv.hostPlatform.isx86_64 {
          # the v8 crate links denoland's prebuilt librusty_v8 and downloads it in build.rs (no
          # network in the sandbox): RUSTY_V8_ARCHIVE points it at the same release asset fetched as
          # a fixed-output derivation, one entry per pinned version (the asset name changed to .a.gz
          # at 0.89). x86_64-linux only; the entry is keyed by package id so other versions are untouched.
          "registry+https://github.com/rust-lang/crates.io-index#v8@0.36.0" = rustyV8 "0.36.0" "librusty_v8_release_x86_64-unknown-linux-gnu.a" "0256b7693e685eb63ec70cd77c1fa92ebea0c5fa121dc31e9fd7a509b752f665";
          "registry+https://github.com/rust-lang/crates.io-index#v8@0.38.1" = rustyV8 "0.38.1" "librusty_v8_release_x86_64-unknown-linux-gnu.a" "bd191be59ac839848a6bce146ec243f8eb9ad30bdeedfd587f790c83f9246126";
          "registry+https://github.com/rust-lang/crates.io-index#v8@0.43.1" = rustyV8 "0.43.1" "librusty_v8_release_x86_64-unknown-linux-gnu.a" "c6c295dff317c1013138de41ab5a9151284f574c1712d50707f0d356357259f4";
          "registry+https://github.com/rust-lang/crates.io-index#v8@0.49.0" = rustyV8 "0.49.0" "librusty_v8_release_x86_64-unknown-linux-gnu.a" "97af8d74ccd823daf668753bfce5216e099cfcb9806631052fccbc1ab27e117f";
          "registry+https://github.com/rust-lang/crates.io-index#v8@0.60.1" = rustyV8 "0.60.1" "librusty_v8_release_x86_64-unknown-linux-gnu.a" "3fc1fe5c9aabb7d8dd28cf3ce4bd5ea4c95da7eb2dc26130fb41ad776c77af88";
          "registry+https://github.com/rust-lang/crates.io-index#v8@0.71.2" = rustyV8 "0.71.2" "librusty_v8_release_x86_64-unknown-linux-gnu.a" "402a8225d35a38b5e080819084b395fcdbdb31e6df0378358b2881b643c34bd0";
          "registry+https://github.com/rust-lang/crates.io-index#v8@0.83.2" = rustyV8 "0.83.2" "librusty_v8_release_x86_64-unknown-linux-gnu.a" "44935dcb98d164addd4e0ac7b16b996401d4cb2d44a20c8d36e05e919dc0aeb9";
          "registry+https://github.com/rust-lang/crates.io-index#v8@0.89.0" = rustyV8 "0.89.0" "librusty_v8_release_x86_64-unknown-linux-gnu.a.gz" "5f15f7c772c18892bbebc82fcc8b15eda2a6e989f974b4b72c835d0ce5230c65";
          "registry+https://github.com/rust-lang/crates.io-index#v8@0.90.1" = rustyV8 "0.90.1" "librusty_v8_release_x86_64-unknown-linux-gnu.a.gz" "9441afc4163dd5c83818e4d40a82e729e64e70a3a5fac74049efeafacddea643";
          "registry+https://github.com/rust-lang/crates.io-index#v8@0.91.1" = rustyV8 "0.91.1" "librusty_v8_release_x86_64-unknown-linux-gnu.a.gz" "d89fd80d3b52097a369ec3b42f1ea626a29216eda151cf0798d00bd920fd2262";
          "registry+https://github.com/rust-lang/crates.io-index#v8@0.93.1" = rustyV8 "0.93.1" "librusty_v8_release_x86_64-unknown-linux-gnu.a.gz" "b6d6f0231ccc82285fc308e1deeb2eec5c554f02ededc79753e3326b15df9319";
          "registry+https://github.com/rust-lang/crates.io-index#v8@0.106.0" = rustyV8 "0.106.0" "librusty_v8_release_x86_64-unknown-linux-gnu.a.gz" "8cb625fc2269d99f94b7aa99961eaef82b51f0a37e4e835307eef642755b20a3";
          "registry+https://github.com/rust-lang/crates.io-index#v8@130.0.7" = rustyV8 "130.0.7" "librusty_v8_release_x86_64-unknown-linux-gnu.a.gz" "a6476cb94e9b0247081c465424eb793d77732b8db80848132d78cbb50f34b75d";
          "registry+https://github.com/rust-lang/crates.io-index#v8@137.3.0" = rustyV8 "137.3.0" "librusty_v8_release_x86_64-unknown-linux-gnu.a.gz" "a2681fde53018abd3366018f132617dd598002df78f156c7bc6d2ff608b56567";
          "registry+https://github.com/rust-lang/crates.io-index#v8@145.0.0" = rustyV8 "145.0.0" "librusty_v8_release_x86_64-unknown-linux-gnu.a.gz" "7215753c0c78d141f752d7b993794bae07e18a1dfd466dcaa84fa64e76bacac1";
          "registry+https://github.com/rust-lang/crates.io-index#v8@147.4.0" = rustyV8 "147.4.0" "librusty_v8_release_x86_64-unknown-linux-gnu.a.gz" "09ddef6c51192afff0541131a0ef9c00f83185d2391daab180382a3abf36ac95";
          "registry+https://github.com/rust-lang/crates.io-index#v8@149.2.0" = rustyV8 "149.2.0" "librusty_v8_release_x86_64-unknown-linux-gnu.a.gz" "8aed98637db7e77dc8bfb8bb4759ec5bde472d0bf7943f58e0e62a350945c559";
          "registry+https://github.com/rust-lang/crates.io-index#v8@149.4.0" = rustyV8 "149.4.0" "librusty_v8_release_x86_64-unknown-linux-gnu.a.gz" "e4f6c8478b2c19bf237ca05b5c20ec89abe640e73f684cd6bafc68844f5e9c15";
          "registry+https://github.com/rust-lang/crates.io-index#v8@150.4.0" = rustyV8 "150.4.0" "librusty_v8_release_x86_64-unknown-linux-gnu.a.gz" "5869fdb7071b1f21f200a97ce97d20125877e0f31cd802ed99de2c53f488b06c";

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
          # Every crate version of the index as a flat package next to the shards:
          # `nix build .#serde-1_0_229` (the version's dots become underscores, dashes stay:
          # `tokio-util-0_7_1`, `foo-1_0_0-alpha_1`) and `nix build .#serde` for the version
          # shards/latest.json names (the newest stable, non-yanked one; tools/gen-index.py writes
          # both files from the locks). The attribute is the crate's output of its shard's
          # `crates.drv` (see exposeCrates). The index stays the source of truth: an attribute name
          # cannot be split back into crate and version (`md-5-0_10_6`). Shard numbers win on a
          # name clash so CI keeps building `.#<n>`.
          index = builtins.fromJSON (builtins.readFile ./shards/index.json);
          latest = builtins.fromJSON (builtins.readFile ./shards/latest.json);
          crateOf = name: version: d.${index.${name}.${version}}.crate "${name}-${version}";
          versioned = builtins.listToAttrs (
            builtins.concatMap (
              name:
              map (version: {
                name = "${name}-${builtins.replaceStrings [ "." ] [ "_" ] version}";
                value = crateOf name version;
              }) (builtins.attrNames index.${name})
            ) (builtins.attrNames index)
          );
          aliases = builtins.mapAttrs crateOf latest;
        in
        versioned // aliases // d
      );

      # The same crates as a nested view, `nix build .#crates.serde."1.0.229"` (legacyPackages, so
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
