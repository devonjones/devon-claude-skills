"""Ticket workers in cli.py box: their sessions fold into the ticket's repo, and the
box file lists each ticket with the history that exists."""

import json
import os
import subprocess
import time

import pytest

from dreamlib import cli, config, tickets

DAY = 86400


@pytest.fixture
def home(tmp_path, monkeypatch):
    h = tmp_path / "home"
    (h / ".local/share/ticket-worker/jobs").mkdir(parents=True)
    monkeypatch.setenv("HOME", str(h))
    return h


def _write(path, text="x"):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(text)
    return str(path)


def _job(home, ticket, /, on="claude", **extra):
    root = home / ".local/share/ticket-worker"
    job = {"ticket": ticket, "repo": "/home/someone/repo", "on": on, "model": "m", "pm": "pm-x",
           "tree": str(root / "trees" / ticket), "started_at": 1, **extra}
    _write(root / "jobs" / f"{ticket}.json", json.dumps(job))
    return job


def _claude(home, cwd, sid="s1", models=()):
    events = [{"type": "user", "sessionId": sid, "cwd": cwd,
               "message": {"role": "user", "content": "do it"}}]
    events += [{"type": "assistant", "message": {"role": "assistant", "model": m, "content": []}} for m in models]
    return _write(home / ".claude/projects" / config.log_slug(cwd) / f"{sid}.jsonl",
                  "\n".join(map(json.dumps, events)))


def _agy(home, name, text):
    return _write(home / f".gemini/antigravity-cli/brain/{name}/.system_generated/logs/transcript.jsonl",
                  json.dumps({"type": "USER_INPUT", "content": text}) + "\nlater lines\n")


def _box(home, *extra):
    (home / ".claude/projects").mkdir(parents=True, exist_ok=True)
    assert cli.main(["box", "--include-tmp", *extra]) == 0
    (manifest,) = (home / ".dream/box").glob("*-box.json")
    box = json.loads(manifest.read_text())
    return {r["repo"]: r["sessions"] for r in box["repos"]}, {t["ticket"]: t for t in box["tickets"]}


def test_a_closed_workers_session_folds_into_its_repo(home):
    job = _job(home, "proj-a.1", closed_at=time.time())  # its tree never existed here
    log = _claude(home, job["tree"] + "/sub", sid="below")
    _claude(home, job["tree"])
    _claude(home, job["tree"] + "0", sid="other")  # proj-a.10, no record
    repos, found = _box(home)
    assert {s["session_id"]: s.get("ticket") for s in repos["/home/someone/repo"]} == {
        "s1": "proj-a.1", "below": "proj-a.1"}
    assert "ticket" not in repos[job["tree"] + "0"][0]
    assert log not in found["proj-a.1"]["transcripts"]
    assert [os.path.basename(t) for t in found["proj-a.1"]["transcripts"]] == ["s1.jsonl"]
    assert found["proj-a.1"]["pm"] == "pm-x"


@pytest.mark.parametrize("on", ["zai", "claude-api", "a-later-pi-worker"])
def test_pi_history_keeps_its_dots(home, on):
    job = _job(home, "a.1", on=on, kind="small bug fix")
    folder = "--" + job["tree"].strip("/").replace("/", "-") + "--"
    assert ".local" in folder
    log = _write(home / ".pi/agent/sessions" / folder / "x.jsonl")
    assert _box(home)[1]["a.1"]["transcripts"] == [log]


def test_agy_history_with_and_without_a_conversation(home):
    job = _job(home, "T-1", on="agy-gemini")
    mine = _agy(home, "c1", f"Your worktree and branch: {job['tree']}, worker/T-1.")
    _agy(home, "c2", f"Your worktree and branch: {job['tree']}0, worker/T-10.")
    _agy(home, "c3", f"Your worktree and branch: {job['tree']}.2, worker/T-1.2.")
    named = _agy(home, "c4", "anything")
    assert _box(home)[1]["T-1"]["transcripts"] == [mine]
    _job(home, "T-1", on="agy-gemini", conversation="c4")
    assert _box(home)[1]["T-1"]["transcripts"] == [named]


def test_files_of_a_ticket_and_of_its_child(home):
    root = home / ".local/share/ticket-worker"
    _job(home, "a")
    _job(home, "a.1")
    for name in ("a", "a.1", "a.1798856882", "a.1.1798856882123456789"):
        _write(root / "tasks" / f"{name}.md")
        _write(root / "reports" / f"{name}.md")
    _, found = _box(home)
    for key in ("task_files", "reports"):
        names = {t: [os.path.basename(f) for f in found[t][key]] for t in found}
        assert names == {"a": ["a.1798856882.md", "a.md"], "a.1": ["a.1.1798856882123456789.md", "a.1.md"]}
    assert found["a"]["transcripts"] == []  # looked for, not found


