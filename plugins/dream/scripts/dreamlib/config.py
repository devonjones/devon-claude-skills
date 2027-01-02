"""Runtime configuration — derive everything from the current project context so
the skill works on any repo, not just wyrd.

- project_log_dir : where Claude Code stores this project's session JSONL
- dream_home      : per-project derived-data root (`~/.dream/<slug>`, outside the repo)
- markers_dir     : the dream-marker stream producers append to (see
                    references/MARKER-CONTRACT.md)
- repo_slug       : owner/name for the GitHub-mining pipeline
"""

from __future__ import annotations

import os
import re
import subprocess


def _run(cmd: list[str], cwd: str | None = None) -> str:
    try:
        return subprocess.run(
            cmd, capture_output=True, text=True, cwd=cwd, timeout=10
        ).stdout.strip()
    except Exception:
        return ""


def project_dir() -> str:
    return os.environ.get("DREAM_PROJECT_DIR") or os.getcwd()


def git_root(cwd: str | None = None) -> str:
    return _run(["git", "rev-parse", "--show-toplevel"], cwd=cwd or project_dir())


def main_checkout(cwd: str | None = None) -> str:
    """A path whose basename is the SAME from every worktree of a repo.

    `--show-toplevel` returns the worktree dir, so keying on it gives each
    worktree its own orphan slug. The common git dir is shared by every
    worktree, so it is the identity:

      /repo/.git              -> /repo           (normal clone; slug unchanged)
      /x/store.git            -> /x/store        (--separate-git-dir)
      /super/.git/modules/sub -> .../modules/sub (submodule)

    For the last two the main checkout's own name is not recorded anywhere git
    can reach from a linked worktree - there is no core.worktree and nothing in
    the store points back at it - so the common dir's name is used instead. It
    is stable across worktrees, which is what the slug needs.

    Falls back to the worktree root only when git cannot report a common dir
    at all (git older than 2.13)."""
    common = _run(
        ["git", "rev-parse", "--path-format=absolute", "--git-common-dir"],
        cwd=cwd or project_dir(),
    )
    if not common:
        return git_root(cwd)
    common = common.rstrip("/")
    if common.endswith("/.git"):
        return os.path.dirname(common)
    return common[:-4] if common.endswith(".git") else common


def repo_of(cwd: str | None) -> str | None:
    """The repo a session belongs to, for grouping a whole box's sessions: the
    main checkout, so worktrees fold in; git's innermost repo, so a nested repo
    stays separate from its parent; the cwd itself outside git or when the
    directory no longer exists."""
    if not cwd:
        return None
    if not os.path.isdir(cwd):
        return cwd
    return main_checkout(cwd) or cwd


def project_slug(cwd: str | None = None) -> str:
    """Stable per-project key: the MAIN checkout's basename (so a sibling producer
    like pr-review-loop computes the SAME markers path, and every worktree of a repo
    writes to one stream)."""
    root = main_checkout(cwd)
    return os.path.basename(root or os.path.abspath(cwd or project_dir()))


def dream_home() -> str:
    """Per-project derived-data root, OUTSIDE the repo (never pollute the
    checkout): `~/.dream/<slug>`. Override with $DREAM_HOME."""
    d = os.environ.get("DREAM_HOME") or os.path.join(
        os.path.expanduser("~/.dream"), project_slug()
    )
    os.makedirs(d, exist_ok=True)
    return d


def subdir(name: str) -> str:
    d = os.path.join(dream_home(), name)
    os.makedirs(d, exist_ok=True)
    return d


def markers_dir() -> str:
    return subdir("markers")


def log_slug(path: str) -> str:
    """Claude Code's folder name for a project: every character but letters and digits
    becomes '-', so '.' and '_' do too, not only '/'."""
    return re.sub(r"[^A-Za-z0-9]", "-", path)


def project_log_dir(cwd: str | None = None) -> str:
    """Claude Code stores logs at ~/.claude/projects/<log_slug(cwd)>."""
    p = os.path.abspath(cwd or project_dir())
    return os.path.expanduser(os.path.join("~/.claude/projects", log_slug(p)))


def memory_dir(cwd: str | None = None) -> str:
    return os.path.join(project_log_dir(cwd), "memory")


def repo_slug(cwd: str | None = None) -> str:
    """owner/name for the current repo — $DREAM_REPO, else gh, else git remote."""
    if os.environ.get("DREAM_REPO"):
        return os.environ["DREAM_REPO"]
    cwd = cwd or project_dir()
    out = _run(
        ["gh", "repo", "view", "--json", "nameWithOwner", "-q", ".nameWithOwner"], cwd
    )
    if out:
        return out
    url = _run(["git", "remote", "get-url", "origin"], cwd)
    m = re.search(r"[:/]([^/:]+/[^/]+?)(?:\.git)?$", url)
    return m.group(1) if m else ""


# Dirs never worth scanning for a project DECISIONS.md (vendored / VCS / build).
_CORPUS_SKIP_DIRS = frozenset(
    {".git", ".venv", "venv", "node_modules", "__pycache__", ".tox", ".mypy_cache", "dist", "build"}
)


def known_corpus_files(cwd: str | None = None) -> list[str]:
    """Files the dedup pass treats as 'already known'. Walk up from the project
    dir to the git root collecting CLAUDE.md / AGENTS.md, plus ~/.claude/CLAUDE.md,
    plus EVERY DECISIONS.md under the git root (a project's authoritative
    architectural record), plus any paths in $DREAM_EXTRA_CORPUS (colon-separated).

    DECISIONS.md auto-discovery is presence-gated: repos without one are
    unaffected. The deterministic synth pre-flag already routes a strong
    DECISIONS.md match to a product/decision bucket, so recorded decisions get
    flagged without any per-project config."""
    cwd = os.path.abspath(cwd or project_dir())
    root = git_root(cwd) or cwd
    files: list[str] = []
    d = cwd
    while True:
        for name in ("CLAUDE.md", "AGENTS.md"):
            p = os.path.join(d, name)
            if os.path.exists(p):
                files.append(p)
        if d == root or os.path.dirname(d) == d:
            break
        d = os.path.dirname(d)
    # Every DECISIONS.md under the git root (skip vendored / VCS / build dirs).
    for dirpath, dirnames, filenames in os.walk(root):
        dirnames[:] = [dn for dn in dirnames if dn not in _CORPUS_SKIP_DIRS]
        if "DECISIONS.md" in filenames:
            files.append(os.path.join(dirpath, "DECISIONS.md"))
    for extra in (os.environ.get("DREAM_EXTRA_CORPUS", "").split(os.pathsep)):
        if extra and os.path.exists(extra):
            files.append(extra)
    home_claude = os.path.expanduser("~/.claude/CLAUDE.md")
    if os.path.exists(home_claude):
        files.append(home_claude)
    # De-dup, preserving first-seen order (DREAM_EXTRA_CORPUS may repeat a walk hit).
    return list(dict.fromkeys(files))
