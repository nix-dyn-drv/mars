#!/usr/bin/env python3
"""Generate the MARS status site (GitHub Pages) from the shards, the scoreboard and the stored logs.

    python3 tools/gen-site.py --scoreboard <checkout of the scoreboard branch> --out _site

Reads shards/*/Cargo.lock (which crate versions each shard builds), shards/index.json (the shard
that provides each crate version to the flake), ci/scoreboard.tsv and ci/logs/<shard>.log from the
scoreboard checkout, and site/ (the static page). Writes:

  _site/data/summary.json     totals, per-shard status (status, run, date, crate count, failure)
  _site/data/crates.txt       one line per crate: name TAB version:shard:status:failures|...
                              status p=pass f=failed n=not built (its shard failed elsewhere)
                              u=untracked (never built); failures = shards where it failed
  _site/data/errors.json      every failed derivation of every stored log, one summary line each
  _site/data/shards/<n>.json  per shard: crates with status, failures with excerpts, the log
"""

import argparse
import json
import os
import re
import shutil
import subprocess
import sys
import time

sys.path.insert(0, os.path.dirname(os.path.abspath(__file__)))
import buildlog  # noqa: E402

LOCK_PKG = re.compile(r'\[\[package\]\]\nname = "([^"]+)"\nversion = "([^"]+)"\nsource = "registry\+')


def read_locks(root):
    """shard -> ordered list of (name, version) registry crates in its Cargo.lock."""
    shards = {}
    base = os.path.join(root, "shards")
    for n in sorted(os.listdir(base), key=lambda x: (len(x), x)):
        lock = os.path.join(base, n, "Cargo.lock")
        if not n.isdigit() or not os.path.isfile(lock):
            continue
        with open(lock, encoding="utf-8", errors="replace") as f:
            shards[n] = LOCK_PKG.findall(f.read())
    return shards


def read_scoreboard(path):
    board = {}
    if not os.path.isfile(path):
        return board
    with open(path) as f:
        for line in f:
            parts = line.rstrip("\n").split("\t")
            if len(parts) >= 2 and parts[0].isdigit():
                board[parts[0]] = {"status": parts[1], "run": parts[2] if len(parts) > 2 else "",
                                   "date": parts[3] if len(parts) > 3 else ""}
    return board


