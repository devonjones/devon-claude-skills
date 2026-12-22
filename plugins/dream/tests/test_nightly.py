import os
import shutil
import subprocess
import time

import pytest

SRC = os.path.join(os.path.dirname(__file__), "..", "scripts", "dream-nightly")


def _sh(path, body):
    with open(path, "w") as f:
        f.write("#!/usr/bin/env bash\n" + body)
    os.chmod(path, 0o755)


@pytest.fixture
def box(tmp_path):
    scripts = tmp_path / "repo" / "plugins" / "dream" / "scripts"
    bin_, home = tmp_path / "bin", tmp_path / "home"
    boxdir = home / ".dream" / "box"
    for d in (scripts, bin_, boxdir):
        d.mkdir(parents=True)
    (boxdir / "20000101-box.json").write_text("{}")
    shutil.copy(SRC, scripts / "dream-nightly")
    args, log = tmp_path / "dream-args", tmp_path / "prompts"
    _sh(scripts / "dream", f"""
echo "$@" > {args}
[ -n "${{DREAM_NOWRITE:-}}" ] || touch "$HOME/.dream/box/$(date +%Y%m%d)-box.json"
[ -z "${{DREAM_FAIL:-}}" ] || exit 3
""")
    _sh(bin_ / "claude", f"""
printf '%s\\n' "$PWD" "$@" > {log}
exit "${{CLAUDE_EXIT:-0}}"
""")

    def run(**env):
        e = {"HOME": str(home), "PATH": f"{bin_}:/usr/bin:/bin",
             "DREAM_REPO": str(tmp_path), **env}
        r = subprocess.run([str(scripts / "dream-nightly")], env=e,
                           capture_output=True, text=True)
        read = lambda p: p.read_text() if p.exists() else ""
        return r, read(log), read(args)
    return run


def test_runs_headless_claude_on_todays_box(box, tmp_path):
    r, prompts, args = box()
    assert r.returncode == 0, r.stderr
    cwd, flag, prompt, *rest = prompts.splitlines()
    assert cwd == str(tmp_path)
    assert flag == "-p" and rest == ["--permission-mode", "auto"]
    assert time.strftime("%Y%m%d") + "-box.json" in prompt
    assert "references/box-pass.md" in prompt
    assert args.strip() == "box --days 1"


def test_days_passes_through(box):
    _, _, args = box(DREAM_DAYS="3")
    assert args.strip() == "box --days 3"


@pytest.mark.parametrize("env", [{"DREAM_FAIL": "1"}, {"DREAM_NOWRITE": "1"}])
def test_no_fresh_box_fails_without_claude(box, env):
    r, prompts, _ = box(**env)
    assert r.returncode != 0
    assert prompts == ""


def test_claude_override(box, tmp_path):
    os.rename(tmp_path / "bin" / "claude", tmp_path / "my-claude")
    r, prompts, _ = box(CLAUDE=str(tmp_path / "my-claude"))
    assert r.returncode == 0, r.stderr
    assert prompts


def test_claude_failure_fails(box):
    r, _, _ = box(CLAUDE_EXIT="2")
    assert r.returncode == 2


def test_repo_defaults_to_the_clone_holding_the_script(box, tmp_path):
    r, prompts, _ = box(DREAM_REPO="")
    assert r.returncode == 0, r.stderr
    assert prompts.splitlines()[0] == str(tmp_path / "repo")


def _stamp(tmp_path, text):
    (tmp_path / "home" / ".dream" / "box" / "last-good").write_text(text)


def _boot_id():
    try:
        return open("/proc/sys/kernel/random/boot_id").read().strip()
    except OSError:
        return ""


def test_good_run_writes_stamp_and_next_run_skips(box, tmp_path):
    r, _, _ = box()
    assert r.returncode == 0, r.stderr
    assert (tmp_path / "home" / ".dream" / "box" / "last-good").exists()
    (tmp_path / "prompts").unlink()
    r, prompts, _ = box()
    assert r.returncode == 0 and "skipping" in r.stdout
    assert prompts == ""


