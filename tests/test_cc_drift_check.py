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


@pytest.mark.parametrize("text", ["@`", "`", "\U0001f600", "a\u20ac"])
def test_body_stays_under_the_github_limit_and_says_what_was_cut(text):
    body = d.render_body("2.1.9", ["- " + text * 5000] * 500)
    assert len(body.encode()) < 65536  # GitHub rejects a longer issue body
    assert "\ufffd" not in body  # a character cut in half is dropped, not garbled
    assert "400 more" in body
    assert "more" not in d.render_body("2.1.9", ["- x"] * 100).split("```")[2]


def test_clean_run_names_the_newest_version_read(tmp_path, capsys):
    cl = tmp_path / "cl.md"
    inv = tmp_path / "inv.md"
    cl.write_text(CHANGELOG)
    inv.write_text(INVENTORY)
    args = ["--changelog", str(cl), "--inventory", str(inv), "--out-dir", str(tmp_path / "out")]
    newest = d.latest_version(CHANGELOG)
    assert d.main([*args, "--baseline", "2.1.10"]) == 0
    assert f"newest version read: {newest}" in capsys.readouterr().out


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


# --- review fixes (PR #131) ---


def test_changed_heading_format_is_error_not_clean():
    text = "# Changelog\n\n## v2.1.347\n\n- Changed `--model` default\n\n## 2.1.346\n\n- x\n"
    with pytest.raises(d.DriftError):
        d.check(text, INVENTORY, "2.0.0")


def test_later_non_version_heading_is_tolerated():
    text = "# Changelog\n\n## 2.1.9\n\n- Changed `--model` default\n\n## Notes\n\n- x\n"
    assert d.check(text, INVENTORY, "2.0.0") == [("2.1.9", ["- Changed `--model` default"])]


def test_duplicate_and_prerelease_headings_merge_by_version():
    text = (
        "## 2.1.9\n\n- Changed `--model` default\n\n"
        "## 2.1.9-rc.1\n\n- Removed `-p` flag\n\n## 2.1.9\n\n- Changed `permissions` x\n"
    )
    parsed = d.parse_changelog(text)
    assert [v for v, _ in parsed] == ["2.1.9"]
    hits = d.find_matches(text, d.parse_inventory(INVENTORY), "2.0.0")
    assert [v for v, _ in hits] == ["2.1.9"]
    assert len(hits[0][1]) == 3


def test_unexpected_exception_maps_to_exit_2(tmp_path, monkeypatch, capsys):
    cl = tmp_path / "cl.md"
    inv = tmp_path / "inv.md"
    cl.write_text(CHANGELOG)
    inv.write_text(INVENTORY)
    args = ["--changelog", str(cl), "--inventory", str(inv), "--baseline", "2.1.1"]

    huge = "## " + "9" * 5000 + ".1.1\n\n- Changed `--model`\n"
    cl.write_text(huge)  # int() ValueError on a huge heading
    assert d.main([*args, "--out-dir", str(tmp_path / "o1")]) == 2

    cl.write_text(CHANGELOG)

    def boom(*_a, **_k):
        raise OSError("disk full")

    monkeypatch.setattr(d.Path, "write_text", boom)
    assert d.main([*args, "--out-dir", str(tmp_path / "o2")]) == 2

    def boom2(*_a, **_k):
        raise RuntimeError("unexpected")

    monkeypatch.setattr(d, "render_body", boom2)
    assert d.main([*args, "--out-dir", str(tmp_path / "o3")]) == 2


def test_non_ascii_digits_and_case_folding_do_not_match():
    # Arabic-Indic digits are not a version heading
    with pytest.raises(d.DriftError):
        d.check("## \u0662.\u0661.\u0663\n\n- Changed `--model`\n", INVENTORY, "2.0.0")
    # KELVIN SIGN case-folds to "k" under Unicode IGNORECASE; ASCII mode must not
    assert d.BREAKING_PHRASES.search("brea\u212aing") is None
    assert d.BREAKING_PHRASES.search("BREAKING") is not None


def test_headings_inside_fenced_code_blocks_are_skipped():
    text = (
        "## 2.1.9\n\n- Changed `--model` default\n\n```md\n## 9.9.9\n\n- Changed `--model`\n```\n"
        "\n~~~\n## 8.8.8\n~~~\n"
    )
    assert [v for v, _ in d.parse_changelog(text)] == ["2.1.9"]
    # a fenced heading must not be the "first heading" either
    with pytest.raises(d.DriftError):
        d.check("```\n## 2.1.9\n```\n\n## v3\n", INVENTORY, "2.0.0")


NARROW_INVENTORY = """\
| Kind | Item | Set in |
| --- | --- | --- |
| flag | `claude -p` | `ralph/scripts/ralph.sh:400` |
| setting | `permissions.deny` | `.claude/settings.json:19` |
| setting | `env block` | `.claude/settings.json:2` |
"""


def _hit(line: str) -> bool:
    items = d.parse_inventory(NARROW_INVENTORY)
    return any(d._line_matches(line, it) for it in items)


@pytest.mark.parametrize(
    "line",
    [
        "- Changed `claude -p` to exit 1 when a skill cannot build its prompt",
        "- Removed support for claude -p with a custom flag",
        "- Changed `permissions.deny` rules to apply in every mode",
        "- Changed the settings `env` block to apply only from user settings",
        "- Changed `env` block handling in project settings",
    ],
)
def test_narrowed_entries_match_template_usage(line):
    assert _hit(line)


@pytest.mark.parametrize(
    "line",
    [
        "- Changed `-p` and SDK runs to wait for subagents",
        "- Changed plugins fetched during a headless first start (`-p`, Agent SDK)",
        "- Changed `claude -p-extra` output",
        "- Changed `permissions` handling for plugins",
        "- Changed the `/permissions` rule details view",
        "- Changed `permissions.allow` prompts",
        "- Changed a mod's `$.env.set` to resolve with `{}`",
        "- Changed edits to `.env` and similar files in the new look",
        "- Changed `allowedMcpServers` for stdio servers that use `${VAR}` only in `env`",
    ],
)
def test_narrowed_entries_ignore_generic_mentions(line):
    assert not _hit(line)
