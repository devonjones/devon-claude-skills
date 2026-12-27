"""Memory audit, deterministic stage: find memories that may be stale, wrong or
duplicated, with evidence, for a judgment pass to classify. It reads and never
writes a memory.

Sources: every Claude Code memory dir under ~/.claude/projects (one per cwd),
plus `bd memories` for each audited cwd that has a beads store.

Checks, most harmful first:
  retired      mentions a term listed in ~/.dream/retired (a decommissioned host, a renamed tool)
  dead-path    names a backticked path that no longer exists (not /tmp, not a bare /route)
  duplicate    same body, same name, or near-same text as a memory in another dir or file
  index        a MEMORY.md line points at a missing file, or a file has no MEMORY.md line
  link         a [[link]] names no memory in the same dir
  closed-bead  names a closed bead of its repo: stale only if it waits on that bead, since
               most memories cite the bead they were learned in
  frontmatter  name, description or type missing
and per dir: orphan (its cwd is gone), symlinked (its cwd resolves elsewhere, so a
second dir may hold the live memories), tmp (a /tmp cwd), and unreadable or
bd-unavailable when a check could not run, so a skipped check never reads as clean.

For the judgment pass each audited dir also lists its canon: the CLAUDE.md,
AGENTS.md, TEAM.md and DECISIONS.md files that outrank a memory, so a memory
contradicting them can be found.
"""

from __future__ import annotations

import glob
import json
import os
import re
import subprocess
import time
from dataclasses import dataclass, field

from . import config

SEVERITY = {"retired": 1, "dead-path": 1, "orphan": 1, "unreadable": 1,
            "duplicate": 2, "symlinked": 2, "index": 2, "bd-unavailable": 2, "link": 3,
            "closed-bead": 3, "frontmatter": 3, "tmp": 3}

_FRONT = re.compile(r"\s*---\n(.*?)\n---\n?(.*)", re.S)
_PATH = re.compile(r"`((?:~|/)[^`\s*<>{}$|\"']+)`")
_LINK = re.compile(r"\[\[([^\]|#]+)")
_INDEX = re.compile(r"\]\(([^)#\s]+\.md)\)")
_BEAD = re.compile(r"\b[A-Za-z][\w-]*-[a-z0-9]{2,5}(?:\.\d+)*\b")
# Placeholder paths in examples are not claims about the box.
_PLACEHOLDER = re.compile(r"<|\.\.\.|…|\bfoo\b|\bexample\b|XXX|/path/to")


@dataclass
class Memory:
    dir: str          # the ~/.claude/projects/<x> dir, or the repo for beads
    name: str         # file name relative to the memory dir, or the bd key
    src: str          # "file" or "beads"
    text: str
    mtime: float | None = None
    front: dict = field(default_factory=dict)
    body: str = ""
    findings: list = field(default_factory=list)

    def add(self, kind: str, detail: str) -> None:
        self.findings.append({"kind": kind, "detail": detail})


def frontmatter(text: str) -> tuple[dict, str]:
    m = _FRONT.match(text)
    if not m:
        return {}, text.strip()
    d = {}
    for line in m[1].split("\n"):
        k = re.match(r"\s*(name|description|type):\s*(.*)", line)
        if k and k[1] not in d and k[2].strip():
            d[k[1]] = k[2].strip().strip("\"'")
    return d, m[2].strip()


def project_cwd(projdir: str) -> str | None:
    """The cwd a project dir belongs to: the cwd in its newest session log whose
    slug is the dir's name, else that log's last cwd (a session can cd away)."""
    want = os.path.basename(projdir.rstrip("/"))
    logs = sorted(glob.glob(os.path.join(projdir, "*.jsonl")), key=os.path.getmtime,
                  reverse=True)
    err = None
    for log in logs:
        last = None
        try:
            with open(log, encoding="utf-8", errors="replace") as fh:
                for line in fh:
                    if '"cwd"' not in line:
                        continue
                    try:
                        cwd = json.loads(line).get("cwd")
                    except ValueError:
                        continue
                    if not cwd:
                        continue
                    if re.sub(r"[^A-Za-z0-9]", "-", cwd) == want:
                        return cwd
                    last = cwd
        except OSError as e:
            err = e
            continue
        if last:
            return last
    if err:
        raise err  # not an orphan: the log that names the cwd may be the unreadable one
    return None


