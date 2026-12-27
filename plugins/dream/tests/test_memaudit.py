"""memaudit — deterministic memory checks."""

import json
import pytest
import os

from dreamlib import cli, memaudit


def _proj(root, name, cwd, files, index=None):
    d = root / name
    (d / "memory").mkdir(parents=True)
    (d / "s.jsonl").write_text(json.dumps({"type": "user", "cwd": str(cwd)}) + "\n")
    for f, text in files.items():
        (d / "memory" / f).write_text(text)
    if index is not None:
        (d / "memory" / "MEMORY.md").write_text(index)
    return str(d)


def _mem(name, body, type_="feedback"):
    return f"---\nname: {name}\ndescription: d\ntype: {type_}\n---\n\n{body}\n"


def _kinds(report, d, name):
    (entry,) = [e for e in report["dirs"] if e["dir"] == d]
    for m in entry["memories"]:
        if m["name"] == name:
            return {(f["kind"], f["detail"]) for f in m["findings"]}
    return set()


def test_audit_flags_dead_refs_index_links_and_duplicates(tmp_path):
    repo = tmp_path / "repo"
    repo.mkdir()
    # Never created, so the memory's claim is stale. Not under /tmp, which is skipped.
    gone = f"~/{tmp_path.name}-deleted-by-memaudit-test.py"
    live = repo / "kept.py"
    live.write_text("")
    shared = "Always run the full suite with `make test` before pushing anything to main."
    root = tmp_path / "projects"
    a = _proj(root, "a", repo, {
        "stale.md": _mem("stale", f"The parser lives in `{gone}`; see `{live}`. "
                                  "Deploys go through hades. See [[nope]], [[fine]] and [[snake-case]]."),
        "fine.md": _mem("fine", "Nothing to see. Example: `/path/to/thing`, the "
                                "`/apply` route and scratch `/tmp/x.bak`."),
        "snake_case.md": _mem("snake_case", "Linked in kebab case."),
        "unlisted.md": "---\nname: unlisted\n---\nbody\n",
        "rule.md": _mem("rule", shared),
    }, index="- [Stale](stale.md)\n- [Fine](fine.md)\n- [Rule](rule.md)\n"
              "- [Snake](snake_case.md)\n- [Missing](missing.md)\n")
    b = _proj(root, "b", tmp_path / "moved-away", {"rule.md": _mem("rule", shared)})

    r = memaudit.audit(str(root), retired=[("hades", "decommissioned 2026-11-21")],
                       beads=False)

    stale = _kinds(r, a, "stale.md")
    assert ("dead-path", str(gone)) in stale
    assert not any(d == str(live) for _, d in stale)
    assert ("retired", "hades: decommissioned 2026-11-21") in stale
    assert {d for k, d in stale if k == "link"} == {"[[nope]]"}
    assert _kinds(r, a, "fine.md") == set()  # placeholder, route and /tmp are not claims
    assert _kinds(r, a, "unlisted.md") == {("index", "no MEMORY.md line"),
                                           ("frontmatter", "missing description, type")}
    assert ("duplicate", f"same body as {b}:rule.md") in _kinds(r, a, "rule.md")
    (ea,) = [e for e in r["dirs"] if e["dir"] == a]
    assert {"kind": "index", "detail": "MEMORY.md links missing missing.md"} in ea["findings"]
    assert ea["memories"][0]["name"] == "stale.md"  # severity 1 ranks first
    (eb,) = [e for e in r["dirs"] if e["dir"] == b]
    assert eb["findings"][0]["kind"] == "orphan"

    md = memaudit.render(r)
    assert f"dead-path: {gone}" in md and "dir orphan" in md


def test_audit_only_flags_audited_dirs_and_cli_rotates(tmp_path, monkeypatch):
    monkeypatch.setenv("HOME", str(tmp_path / "home"))
    root = tmp_path / "projects"
    big = _proj(root, "big", tmp_path, {f"m{i}.md": _mem(f"m{i}", f"fact {i}") for i in range(3)})
    small = _proj(root, "small", tmp_path, {"m0.md": _mem("m0", "fact 0")})

    r = memaudit.audit(str(root), only=[small], retired=[], beads=False)
    assert [e["dir"] for e in r["dirs"]] == [small]
    assert ("duplicate", f"same body as {big}:m0.md") in _kinds(r, small, "m0.md")

    args = ["memaudit", "--projects", str(root), "--limit", "1", "--no-beads"]
    assert cli.main(args) == 0  # never audited, larger first
    state = json.loads((tmp_path / "home/.dream/box/memaudit-state.json").read_text())
    assert list(state) == [big]
    assert cli.main(args) == 0  # then the one not yet audited
    state = json.loads((tmp_path / "home/.dream/box/memaudit-state.json").read_text())
    assert set(state) == {big, small}
    (md,) = (tmp_path / "home/.dream/box").glob("*-memaudit.md")
    assert small in md.read_text()


