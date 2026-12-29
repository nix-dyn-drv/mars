#!/usr/bin/env python3
"""Build a run's shards as one evaluation on the Gradient server (the build service that evaluates
this repository beside the CI, builds every derivation on the cluster and checks each one it
builds for reproducibility) and record the result the way the chunk jobs always did.

    MARS_GRADIENT_URL=http://... MARS_GRADIENT_API_KEY=... \\
      python3 -I tools/gradient_ci.py --commit <sha> --deadline <epoch> --out . <shard>...

Starts an evaluation of the commit on the CI task with the shard attributes as the wildcard (the
server fetches the commit from the repository itself: nothing is uploaded), or re-attaches to the
evaluation named by --evaluation (a follow-up run after the ceiling, see the workflow header),
waits for it until it finishes or the deadline passes, and writes under --out:

  evaluation.txt   the evaluation UUID (a follow-up run re-attaches to it)
  status.tsv       one line per finished shard: shard, pass | fail
  cut.txt          shards the evaluation had not finished by the deadline
  logs/<shard>.log the shard's record: the root build's log, then the log of every failed build
                   in its closure that the server lists (dynamic derivations inside a shard are
                   built by the shard's own job and have no build of their own)
  build.log        the concatenation of logs/*.log

--chunk N splits the list into evaluations of at most N shards (0 = one evaluation for the whole
list), at most --parallel of them alive at a time. One failed planner import ends an evaluation
for every shard in it, and the server's work per evaluation grows with the number of imports it
waits on, so a few hundred shards per evaluation keep a full build from depending on one shard
and one very large evaluation. evaluation.txt then has one line per chunk (the UUID, a tab, the
chunk's shards) and --evaluation takes several UUIDs separated by commas: a follow-up run
re-attaches each of its shards to the listed evaluation that covers it and starts new chunks
for the rest. A chunk the server cannot start or be followed for is cut, not failed.

pass: the shard's root build completed or came from a cache. fail: it failed, a dependency of it
failed, it was aborted or skipped, or the attribute failed to evaluate (the message is its log).
A shard the server still lists as queued or building at the deadline is cut, as is one the
evaluation never reached. The exit status is 0 once results were recorded, whatever they are, and
1 when no evaluation could be started or found (no key, the server refused, unreachable).

The key is only needed to start an evaluation; reads use the public project anonymously.
MARS_GRADIENT_PROJECT (default mars), MARS_GRADIENT_TASK (default ci).
"""

import argparse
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
PAGE = 500
POLL = 30               # seconds between status reads
REQUEST_TIMEOUT = 30    # seconds per request
OUTAGE = 600            # seconds a read keeps trying while the server does not answer
TERMINAL_EVALUATION = {"Completed", "Failed", "Aborted"}
PASS = {"Completed", "Substituted"}
FAIL = {"FailedPermanent", "FailedTransient", "FailedTimeout", "DependencyFailed", "Aborted", "Skipped"}
STORE_DRV = re.compile(r"^(?:.*/)?[a-z0-9]{32}-(.+?)(?:\.drv)?(?:\^.*)?$")


class ApiError(Exception):
    pass