def load_retired(path: str | None = None) -> list[tuple[str, str]]:
    """~/.dream/retired: one term per line, then why, e.g.
    `hades  decommissioned 2026-11-21`. Blank lines and # comments are skipped."""
    path = path or os.path.expanduser("~/.dream/retired")
    out = []
    try:
        with open(path) as fh:
            for line in fh:
                parts = line.split(None, 1)
                if parts and not parts[0].startswith("#"):
                    out.append((parts[0], parts[1].strip() if len(parts) > 1 else ""))
    except FileNotFoundError:
        pass
    return out


class BdError(Exception):
    pass


def _bd(args: list[str], cwd: str):
    try:
        r = subprocess.run(["bd", *args], cwd=cwd, capture_output=True, text=True,
                           timeout=60)
    except (OSError, subprocess.TimeoutExpired) as e:
        raise BdError(f"bd {args[0]}: {e}") from e
    if r.returncode != 0:
        raise BdError(f"bd {args[0]} exited {r.returncode}: {r.stderr.strip()[:200]}")
    try:
        return json.loads(r.stdout or "null")
    except ValueError as e:
        raise BdError(f"bd {args[0]}: bad JSON: {e}") from e


def has_beads(cwd: str | None) -> bool:
    return bool(cwd) and os.path.isdir(os.path.join(cwd, ".beads"))


def closed_beads(cwd: str) -> set[str]:
    # ponytail: only the cwd's own store; a memory naming another repo's bead isn't checked.
    rows = _bd(["list", "--status=closed", "--json", "--brief", "--limit", "0"], cwd)
    if not isinstance(rows, list | None):
        raise BdError(f"bd list: expected a JSON list, got {type(rows).__name__}")
    return {r["id"] for r in rows or [] if isinstance(r, dict) and "id" in r}


def bd_memories(cwd: str) -> dict:
    d = _bd(["memories", "--json"], cwd)
    if not isinstance(d, dict | None):
        raise BdError(f"bd memories: expected a JSON object, got {type(d).__name__}")
    return {k: v for k, v in (d or {}).items() if isinstance(v, str)}


def canon(cwd: str | None) -> list[str]:
    if not cwd or not os.path.isdir(cwd):
        return []
    home = os.path.expanduser("~")
    files = []
    # A symlinked cwd has two sets of parents; a shared doc may sit beside either.
    for start in dict.fromkeys((os.path.abspath(cwd), os.path.realpath(cwd))):
        d = start
        while True:
            for n in ("CLAUDE.md", "AGENTS.md", "TEAM.md"):
                p = os.path.join(d, n)
                if os.path.isfile(p):
                    files.append(p)
            if d in (home, os.path.dirname(d)):
                break
            d = os.path.dirname(d)
    files += [f for f in config.known_corpus_files(cwd) if f.endswith("DECISIONS.md")]
    files.append(os.path.join(home, ".claude", "CLAUDE.md"))
    return [f for f in dict.fromkeys(files) if os.path.isfile(f)]


def _slug(name: str) -> str:
    """[[feedback-x]] names feedback_x.md: links are kebab, files often snake."""
    return name.strip().lower().replace("_", "-")


def _shingles(text: str) -> set:
    w = re.findall(r"\w+", text.lower())
    return {tuple(w[i:i + 3]) for i in range(len(w) - 2)}


def _load_dir(projdir: str) -> tuple[list[Memory], str | None, list[str]]:
    mem = os.path.join(projdir, "memory")
    out, index, unreadable = [], None, []
    def walk_error(e: OSError) -> None:
        unreadable.append(f"{os.path.relpath(e.filename, mem)}/: {e.strerror or e}")

    for root, _, files in os.walk(mem, onerror=walk_error):
        for f in sorted(files):
            p = os.path.join(root, f)
            rel = os.path.relpath(p, mem)
            try:
                with open(p, encoding="utf-8", errors="replace") as fh:
                    text = fh.read()
            except OSError as e:
                unreadable.append(f"{rel}: {e.strerror or e}")
                continue
            if rel == "MEMORY.md":
                index = text
                continue
            if not f.endswith(".md"):
                continue
            m = Memory(projdir, rel, "file", text, os.path.getmtime(p))
            m.front, m.body = frontmatter(text)
            out.append(m)
    return out, index, unreadable


