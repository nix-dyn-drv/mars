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
  `github:lisanna-dettwyler/cargo-dyndrv/refs/pull/1/head` (upstream PR 4 + the shard fixes; its
  overlay provides `buildDynamicCrate`). The PR head branch is `cargo-feature-env` on tomberek's
  fork: push there, then `nix flake lock --update-input cargo-dyndrv` (GitHub updates
  `refs/pull/1/head` a few seconds after the push). Test a local dyndrv change with
  `nix build .#N --override-input cargo-dyndrv path:/tmp/fork`. The old in-repo
  `patches/cargo-dyndrv-mars.patch` is gone (removed when the fork was pinned).
- The `crates.io-index` submodule is only needed to regenerate shards (`gen-crates`), not to build one.

## Build and prove

```bash
nix eval --raw '.#1599.dummy.outPath'          # fast evaluation check (prints a DD path that does not exist yet)
nix build --no-link --print-out-paths -L '.#1599'   # real build; prints .../shard-1599-unstable-dummy
<that-path>/dummy                              # must print "Hello, world!"
ls /nix/store/*-syn-*                          # per-crate outputs: lib<name>.rlib + .rmeta  ← the cacheable artifacts
```

Pick a target by size when triaging: `grep -c '^\[\[package\]\]' shards/*/Cargo.lock | sort -t: -k2 -n`.

Iterate on one crate without building its whole shard — every lock-file library unit is reachable as
a flake output (`shards/index.json` maps crate+version → shard; `tools/gen-index.py` regenerates it):

```bash
nix build --no-link -L '.#crates.wgpu."30.0.1"'   # that crate and its deps only, via the shard's crates.drv
```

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

Two layers of extern config (`ExternConfig { inputs, env, path, rustflags, linkSearch }`; all fields default to
empty, so `extern = { "web-sys" = { rustflags = [ "--cfg" "web_sys_unstable_apis" ]; }; };` is the
whole entry. `rustflags` goes on that crate's own compile units — for crates whose real API surface
is gated behind a plain rustc `--cfg` no manifest can set (web-sys unstable bindings). `linkSearch` lists native library directories and,
with the entry's `inputs`, reaches every unit that depends on the crate (the final link included),
like cargo's `rustc-link-search`: use it when a `-sys` build script only emits `rustc-link-lib`
(libxdo-sys, shard 1595). Lookup is
first-match-wins and entries do not merge: any entry keyed to a crate replaces the `"*"` entry for
that crate entirely, so if it also has a build script re-state the env/path it needs):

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

## Failure taxonomy (what not to waste time on)