def test_trials_are_left_out_but_not_a_ticket_called_trial(home, capfd):
    share = home / ".local/share"
    _job(home, "t1", tree=str(share / "ticket-worker-trial/trees/t1"))
    _job(home, "t2", tree=str(home / ".cache/live/trees/t2"))
    _job(home, "trial-balance")
    _claude(home, str(share / "ticket-worker-trial/trees/t3"), sid="s3")  # its record is elsewhere
    _claude(home, str(home / ".cache/live/trees/t2"), sid="s2")
    _claude(home, str(home / ".cache/review-worktree"), sid="real")
    repos, found = _box(home)
    assert list(found) == ["trial-balance"]
    assert [s["session_id"] for r in repos.values() for s in r] == ["real"]
    assert "2 ticket trials skipped" in capfd.readouterr().err


def test_tickets_stay_listed_for_14_days_whatever_the_window(home):
    _job(home, "open")
    _job(home, "recent", closed_at=time.time() - 13 * DAY)
    _job(home, "old", closed_at=time.time() - 15 * DAY)
    assert sorted(_box(home, "--days", "1")[1]) == ["open", "recent"]


def test_a_bad_record_is_reported_and_skipped(home, capfd):
    _job(home, "good")
    jobs = home / ".local/share/ticket-worker/jobs"
    _write(jobs / "broken.json", "{")
    _write(jobs / "list.json", "[]")
    _write(jobs / "partial.json", '{"ticket": "x"}')
    (jobs / "folder.json").mkdir()
    for field, value in {"closed_at": "yesterday", "on": None, "tree": "", "repo": 5, "ticket": 5,
                         "conversation": 5}.items():
        _job(home, f"bad-{field}", **{field: value})
    assert list(_box(home)[1]) == ["good"]
    assert capfd.readouterr().err.count("ticket record unreadable") == 10


def test_an_unreadable_agy_transcript_is_reported(home, capfd):
    _job(home, "T-1", on="agy-gemini")
    (home / ".gemini/antigravity-cli/brain/c1/.system_generated/logs/transcript.jsonl").mkdir(parents=True)
    assert _box(home)[1]["T-1"]["transcripts"] == []
    assert "transcript unreadable" in capfd.readouterr().err


def test_a_job_started_from_a_subfolder_counts_for_the_main_repo(home, tmp_path):
    repo = tmp_path / "repo"
    (repo / "sub").mkdir(parents=True)
    subprocess.run(["git", "init", "-q", repo], check=True)
    job = _job(home, "T-1", repo=str(repo / "sub"))
    _claude(home, job["tree"])
    assert list(_box(home)[0]) == [str(repo)]


def test_models_and_subagents(home, capfd):
    log = _claude(home, "/home/someone/x", models=["big", "<synthetic>", "small", "big"])
    for i, (model, kind) in enumerate([("s", "Explore"), ("s", "Explore"), ("s", "Plan"), (None, "Plan")]):
        _write(home / log[:-6] / f"subagents/workflows/w{i}/a.meta.json", json.dumps({"model": model, "agentType": kind}))
    _write(home / log[:-6] / "subagents/bad.meta.json", "[")
    _write(home / log[:-6] / "subagents/list.meta.json", "[]")
    (home / log[:-6] / "subagents/folder.meta.json").mkdir()
    _write(home / log[:-6] / "subagents/odd.meta.json", '{"model": ["s"], "agentType": ["Plan"]}')
    _write(home / log[:-6] / "subagents/untyped.meta.json", '{"model": "s"}')
    (s,) = _box(home)[0]["/home/someone/x"]
    assert s["models"] == ["big", "small"]
    assert s["subagents"] == {"s": {"Explore": 2, "Plan": 1, "unknown": 1}, "unknown": {"Plan": 1},
                              "['s']": {"['Plan']": 1}}
    assert "3 subagent records unreadable" in capfd.readouterr().err


def test_no_jobs_folder(tmp_path, monkeypatch):
    monkeypatch.setenv("HOME", str(tmp_path))
    _claude(tmp_path, "/home/someone/x")
    repos, found = _box(tmp_path)
    assert list(repos) == ["/home/someone/x"] and found == {}


def test_log_slug_matches_claude_code():
    assert config.log_slug("/home/d/.local/my_repo.x") == "-home-d--local-my-repo-x"
