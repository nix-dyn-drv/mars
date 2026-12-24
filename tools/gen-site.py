#!/usr/bin/env python3
"""Generate the MARS status site (GitHub Pages) from the shards and one build run's results.

    python3 tools/gen-site.py --results <dir of shard-status-* artifacts> --run <run id> --out _site

Reads shards/*/Cargo.lock (which crate versions each shard builds), shards/index.json (the shard
that provides each crate version to the flake), the run's */status.tsv and */logs/<shard>.log
(scrubbed and trimmed by tools/buildlog.py first), and site/ (the static page). Writes:

  _site/data/summary.json     totals, per-shard status (status, run, date, crate count, failure)
  _site/data/crates.txt       one line per crate: name TAB version:shard:status:failures|...
                              status p=pass f=failed n=not built (its shard failed elsewhere)
                              u=unbuilt (not built in this run); failures = shards where it failed
  _site/data/errors.json      every failed derivation of every log, one summary line each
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


def read_results(path):
    """The shard-status-* artifacts of a run, or of a chain of runs (each hop's artifacts under
    run-<id>-shard-status-<chunk>): {shard: status}, {shard: log path} and {shard: run id}."""
    board, logs, runs = {}, {}, {}
    for d in sorted(os.listdir(path)) if os.path.isdir(path) else []:
        hop = re.match(r"run-(\d+)-", d)
        tsv = os.path.join(path, d, "status.tsv")
        if os.path.isfile(tsv):
            with open(tsv) as f:
                for line in f:
                    parts = line.rstrip("\n").split("\t")
                    if len(parts) >= 2 and parts[0].isdigit():
                        board[parts[0]] = parts[1]
                        if hop:
                            runs[parts[0]] = hop.group(1)
        logdir = os.path.join(path, d, "logs")
        if os.path.isdir(logdir):
            for name in os.listdir(logdir):
                if name.endswith(".log") and name[:-4].isdigit():
                    logs[name[:-4]] = os.path.join(logdir, name)
    return board, logs, runs


def git(root, *args):
    try:
        return subprocess.run(["git", "-C", root, *args], capture_output=True, text=True, check=True).stdout.strip()
    except (subprocess.CalledProcessError, FileNotFoundError):
        return ""


def main():
    ap = argparse.ArgumentParser()
    ap.add_argument("--root", default=os.path.join(os.path.dirname(os.path.abspath(__file__)), ".."))
    ap.add_argument("--results", required=True, help="directory of the run's shard-status-* artifacts")
    ap.add_argument("--run", default=os.environ.get("GITHUB_RUN_ID", ""), help="the run id")
    ap.add_argument("--run-date", default=time.strftime("%Y-%m-%d", time.gmtime()))
    ap.add_argument("--out", default="_site")
    ap.add_argument("--commit", default=os.environ.get("GITHUB_SHA", ""))
    args = ap.parse_args()
    root = os.path.abspath(args.root)
    out = os.path.abspath(args.out)

    t0 = time.time()
    shards = read_locks(root)
    with open(os.path.join(root, "shards", "index.json")) as f:
        index = json.load(f)
    board, logs, runs = read_results(args.results)
    print(f"{len(shards)} shards, {len(board)} built in run {args.run or '?'}, {len(logs)} logs ({time.time() - t0:.1f}s)")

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
        status = board.get(shard, "unbuilt")
        names = {f"{n}-{v}" for n, v in crates}
        log, parsed, logged = "", {"attempted": [], "failures": [], "notes": [], "header": [], "infra": False}, False
        path = logs.get(shard)
        if path and os.path.isfile(path):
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
            "shard": shard, "status": status, "run": runs.get(shard, args.run) if shard in board else "",
            "date": args.run_date if shard in board else "", "logged": logged,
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
    shard_counts = {"pass": 0, "fail": 0, "unbuilt": 0}
    for d in details.values():
        shard_counts[d["status"] if d["status"] in shard_counts else "unbuilt"] += 1
    summary = {
        "generated": time.strftime("%Y-%m-%dT%H:%M:%SZ", time.gmtime()),
        "commit": args.commit or git(root, "rev-parse", "HEAD"),
        "run": args.run,
        "run_date": args.run_date if board else "",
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
