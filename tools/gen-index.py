#!/usr/bin/env python3
"""Write shards/index.json: {"<crate>": {"<version>": "<shard>"}} for every registry package in
every shard's Cargo.lock, so the flake can find the shard that carries a crate without reading
1,630 lock files, and shards/latest.json: {"<crate>": "<version>"}, the version the flake's bare
`<crate>` package attribute points at (the highest stable, non-yanked version of the index; a
pre-release or yanked version only when nothing else is published). Yank flags come from the
crates.io-index submodule when it is checked out. Run after gen-crates (the relock workflow does)."""
import json, os, re, sys

root = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "shards")
registry = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "crates.io-index")
pkg = re.compile(r'^\[\[package\]\]\nname = "([^"]+)"\nversion = "([^"]+)"\nsource = "registry\+', re.M)


def registry_path(name):
    """Path of a crate's file inside the crates.io index (lowercase, bucketed by name length)."""
    n = name.lower()
    if len(n) == 1:
        return os.path.join(registry, "1", n)
    if len(n) == 2:
        return os.path.join(registry, "2", n)
    if len(n) == 3:
        return os.path.join(registry, "3", n[0], n)
    return os.path.join(registry, n[:2], n[2:4], n)


def yanked_versions(name):
    """Versions of a crate the registry marks yanked; empty when the submodule is absent."""
    try:
        with open(registry_path(name), encoding="utf-8") as f:
            lines = f.read().splitlines()
    except FileNotFoundError:
        return set()
    out = set()
    for line in lines:
        if not line.strip():
            continue
        entry = json.loads(line)
        if entry.get("yanked"):
            out.add(entry["vers"])
    return out


def semver_key(version):
    """Sort key following semver precedence: numeric core, then pre-release (a release sorts above
    every pre-release of the same core, identifiers compare numerically when both are digits)."""
    core, _, _build = version.partition("+")
    core, _, pre = core.partition("-")
    nums = []
    for part in core.split("."):
        try:
            nums.append(int(part))
        except ValueError:
            nums.append(-1)
    nums = tuple(nums + [0] * (3 - len(nums)))
    if not pre:
        return (nums, 1, ())
    idents = tuple((0, int(p), "") if p.isdigit() else (1, 0, p) for p in pre.split("."))
    return (nums, 0, idents)


def is_prerelease(version):
    core, _, _build = version.partition("+")
    return "-" in core


def latest_version(versions, yanked):
    """The alias target: prefer stable + not yanked, then stable, then anything."""
    for pool in (
        [v for v in versions if not is_prerelease(v) and v not in yanked],
        [v for v in versions if not is_prerelease(v)],
        list(versions),
    ):
        if pool:
            return max(pool, key=semver_key)
    raise ValueError("no versions")


index = {}
shards = sorted(d for d in os.listdir(root) if d.isdigit())
for n in shards:
    try:
        with open(os.path.join(root, n, "Cargo.lock"), encoding="utf-8") as f:
            lock = f.read()
    except FileNotFoundError:
        continue
    for name, version in pkg.findall(lock):
        index.setdefault(name, {})[version] = n
with open(os.path.join(root, "index.json"), "w", encoding="utf-8") as f:
    json.dump(index, f, separators=(",", ":"), sort_keys=True)
print(f"{sum(len(v) for v in index.values())} crate versions in {len(shards)} shards -> shards/index.json", file=sys.stderr)

have_registry = os.path.isdir(os.path.join(registry, "1"))
if not have_registry:
    print("crates.io-index submodule not checked out: latest.json ignores yank flags", file=sys.stderr)
latest = {}
yanked_skipped = 0
for name, versions in index.items():
    yanked = yanked_versions(name) if have_registry else set()
    latest[name] = latest_version(versions, yanked)
    if yanked and max(versions, key=semver_key) in yanked and latest[name] not in yanked:
        yanked_skipped += 1
with open(os.path.join(root, "latest.json"), "w", encoding="utf-8") as f:
    json.dump(latest, f, separators=(",", ":"), sort_keys=True)
print(f"{len(latest)} crates -> shards/latest.json ({yanked_skipped} newest versions skipped as yanked)", file=sys.stderr)
