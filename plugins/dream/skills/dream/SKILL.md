---
name: dream
description: |
  Mines a project's Claude Code session logs into proposed memories, CLAUDE.md
  rules, docs, skills, and DECISIONS.md entries ("AI dreaming"): distills
  sessions into friction digests, then consolidates across sessions with dedup
  against existing memory/docs and frequency-gated promotion. Also audits
  existing memories for stale, wrong or duplicated ones (`dream memaudit`).
  Use when the user asks to mine or learn from past sessions, "dream over my
  logs", improve project memory/docs from experience, audit memories for
  drift or retired hosts, or run a nightly or
  post-work self-improvement pass. Not for reviewer-roster tuning; use
  `dream-reviewers`.
argument-hint: "(optional) project dir, or session id to focus on"
---

# Dream — session miner

Turn accumulated session traces into durable project improvements. Two stages:
cheap deterministic distillation, then an Opus consolidation pass that you run.

Read [`references/MARKER-CONTRACT.md`](../../references/MARKER-CONTRACT.md) to also
fold in any structured markers producers left for you.

## 0. Locate the scripts

Use Glob to find the entry wrapper, then use its full literal path for every call:
```
Glob: **/plugins/dream/scripts/dream      (clone)   OR   **/dream/*/scripts/dream  (installed)
```
Run everything from the **target project directory** (so paths derive correctly),
or pass `DREAM_PROJECT_DIR=/path/to/project`. The tool needs nothing project-specific
— it derives the log dir, repo, `~/.dream/<slug>/` home, and the known-corpus
(CLAUDE.md/AGENTS.md + the project's memory dir + **every `DECISIONS.md` under the
git root**, auto-discovered) from context. `$DREAM_EXTRA_CORPUS` still appends more.

## 1. Distill (stage 1 — deterministic + local model)

```bash
<scripts>/dream distill          # all un-distilled sessions (cached by source hash)
<scripts>/dream distill --no-model   # heuristic only (fast, skips ollama)
<scripts>/dream stats            # friction + candidate-insight tallies
```