class Api:
    """JSON envelope {"error": bool, "message": ...}; error text never carries the server's
    address (it ends up in public logs)."""

    def __init__(self, url, key):
        self.base = url.rstrip("/")
        self.host = urllib.parse.urlsplit(self.base).netloc
        self.key = key

    def hide(self, text):
        for s in (self.base, self.host):
            if s:
                text = text.replace(s, "<server>")
        return text

    def request(self, method, path, body=None, params=None, text=False):
        query = urllib.parse.urlencode({k: v for k, v in (params or {}).items() if v is not None})
        headers = {"Accept": "text/plain" if text else "application/json"}
        data = None
        if body is not None:
            data = json.dumps(body).encode()
            headers["Content-Type"] = "application/json"
        # reads go out anonymously: the project is public, and the server refuses a project key
        # on the task listings (it answers 403 where the same request without a key gets 200)
        if self.key and method != "GET":
            headers["Authorization"] = f"Bearer {self.key}"
        req = urllib.request.Request(self.base + path + (f"?{query}" if query else ""),
                                     data=data, headers=headers, method=method)
        # A read rides out an outage: the way to the server goes through a worker of the cluster
        # and is set up again when that worker is replaced, and the server itself restarts on an
        # update; the evaluation runs on regardless. A request that changes something (starting
        # the evaluation) is not repeated that long: three tries.
        give_up = time.monotonic() + (OUTAGE if method == "GET" else 0)
        attempt, noted = 0, False
        while True:
            attempt += 1
            try:
                with urllib.request.urlopen(req, timeout=REQUEST_TIMEOUT) as r:
                    return r.read().decode("utf-8", "replace") if text else json.load(r)
            except urllib.error.HTTPError as e:
                detail = ""
                try:
                    detail = json.load(e).get("message") or ""
                except Exception:
                    pass
                if e.code < 500:
                    raise ApiError(self.hide(f"HTTP {e.code} for {method} {path}: {str(detail)[:200]}")) from None
                error = f"HTTP {e.code} for {method} {path}: {str(detail)[:200]}"
            except (urllib.error.URLError, OSError, ValueError) as e:
                error = f"{method} {path}: {e}"
            if attempt >= 3 and time.monotonic() >= give_up:
                raise ApiError(self.hide(error))
            if attempt == 3 and not noted:
                print(f"{time.strftime('%H:%M:%S')} the server does not answer; trying for up to {OUTAGE} s",
                      flush=True)
                noted = True
            time.sleep(min(5 * attempt, 20))

    def get(self, path, **params):
        body = self.request("GET", path, params=params)
        if not isinstance(body, dict) or body.get("error"):
            raise ApiError(self.hide(f"{path}: {str(body.get('message') if isinstance(body, dict) else body)[:200]}"))
        return body.get("message")

    def post(self, path, body):
        reply = self.request("POST", path, body=body)
        if not isinstance(reply, dict) or reply.get("error"):
            raise ApiError(self.hide(f"{path}: {str(reply.get('message') if isinstance(reply, dict) else reply)[:200]}"))
        return reply.get("message")

    def pages(self, path, key, **params):
        items, offset = [], 0
        while True:
            page = self.get(path, limit=PAGE, offset=offset, **params) or {}
            got = page.get(key) or []
            items.extend(got)
            offset += len(got)
            if not got or offset >= int(page.get("total") or 0):
                return items, page

    def log(self, build_id):
        try:
            return self.request("GET", f"/api/v1/builds/{build_id}/log", params={"format": "plain"}, text=True)
        except ApiError as e:
            return f"(no log: {e})\n"


def drv_name(text):
    m = STORE_DRV.match(text or "")
    return m.group(1) if m else (text or "").rsplit("/", 1)[-1].removesuffix(".drv")


def attr_of(shard):
    return ATTR_PREFIX + shard


def start(api, project, task, commit, shards):
    """The evaluation of the commit covering exactly these shards: a new one, or the incomplete one
    the server already runs for the same commit and wildcard."""
    if not api.key:
        raise ApiError("MARS_GRADIENT_API_KEY is not set: nothing can start an evaluation")
    created = api.post(f"/api/v1/tasks/{project}/{task}/evaluate",
                       {"commit": commit, "attr": ",".join(attr_of(s) for s in shards)})
    return created["id"]


def wait(api, evaluation, deadline):
    last, last_progress = None, 0
    while True:
        e = api.get(f"/api/v1/evals/{evaluation}") or {}
        status = e.get("status", "")
        progress = e.get("progress") or {}
        line = status
        if progress.get("kind"):
            line += f" ({', '.join(f'{k}={v}' for k, v in progress.items() if k != 'kind')})"
        if status in TERMINAL_EVALUATION:
            print(f"evaluation {status}" + (f": {e.get('error')}" if e.get("error") else ""))
            return e
        now = time.monotonic()
        if line != last or now - last_progress >= 600:
            print(f"{time.strftime('%H:%M:%S')} {line}", flush=True)
            last, last_progress = line, now
        if time.time() >= deadline:
            print(f"deadline reached while the evaluation is {status}: unfinished shards are cut")
            return e
        time.sleep(min(POLL, max(1, deadline - time.time())))


