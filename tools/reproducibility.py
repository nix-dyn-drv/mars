#!/usr/bin/env python3
"""Reproducibility verdicts for a chunk's shards, read from the Gradient server (the build service
that evaluates this repository beside the CI and checks every derivation it builds for
reproducibility: a second build on the same machine, compared with the first byte for byte).

    MARS_GRADIENT_URL=https://... [MARS_GRADIENT_API_KEY=...] \\
      python3 -I tools/reproducibility.py --commit <sha> --out . <shard>...

The key is optional: a public project answers anonymous reads (the CI reads through a port
forward into the cluster, see the workflow).

For each shard the newest evaluation of the commit whose wildcard covers
`packages.x86_64-linux.<shard>` is found across the project's tasks; the shard's root build (its
entry point) and the builds of its build-time closure are listed and their verdicts counted.
Everything is read-only. Writes under --out:

  determinism.tsv            one line per shard: shard, state, reproducible, non_reproducible,
                             inconclusive, unchecked
  determinism/<shard>.json   {"shard", "state", "evaluation", "evaluation_status", "message",
                             "counts": {"reproducible", "non_reproducible", "inconclusive",
                             "unchecked"}, "builds": [{"name", "verdict", "message"}, ...]}
                             (builds lists only the checked derivations, worst verdict first)

state: checked  the root build finished and the verdicts of its closure were read
       pending  no evaluation of this commit covers the shard yet, or it is still evaluating or
                building it
       none     no task of the project covers the shard's attribute (or no server is configured)
       error    the server could not be asked (unreachable, refused, the attribute failed to
                evaluate, or the time budget ran out)

The exit status is always 0: a missing or unreachable server leaves "none"/"error" lines, never a
red chunk. MARS_GRADIENT_PROJECT (default mars), MARS_DETERMINISM_BUDGET (seconds for the whole
chunk, default 600), MARS_DETERMINISM_WORKERS (parallel requests, default 8).
"""

import argparse
import concurrent.futures
import json
import os
import re
import sys
import threading
import time
import urllib.error
import urllib.parse
import urllib.request

ATTR_PREFIX = "packages.x86_64-linux."
PAGE = 500            # builds / entry points per request
EVALS_PER_TASK = 20   # newest evaluations of the commit considered per task
REQUEST_TIMEOUT = 15  # seconds per request
TERMINAL_EVALUATION = {"Completed", "Failed", "Aborted"}
TERMINAL_BUILD = {"Completed", "Substituted", "FailedPermanent", "FailedTransient", "FailedTimeout",
                  "DependencyFailed", "Aborted", "Skipped"}
COUNT_KEY = {"Reproducible": "reproducible", "NonReproducible": "non_reproducible",
             "Inconclusive": "inconclusive", "Unchecked": "unchecked"}
VERDICT_ORDER = {"NonReproducible": 0, "Inconclusive": 1, "Reproducible": 2}
STORE_DRV = re.compile(r"^(?:.*/)?[a-z0-9]{32}-(.+?)(?:\.drv)?(?:\^.*)?$")


class ApiError(Exception):
    pass


class BudgetExhausted(Exception):
    pass