def test_failed_claude_writes_no_stamp(box, tmp_path):
    box(CLAUDE_EXIT="2")
    assert not (tmp_path / "home" / ".dream" / "box" / "last-good").exists()


def test_force_overrides_skip(box, tmp_path):
    _stamp(tmp_path, f"x 0 {int(time.time())}")
    r, prompts, _ = box(DREAM_FORCE="1")
    assert r.returncode == 0, r.stderr
    assert prompts


def test_old_stamp_runs(box, tmp_path):
    _stamp(tmp_path, f"other-boot 0 {int(time.time()) - 21 * 3600}")
    _, prompts, _ = box()
    assert prompts


def test_future_wall_clock_stamp_is_ignored(box, tmp_path):
    # Written while the clock had jumped ahead; must not block the real run.
    _stamp(tmp_path, f"other-boot 0 {int(time.time()) + 6 * 3600}")
    _, prompts, _ = box()
    assert prompts


@pytest.mark.skipif(not _boot_id(), reason="needs /proc boot_id")
def test_same_boot_uses_uptime_not_wall_clock(box, tmp_path):
    up = int(float(open("/proc/uptime").read().split()[0]))
    # Wall-clock epoch says 2 days ago, but uptime says a minute ago: skip.
    # Clamp at 0: a fresh CI runner can have under a minute of uptime.
    _stamp(tmp_path, f"{_boot_id()} {max(up - 60, 0)} {int(time.time()) - 2 * 86400}")
    r, prompts, _ = box()
    assert "skipping" in r.stdout and prompts == ""


@pytest.mark.parametrize("text", ["a b c", "x 12x 5", "", "garbage"])
def test_unreadable_stamp_runs(box, tmp_path, text):
    _stamp(tmp_path, text)
    r, prompts, _ = box()
    assert r.returncode == 0, r.stderr
    assert prompts


def test_no_proc_stamp_skips_by_wall_clock(box, tmp_path):
    # macOS writes "-" for the boot id; the fields must not shift.
    _stamp(tmp_path, f"- 0 {int(time.time()) - 60}")
    r, prompts, _ = box()
    assert "skipping" in r.stdout and prompts == ""


def test_min_gap_hours_override(box, tmp_path):
    _stamp(tmp_path, f"other-boot 0 {int(time.time()) - 3 * 3600}")
    r, prompts, _ = box(DREAM_MIN_GAP_HOURS="2")
    assert prompts


@pytest.mark.parametrize("hours_ago,days", [
    (21, 1.0), (23 + 50 / 60, 1.03), (43, 1.83), (50, 2.12), (24 * 30, 7.0), (-6, 1.0)])
def test_days_cover_the_time_since_the_last_good_run(box, tmp_path, hours_ago, days):
    # 23h50m: a normal night, whose stamp was written ten minutes into the run.
    _stamp(tmp_path, f"other-boot 0 {int(time.time() - hours_ago * 3600)}")
    r, _, args = box(DREAM_FORCE="1")
    verb, flag, value = args.split()
    assert (verb, flag) == ("box", "--days")
    assert abs(float(value) - days) <= 0.011
    assert ("mining only the last 7" in r.stderr) == (hours_ago > 24 * 7)


def test_unreadable_stamp_epoch_keeps_one_day_and_says_so(box, tmp_path):
    _stamp(tmp_path, "other-boot 0 garbage")
    r, _, args = box()
    assert args.strip() == "box --days 1"
    assert "unreadable stamp" in r.stderr


def test_dream_days_beats_the_stamp(box, tmp_path):
    _stamp(tmp_path, f"other-boot 0 {int(time.time()) - 50 * 3600}")
    _, _, args = box(DREAM_DAYS="1")
    assert args.strip() == "box --days 1"