def collect(api, project, task, evaluation, shards, out):
    e = api.get(f"/api/v1/evals/{evaluation}") or {}
    terminal = e.get("status") in TERMINAL_EVALUATION
    entry_points, page = api.pages(f"/api/v1/tasks/{project}/{task}/entry-points", "entry_points",
                                   evaluation_id=evaluation)
    roots = {ep.get("eval", ""): ep for ep in entry_points if not ep.get("ifd")}
    failed_attrs = {fa.get("eval", ""): fa.get("message", "") for fa in page.get("failed_attributes") or []}
    os.makedirs(os.path.join(out, "logs"), exist_ok=True)
    status, cut = [], []
    for shard in shards:
        attr = attr_of(shard)
        root = roots.get(attr)
        header = f"# shard {shard}: evaluation {evaluation} ({e.get('status', '?')}), commit {e.get('commit', '?')}\n"
        if root is None and attr in failed_attrs:
            status.append((shard, "fail"))
            write_log(out, shard, header + f"# the attribute failed to evaluate\n{failed_attrs[attr]}\n")
        elif root is None:
            if terminal:
                status.append((shard, "fail"))
                write_log(out, shard, header + "# the evaluation ended without a build for the attribute\n"
                          + (f"{e.get('error')}\n" if e.get("error") else ""))
            else:
                cut.append(shard)
        elif root.get("build_status") in PASS:
            status.append((shard, "pass"))
        elif root.get("build_status") in FAIL or (terminal and root.get("build_status") not in PASS):
            status.append((shard, "fail"))
            text = header + f"# root build {drv_name(root.get('derivation_path', ''))}: {root.get('build_status')}\n"
            text += api.log(root["build_id"])
            builds, _ = api.pages(f"/api/v1/evals/{evaluation}/builds", "builds", scope=root["build_id"])
            for b in builds:
                if b.get("id") != root["build_id"] and b.get("status") in FAIL - {"DependencyFailed", "Skipped"}:
                    text += f"\n## failed dependency {drv_name(b.get('name', ''))}: {b.get('status')}\n"
                    text += api.log(b["id"])
            write_log(out, shard, text if text.endswith("\n") else text + "\n")
        else:
            cut.append(shard)
    with open(os.path.join(out, "status.tsv"), "w") as f:
        for shard, verdict in status:
            f.write(f"{shard}\t{verdict}\n")
    with open(os.path.join(out, "cut.txt"), "w") as f:
        for shard in cut:
            f.write(f"{shard}\n")
    with open(os.path.join(out, "build.log"), "w") as f:
        for shard, verdict in status:
            if verdict == "fail":
                with open(os.path.join(out, "logs", f"{shard}.log")) as g:
                    f.write(g.read())
    passes = sum(1 for _, v in status if v == "pass")
    fails = len(status) - passes
    return passes, fails, cut


def write_log(out, shard, text):
    with open(os.path.join(out, "logs", f"{shard}.log"), "w") as f:
        f.write(text)


def covered(api, evaluation):
    """The shards an existing evaluation covers, read back from its wildcard."""
    e = api.get(f"/api/v1/evals/{evaluation}") or {}
    return [a[len(ATTR_PREFIX):] for a in (e.get("wildcard") or "").split(",") if a.startswith(ATTR_PREFIX)]


def plan_chunks(api, shards, reattach, chunk):
    """[(evaluation or "", [shards])]: first the listed evaluations with the shards of this run
    they cover, then new chunks of at most `chunk` shards for what is left."""
    left, plan = list(shards), []
    for evaluation in reattach:
        try:
            mine = set(covered(api, evaluation))
        except ApiError as e:
            print(f"::warning::evaluation {evaluation} cannot be read ({e}): its shards start anew")
            continue
        take = [s for s in left if s in mine]
        if take:
            plan.append((evaluation, take))
            left = [s for s in left if s not in mine]
    size = chunk if chunk > 0 else max(1, len(left))
    for i in range(0, len(left), size):
        plan.append(("", left[i:i + size]))
    return plan