Distillation extracts **friction** (denials, corrections, tool errors) and runs a
local ollama model ([install](https://ollama.com), then `ollama pull` the model;
`WYRD_OLLAMA_URL`, default `http://localhost:11434`; `DREAM_MODEL`, default
`qwen2.5:7b`) to emit per-session candidate insights. The
live (most-recent) session is skipped unless `--include-live`. Digests are cached
in `~/.dream/<slug>/digests/` — only new sessions re-distill.

### Whole box (`dream box`)

```bash
<scripts>/dream box --days 7     # every session on this box from the last 7 days
```

Distills every session under `~/.claude/projects` modified in the window,
grouped by repo: a worktree that still exists folds into its main checkout,
nested repos stay separate, and a non-git directory, or one that no longer
exists, is its own group. Live sessions are
included. Sessions
whose cwd is under `/tmp` are skipped unless `--include-tmp`. The local model
is off unless `--with-model`. Writes
`~/.dream/box/<YYYYMMDD>-box.json`: each repo with its sessions (digest path,
human-turn, correction and denial counts, `models` used, `subagents` started by
model and type) and its memory dirs, the first place to dedup against.

On a box that runs the ticket-worker skill, a worker's session folds into the
ticket's repo and carries its `ticket`. The box file's `tickets` list has every
open ticket and those closed in the last 14 days, with the paths of their
transcripts (Claude, pi or agy), task files and reports. Trial runs are left out.

In every digest, `user_turns` holds only the human's own words, each with the
assistant text it answered (`after`). Relayed messages from other sessions,
task and Monitor notices, and Stop-hook feedback are dropped.

### Memory audit (`dream memaudit`)

```bash
<scripts>/dream memaudit --dir ~/.claude/projects/$(pwd | sed 's/[^A-Za-z0-9]/-/g')
<scripts>/dream memaudit --limit 3    # the 3 dirs on the box longest since audited
```

Flags memories that may no longer hold (the checks are listed at the top of
`scripts/dreamlib/memaudit.py`). Run it when asked to audit memories; the
nightly box pass runs `--limit 3`. It writes `~/.dream/box/<YYYYMMDD>-memaudit.md`
with each audited dir's canon files. Terms to flag go in `~/.dream/retired`, one
per line with the reason. The findings are leads; step 3 routes the verdicts.

## 2. Pool (stage 2a — deterministic)

```bash
<scripts>/dream synth            # → ~/.dream/<slug>/review/queue.json + QUEUE.md
```

Pools all candidate insights and lexically pre-flags likely-already-captured
ones. This is a HINT only — local clustering under-merges; you do the real
consolidation next.

## 3. Consolidate (stage 2b — YOU, or a spawned Opus Task)

Local embeddings/lexical clustering are too weak for semantic dedup, so the
judgment is yours. Read `review/queue.json` + the known corpus (defined in step 0).

**If the project has `DECISIONS.md` file(s), read each one IN FULL before
consolidating** — start to finish, do NOT skim or sample despite their length.
They are the authoritative architectural record and your single best dedup
reference: most "new architecture insight" candidates are already a numbered
decision (with its motivating example and a regression test), and you can only
see that — and spot when the log has drifted from shipped behavior — by holding
the whole log. Then:

1. **Cluster** the candidates into distinct lessons; count DISTINCT sessions per
   cluster (frequency).
2. **Dedup** against the known corpus — drop anything already captured (cite what,
   e.g. `DECISIONS.md:NNNN` / the decision number).
3. **Route** each surviving cluster:
   - `memory` — one-off preference, OR any lesson seen in only 1 session.
   - `CLAUDE.md` — a behavior rule recurring across **≥2 sessions** (frequency gates this).
   - `doc` / `skill` — deeper explanation / repeatable procedure.
   - `decisions-log` — a PRODUCT/architecture decision that belongs in a project
     `DECISIONS.md`, in one of two flavors: **(a)** a decision made or shipped in a
     session but never recorded, or **(b)** an existing entry now **stale or
     contradicted** by what shipped (drift). Cite the commits/code that prove it.
     **Anti-manufacture bar:** propose one ONLY when a session shows a real
     decision or reversal — never because something merely "looks undocumented."
     A well-maintained log (inline supersession tombstones) legitimately yields
     **zero** here; that is the correct, honest output, not a gap to fill.
   - `product-decision` — a product decision better tracked as an issue/ticket
     (e.g. a `bd` decision) than a `DECISIONS.md` entry. NEVER agent instructions.
   - `memory-audit` — if `dream memaudit` ran: each existing memory as keep,
     update (with the new text), merge (into which) or delete (with the
     evidence), after checking it against its dir's canon files. Propose only;
     never edit a memory. (The nightly box pass sends these to the owning tab
     instead; see [`references/box-pass.md`](../../references/box-pass.md).)
4. Write the routed buckets to **one self-contained per-run file**:
   `~/.dream/<slug>/review/pending/<YYYYMMDD>-dream.md` (today's date; **overwrite**
   it if a run already wrote it today — latest consolidation wins, do NOT append/
   accrete). This is the human review unit: everything from this run in one file
   the user can read in a sitting, then archive whole.

For a large backlog, spawn this step as a Task to keep main context lean.

## 4. Promote (copy-on-write gate)

- **memory** candidates → write to the project memory dir (low-stakes, reversible).
- **CLAUDE.md / doc / skill / decisions-log / product-decision** → **propose only**,
  collected into this run's `review/pending/<YYYYMMDD>-dream.md`. These are shared
  and load-bearing; never auto-edit — and `DECISIONS.md` especially is append-with-
  supersession by hand, so route every `decisions-log` proposal to the pending
  file, never an edit.

**Pending → reviewed lifecycle.** Proposals live in `review/pending/`; the
SessionStart hook warns about anything there. The user dismisses a run by moving
its file into `review/reviewed/` (or deleting it) once actioned — so keep each
run's proposals in its own file and never write into `review/reviewed/` yourself.

Report what you auto-wrote and what you propose (with a per-bucket count, including
a `decisions-log` count even when it is 0, and a `memory-audit` count when one ran).

## Running on a schedule (nightly, unattended)

Run headlessly on the local machine (it needs local session logs, `~/.dream/`
state and a reachable ollama, so not a cloud scheduler). See
[`references/SCHEDULING.md`](../../references/SCHEDULING.md) for the headless
command (`claude -p ... --permission-mode auto`) and systemd, launchd and cron
setups. For a whole box, use [`scripts/dream-nightly`](../../scripts/dream-nightly), which runs `dream box`
and then a headless lesson pass over the result.