def git(root, *args):
    try:
        return subprocess.run(["git", "-C", root, *args], capture_output=True, text=True, check=True).stdout.strip()
    except (subprocess.CalledProcessError, FileNotFoundError):
        return ""


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--root", default=os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
    ap.add_argument("--scoreboard", required=True, help="directory holding ci/scoreboard.tsv and ci/logs/")
    ap.add_argument("--out", default="_site")
    ap.add_argument("--commit", default=os.environ.get("GITHUB_SHA", ""))
    ap.add_argument("--scoreboard-commit", default="")
    args = ap.parse_args()
    root = os.path.abspath(args.root)
    out = os.path.abspath(args.out)

    t0 = time.time()
    shards = read_locks(root)
    with open(os.path.join(root, "shards", "index.json")) as f:
        index = json.load(f)
    board = read_scoreboard(os.path.join(args.scoreboard, "ci", "scoreboard.tsv"))
    logdir = os.path.join(args.scoreboard, "ci", "logs")
    print(f"{len(shards)} shards, {len(board)} on the scoreboard, "
          f"{len(os.listdir(logdir)) if os.path.isdir(logdir) else 0} logs ({time.time() - t0:.1f}s)")

    # canonical shard per crate version: the index, else the first shard whose lock has it
    canonical = {}
    for name, versions in index.items():
        for version, shard in versions.items():
            canonical[(name, version)] = shard
    members = {}  # (name, version) -> [shards]
    for shard, crates in shards.items():
        for nv in crates:
            members.setdefault(nv, []).append(shard)
    for nv, where in members.items():
        canonical.setdefault(nv, where[0])

    # per-shard parse
    details = {}
    failed_in = {}  # (name, version) -> [shards where its derivation failed]
    errors = []
    for shard, crates in shards.items():
        entry = board.get(shard)
        status = entry["status"] if entry else "untracked"
        names = {f"{n}-{v}" for n, v in crates}
        log, parsed, logged = "", {"attempted": [], "failures": [], "notes": [], "header": [], "infra": False}, False
        path = os.path.join(logdir, f"{shard}.log")
        if os.path.isfile(path):
            with open(path, encoding="utf-8", errors="replace") as f:
                log = f.read()
            parsed = buildlog.parse(log, names)
            logged = True
        failing = {f["drv"] for f in parsed["failures"]}
        for f in parsed["failures"]:
            f["summary"] = buildlog.summary_line(f)
            errors.append({"shard": shard, "drv": f["drv"], "kind": f["kind"], "reason": f["reason"],
                           "summary": f["summary"], "status": status})
            if f["kind"] == "crate":
                nv = next((x for x in crates if f"{x[0]}-{x[1]}" == f["drv"]), None)
                if nv:
                    failed_in.setdefault(nv, []).append(shard)

        def st(n, v):
            if status == "pass":
                return "p"
            if status == "fail":
                return "f" if f"{n}-{v}" in failing else "n"
            return "u"

        details[shard] = {
            "shard": shard, "status": status, "run": entry["run"] if entry else "",
            "date": entry["date"] if entry else "", "logged": logged,
            "crates": [[n, v, st(n, v)] for n, v in crates],
            "failures": parsed["failures"], "notes": parsed["notes"], "header": parsed["header"],
            "infra": parsed["infra"],
            "log": log,
        }

    # per crate version status in its canonical shard
    by_name = {}
    for (name, version), shard in canonical.items():
        d = details.get(shard)
        if d is None:
            code = "u"
        elif d["status"] == "pass":
            code = "p"
        elif d["status"] == "fail":
            code = "f" if any(f["drv"] == f"{name}-{version}" for f in d["failures"]) else "n"
        else:
            code = "u"
        by_name.setdefault(name, []).append((version, shard, code, len(failed_in.get((name, version), []))))

    # outputs
    data = os.path.join(out, "data")
    shutil.rmtree(out, ignore_errors=True)
    shutil.copytree(os.path.join(root, "site"), out)
    os.makedirs(os.path.join(data, "shards"), exist_ok=True)
    for shard, d in details.items():
        with open(os.path.join(data, "shards", f"{shard}.json"), "w") as f:
            json.dump(d, f, separators=(",", ":"))
    with open(os.path.join(data, "crates.txt"), "w") as f:
        for name in sorted(by_name, key=str.lower):
            f.write(name + "\t" + "|".join(f"{v}:{s}:{c}:{x}" for v, s, c, x in by_name[name]) + "\n")
    errors.sort(key=lambda e: (int(e["shard"]), e["drv"]))
    with open(os.path.join(data, "errors.json"), "w") as f:
        json.dump(errors, f, separators=(",", ":"))

    crate_counts = {"p": 0, "f": 0, "n": 0, "u": 0}
    for vs in by_name.values():
        for _, _, c, _ in vs:
            crate_counts[c] += 1
    shard_counts = {"pass": 0, "fail": 0, "untracked": 0}
    for d in details.values():
        shard_counts[d["status"] if d["status"] in shard_counts else "untracked"] += 1
    summary = {
        "generated": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
        "commit": args.commit or git(root, "rev-parse", "HEAD"),
        "scoreboard_commit": args.scoreboard_commit or git(args.scoreboard, "rev-parse", "HEAD"),
        "scoreboard_date": max((e["date"] for e in board.values()), default=""),
        "totals": {"shards": shard_counts, "crates": crate_counts, "crate_names": len(by_name),
                   "crate_versions": sum(len(v) for v in by_name.values()), "errors": len(errors)},
        "shards": {
            s: [d["status"], d["run"], d["date"], len(d["crates"]),
                d["failures"][0]["drv"] if d["failures"] else "",
                d["failures"][0]["summary"] if d["failures"] else (d["notes"][-1][:200] if d["notes"] and d["status"] == "fail" else ""),
                int(d["logged"])]
            for s, d in details.items()
        },
    }
    with open(os.path.join(data, "summary.json"), "w") as f:
        json.dump(summary, f, separators=(",", ":"))
    print(f"wrote {out}: shards {shard_counts}, crate versions {crate_counts}, "
          f"{len(errors)} failures ({time.time() - t0:.1f}s)")


if __name__ == "__main__":
    main()