| symptom | class | action |
|---|---|---|
| `Could not run pkg-config …` / missing `.pc` | system dep not declared | extend `externFor` (`pcDirs` + crate name) |
| `fatal error: <x>.h: No such file or directory` | cc-rs/raw gcc header gap | check whether the build.rs can probe (pkg-config → `pcDirs` entry); if not, per-shard extern with `inputs` + `CFLAGS` (see 308) |
| build.rs unwraps `PROFILE`, `NUM_JOBS`, `RUSTDOC`, `CARGO_ENCODED_RUSTFLAGS`, `CARGO_MANIFEST_LINKS` | missing cargo env | already fixed in the fork; send a branch/PR there if a new var shows up |
| hundreds of E0277 "X cannot be shared between threads safely" / feature-gated code silently absent (wgpu-core's cfg_aliases `send_sync`, cranelift, blst, ahash 0.7) | build-script feature env: cargo sets `CARGO_FEATURE_*` to `1`; empty values make every `feature = ...` condition in build scripts false (`cfg_aliases!` compares `== "1"`) | fixed on fork branch `cargo-feature-env` (commit c5c7ab5); verify it is merged before debugging this class again |
| Windows-only crate pinned ungated fails on Linux: `windows-future 0.3.x` E0425 (`windows_core::imp::IMarshal`, `windows_threading::submit` are cfg(windows)-only inside, but its std path uses them unconditionally) — reached via e.g. dx9's ungated `windows = "=0.62.2"` | crate cannot build for the host platform at all (real cargo fails too; the unit graph from `cargo build --unit-graph` IS host-filtered, so a Windows unit in it means an ungated edge) | exclude the root crate from the shard: delete its line from Cargo.toml and from MARS's lock dep list, then prune unreachable lock blocks (reachability from MARS); gen-crates rewrites this at next relock — durable fix is per-crate constraints (#11) |
| `has unexpected crate types, ["cdylib","rlib"]` | multi-type unit | already fixed (`pick_crate_type` builds it as `lib`) |
| `#![deny(warnings)]` trips on newer rustc | lint noise | already fixed (`--cap-lints allow` for registry crates) |
| `sh: command not found`, `configure: No such file or directory` in build.rs output | autotools flow needs a shell; `"*"` has autoconf/make but no bash/coreutils | crate-name-keyed extern entry = star path ++ `[bash coreutils gawk gnused gnugrep diffutils findutils binutils]` (flake.nix `shellScripts` for jemalloc-sys/tikv-jemalloc-sys shard 1001, suricata-lua-sys shard 1422) |
| build.rs unwraps `DEP_<LINKS>_*` → `NotPresent` (wasmtime-wasi ← wasi-common `links = "wasi-common-19"`, shard 1012) | cargo-dyndrv does not propagate custom metadata from dependency build scripts to dependent build scripts | tooling gap: extend the dyndrv patch, else exclude |
| `.crate` download 404 despite an index entry (tauri-plugin-zsuite-assistant 0.2.0, shard 1079) | tarball deleted from crates.io | dead end unless another version resolves |
| `couldn't read .../src/../../<dir>/<file>` on a plain rustc unit — `include_str!` path escapes the package root (vyre-driver 0.4.1's `devices/blackwell_120.toml`, shard 1553) | published tarball lacks the workspace-sibling file; cargo never packages outside the crate dir, so every crates.io consumer fails | check newer versions in the required range (`find crates.io-index -name <c> | xargs jq .vers`); if the dependents pin an exact old family with no fixed release (vyre-std 0.1.0 → vyre ^0.4.0 → driver ^0.4.1, only 0.4.1 exists), exclude; empty leftover shards still build — dyndrv gives a zero-unit crates derivation an inert placeholder output |
| `VcpkgNotFound`, or build.rs demands a vcpkg tree (shard 1216 / sdl2-sys via red-sdl's `use-vcpkg`) | features force vcpkg discovery; extern cannot redirect it, no build-script skip exists | exclude the crate from shards, or provide real vcpkg provisioning — new machinery, not an override |
| "requires a nightly or dev version of Rust" (pyo3 0.8.5), "older versions of wasm-bindgen are incompatible" (shard 1370) | crate too old for the pinned stable rustc | needs per-shard toolchain pinning or exclusion |
| build.rs downloads vendor binaries (mosek, shard 1122/835) | network in sandbox | pre-fetch as a fixed-output derivation and pass via `inputs` |
| crate's own C/C++ fails to compile (jsi-sys, shard 822) | upstream breakage | patch the crate or exclude it |
| E0308 "found a different X" + note *multiple different versions of crate* | two version trains of one shared type-defining dep in one unit (1047: aws-types 1.7 switched to aws-smithy-schema 0.4 while aws-config stayed on ^0.2) | bisect the dep's tarballs from static.crates.io to find the switch; durable fix is a per-crate version constraint (#11), else exclude — hand-edited locks are rewritten by gen-crates |
| E0308/E0599 on one call site, field or API changed shape in a newer dep version | API drift in the shared type-defining dep; check BOTH directions before picking a version (netget-tool 0.3.5 needs `JsonRpcError.id` non-Option ⇒ rmcp ≤1.6 and calls `schema_for_input` ⇒ ≥1.8, so it targets no published rmcp) | if the consumer straddles the boundary both ways it is an upstream bug: feature-gate it off via a per-crate constraint (#11) or exclude; do not commit lock/toml edits (gen-crates rewrites them) |

## Regenerating shards after an index update

```bash
nix develop          # dev shell: index-select + gen-crates
gen-crates           # = index-select crates.io-index shards
rm shards/resolved.tsv   # only after updating the crates.io-index submodule
```

`index-select` skips yanked and unparseable index entries, buckets ≤ 50k crates per shard under one
consistent resolution, and appends each resolution to `shards/resolved.tsv` (gitignored) for reuse.

## Contributing a fix
- One branch + PR per shard: `shard-<N>-fix` off main, commit titled `shards/<N>: <change>` with the
  error class and evidence in the body. Flake/tooling changes are their own PR (shard fixes usually
  depend on them - land those first).
- Create the PR (`gh pr create -R nix-dyn-drv/mars`) but NEVER self-merge; leave it open for review.

## CI feedback (is my change helping?)
- The build workflow runs on `pull_request` too: it rebuilds shards whose `Cargo.lock` the PR
  changes, plus — when flake.nix/flake.lock/patches are touched — a deterministic sample from the
  scoreboard: up to 128 currently-failing shards (does the PR fix any?) and 64 passing ones
  (regression check). The `scoreboard` job posts "newly green / regressions / still failing" as a
  comment on the PR; the check itself stays green when only sampled shards fail.
- Current per-shard status: `ci/scoreboard.tsv` on the orphan branch `scoreboard`:
  `git fetch origin scoreboard && git show origin/scoreboard:ci/scoreboard.tsv`
  (columns: shard, pass|fail, run id, date). Pushes to main and a weekly full sweep update it; PR
  runs only read it, so unmerged changes never move the baseline. Manual full sweep: Actions ->
  build workflow -> `shards=all`.

## Gotchas

- `nix eval .#N.<out>.outPath` on a DD prints an unprefixed path (`/0an2…`) that does not exist yet;
  use `nix build --print-out-paths`.
- `warning: Ignoring dynamic derivation … while querying missing paths; not yet implemented` is harmless.
- Re-running a shard build re-submits the top-level DD even when every crate is cached.
- `nix path-info --recursive .#N.dummy` under-reports (DD traversal unimplemented); count artifacts by
  listing store paths instead.
- CI splits the shard list into chunks over WireGuard peers; a rerun only submits what the cache lacks.
- A crate's index entry can be **stale** vs its published Cargo.toml (netget-tool 0.3.5 lists one
  feature, no defaults; the .crate has nine default features). Resolution reads index summaries but
  unit construction uses the real manifest, so `#[cfg(feature = ...)]` modules compile even when
  nothing asked for them — read `/nix/store/*-<crate>-src/Cargo.toml`, not the index JSON. Requested
  `features = [...]` validate against the index entry, so a stale index blocks selectively enabling
  features.
