---
name: build-a-mars-shard
description: Build, debug, and fix a MARS crate shard (nix build .#N) — extern/override fixes for system deps, failure taxonomy, and how to prove a shard works.
---

# Building a MARS shard

A shard is `shards/<N>/` — one dummy package (`MARS`, bin `dummy`, `path = "/dev/null"`) whose
`[dependencies]` pin an exact version of every crate assigned to that shard, plus the generated
`Cargo.lock`. `flake.nix` turns each directory into a package attr named after the number, built with
`pkgs.buildDynamicCrate`; cargo-dyndrv emits one dynamic derivation per crate unit.

## Prerequisites (check once per machine)

- nix with `nix-command flakes ca-derivations impure-derivations dynamic-derivations` in
  `experimental-features`. Upstream nix ≥ 2.31 pre builds the DDs here; CI instead remote-builds onto
  the Slurm cluster through nsh (`--store nsh://`, see `.github/workflows/build.yml`).
- Network for flake inputs: pinned nixpkgs-unstable, oxalica/rust-overlay, and
  `github:obsidiansystems/cargo-dyndrv/refs/pull/4/head` plus `patches/cargo-dyndrv-mars.patch`.
- The `crates.io-index` submodule is only needed to regenerate shards (`gen-crates`), not to build one.

## Build and prove

```bash
nix eval --raw '.#1599.dummy.outPath'          # fast evaluation check (prints a DD path that does not exist yet)
nix build --no-link --print-out-paths -L '.#1599'   # real build; prints .../shard-1599-unstable-dummy
<that-path>/dummy                              # must print "Hello, world!"
ls /nix/store/*-syn-*                          # per-crate outputs: lib<name>.rlib + .rmeta  ← the cacheable artifacts
```

Pick a target by size when triaging: `grep -c '^\[\[package\]\]' shards/*/Cargo.lock | sort -t: -k2 -n`.

Sweep many shards cheaply (each failure is isolated, keep-going semantics per invocation):

```bash
for s in 1006 1599 ...; do nix build --no-link ".#$s" 2>&1 \
  | grep -E 'error:|panicked|No such file|not found|Could not run' > /tmp/err.$s; done
```

## Reading a failure

The cascade prints four `Cannot build` lines; only the **lowest** one is real — `<crate>-<ver>.drv`.
The `-src.drv`, `cargo-dyndrv-build-dummy.drv` and `shard-N-unstable.drv` lines just say
"1 dependency failed". Full output:

```bash
nix log /nix/store/<hash>-<crate>-<ver>.drv
ls -d /nix/store/*-<crate>-<ver>-src   # the crate's build.rs, read it before guessing
crates.io-index/<shard>/<name>         # index JSON: jq 'select(.vers=="X") | .features,.deps' — who forces a feature
```

## Fixing a system dependency (the supported mechanism)

Two layers of extern config (`ExternConfig { inputs, env, path }`):

- `externFor pkgs` in `flake.nix`: default map. Bare crate-name keys (`"openssl-sys"`) cover every
  version in the lock; a `"*"` entry gives every build script pkg-config, cmake, protoc, python3,
  make, autotools, nasm, clang on `PATH` plus `PKG_CONFIG_PATH`, `PROTOC`, `LIBCLANG_PATH`.
- `self.overrides."<N>" = pkgs: { extern = { ... }; }`: per-shard, merged on top. Keys may be bare
  crate names or exact package ids (`"registry+https://github.com/rust-lang/crates.io-index#ring@0.17.14"`).

Recipe for a build script that cannot find a library. **Prefer the pkg-config mechanism**: it is what
the `"*"` entry already gives every build script, and one `externFor` line covers all shards; reserve
per-shard CFLAGS for when probing is provably impossible:

1. Read its `build.rs` in the store to see how it probes (pkg-config? cc-rs + hardcoded include?
   cmake? plain `Command::new`).
2. Probes via pkg-config → add the crate name to `externFor`'s list and the package to `pcDirs`.
   Only when a probing crate actually needs it: `pcDirs` is part of the `"*"` extern env, so adding
   one package invalidates every build-script derivation in every shard.
3. Probing impossible (cc-rs has no pkg-config support at all — grep for `pkg.config` finds nothing
   in its source — and the crate's build.rs doesn't call it) → per-shard entry:
   `inputs = [ "${pkgs.lib.getDev pkgs.gmp}" ]` plus
   `env.CFLAGS = "-I${pkgs.lib.getDev pkgs.gmp}/include";` (`CFLAGS` is the only env cc-rs forwards
   to the compiler). Tested on 308: `inputs` + global `PKG_CONFIG_PATH` alone still fails with
   `gmp.h: No such file or directory`.
4. Needs a tool at build time → add it to the `"*"` entry's `path`, or set an env var like `PROTOC`.
5. Only rlibs are compiled here, so link flags (`rustc-link-lib`) are usually unnecessary — compile-time
   headers and tools are what matter.

Worked example (shard 308, pbc-ffi needing `<gmp.h>`), added to `flake.nix`:

```nix
"308" = pkgs: {
  extern = {
    "pbc-ffi" = {
      inputs = [ "${pkgs.lib.getDev pkgs.gmp}" ];
      env = { CFLAGS = "-I${pkgs.lib.getDev pkgs.gmp}/include"; };
    };
  };
};
```

## Fixing bad resolutions in Cargo.lock (no extern involved)

Symptom: a crate compiles against the wrong version of a dependency — E0425/E0308/E0599 naming an
API that exists only in some other version, or `error: no matching package` during dyndrv's offline
re-resolution. The lock is generated by `index-select` picking newest-compatible; hand-edits are the
accepted fix (CI diffs `shards/*/Cargo.lock`).

Recipe (worked on 573: embly-wrapper vendors protoc-rust-2.10-generated code referencing
`::protobuf::VERSION_2_10_0`, but protobuf only emits `VERSION_<own version>` from its build.rs, so
the whole stack must be pinned to exactly 2.10.0):

1. Find the forcing edge: `awk '/^\[\[package\]\]/{name=""} /^name = /{...} /^ "dep",/{print name}' shards/N/Cargo.lock`.
2. Read requirements from the index JSON (`jq 'select(.vers=="X") | .deps'`); pick versions whose
   `=`/caret reqs close the loop (protoc-rust 2.10.0 pins protobuf/codegen/protoc `= 2.10.0`).
3. Rewrite each stack entry's `version` + `checksum` (cksum from the index JSON, or
   `curl static.crates.io/crates/<n>/<n>-<v>.crate`) and fix its `dependencies = [...]` list to the
   chosen version's actual deps. Use `"name ver"` keys when the lock holds several versions of a name.
