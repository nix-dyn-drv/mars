#!/usr/bin/env python3
"""Per-shard nix build logs: scrub, trim and parse.

A shard builds as one `nix build --store nsh:// .#<shard>` whose output is captured to
`logs/<shard>.log` by the build workflow. The scoreboard job stores a scrubbed, trimmed copy on
the `scoreboard` branch as `ci/logs/<shard>.log`, and tools/gen-site.py parses those into the
status page (per-crate status, the failing crate's error excerpt).

    python3 tools/buildlog.py trim < logs/1595.log > ci/logs/1595.log

Scrubbing is mandatory: the branch is public, the logs are not. Worker addresses, private
networks and anything listed in SCRUB_WORDS (space separated) are replaced.
"""

import os
import re
import sys

MAX_LINES = 600  # a trimmed log keeps its first HEAD_LINES and the last of the rest
HEAD_LINES = 60

HASH = r"[a-z0-9]{32}"
BUILDING = re.compile(rf"^building '/nix/store/{HASH}-(?P<nv>.+?)\.drv'(?: on '[^']*' \(job \d+\))?\.\.\.$")
# the remote planner's failure (nsh): "error: build of '<drv>' on '<worker>' failed: ..."
REMOTE_FAIL = re.compile(rf"^error: build of '/nix/store/{HASH}-(?P<nv>.+?)\.drv' on '[^']*' failed: ?(?P<msg>.*)$")
# nix's own local failure
LOCAL_FAIL = re.compile(rf"^error: builder for '/nix/store/{HASH}-(?P<nv>.+?)\.drv' failed with exit code (?P<code>\d+);?(?P<msg>.*)$")
# the planner's one-line summary that names the shard and its failing derivation
SHARD_FAIL = re.compile(rf"^build of '/nix/store/{HASH}-shard-(?P<shard>\d+)-unstable\.drv\^dummy' failed: (?P<msg>.*)$")
REASON = re.compile(r"^\s+Reason: (?P<reason>.*)$")
EXCERPT = re.compile(r"^\s+> ?(?P<line>.*)$")
LAST_LINES = re.compile(r"^\s+[Ll]ast \d+ log lines:$")
ANSI = re.compile(r"\x1b\[[0-9;]*[A-Za-z]")

NOISE = (
    re.compile(r"^  /nix/store/"),  # the "these N paths will be fetched" listing
    re.compile(r"^these \d+ (?:paths|derivations) will be (?:fetched|built)"),
    re.compile(r"^warning: Ignoring dynamic derivation "),
    re.compile(r"^error \(ignored\): SQLite database "),
    re.compile(r"^unpacking '.*' into the Git cache\.\.\.$"),
    re.compile(r"^copying path '/nix/store/"),
)
NOT_CRATES = ("cargo-dyndrv-build-dummy", "cargo-dyndrv-build", "src", "source")


def scrub(text, words=()):
    """Mask worker addresses, private networks, internal hostnames and the given words."""
    text = ANSI.sub("", text)
    for w in sorted((w for w in words if len(w) >= 6), key=len, reverse=True):
        text = text.replace(w, "<redacted>")
    text = re.sub(r"\bon '[^']*'", "on '<worker>'", text)
    text = re.sub(r"\b(?:10|127)\.\d{1,3}\.\d{1,3}\.\d{1,3}\b", "<ip>", text)
    text = re.sub(r"\b192\.168\.\d{1,3}\.\d{1,3}\b", "<ip>", text)
    text = re.sub(r"\b172\.(?:1[6-9]|2\d|3[01])\.\d{1,3}\.\d{1,3}\b", "<ip>", text)
    text = re.sub(r"\b[a-z0-9][a-z0-9.-]*\.(?:internal|local|amazonaws\.com|elb\.[a-z0-9.-]+)\b", "<host>", text)
    text = re.sub(r"(?:ssh(?:-ng)?://)[^\s'\"]+", "<ssh-host>", text)
    return text


def trim(text):
    lines = [l for l in text.split("\n") if not any(n.match(l) for n in NOISE)]
    while lines and not lines[-1].strip():
        lines.pop()
    if len(lines) > MAX_LINES:
        tail = MAX_LINES - HEAD_LINES - 1
        lines = lines[:HEAD_LINES] + [f"... {len(lines) - HEAD_LINES - tail} lines omitted ..."] + lines[-tail:]
    return "\n".join(lines) + ("\n" if lines else "")