class Api:
    """GET against the server's JSON envelope {"error": bool, "message": ...}; every failure is an
    ApiError whose text never carries the server's address (it ends up on a public page)."""

    def __init__(self, url, key, deadline):
        self.base = url.rstrip("/")
        self.host = urllib.parse.urlsplit(self.base).netloc
        self.key = key
        self.deadline = deadline
        self.requests = 0
        self.lock = threading.Lock()

    def remaining(self):
        return self.deadline - time.monotonic()

    def get(self, path, **params):
        if self.remaining() <= 0:
            raise BudgetExhausted()
        query = urllib.parse.urlencode({k: v for k, v in params.items() if v is not None})
        headers = {"Accept": "application/json"}
        if self.key:
            headers["Authorization"] = f"Bearer {self.key}"
        req = urllib.request.Request(self.base + path + (f"?{query}" if query else ""), headers=headers)
        with self.lock:
            self.requests += 1
        for attempt in (1, 2):
            try:
                with urllib.request.urlopen(req, timeout=min(REQUEST_TIMEOUT, max(1, self.remaining()))) as r:
                    body = json.load(r)
                break
            except urllib.error.HTTPError as e:
                if e.code >= 500 and attempt == 1:
                    time.sleep(2)
                    continue
                raise ApiError(f"HTTP {e.code} for {path}") from None
            except (urllib.error.URLError, OSError, ValueError) as e:
                if attempt == 1 and self.remaining() > 5:
                    time.sleep(2)
                    continue
                raise ApiError(self.hide(f"{path}: {e}")) from None
        if not isinstance(body, dict) or body.get("error"):
            detail = body.get("message") if isinstance(body, dict) else body
            raise ApiError(self.hide(f"{path}: {str(detail)[:200]}"))
        return body.get("message")

    def hide(self, text):
        for s in (self.base, self.host):
            if s:
                text = text.replace(s, "<server>")
        return text

    def pages(self, path, key, **params):
        """Every item of a paginated list ({key: [...], "total": n})."""
        items, offset = [], 0
        while True:
            page = self.get(path, limit=PAGE, offset=offset, **params) or {}
            got = page.get(key) or []
            items.extend(got)
            offset += len(got)
            if not got or offset >= int(page.get("total") or 0):
                return items


# ---------- wildcards: the server's selector syntax (comma-separated patterns of dot-separated
# segments; `*` any segment, `**` the segment and one below, globs with `*`, quoted literals,
# `!pattern` exclusions) ----------

def split_segments(text):
    segments, current, in_quotes, quoted = [], "", False, False
    for ch in text:
        if ch == '"':
            in_quotes = not in_quotes
            quoted = quoted or in_quotes
            current += ch
        elif ch == "." and not in_quotes:
            segments.append((current, quoted))
            current, quoted = "", False
        else:
            current += ch
    segments.append((current, quoted))
    return segments


def attr_path(text):
    return tuple(s.strip('"') if q else s for s, q in split_segments(text))


def star_match(glob, name):
    parts = glob.split("*")
    if len(parts) == 1:
        return glob == name
    if not name.startswith(parts[0]) or not name.endswith(parts[-1]):
        return False
    pos, end = len(parts[0]), len(name) - len(parts[-1])
    for part in parts[1:-1]:
        i = name.find(part, pos, end)
        if i < 0:
            return False
        pos = i + len(part)
    return pos <= end


def pattern_covers(pattern, path):
    segs = []
    for seg, quoted in split_segments(pattern):
        if quoted:
            kind = ("lit", seg.strip('"'))
        elif seg == "*":
            kind = ("any", "")
        elif seg == "**":
            kind = ("deep", "")
        elif "*" in seg:
            kind = ("glob", seg)
        else:
            kind = ("lit", seg)
        if kind[0] == "deep" and segs and segs[-1][0] == "deep":
            continue
        segs.append(kind)
    if not segs:
        return False
    deep = segs[-1][0] == "deep"
    if len(path) != len(segs) and not (deep and len(path) == len(segs) + 1):
        return False
    for (kind, value), name in zip(segs, path):
        if kind == "lit" and value != name:
            return False
        if kind == "glob" and not star_match(value, name):
            return False
    return True


def wildcard_covers(wildcard, attr):
    path = attr_path(attr)
    patterns = [p.strip() for p in (wildcard or "").split(",") if p.strip()]
    included = [p for p in patterns if not p.startswith("!")]
    excluded = [attr_path(p[1:]) for p in patterns if p.startswith("!")]
    return bool(path) and any(pattern_covers(p, path) for p in included) and path not in excluded


# ---------- verdicts ----------

def drv_name(text):
    """`foo-1.2.3` from a store path, `.drv` or not, with or without a `^output`."""
    m = STORE_DRV.match(text or "")
    return m.group(1) if m else (text or "").rsplit("/", 1)[-1].removesuffix(".drv")


def result(shard, state, message="", evaluation=None, counts=None, builds=None):
    return {
        "shard": shard, "state": state,
        "evaluation": evaluation.get("id", "") if evaluation else "",
        "evaluation_status": evaluation.get("status", "") if evaluation else "",
        "message": message,
        "counts": counts or {"reproducible": 0, "non_reproducible": 0, "inconclusive": 0, "unchecked": 0},
        "builds": builds or [],
    }