4. Add any newly-required transitive packages (alphabetical position, full metadata from the index;
   copy an entry from another shard's lock if unsure). Orphaned entries cargo prunes silently — leave them.
5. Rebuild `.#N` and run `dummy`.

Downgrade-the-consumer variant: when crate A under-declares a dep bound (pest 2.x wanting memchr ≥2.4
while nom pins `<2.4`), check the vendored source (`grep -rn 'memchr::' src/`) for what it actually
uses, then pin A to the newest version whose declared bounds fit.

Dead ends in this class: a direct `=`-pin in the shard's Cargo.toml to an old crate whose best
compatible dep version fails on current rustc (631: `pact_verifier_ffi = "=0.0.6"` → pact_models
`^0.0` caps at 0.0.5, E0283 on rustc 1.99). Not fixable without changing the pin.

## Failure taxonomy (what not to waste time on)

| symptom | class | action |
|---|---|---|
| `Could not run pkg-config …` / missing `.pc` | system dep not declared | extend `externFor` (`pcDirs` + crate name) |
| `fatal error: <x>.h: No such file or directory` | cc-rs/raw gcc header gap | check whether the build.rs can probe (pkg-config → `pcDirs` entry); if not, per-shard extern with `inputs` + `CFLAGS` (see 308) |
| build.rs unwraps `PROFILE`, `NUM_JOBS`, `RUSTDOC`, `CARGO_ENCODED_RUSTFLAGS`, `CARGO_MANIFEST_LINKS` | missing cargo env | already fixed by `patches/cargo-dyndrv-mars.patch`; extend the patch if a new var shows up |
| `has unexpected crate types, ["cdylib","rlib"]` | multi-type unit | already fixed (`pick_crate_type` builds it as `lib`) |
| `#![deny(warnings)]` trips on newer rustc | lint noise | already fixed (`--cap-lints allow` for registry crates) |
| `sh: command not found`, `configure: No such file or directory` in build.rs output | autotools flow needs a shell; `"*"` has autoconf/make but no bash/coreutils | crate-name-keyed extern entry = star path ++ `[bash coreutils gawk gnused gnugrep diffutils findutils binutils]` (flake.nix `jemalloc` for jemalloc-sys/tikv-jemalloc-sys, shard 1001) |
| build.rs unwraps `DEP_<LINKS>_*` → `NotPresent` (wasmtime-wasi ← wasi-common `links = "wasi-common-19"`, shard 1012) | cargo-dyndrv does not propagate custom metadata from dependency build scripts to dependent build scripts | tooling gap: extend the dyndrv patch, else exclude |
| `.crate` download 404 despite an index entry (tauri-plugin-zsuite-assistant 0.2.0, shard 1079) | tarball deleted from crates.io | dead end unless another version resolves |
| `VcpkgNotFound`, or build.rs demands a vcpkg tree (shard 1216 / sdl2-sys via red-sdl's `use-vcpkg`) | features force vcpkg discovery; extern cannot redirect it, no build-script skip exists | exclude the crate from shards, or provide real vcpkg provisioning — new machinery, not an override |
| "requires a nightly or dev version of Rust" (pyo3 0.8.5), "older versions of wasm-bindgen are incompatible" (shard 1370) | crate too old for the pinned stable rustc | needs per-shard toolchain pinning or exclusion |
| build.rs downloads vendor binaries (mosek, shard 1122/835) | network in sandbox | pre-fetch as a fixed-output derivation and pass via `inputs` |
| crate's own C/C++ fails to compile (jsi-sys, shard 822) | upstream breakage | patch the crate or exclude it |

## Regenerating shards after an index update

```bash
nix develop          # dev shell: index-select + gen-crates
gen-crates           # = index-select crates.io-index shards
rm shards/resolved.tsv   # only after updating the crates.io-index submodule
```

`index-select` skips yanked and unparseable index entries, buckets ≤ 50k crates per shard under one
consistent resolution, and appends each resolution to `shards/resolved.tsv` (gitignored) for reuse.

## Gotchas

- `nix eval .#N.<out>.outPath` on a DD prints an unprefixed path (`/0an2…`) that does not exist yet;
  use `nix build --print-out-paths`.
- `warning: Ignoring dynamic derivation … while querying missing paths; not yet implemented` is harmless.
- Re-running a shard build re-submits the top-level DD even when every crate is cached.
- `nix path-info --recursive .#N.dummy` under-reports (DD traversal unimplemented); count artifacts by
  listing store paths instead.
- CI splits the shard list into chunks over WireGuard peers; a rerun only submits what the cache lacks.
