# Box lesson pass

The standing instructions for the nightly `dream-nightly` run, which reads the
box file that `dream box` just wrote, from the skills repo (`DREAM_REPO`, the
run's working directory). Per-repo memory capture already works; the gap is
lessons that recur across repos and never spread, so most nights file nothing.

## Bookkeeping

- Start with `bd dolt pull` in the skills repo.
- Before filing a bead in a repo, run `bd dolt pull` there, and `bd dolt push`
  after.
- Run each sync as `GIT_SSH_COMMAND="ssh -o BatchMode=yes -o ConnectTimeout=20"
  timeout 90 bd dolt pull` (or `push`). If it fails, run it once more with
  `ssh -v` added and put the last 15 lines in the report: dolt's own error is
  only "ssh-add" hints, which don't say whether it was the network, auth or a
  hang. Carry on without the sync; a bead filed while push fails stays local,
  so say so in the report.
- Never run `bd migrate schema`, even if bd says to. Leave the store alone,
  skip that repo's beads, and put bd's message in the report; schema
  migrations belong to the box's beads-* session.
- Log each delivery in `~/.dream/<slug>/review/delivered.md`, where `<slug>` is
  the repo's `slug` in the box file (date, lesson, owner tab, outcome). Check
  that file before sending, and never resend.
- Read `~/.dream/box/watch.md` before mining, so a pattern seen again tonight
  is recognised and sent.

## Mine

Read the box file. In each digest, `user_turns` has the human's words with the
assistant text they answered (`after`). A digest holds the whole session, so
read only turns whose `ts` falls inside the run's `--days` window. Skip relayed
peer text (lines that start like `[from X]`, `[A MC -> B MC]` or
`cryo-backend:`), which the human pasted but did not write.

Dedup every lesson against the repo's `memory_dirs`, its CLAUDE.md, AGENTS.md
and `docs/` (and sibling repos' `docs/`), `bd memories`, `~/.claude/CLAUDE.md`
and every `~/.claude/projects/*/memory`. Those dirs start with `-`, so grep from
`~/.claude/projects` with `./*/memory/`: a bare `*/memory/` is read as grep
options and fails.

## Audit memories

Memories go stale: a rule changes in CLAUDE.md or TEAM.md and the lanes' own
memories keep the old one (and outrank a peer who quotes the new one), a host is
retired, a path moves, an observation was wrong. Each night audit a few dirs:

1. Run `dream memaudit --limit 3` (the `dream` script beside `dream-nightly`).
   It picks the dirs longest since audited and writes
   `~/.dream/box/<YYYYMMDD>-memaudit.md`: per dir its cwd, its canon files,
   dir findings, and each flagged memory with its evidence, most severe first.
   Terms to flag (retired hosts, renamed tools) come from `~/.dream/retired`,
   one per line with the reason: `hades decommissioned 2026-11-21`.
2. Judge every memory in each audited dir, not just the flagged ones. Read the
   dir's canon files first. The most harmful case is a memory that contradicts
   its canon or a newer verbatim statement from Devon, so look for those across
   all the dir's memories, and against sibling lanes' memories in the same
   workspace. Then classify each memory: keep, update (give the corrected
   text), merge (name the one it merges into) or delete (give the evidence).
   A `closed-bead` finding means stale only when the memory waits on that
   bead; citing the bead it was learned in is fine. An `orphan` dir's
   memories load for no one: propose moving whatever still holds to the
   lane's current dir.
3. Propose only. Never edit, move or delete a memory: they belong to the
   sessions that load them.

## Deliver

- If `~/.dream/routing.md` exists, its routes win (for example, a repo group
  that reports to one coordinator tab).
- A per-repo lesson becomes a bead in the owner repo (`-l dream`) and a message
  to the owner tab. A repo without beads gets the message only. When several
  tabs share one cwd, message each tab whose area the lesson concerns.
- A lesson seen in 2+ repos goes to mission-control, prefixed `dream:`.
- A bug in the dream tooling becomes a `-l dream` bead in the skills repo, and
  the box's skills tab hears about it.
- A pattern seen only once: don't send it. Append it to
  `~/.dream/box/watch.md` (date, repo, pattern, session id) and send it when a
  later night sees it again.
- Memory-audit proposals go to the tab whose cwd is the audited dir's cwd, one
  message per tab listing each memory and its proposed change; no bead. A dir
  with no live tab, or an orphan dir, goes in the mission-control report.
- Finish with a short report to mission-control: repos read, beads filed,
  messages sent, and dirs audited with their keep/update/merge/delete counts.

Send every message with `SendMessage`, addressing tabs by the names `ListAgents`
shows. If a tab is not listed, don't retry: log the lesson in `delivered.md` as
undelivered and name it in the mission-control report.

Never edit other repos, open PRs, print secrets, or quote vault or paid text.
