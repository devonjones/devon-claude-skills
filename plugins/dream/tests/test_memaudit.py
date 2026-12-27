"""memaudit — deterministic memory checks."""

import json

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