class Verdicts:
    def __init__(self, api, project, commit, workers):
        self.api, self.project, self.commit, self.workers = api, project, commit, workers
        self.entry_points = {}  # evaluation id -> (attr path -> entry point, failed attrs -> message)
        self.details = {}       # build id -> (verdict, message, name)
        self.pool = concurrent.futures.ThreadPoolExecutor(max_workers=workers)

    def tasks(self):
        tasks, page = [], 0
        while True:
            got = self.api.get(f"/api/v1/tasks/{self.project}", page=page, per_page=100) or {}
            items = got.get("items") or []
            tasks.extend((t.get("name", ""), t.get("wildcard", "")) for t in items)
            page += 1
            if not items or len(tasks) >= int(got.get("total") or 0):
                return tasks

    def evaluations(self, tasks):
        """Evaluations of the commit across the tasks, newest first."""
        evals = []
        for name, _ in tasks:
            for e in self.api.get(f"/api/v1/tasks/{self.project}/{name}/evaluations",
                                  commit=self.commit, limit=EVALS_PER_TASK) or []:
                c = e.get("commit") or ""
                if c and (c.startswith(self.commit) or self.commit.startswith(c)):
                    e["task"] = name
                    evals.append(e)
        evals.sort(key=lambda e: e.get("created_at") or "", reverse=True)
        return evals

    def entry_points_of(self, evaluation):
        key = evaluation["id"]
        if key not in self.entry_points:
            found, failed, offset = {}, {}, 0
            while True:
                page = self.api.get(f"/api/v1/tasks/{self.project}/{evaluation['task']}/entry-points",
                                    evaluation_id=key, limit=PAGE, offset=offset) or {}
                got = page.get("entry_points") or []
                for ep in got:
                    found[attr_path(ep.get("eval", ""))] = ep
                for fa in page.get("failed_attributes") or []:
                    failed[attr_path(fa.get("eval", ""))] = fa.get("message", "")
                offset += len(got)
                if not got or offset >= int(page.get("total") or 0):
                    break
            self.entry_points[key] = (found, failed)
        return self.entry_points[key]

    def detail(self, build_id):
        if build_id not in self.details:
            b = self.api.get(f"/api/v1/builds/{build_id}") or {}
            self.details[build_id] = (b.get("determinism") or "Unchecked", b.get("determinism_message") or "",
                                      drv_name(b.get("derivation_path") or ""))
        return self.details[build_id]

    def closure(self, shard, evaluation, root):
        builds = self.api.pages(f"/api/v1/evals/{evaluation['id']}/builds", "builds", scope=root["build_id"])
        counts = {"reproducible": 0, "non_reproducible": 0, "inconclusive": 0, "unchecked": 0}
        checked = []
        completed = [b for b in builds if b.get("status") == "Completed"]
        # Substituted, failed and skipped builds have nothing to compare: unchecked by definition.
        counts["unchecked"] += len(builds) - len(completed)
        for b, fut in [(b, self.pool.submit(self.detail, b["id"])) for b in completed]:
            verdict, message, name = fut.result()
            counts[COUNT_KEY.get(verdict, "unchecked")] += 1
            if verdict in VERDICT_ORDER:
                checked.append({"name": name or drv_name(b.get("name", "")), "verdict": verdict, "message": message})
        checked.sort(key=lambda c: (VERDICT_ORDER[c["verdict"]], c["name"]))
        return result(shard, "checked", f"{len(builds)} builds in the closure", evaluation, counts, checked)

    def shard(self, shard, tasks, evals):
        attr = ATTR_PREFIX + shard
        covering = [e for e in evals if wildcard_covers(e.get("wildcard", ""), attr)]
        if not covering:
            if any(wildcard_covers(wc, attr) for _, wc in tasks):
                return result(shard, "pending", "no evaluation of this commit yet")
            return result(shard, "none", "no task covers the attribute")
        evaluation = covering[0]
        found, failed = self.entry_points_of(evaluation)
        root = found.get(attr_path(attr))
        if root is None:
            if attr_path(attr) in failed:
                return result(shard, "error", f"the attribute failed to evaluate: {failed[attr_path(attr)][:200]}", evaluation)
            if evaluation.get("status") in TERMINAL_EVALUATION:
                return result(shard, "none", f"the evaluation ({evaluation.get('status')}) has no entry point for the attribute", evaluation)
            return result(shard, "pending", f"the evaluation is {evaluation.get('status', 'running')}", evaluation)
        if root.get("build_status") not in TERMINAL_BUILD:
            return result(shard, "pending", f"the root build is {root.get('build_status', 'queued')}", evaluation)
        return self.closure(shard, evaluation, root)

    def run(self, shards):
        out = {}
        try:
            tasks = self.tasks()
            evals = self.evaluations(tasks)
            print(f"{len(tasks)} task(s), {len(evals)} evaluation(s) of {self.commit[:10]} on the server")
        except BudgetExhausted:
            return {s: result(s, "error", "time budget exhausted before the server answered") for s in shards}
        except ApiError as e:
            return {s: result(s, "error", str(e)) for s in shards}
        for s in shards:
            try:
                out[s] = self.shard(s, tasks, evals)
            except BudgetExhausted:
                out[s] = result(s, "error", "time budget exhausted")
            except ApiError as e:
                out[s] = result(s, "error", str(e))
        self.pool.shutdown(wait=False, cancel_futures=True)
        return out


