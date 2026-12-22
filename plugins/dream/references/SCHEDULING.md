# Scheduling dream runs (nightly, unattended)

Run `dream` (and `dream-reviewers`) on a schedule so the corpus stays mined
without you remembering to. Two pieces: a **headless command** that runs the
skill, and an **OS scheduler** that fires it. Pair it with the SessionStart
proposals hook (`hooks/session-start-proposals.sh`) so you're warned about
pending recommendations next time you open the project.

> This skill depends on **local files** (your Claude Code session logs, the
> `~/.dream/<slug>/` state, and — for the model pass — a reachable ollama). So it
> must run **on the machine where those live**, not in a cloud scheduler.

**Contents:** Box-wide nightly pass · The headless command · Linux (systemd) ·
macOS (launchd) · cron · Staggering dream + dream-reviewers

## Box-wide nightly pass (one per box, recommended)

Each box runs one timer that covers every repo on it. `scripts/dream-nightly`
runs `dream box`, then a headless `claude -p --permission-mode auto`
from the skills repo (`DREAM_REPO`, default: the clone the script lives in)
that follows [`box-pass.md`](box-pass.md): dedup, file dream beads, message
owner tabs, report to mission-control. `claude` and `bd` must be on the unit's
PATH (override the binary with `CLAUDE`); a Homebrew bd lives in
`/home/linuxbrew/.linuxbrew/bin`. If either step fails, the unit fails.

A run within 20 hours of the last good one (`DREAM_MIN_GAP_HOURS`) exits 0
without doing anything, because a WSL clock jump can fire the timer early. The
age comes from uptime when the box hasn't rebooted, so a clock jump can't fake
it. The stamp is `~/.dream/box/last-good`. For a manual or catch-up run, set
`DREAM_FORCE=1`, e.g. `DREAM_FORCE=1 DREAM_DAYS=7 scripts/dream-nightly`.

The window reaches back to the last good run (whole days, 1 to 7), so a
skipped or late night is mined by the next run. `DREAM_DAYS` sets it outright.

`~/.config/systemd/user/dream-nightly.service`:

```ini
[Unit]
Description=Nightly dream box pass

[Service]
Type=oneshot
Environment=PATH=%h/.local/bin:/home/linuxbrew/.linuxbrew/bin:/usr/local/bin:/usr/bin:/bin
ExecStart=%h/CouncilOfClaudes/skills/devon-claude-skills/plugins/dream/scripts/dream-nightly
TimeoutStartSec=2400
```

`~/.config/systemd/user/dream-nightly.timer`:

```ini
[Unit]
Description=Run dream-nightly daily

[Timer]
OnCalendar=*-*-* 04:13:00
Persistent=true
RandomizedDelaySec=300

[Install]
WantedBy=timers.target
```

Enable it with `systemctl --user daemon-reload && systemctl --user enable --now
dream-nightly.timer` (plus `loginctl enable-linger "$USER"`). It replaces the
per-project timers below, so disable any `dream-<project>` timers on that box.

## The headless command

```bash
claude -p "Run the dream skill on this project: distill new sessions, synth, then \
consolidate. Auto-write only genuinely-new memories; collect every proposal into \
the skill's review/pending/ file; do NOT auto-edit CLAUDE.md, skills, or DECISIONS.md. \
Print a per-bucket count. Do not manufacture insights." \
  --permission-mode auto
```

- **Run it from the target project directory** — the tool derives the log dir,
  repo, `~/.dream/<slug>/` home, and known-corpus from the working directory.
- **`--permission-mode auto`** is the key flag for unattended runs: the classifier
  auto-approves safe tool calls and blocks dangerous ones, failing **closed** when
  there's no human to ask. The pipeline shells out (the `dream` scripts, `python`,
  `git`, `gh`), so a stricter mode like `acceptEdits` would stall on those Bash
  calls. Avoid `--dangerously-skip-permissions` unless you accept full unattended
  tool access as yourself.
- **Auth** comes from your logged-in `~/.claude` credentials — the scheduled job
  runs as your user, so no API key is needed if you're signed in.
- Set `WYRD_OLLAMA_URL` / `DREAM_MODEL` if your ollama isn't at the default
  (`http://localhost:11434` / `qwen2.5:7b`).

For `dream-reviewers`, swap the prompt and ensure `gh` is authenticated.

---

## Linux — systemd user timer (recommended)

A user timer survives logout/reboot (with linger), catches missed runs, and logs
to the journal. Replace `<project>`, the project dir, and the `claude` path.

`~/.config/systemd/user/dream-<project>.service`:

```ini
[Unit]
Description=Dream session-miner for <project>

[Service]
Type=oneshot
WorkingDirectory=/home/<you>/path/to/<project>
# User units start with a MINIMAL PATH — this is the #1 cause of silent failure.
# Include the dir holding the `claude` binary (and node if your install needs it).
Environment=PATH=/home/<you>/.local/bin:/usr/local/bin:/usr/bin:/bin
# Optional: point at a non-default ollama for the model pass.
Environment=WYRD_OLLAMA_URL=http://localhost:11434
# Skip the night when there is nothing new to mine (see "Gating" below).
ExecCondition=/path/to/plugins/dream/scripts/dream gate --check sessions --peek
ExecStart=/home/<you>/.local/bin/claude -p "Run the dream skill on this project: distill new sessions, synth, consolidate. Auto-write only genuinely-new memories; collect proposals into the skill's review/pending/ file; do NOT auto-edit CLAUDE.md, skills, or DECISIONS.md. Print a per-bucket count. Do not manufacture insights." --permission-mode auto
ExecStartPost=/path/to/plugins/dream/scripts/dream gate --check sessions
TimeoutStartSec=2400
```