def parse(text, crates=None):
    """Parse a per-shard log.

    crates: the shard's `<name>-<version>` strings (from shards/index.json); a failed derivation
    with one of those names is a crate failure, anything else (the dummy package, src) a shard
    failure. Returns {'attempted': [...], 'failures': [...], 'notes': [...], 'header': [...],
    'infra': bool}: notes are stray error lines, header the leading "# " comments.
    """
    crates = set(crates or ())
    attempted, failures, notes, header = [], [], [], []
    seen = set()
    infra = False
    lines = text.split("\n")
    i = 0
    while i < len(lines):
        line = lines[i]
        if line.startswith("# "):
            header.append(line[2:])
            i += 1
            continue
        m = BUILDING.match(line)
        if m:
            nv = m.group("nv")
            if nv in crates and nv not in seen:
                seen.add(nv)
                attempted.append(nv)
            i += 1
            continue
        m = REMOTE_FAIL.match(line) or LOCAL_FAIL.match(line)
        if m:
            nv = m.group("nv")
            f = {"drv": nv, "kind": "crate" if nv in crates else "shard", "message": m.group("msg").strip(),
                 "reason": "", "excerpt": []}
            if "code" in m.groupdict() and m.group("code"):
                f["reason"] = f"builder failed with exit code {m.group('code')}"
            i += 1
            in_excerpt = False
            while i < len(lines):
                l = lines[i]
                r = REASON.match(l)
                if r and not in_excerpt:
                    f["reason"] = r.group("reason").rstrip(".")
                elif LAST_LINES.match(l):
                    in_excerpt = True
                elif EXCERPT.match(l) and (in_excerpt or l.startswith("       >")):
                    f["excerpt"].append(EXCERPT.match(l).group("line"))
                elif l.startswith("       ") or l.startswith("         nix log"):
                    pass  # "For full logs, run:" / the nix log hint / wrapped reasons
                else:
                    break
                i += 1
            if not any(x["drv"] == nv for x in failures):
                failures.append(f)
            continue
        m = SHARD_FAIL.match(line)
        if m:
            msg = m.group("msg")
            if not REMOTE_FAIL.match(msg) and not LOCAL_FAIL.match(msg):
                notes.append(f"shard build failed: {msg.strip()}")
            i += 1
            continue
        if re.match(r"^cancelling job \d+:|^error: .*(timed out|connection|Connection|did not finish|unreachable|cannot connect|SSH)", line):
            infra = True
            if line.startswith("error:"):
                notes.append(line)
        elif line.startswith("error:") and not line.startswith("error (ignored)"):
            notes.append(line)
        i += 1
    # the client cancels its reservation after any failure; only a cancel or a lost connection
    # without a failed derivation points at the infrastructure
    infra = infra and not failures
    return {"attempted": attempted, "failures": failures, "notes": notes, "header": header, "infra": infra}


def summary_line(failure):
    """One line that says why a derivation failed, for search and lists."""
    ex = [l.rstrip() for l in failure["excerpt"]]
    skip = re.compile(r"aborting due to|rustc --explain|check-cfg|rerun-if|RUST_BACKTRACE|^\s*=\s*note", re.I)

    def with_next(i):
        s = ex[i].strip()
        for l in ex[i + 1:i + 3]:
            if l.strip():
                return (s + " " + l.strip())[:300]
        return s[:300]

    patterns = (
        (re.compile(r"^(?:error(?:\[E\d+\])?: |.*: fatal error: |fatal error: |cargo::?error=|Build script error: )"), False),
        (re.compile(r"panicked at "), True),
        (re.compile(r"^cargo:warning=.*\b(?:error|not found|No such file)", re.I), False),
        (re.compile(r"^Error:?$", re.I), True),
        (re.compile(r"(?:could not find|Could not run|not found|No such file|undefined reference|failed to)", re.I), False),
        (re.compile(r"error", re.I), False),
    )
    for pat, join_next in patterns:
        for i, l in enumerate(ex):
            s = l.strip()
            if s and pat.search(s) and not skip.search(s):
                return with_next(i) if join_next else s[:300]
    if failure["reason"]:
        return failure["reason"][:300]
    return (failure["message"] or "build failed")[:300]


def main(argv):
    if len(argv) < 2 or argv[1] not in ("trim", "parse"):
        print(__doc__, file=sys.stderr)
        return 2
    text = sys.stdin.read()
    if argv[1] == "trim":
        words = os.environ.get("SCRUB_WORDS", "").split()
        sys.stdout.write(trim(scrub(text, words)))
        return 0
    import json
    crates = set(argv[2:])
    print(json.dumps(parse(text, crates), indent=1))
    return 0


if __name__ == "__main__":
    sys.exit(main(sys.argv))