def write(out_dir, results, order):
    os.makedirs(os.path.join(out_dir, "determinism"), exist_ok=True)
    with open(os.path.join(out_dir, "determinism.tsv"), "w") as tsv:
        for s in order:
            r = results[s]
            c = r["counts"]
            tsv.write(f"{s}\t{r['state']}\t{c['reproducible']}\t{c['non_reproducible']}\t{c['inconclusive']}\t{c['unchecked']}\n")
            with open(os.path.join(out_dir, "determinism", f"{s}.json"), "w") as f:
                json.dump(r, f, separators=(",", ":"))


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--commit", required=True, help="the commit the run builds")
    ap.add_argument("--out", default=".", help="where determinism.tsv and determinism/ go")
    ap.add_argument("shards", nargs="*", help="shard numbers")
    args = ap.parse_args()
    shards = [s for s in args.shards if s.isdigit()]
    url = os.environ.get("MARS_GRADIENT_URL", "").strip()
    key = os.environ.get("MARS_GRADIENT_API_KEY", "").strip()
    project = os.environ.get("MARS_GRADIENT_PROJECT", "").strip() or "mars"
    budget = float(os.environ.get("MARS_DETERMINISM_BUDGET", "") or 600)
    workers = int(os.environ.get("MARS_DETERMINISM_WORKERS", "") or 8)
    t0 = time.monotonic()
    requests = 0
    if not url:
        results = {s: result(s, "none", "no build service configured") for s in shards}
        print("reproducibility: no build service configured (MARS_GRADIENT_URL), every shard none")
    else:
        api = Api(url, key, deadline=t0 + budget)
        try:
            results = Verdicts(api, project, args.commit, workers).run(shards)
        except Exception as e:  # never a red chunk: whatever broke, every shard gets an error line
            results = {s: result(s, "error", api.hide(f"{type(e).__name__}: {e}")[:200]) for s in shards}
        requests = api.requests
    write(args.out, results, shards)
    states = {}
    for r in results.values():
        states[r["state"]] = states.get(r["state"], 0) + 1
    differing = sum(1 for r in results.values() if r["counts"]["non_reproducible"])
    print(f"reproducibility: {len(shards)} shard(s): " + ", ".join(f"{n} {k}" for k, n in sorted(states.items()))
          + f"; non-reproducible builds in {differing} shard(s); {requests} request(s), {time.monotonic() - t0:.0f}s")


if __name__ == "__main__":
    try:
        main()
    except SystemExit:
        raise
    except Exception as e:  # the artifact may be missing but the chunk stays green
        print(f"reproducibility: {type(e).__name__}: {e}", file=sys.stderr)
    sys.exit(0)