def run_chunk(api, project, task, commit, evaluation, shards, deadline, out):
    """One evaluation from start (or re-attach) to its results under `out`.
    Returns (evaluation, passes, fails, cut); a chunk the server cannot serve is cut whole."""
    os.makedirs(out, exist_ok=True)
    try:
        reattached = bool(evaluation)
        evaluation = evaluation or start(api, project, task, commit, shards)
    except ApiError as e:
        print(f"::warning::could not start an evaluation for {len(shards)} shard(s): {e}")
        return "", 0, 0, list(shards)
    print(f"evaluation {evaluation}: {len(shards)} shard(s) of {commit[:10]}" + (" (re-attached)" if reattached else ""),
          flush=True)
    try:
        wait(api, evaluation, deadline)
        passes, fails, cut = collect(api, project, task, evaluation, shards, out)
    except ApiError as e:
        print(f"::warning::lost the server while following evaluation {evaluation}: {e}")
        return evaluation, 0, 0, list(shards)
    return evaluation, passes, fails, cut


def merge(out, parts):
    """Fold the chunks' result directories into `out`, the layout a single evaluation writes."""
    os.makedirs(os.path.join(out, "logs"), exist_ok=True)
    for name in ("status.tsv", "build.log"):
        with open(os.path.join(out, name), "w") as f:
            for part in parts:
                path = os.path.join(part, name)
                if os.path.isfile(path):
                    with open(path) as g:
                        f.write(g.read())
    for part in parts:
        logs = os.path.join(part, "logs")
        for name in (os.listdir(logs) if os.path.isdir(logs) else []):
            os.replace(os.path.join(logs, name), os.path.join(out, "logs", name))


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    ap.add_argument("--commit", required=True, help="the commit to evaluate")
    ap.add_argument("--evaluation", default="",
                    help="re-attach to these evaluations (comma separated) instead of starting new ones")
    ap.add_argument("--deadline", type=float, required=True, help="epoch seconds; unfinished shards are cut then")
    ap.add_argument("--chunk", type=int, default=0, help="shards per evaluation (0: one evaluation)")
    ap.add_argument("--parallel", type=int, default=2, help="evaluations alive at a time")
    ap.add_argument("--out", default=".")
    ap.add_argument("shards", nargs="+")
    args = ap.parse_args()
    url = os.environ.get("MARS_GRADIENT_URL", "")
    if not url:
        print("::error::MARS_GRADIENT_URL is not set: no build service to ask")
        return 1
    api = Api(url, os.environ.get("MARS_GRADIENT_API_KEY", ""))
    project = os.environ.get("MARS_GRADIENT_PROJECT", "") or "mars"
    task = os.environ.get("MARS_GRADIENT_TASK", "") or "ci"
    shards = list(dict.fromkeys(args.shards))
    os.makedirs(args.out, exist_ok=True)
    reattach = [e for e in args.evaluation.replace(",", " ").split() if e]
    plan = plan_chunks(api, shards, reattach, args.chunk)
    if len(plan) > 1:
        print(f"{len(shards)} shard(s) in {len(plan)} evaluation(s), {max(1, args.parallel)} at a time")
    parts = [os.path.join(args.out, ".chunks", str(i)) for i in range(len(plan))]
    results = [None] * len(plan)
    gate = threading.Semaphore(max(1, args.parallel))

    def work(i):
        with gate:
            if time.time() >= args.deadline:  # the ceiling passed before this chunk's turn
                results[i] = ("", 0, 0, list(plan[i][1]))
                return
            results[i] = run_chunk(api, project, task, args.commit, plan[i][0], plan[i][1], args.deadline, parts[i])

    threads = [threading.Thread(target=work, args=(i,)) for i in range(len(plan))]
    for t in threads:
        t.start()
    for t in threads:
        t.join()
    merge(args.out, parts)
    passes = sum(r[1] for r in results)
    fails = sum(r[2] for r in results)
    cut = [s for r in results for s in r[3]]
    with open(os.path.join(args.out, "cut.txt"), "w") as f:
        for shard in cut:
            f.write(f"{shard}\n")
    with open(os.path.join(args.out, "evaluation.txt"), "w") as f:
        for (_, chunk_shards), r in zip(plan, results):
            if r[0]:
                f.write(f"{r[0]}\t{' '.join(chunk_shards)}\n")
    print(f"{passes} pass / {fails} fail / {len(cut)} cut")
    if not any(r[0] for r in results):
        print("::error::no evaluation could be started or followed")
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