def _fake_bd(tmp_path, monkeypatch, script):
    bindir = tmp_path / "bin"
    bindir.mkdir()
    bd = bindir / "bd"
    bd.write_text("#!/bin/sh\n" + script)
    bd.chmod(0o755)
    monkeypatch.setenv("PATH", f"{bindir}:{os.environ['PATH']}")


def test_index_check_is_by_link_target_not_substring(tmp_path):
    root = tmp_path / "projects"
    d = _proj(root, "a", tmp_path, {"rule.md": _mem("rule", "x"),
                                    "old_rule.md": _mem("old_rule", "y")},
              index="- [Old](old_rule.md)\n")
    r = memaudit.audit(str(root), retired=[], beads=False)
    assert ("index", "no MEMORY.md line") in _kinds(r, d, "rule.md")
    assert ("index", "no MEMORY.md line") not in _kinds(r, d, "old_rule.md")


def test_near_same_text_and_same_name_in_another_dir(tmp_path):
    root = tmp_path / "projects"
    words = " ".join(f"word{i}" for i in range(60))
    a = _proj(root, "a", tmp_path, {"near.md": _mem("near", words + " alpha beta"),
                                    "named.md": _mem("named", "one body"),
                                    "other.md": _mem("other", " ".join(f"zz{i}" for i in range(60)))})
    b = _proj(root, "b", tmp_path, {"close.md": _mem("close", words + " gamma"),
                                    "named.md": _mem("named", "a different body")})
    r = memaudit.audit(str(root), retired=[], beads=False)
    assert ("duplicate", f"near-same text as {b}:close.md") in _kinds(r, a, "near.md")
    assert ("duplicate", f"same name as {b}:named.md") in _kinds(r, a, "named.md")
    assert _kinds(r, a, "other.md") == set()


def test_beads_closed_beads_and_bd_memories(tmp_path, monkeypatch):
    repo = tmp_path / "repo"
    (repo / ".beads").mkdir(parents=True)
    _fake_bd(tmp_path, monkeypatch, """case "$1" in
  list) echo '[{"id": "repo-abc"}, {"id": "repo-x9z"}]' ;;
  memories) echo '{"shared-lesson": "Same lesson body in both places, cites repo-x9z."}' ;;
esac
""")
    root = tmp_path / "projects"
    d = _proj(root, "a", repo, {
        "waits.md": _mem("waits", "Blocked until repo-abc lands; repo-open is still open."),
        "copy.md": _mem("copy", "Same lesson body in both places, cites repo-x9z."),
    })
    r = memaudit.audit(str(root), retired=[])
    assert _kinds(r, d, "waits.md") == {("closed-bead", "repo-abc")}
    (e,) = r["dirs"]
    (bm,) = [m for m in e["memories"] if m["src"] == "beads"]
    assert bm["name"] == "shared-lesson"
    assert {("closed-bead", "repo-x9z"), ("duplicate", f"same body as {d}:copy.md")} \
        <= {(f["kind"], f["detail"]) for f in bm["findings"]}


def test_bd_failure_is_a_finding_not_a_clean_store(tmp_path, monkeypatch):
    repo = tmp_path / "repo"
    (repo / ".beads").mkdir(parents=True)
    _fake_bd(tmp_path, monkeypatch, "echo 'database locked' >&2; exit 1\n")
    root = tmp_path / "projects"
    _proj(root, "a", repo, {"m.md": _mem("m", "cites repo-abc")})
    (e,) = memaudit.audit(str(root), retired=[])["dirs"]
    (f,) = [f for f in e["findings"] if f["kind"] == "bd-unavailable"]
    assert "database locked" in f["detail"]