def _check_refs(m: Memory, retired, closed: set[str]) -> None:
    text = m.text
    for p in sorted({x.rstrip(".,:;)") for x in _PATH.findall(text)}):
        p = p.split(":")[0]
        if _PLACEHOLDER.search(p) or p.startswith("/tmp/") or \
                (p.startswith("/") and p.rstrip("/").count("/") < 2):
            continue
        if not os.path.lexists(os.path.expanduser(p)):
            m.add("dead-path", p)
    for term, why in retired:
        if re.search(r"\b" + re.escape(term) + r"\b", text, re.I):
            m.add("retired", f"{term}: {why}" if why else term)
    for bead in sorted(set(_BEAD.findall(text)) & closed):
        m.add("closed-bead", bead)


def audit(projects: str = "~/.claude/projects", only: list[str] | None = None,
          retired: list[tuple[str, str]] | None = None, beads: bool = True) -> dict:
    """Audit the project dirs in `only` (default: every dir with memories).
    Every dir is still read, so a duplicate in an unaudited dir is found."""
    projects = os.path.expanduser(projects)
    retired = load_retired() if retired is None else retired
    dirs = sorted(d for d in glob.glob(os.path.join(projects, "*"))
                  if os.path.isdir(os.path.join(d, "memory")))
    want = set(only) if only is not None else set(dirs)

    every: list[Memory] = []
    report = {"generated_at": time.strftime("%Y-%m-%dT%H:%M:%S%z"),
              "retired": [t for t, _ in retired], "dirs": []}
    for d in dirs:
        mems, index, unreadable = _load_dir(d)
        every += mems
        if d not in want:
            continue
        found = [{"kind": "unreadable", "detail": u} for u in unreadable]
        try:
            cwd = project_cwd(d)
        except OSError as e:
            cwd = None
            found.append({"kind": "unreadable", "detail": f"session log: {e.strerror or e}"})
        entry = {"dir": d, "cwd": cwd, "count": len(mems), "findings": found,
                 "canon": canon(cwd), "memories": mems}
        if cwd is None:
            if not found:
                entry["findings"].append({"kind": "orphan",
                                          "detail": "no session log names a cwd"})
        elif not os.path.isdir(cwd):
            entry["findings"].append({"kind": "orphan", "detail": f"{cwd} no longer exists"})
        elif os.path.realpath(cwd) != os.path.abspath(cwd):
            entry["findings"].append({"kind": "symlinked",
                                      "detail": f"{cwd} -> {os.path.realpath(cwd)}"})
        if cwd and cwd.startswith("/tmp/"):
            entry["findings"].append({"kind": "tmp", "detail": cwd})

        closed: set[str] = set()
        bmems: dict = {}
        if beads and has_beads(cwd):
            try:
                closed, bmems = closed_beads(cwd), bd_memories(cwd)
            except BdError as e:
                entry["findings"].append({"kind": "bd-unavailable", "detail": str(e)})
        names = {_slug(os.path.splitext(os.path.basename(m.name))[0]) for m in mems}
        names |= {_slug(m.front["name"]) for m in mems if "name" in m.front}
        indexed = set(_INDEX.findall(index or ""))
        if index is not None:
            for target in sorted(indexed):
                if "/" not in target and not os.path.exists(os.path.join(d, "memory", target)):
                    entry["findings"].append({"kind": "index",
                                              "detail": f"MEMORY.md links missing {target}"})
        for m in mems:
            missing = [k for k in ("name", "description", "type") if k not in m.front]
            if missing:
                m.add("frontmatter", "missing " + ", ".join(missing))
            if index is not None and m.name not in indexed:
                m.add("index", "no MEMORY.md line")
            for link in sorted(set(_LINK.findall(m.body))):
                if _slug(link) not in names:
                    m.add("link", f"[[{link.strip()}]]")
            _check_refs(m, retired, closed)
        for key, text in sorted(bmems.items()):
            bm = Memory(cwd, key, "beads", text, None, {}, text)
            _check_refs(bm, retired, closed)
            every.append(bm)
            entry["memories"].append(bm)
        report["dirs"].append(entry)

    _duplicates(every, want)
    for entry in report["dirs"]:
        flagged = [m for m in entry["memories"] if m.findings]
        flagged.sort(key=lambda m: (min(SEVERITY[f["kind"]] for f in m.findings),
                                    -len(m.findings), m.name))
        entry["memories"] = [_row(m) for m in flagged]
        entry["flagged"] = len(flagged)
    report["dirs"].sort(key=lambda e: (-sum(4 - SEVERITY[f["kind"]] for m in e["memories"]
                                            for f in m["findings"]), e["dir"]))
    return report


