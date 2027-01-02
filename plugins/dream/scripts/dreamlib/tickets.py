"""Ticket workers: one short agent session per ticket, started by a PM session with
the ticket-worker skill. Its job records outlive the worktrees, so they say which
repo a closed worker's session belongs to and where its history is.
"""

from __future__ import annotations

import glob
import json
import os
import re
import time

from . import config

KEEP_DAYS = 14  # a closed ticket stays listed: review findings arrive after closing


def _root() -> str:
    return os.path.expanduser("~/.local/share/ticket-worker")


def is_trial(path: str | None) -> bool:
    """Is this a worktree of a test run? Those keep their state under ~/.cache or in a
    folder named for the trial. The ticket id after /trees/ doesn't count."""
    state, trees, _ = (path or "").partition("/trees/")
    return bool(trees) and (
        state.startswith(os.path.expanduser("~/.cache/")) or "trial" in os.path.basename(state)
    )


def load_jobs(warn) -> list[dict]:
    jobs = []
    for f in sorted(glob.glob(os.path.join(_root(), "jobs", "*.json"))):
        try:
            with open(f) as fh:
                job = json.load(fh)
            if not (all(job[k] and isinstance(job[k], str) for k in ("ticket", "repo", "tree", "on"))
                    and isinstance(job.get("closed_at") or 0, (int, float))
                    and isinstance(job.get("conversation") or "", str)):
                raise ValueError("a field is empty or has the wrong type")
            if not is_trial(job["tree"]):
                jobs.append(job)
        except (OSError, ValueError, KeyError, TypeError) as e:
            warn(f"  ticket record unreadable, skipped: {f}: {type(e).__name__}: {e}")
    return jobs


def job_of(cwd: str | None, jobs: list[dict]) -> dict | None:
    return next((j for j in jobs if cwd and (cwd + "/").startswith(j["tree"] + "/")), None)


def _transcripts(job: dict, projects: str, warn) -> list[str]:
    tree, conversation = job["tree"], job.get("conversation")
    if not job["on"].startswith("agy"):
        # Claude Code or pi: each names a folder after the worktree, so look in both.
        pi = os.path.expanduser("~/.pi/agent/sessions/--" + tree.strip("/").replace("/", "-") + "--")
        folders = [os.path.join(projects, config.log_slug(tree)), pi]
        return sorted(f for d in folders for f in glob.glob(os.path.join(glob.escape(d), "*.jsonl")))
    found = sorted(glob.glob(os.path.expanduser(
        f"~/.gemini/antigravity-cli/brain/{glob.escape(conversation or '') or '*'}"
        "/.system_generated/logs/transcript.jsonl")))
    if not conversation:
        # The first line is the PM's brief, which names the worktree. T-1 is not T-10 or T-1.2.
        names_tree = re.compile(re.escape(tree) + r"(?![\w-]|\.\w)")
        found = [f for f in found if names_tree.search(_first_line(f, warn))]
    return found


def _first_line(path: str, warn) -> str:
    try:
        with open(path, encoding="utf-8", errors="replace") as fh:
            return fh.readline()
    except OSError as e:
        warn(f"  transcript unreadable, skipped: {path}: {e}")
        return ""


def _files(folder: str, ticket: str) -> list[str]:
    """<ticket>.md and its timestamped versions. The stamp is 10 digits or more, so that
    ticket a doesn't claim the file of ticket a.1."""
    mine = re.compile(re.escape(ticket) + r"(\.\d{10,})?\.md")
    return sorted(f for f in glob.glob(os.path.join(_root(), folder, "*.md"))
                  if mine.fullmatch(os.path.basename(f)))


def recent(jobs: list[dict], projects: str, warn) -> list[dict]:
    """Open tickets and those closed in the last KEEP_DAYS, each with the files that exist.
    An empty transcripts list means looked for and not found."""
    cutoff = time.time() - KEEP_DAYS * 86400
    return [{**j, "transcripts": _transcripts(j, projects, warn),
             "task_files": _files("tasks", j["ticket"]), "reports": _files("reports", j["ticket"])}
            for j in jobs if (j.get("closed_at") or cutoff) >= cutoff]
