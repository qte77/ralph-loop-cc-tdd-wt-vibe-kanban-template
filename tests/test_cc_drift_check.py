"""Tests for scripts/cc_drift_check.py (synthetic fixtures only; stdlib + pytest)."""

import json
import sys
from pathlib import Path

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "scripts"))

import cc_drift_check as d  # noqa: E402

INVENTORY = """\
# Inventory

| Kind | Item | Set in |
| --- | --- | --- |
| flag | `--model` | `ralph/scripts/ralph.sh:400` |
| flag | `-p` | `ralph/scripts/ralph.sh:400` |
| env | `CLAUDE_AUTOCOMPACT_PCT_OVERRIDE` | `.claude/settings.json:4` |
| setting | `permissions` | `.claude/settings.json:19` |
| hook event | `SessionStart` | `.claude/settings.json:30` |
"""

CHANGELOG = """\
# Changelog

## 2.1.10

- Fixed `--model-foo` handling in the picker
- Renamed `CLAUDE_AUTOCOMPACT_PCT_OVERRIDE_V2` for testing

## 2.1.9

- Changed `--model` default to the newest alias
- Unrelated line about colours

## 2.1.2

- Changed `CLAUDE_AUTOCOMPACT_PCT_OVERRIDE` clamp

## 2.0.99

- Changed old `--model` behaviour
"""


def test_parse_inventory_items():
    items = d.parse_inventory(INVENTORY)
    assert [i.item for i in items] == [
        "--model",
        "-p",
        "CLAUDE_AUTOCOMPACT_PCT_OVERRIDE",
        "permissions",
        "SessionStart",
    ]
    assert items[0].kind == "flag"


def test_parse_changelog_orders_numerically_not_lexically():
    text = "## 2.1.9\n\n- a\n\n## 2.1.10\n\n- b\n\n## 2.1.100\n\n- c\n"
    versions = [v for v, _ in d.parse_changelog(text)]
    assert versions == ["2.1.100", "2.1.10", "2.1.9"]
    assert d.latest_version(text) == "2.1.100"


def test_boundary_matching_flag_does_not_match_longer_flag():
    items = d.parse_inventory(INVENTORY)
    hits = d.find_matches(CHANGELOG, items, "2.1.1")
    by_version = {v: lines for v, lines in hits}
    assert "2.1.10" not in by_version  # only --model-foo and _V2 lines
    assert by_version["2.1.2"] == ["- Changed `CLAUDE_AUTOCOMPACT_PCT_OVERRIDE` clamp"]


def test_baseline_is_exclusive_and_cuts_older_versions():
    items = d.parse_inventory(INVENTORY)
    hits = d.find_matches(CHANGELOG, items, "2.1.2")
    assert [v for v, _ in hits] == ["2.1.9"]
    assert d.find_matches(CHANGELOG, items, "2.1.10") == []


def test_matches_sorted_newest_first():
    items = d.parse_inventory(INVENTORY)
    hits = d.find_matches(CHANGELOG, items, "2.0.99")
    assert [v for v, _ in hits] == ["2.1.9", "2.1.2"]


def test_bare_word_items_match_only_in_code_spans():
    items = d.parse_inventory(INVENTORY)
    prose = "## 3.0.0\n\n- Changed permissions for plugins\n- Changed `permissions` key\n"
    hits = d.find_matches(prose, items, "2.0.0")
    assert hits == [("3.0.0", ["- Changed `permissions` key"])]