def _duplicates(every: list[Memory], want: set[str]) -> None:
    """Flag a memory being audited that matches one elsewhere: same body, same
    file name in another dir, or 3-word-shingle Jaccard >= 0.4. Only audited
    memories get the finding; the other copy is named in its detail. bd
    memories are loaded only for audited dirs, so they always count."""
    audited = lambda m: m.src == "beads" or m.dir in want  # noqa: E731
    where = lambda m: f"{m.dir}:{m.name}"  # noqa: E731
    seen: set[tuple[int, int]] = set()

    def flag(m: Memory, o: Memory, why: str) -> None:
        if audited(m) and (id(m), id(o)) not in seen:
            seen.add((id(m), id(o)))
            m.add("duplicate", f"{why} {where(o)}")

    groups: dict[tuple[str, str], list[Memory]] = {}
    for m in every:
        if m.body.strip():
            groups.setdefault(("same body as", m.body.strip()), []).append(m)
        if m.src == "file":
            groups.setdefault(("same name as", os.path.basename(m.name)), []).append(m)
    for (why, _), ms in groups.items():
        for m in ms:
            for o in ms:
                if o is not m and (why == "same body as" or o.dir != m.dir):
                    flag(m, o, why)
    big = [(m, _shingles(m.body)) for m in every if len(m.body) > 120]
    # ponytail: O(n^2) over ~500 memories is a second or two; bucket by shingle if it grows.
    for i, (a, sa) in enumerate(big):
        for b, sb in big[i + 1:]:
            if (id(a), id(b)) in seen or (id(b), id(a)) in seen:
                continue
            if min(len(sa), len(sb)) * 2.5 < max(len(sa), len(sb)):
                continue
            inter = len(sa & sb)
            if inter and inter / (len(sa) + len(sb) - inter) >= 0.4:
                flag(a, b, "near-same text as")
                flag(b, a, "near-same text as")


def _row(m: Memory) -> dict:
    age = int((time.time() - m.mtime) / 86400) if m.mtime else None
    return {"name": m.name, "src": m.src, "age_days": age,
            "description": m.front.get("description", ""), "findings": m.findings}


def render(report: dict) -> str:
    out = [f"# Memory audit, {report['generated_at']}", "",
           "Deterministic findings only. Each flagged memory still needs a judgment: "
           "keep, update, merge or delete. Severity 1 is most likely wrong.",
           "Retired terms: " + (", ".join(report.get("retired") or [])
                                or "none loaded (add them to ~/.dream/retired)"), ""]
    for e in report["dirs"]:
        if not e["findings"] and not e["memories"]:
            continue
        out.append(f"## {e['cwd'] or e['dir']}")
        out.append(f"{e['dir']} - {e['count']} memories, {e['flagged']} flagged")
        for f in e["findings"]:
            out.append(f"- **dir {f['kind']}**: {f['detail']}")
        if e["canon"]:
            out.append("- canon: " + ", ".join(e["canon"]))
        for m in e["memories"]:
            sev = min(SEVERITY[f["kind"]] for f in m["findings"])
            age = f", {m['age_days']}d old" if m["age_days"] is not None else ""
            tag = " (bd memory)" if m["src"] == "beads" else ""
            out.append(f"- [{sev}] `{m['name']}`{tag}{age}")
            for f in m["findings"]:
                out.append(f"  - {f['kind']}: {f['detail']}")
        out.append("")
    return "\n".join(out) + "\n"


def pick(projects: str, limit: int, state: dict) -> list[str]:
    """The `limit` dirs to audit tonight: never audited first, then the longest
    since audited, larger dirs first on a tie."""
    projects = os.path.expanduser(projects)
    dirs = [d for d in glob.glob(os.path.join(projects, "*"))
            if os.path.isdir(os.path.join(d, "memory"))]
    size = lambda d: len(glob.glob(os.path.join(d, "memory", "*.md")))  # noqa: E731
    dirs.sort(key=lambda d: (state.get(d, ""), -size(d)))
    return dirs[:limit]