def test_dir_findings_canon_retired_file_and_line_suffix(tmp_path, monkeypatch):
    home = tmp_path / "home"
    (home / ".claude").mkdir(parents=True)
    (home / ".claude" / "CLAUDE.md").write_text("global")
    monkeypatch.setenv("HOME", str(home))
    real = home / "work" / "repo"
    real.mkdir(parents=True)
    (real / "CLAUDE.md").write_text("repo")
    (home / "work" / "TEAM.md").write_text("team")
    link = home / "linked"
    link.symlink_to(real)
    retired = home / "retired"
    retired.write_text("# hosts\n\nhades\tdecommissioned 2026-11-21\nzeus\n")
    assert memaudit.load_retired(str(retired)) == [("hades", "decommissioned 2026-11-21"),
                                                   ("zeus", "")]
    root = tmp_path / "projects"
    d = _proj(root, "a", link, {
        "m.md": _mem("m", "HADES ran it, hadesx did not. See `~/gone-memaudit.py:12`."),
    })
    r = memaudit.audit(str(root), retired=memaudit.load_retired(str(retired)), beads=False)
    (e,) = r["dirs"]
    assert e["findings"][0]["kind"] == "symlinked"
    assert e["canon"] == [str(link / "CLAUDE.md"), str(real / "CLAUDE.md"),
                          str(home / "work" / "TEAM.md"), str(home / ".claude" / "CLAUDE.md")]
    assert _kinds(r, d, "m.md") == {("retired", "hades: decommissioned 2026-11-21"),
                                    ("dead-path", "~/gone-memaudit.py")}
    assert "Retired terms: hades, zeus" in memaudit.render(r)
    assert "none loaded" in memaudit.render(memaudit.audit(str(root), retired=[], beads=False))


def test_tmp_cwd_and_unreadable_files_are_reported(tmp_path):
    root = tmp_path / "projects"
    d = _proj(root, "a", "/tmp/scratch-dir", {"ok.md": _mem("ok", "x"),
                                              "locked.md": _mem("locked", "y")})
    locked = root / "a" / "memory" / "locked.md"
    locked.chmod(0)
    try:
        (e,) = memaudit.audit(str(root), retired=[], beads=False)["dirs"]
    finally:
        locked.chmod(0o644)
    kinds = {(f["kind"], f["detail"].split(":")[0]) for f in e["findings"]}
    assert ("tmp", "/tmp/scratch-dir") in kinds
    if os.geteuid() != 0:  # root reads a mode-0 file
        assert ("unreadable", "locked.md") in kinds
    assert d == e["dir"]


def test_cli_dir_corrupt_state_same_day_merge_and_bad_dir(tmp_path, monkeypatch):
    monkeypatch.setenv("HOME", str(tmp_path / "home"))
    root = tmp_path / "projects"
    a = _proj(root, "a", tmp_path, {"m.md": _mem("m", "alpha")})
    b = _proj(root, "b", tmp_path, {"n.md": _mem("n", "beta")})
    box = tmp_path / "home" / ".dream" / "box"
    box.mkdir(parents=True)
    (box / "memaudit-state.json").write_text("{trunc")

    assert cli.main(["memaudit", "--projects", str(root), "--dir", a, "--no-beads"]) == 0
    assert list(json.loads((box / "memaudit-state.json").read_text())) == [a]
    assert cli.main(["memaudit", "--projects", str(root), "--dir", b, "--no-beads"]) == 0
    (report,) = box.glob("*-memaudit.json")
    assert sorted(e["dir"] for e in json.loads(report.read_text())["dirs"]) == [a, b]
    (md,) = box.glob("*-memaudit.md")
    assert a in md.read_text() and b in md.read_text()

    assert cli.main(["memaudit", "--projects", str(root), "--dir",
                     str(root / "typo"), "--no-beads"]) == 1


def test_unreadable_session_log_is_reported_not_crashed(tmp_path):
    if os.geteuid() == 0:
        pytest.skip("root reads a mode-0 file")
    root = tmp_path / "projects"
    _proj(root, "a", tmp_path, {"m.md": _mem("m", "x")})
    (log,) = (root / "a").glob("*.jsonl")
    log.chmod(0)
    try:
        (e,) = memaudit.audit(str(root), retired=[], beads=False)["dirs"]
    finally:
        log.chmod(0o644)
    assert e["cwd"] is None
    assert [f["kind"] for f in e["findings"]] == ["unreadable"]


def test_cli_rerun_same_dir_and_non_object_state(tmp_path, monkeypatch, capfd):
    monkeypatch.setenv("HOME", str(tmp_path / "home"))
    root = tmp_path / "projects"
    a = _proj(root, "a", tmp_path, {"m.md": _mem("m", "see `~/gone-memaudit-cli.py`")})
    box = tmp_path / "home" / ".dream" / "box"
    box.mkdir(parents=True)
    b = _proj(root, "b", tmp_path, {"n.md": _mem("n", "see `~/gone-memaudit-cli-b.py`")})
    (box / "memaudit-state.json").write_text("[]")
    assert cli.main(["memaudit", "--projects", str(root), "--dir", b, "--no-beads"]) == 0
    for _ in range(2):
        assert cli.main(["memaudit", "--projects", str(root), "--dir", a, "--no-beads"]) == 0
    out = capfd.readouterr()
    assert "not a JSON object" in out.out + out.err
    assert "1 dirs, 1 memories flagged" in out.err and "2 memories flagged" not in out.err
    (report,) = box.glob("*-memaudit.json")
    assert sorted(e["dir"] for e in json.loads(report.read_text())["dirs"]) == [a, b]


