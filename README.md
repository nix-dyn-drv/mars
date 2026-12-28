# MARS

![The MARS build cluster as gradjoeng shows it](docs/mars-cluster.png)

*The MARS build cluster as gradjoeng shows it: x86-64 and aarch64 workers, their nodes, running jobs, and the queue at the warp gate.*

Massive Assortment of Rust Stuff

Think of it as [crater](https://github.com/rust-lang/crater), but run to keep the results.
Crater compiles (and tests) every crate on crates.io to catch regressions in a new Rust release, then throws the builds away.
MARS also compiles all of crates.io, and stores each compiled crate in a shared cache, so a project that depends on that crate downloads it instead of compiling it again.
The builds use [Nix](https://nixos.org), which identifies each compiled crate by exactly what went into it (source, compiler, features, dependencies), so a cached result is reused only when it really is the same build.

<!-- INSERT ART HERE -->

## How to use
- Not usable yet. Still in the early infancy.
- Every crate version of the shards is a package of the flake, named `<crate>-<version>` with the
  version's dots turned into underscores (dashes stay): `nix build .#serde-1_0_229`,
  `.#tokio-util-0_7_16`, `.#foo-1_0_0-alpha_1`. The bare crate name is the newest stable, non-yanked
  version: `nix build .#serde`. The same crates nest under `legacyPackages.<system>.crates.<crate>.<version>`
  (`nix build '.#crates.serde."1.0.229"'`). Both views come from `shards/index.json` and
  `shards/latest.json`, written by `tools/gen-index.py` from the shards' lock files; the attribute
  name is not parsed back into crate and version (`md-5-0_10_6`), the index is the source of truth.
  Each attribute is one crate's output of its shard's `crates.drv` (see `exposeCrates` below), so
  building it builds that crate and its dependencies, not the whole shard. `nix flake show` walks
  every package and is not practical on this flake.

## How to contribute
- Reach out to help with design and to set up the project.
- Provide infrastructure + cache + funding.

- Build a shard `.#SOME_NUMBER` and deal with the errors
- Check where things stand first: the status page https://nix-dyn-drv.github.io/mars/ lists every
  shard and crate version with its status and the error excerpt of each failure, searchable by crate
  name, shard number or error text. It is the result of the latest full build of main: every push
  builds every shard (passes come from the cache, failures rebuild) and the page is generated from
  that run's `status.tsv` and `logs/<shard>.log` artifacts; nothing is stored in the repository.

### Unexpected crate type
```
unit registry+https://github.com/rust-lang/crates.io-index#solana-program@2.3.0 has unexpected crate types, ["cdylib", "rlib"]
```

### pkg-config
```
Could not run `PKG_CONFIG_ALLOW_SYSTEM_CFLAGS=1 pkg-config --libs --cflags
```

## Idea / Roadmap
- Collect all crate metadata from crates.io.
- Bucket them into non-conflicting shards; no more than 50k members per shard.
- Use a dummy package that has no source, only dependencies.
- Generate `Cargo.toml` for this dummy package and an associated `Cargo.lock`.
- Use `github:obsidiansystems:cargo-dyndrv#buildDynamicCrate` to fetch each shard's depenencies and compile them.
- Rust/cargo will create rlib/staticlib/dylib and other artifacts that can be used for end-user application compilation.
- Stand up a CI/infrastructure to build and cache these artifacts for each shard.
- End users are able to declare their builds with `buildDynamicCrate` and will often be able to leverage the intermediate products via the cache.
- Specific crates require system-deps, overrides, and fixes, which will be managed in this repository and maintained over time.
- The build recipes + cache is updated over time to reflect current crates.io on a regular basis.

## Goals
- Improved evaluation and build times for large build graphs.
- Distribute build recipes, overrides, fixes, and dependency declarations as needed for use in the Nix ecosystem.
- Shared binary cache of a plurality of the crates from crates.io pre-compiled in order to speed up subsequent builds for project depending on them.
- Exercise the relevant infrastructure for dynamic derivation support.
- Validate [grey-havens](https://discourse.nixos.org/t/grey-havens-can-do-10x-the-work-of-old-hydra-and-1-3x-the-work-of-new-hydra/81221) project with a large-scale and public workload.

- Long-term: standardize and upstream the discovered system-deps into crates
- North Star: serve as an example for languge-specific package sets and to showcase the benefits of such specialization

## Notes
- A modern variant of Nix including `nix-command flakes ca-derivation dyanmic-derivations` is asummed .
- Binary cache is currently best-effort: we are interested to provide a proper guarantee depending on adoption and support
- We provide coarse-grained artifacts at the crate-level, not at the individul compilation unit.

### cargo-dyndrv fork
The flake pins [lisanna-dettwyler/cargo-dyndrv](https://github.com/lisanna-dettwyler/cargo-dyndrv) branch `mars`: upstream PR 4 plus the fixes below and the `crates.drv` output behind `exposeCrates` (one derivation per shard whose `<crate>-<version>.drv` outputs expose every library unit). Its overlay provides `buildDynamicCrate`.
- `--cap-lints allow` for every non-path crate, as cargo does, so `#![deny(warnings)]` in a registry crate no longer fails on a newer rustc (the most common failure in the first sweep: `hiding a lifetime that's elided elsewhere is confusing`, `implicit autoref ...`, `use of deprecated ...`)
- targets with several crate types (`["cdylib", "rlib"]`) build as `lib` instead of bailing with "unexpected crate types"
- `CARGO_MANIFEST_LINKS` is set for build scripts of `links` packages (ring's build.rs unwraps it)
- `extern` entries may be keyed by bare crate name (`"openssl-sys"`) as well as the exact package id
- `PROFILE`, `DEBUG` and `NUM_JOBS` are set for build scripts (the `built` and `cmake` crates and many hand-written build.rs files unwrap `PROFILE`)
- `RUSTDOC` and `CARGO_ENCODED_RUSTFLAGS` are set for build scripts (`built` reads `RUSTDOC`, av-scenechange's build.rs unwraps the rustflags)
- an `extern` entry keyed `"*"` applies to every unit that has no more specific entry

`externFor` in `flake.nix` is the default extern map (pkg-config for the common `-sys` crates, plus a `"*"` entry that gives every build script pkg-config, cmake, protoc, python3, make, autotools, nasm and clang on `PATH` and sets `PKG_CONFIG_PATH`, `PROTOC` and `LIBCLANG_PATH`); per-shard `overrides` are merged on top.