@pytest.mark.parametrize(
    "line,expected",
    [
        ("- Changed `--model` default", True),
        ("* Removed `--model`", True),
        ("- Deprecated `--model`", True),
        ("- Renamed `--model` to `--mdl`", True),
        ("- Breaking: `--model` needs a value", True),
        ("- Added `--model` alias", False),
        ("- Improved `--model` picker", False),
        ("- Fixed `--model` crash", False),
        ("- Fixed `--model`, which is no longer ignored", True),
        ("- `--model` NO LONGER accepts blanks", True),
        ("- Fixed `--model`: the old value was Deprecated", True),
        ("- `--model` now requires a value", True),
        ("- `--model` now defaults to sonnet", True),
        ("- `--model` default changed to sonnet", True),
        ("- `--model` replaced by `--mdl`", True),
        ("- Added `--model`; foo was removed", True),
        ("- Added `--model`, a renamed alias", True),
        ("- Added `--model`, not a breaking thing", True),
        ("- Added `--model` for unremarkable reasons", False),
        ("- Changedness of `--model`", False),
        ("- Windows: Changed `--model` default", True),
        ("- Self-hosted runner: Removed `--model`", True),
        ("- [VSCode] Changed `--model` default", True),
        ("- Windows: Fixed `--model` crash", False),
        ("- Windows: Added `--model` alias", False),
    ],
)
def test_is_breaking(line, expected):
    assert d.is_breaking(line) is expected


def test_find_matches_keeps_only_breaking_lines():
    items = d.parse_inventory(INVENTORY)
    text = (
        "## 3.0.0\n\n- Fixed `--model` crash\n- Added `--model` alias\n"
        "- Changed `--model` default\n\n## 3.0.1\n\n- Added `-p` flag\n"
    )
    assert d.find_matches(text, items, "2.0.0") == [("3.0.0", ["- Changed `--model` default"])]


def test_short_flag_not_matched_inside_other_tokens():
    items = d.parse_inventory(INVENTORY)
    text = "## 3.0.0\n\n- Changed -pretty output and a-p-b\n"
    assert d.find_matches(text, items, "2.0.0") == []
    text = "## 3.0.0\n\n- Changed `-p` mode output\n"
    assert d.find_matches(text, items, "2.0.0") != []


@pytest.mark.parametrize(
    "changelog,inventory",
    [
        ("", INVENTORY),
        ("   \n", INVENTORY),
        ("no version headings here\n", INVENTORY),
        (CHANGELOG, ""),
        (CHANGELOG, "| Kind | Item | Set in |\n| --- | --- | --- |\n"),
    ],
)
def test_error_paths_raise(changelog, inventory):
    with pytest.raises(d.DriftError):
        d.check(changelog, inventory, "2.0.0")


def test_bad_baseline_is_error():
    with pytest.raises(d.DriftError):
        d.check(CHANGELOG, INVENTORY, "not-a-version")


def test_baseline_newer_than_changelog_is_error():
    with pytest.raises(d.DriftError):
        d.check(CHANGELOG, INVENTORY, "9.9.9")


def test_neutralise_mentions_and_fence():
    body = d.render_body("2.1.9", ["- thanks @someone and @org/team", "- has ```` fence"])
    assert "@someone" not in body.replace("@​someone", "")
    assert "@​someone" in body
    fence = body.splitlines()[
        body.splitlines().index(
            next(line for line in body.splitlines() if set(line) == {"`"} and len(line) >= 5)
        )
    ]
    assert len(fence) >= 5  # longer than the 4-backtick run in the input


def test_main_exit_codes_and_outputs(tmp_path, capsys):
    cl = tmp_path / "cl.md"
    inv = tmp_path / "inv.md"
    out = tmp_path / "out"
    cl.write_text(CHANGELOG)
    inv.write_text(INVENTORY)
    args = ["--changelog", str(cl), "--inventory", str(inv), "--out-dir", str(out)]

    assert d.main([*args, "--baseline", "2.1.10"]) == 0
    assert not list(out.glob("*"))

    assert d.main([*args, "--baseline", "2.1.1"]) == 1
    manifest = json.loads((out / "versions.json").read_text())
    assert manifest == ["2.1.9", "2.1.2"]
    assert "--model" in (out / "2.1.9.md").read_text()

    cl.write_text("")
    assert d.main([*args, "--baseline", "2.1.1"]) == 2
    assert d.main([*args, "--baseline", "2.1.1", "--changelog", str(tmp_path / "nope")]) == 2