### Gating

`dream gate` runs the job only when there is new input. Use the same
`--check` on both lines: `sessions` for dream, `prs` for dream-reviewers.

- The `--peek` line (ExecCondition) exits 0 to run or 75 to skip quietly when
  nothing is new. When it cannot tell (unreadable logs, `gh` failing) it runs
  the job anyway.
- The plain line (ExecStartPost) records what the peek saw. It fails the unit
  when the state under `~/.dream/<slug>/` cannot be read or written, when the peek
  ran blind, or when no peek ran for that check.
- Any other failure (a crash, a misspelt option) exits 255, which systemd
  treats as a failed unit under either line. A skipped night is only ever a
  deliberate 75.

`--check prs` calls `gh pr list` from WorkingDirectory: `gh` must be on the
unit's PATH and authenticated non-interactively (`gh auth status` as that
user). Otherwise every peek runs blind and every record step fails the unit.

`~/.config/systemd/user/dream-<project>.timer`:

```ini
[Unit]
Description=Run dream-<project> daily

[Timer]
OnCalendar=*-*-* 03:17:00
Persistent=true          # run on next wake if the machine was off at fire time
RandomizedDelaySec=120

[Install]
WantedBy=timers.target
```

Enable it:

```bash
systemctl --user daemon-reload
systemctl --user enable --now dream-<project>.timer
loginctl enable-linger "$USER"     # fire even when you're not logged in
```

Operate it:

```bash
systemctl --user list-timers 'dream*'              # next fire times
systemctl --user start dream-<project>.service     # run once now (test)
journalctl --user -u dream-<project>.service -f    # watch a run
```

Note: `claude -p` buffers and prints its summary at exit, so the journal stays
quiet until the run finishes.

---

## macOS — launchd LaunchAgent

`~/Library/LaunchAgents/com.<you>.dream-<project>.plist`:

```xml
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN"
  "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
  <key>Label</key>            <string>com.<you>.dream-<project></string>
  <key>WorkingDirectory</key> <string>/Users/<you>/path/to/<project></string>
  <key>EnvironmentVariables</key>
  <dict>
    <!-- launchd also has a minimal env; set a full PATH. -->
    <key>PATH</key>            <string>/Users/<you>/.local/bin:/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin</string>
    <key>WYRD_OLLAMA_URL</key> <string>http://localhost:11434</string>
  </dict>
  <key>ProgramArguments</key>
  <array>
    <string>/Users/<you>/.local/bin/claude</string>
    <string>-p</string>
    <string>Run the dream skill on this project: distill new sessions, synth, consolidate. Auto-write only genuinely-new memories; collect proposals into the skill's review/pending/ file; do NOT auto-edit CLAUDE.md, skills, or DECISIONS.md. Print a per-bucket count. Do not manufacture insights.</string>
    <string>--permission-mode</string>
    <string>auto</string>
  </array>
  <key>StartCalendarInterval</key>
  <dict>
    <key>Hour</key>    <integer>3</integer>
    <key>Minute</key>  <integer>17</integer>
  </dict>
  <key>RunAtLoad</key>          <false/>
  <key>StandardOutPath</key>    <string>/Users/<you>/.dream/<project>/launchd.out.log</string>
  <key>StandardErrorPath</key>  <string>/Users/<you>/.dream/<project>/launchd.err.log</string>
</dict>
</plist>
```

Load / unload it:

```bash
launchctl bootstrap gui/$(id -u) ~/Library/LaunchAgents/com.<you>.dream-<project>.plist
launchctl bootout  gui/$(id -u) ~/Library/LaunchAgents/com.<you>.dream-<project>.plist   # to remove
launchctl kickstart -k gui/$(id -u)/com.<you>.dream-<project>                            # run once now (test)
```

(Older macOS: `launchctl load -w <plist>` / `launchctl unload -w <plist>`.)

Notes:
- LaunchAgents run only while you're **logged in** — there's no `linger`
  equivalent. If the Mac was asleep at the fire time, launchd runs the missed
  `StartCalendarInterval` job **once** on wake.
- Set the full `PATH` in `EnvironmentVariables` (note `/opt/homebrew/bin` on Apple
  Silicon) — launchd does not source your shell profile.
- Logs go to the `StandardOutPath` / `StandardErrorPath` files.

---

## cron (portable fallback, Linux or macOS)

```bash
crontab -e
```

```cron
# m h dom mon dow  — runs at 03:17 daily
PATH=/home/<you>/.local/bin:/usr/local/bin:/usr/bin:/bin
17 3 * * * cd /home/<you>/path/to/<project> && claude -p "Run the dream skill on this project: distill, synth, consolidate; auto-write only new memories; collect proposals into review/pending/; do not auto-edit shared files. Print a per-bucket count." --permission-mode auto >> "$HOME/.dream/<slug>/cron.log" 2>&1
```

Caveats: cron's env is the most minimal of all — set `PATH` at the top and use
absolute paths. cron does **not** catch missed runs (a machine off at 03:17 skips
that day), and on macOS `cron` needs Full Disk Access granted to `/usr/sbin/cron`
in System Settings → Privacy. Prefer the systemd/launchd options above when
available.

---

## Staggering dream + dream-reviewers

Give each its own unit/job a few minutes apart (e.g. `03:17` and `03:47`) so they
don't contend for ollama or the GitHub API. Both write per-run files into
`~/.dream/<slug>/review/pending/`, which the SessionStart hook surfaces together.