def test_dir_without_session_log_is_orphan(tmp_path):
    root = tmp_path / "projects"
    _proj(root, "a", tmp_path, {"m.md": _mem("m", "x")})
    (log,) = (root / "a").glob("*.jsonl")
    log.unlink()
    (e,) = memaudit.audit(str(root), retired=[], beads=False)["dirs"]
    assert e["findings"] == [{"kind": "orphan", "detail": "no session log names a cwd"}]


def test_unreadable_memory_subdir_is_reported(tmp_path):
    if os.geteuid() == 0:
        pytest.skip("root reads a mode-0 dir")
    root = tmp_path / "projects"
    _proj(root, "a", tmp_path, {"m.md": _mem("m", "x")})
    sub = root / "a" / "memory" / "sub"
    sub.mkdir()
    sub.chmod(0)
    try:
        (e,) = memaudit.audit(str(root), retired=[], beads=False)["dirs"]
    finally:
        sub.chmod(0o755)
    assert [f["detail"].split(":")[0] for f in e["findings"]
            if f["kind"] == "unreadable"] == ["sub/"]


def test_bd_wrong_json_shape_is_bd_unavailable(tmp_path, monkeypatch):
    repo = tmp_path / "repo"
    (repo / ".beads").mkdir(parents=True)
    _fake_bd(tmp_path, monkeypatch, """case "$1" in
  list) echo '"oops"' ;;
  memories) echo '{}' ;;
esac
""")
    root = tmp_path / "projects"
    _proj(root, "a", repo, {"m.md": _mem("m", "x")})
    (e,) = memaudit.audit(str(root), retired=[])["dirs"]
    assert "bd-unavailable" in [f["kind"] for f in e["findings"]]


def test_cli_same_day_report_with_null_dirs(tmp_path, monkeypatch):
    monkeypatch.setenv("HOME", str(tmp_path / "home"))
    root = tmp_path / "projects"
    a = _proj(root, "a", tmp_path, {"m.md": _mem("m", "x")})
    box = tmp_path / "home" / ".dream" / "box"
    box.mkdir(parents=True)
    from datetime import datetime
    (box / (datetime.now().strftime("%Y%m%d") + "-memaudit.json")).write_text('{"dirs": null}')
    assert cli.main(["memaudit", "--projects", str(root), "--dir", a, "--no-beads"]) == 0


def test_project_cwd_prefers_the_cwd_matching_the_dir_name(tmp_path):
    proj = tmp_path / "-home-me-repo-x"
    proj.mkdir()
    lines = [{"cwd": "/home/me/other"}, {"cwd": "/home/me/repo_x"}, {"cwd": "/home/me/third"}]
    (proj / "s.jsonl").write_text("".join(json.dumps(x) + "\n" for x in lines))
    assert memaudit.project_cwd(str(proj)) == "/home/me/repo_x"
    (proj / "s.jsonl").write_text("".join(json.dumps(x) + "\n" for x in lines[::2]))
    assert memaudit.project_cwd(str(proj)) == "/home/me/third"


def test_project_cwd_searches_older_logs_and_reports_unreadable(tmp_path):
    proj = tmp_path / "-home-me-repo"
    proj.mkdir()
    old, new = proj / "old.jsonl", proj / "new.jsonl"
    old.write_text(json.dumps({"cwd": "/home/me/repo"}) + "\n")
    new.write_text(json.dumps({"cwd": "/home/me/elsewhere"}) + "\n")
    os.utime(old, (1, 1))
    assert memaudit.project_cwd(str(proj)) == "/home/me/repo"
    old.write_text(json.dumps({"cwd": "/home/me/older"}) + "\n")
    os.utime(old, (1, 1))
    assert memaudit.project_cwd(str(proj)) == "/home/me/elsewhere"
    if os.geteuid() != 0:
        new.chmod(0)
        try:
            with pytest.raises(OSError):
                memaudit.project_cwd(str(proj))
        finally:
            new.chmod(0o644)
