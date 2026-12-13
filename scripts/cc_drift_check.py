#!/usr/bin/env python3
"""Report Claude Code changelog lines that mention items this template uses.

Inputs: the CC CHANGELOG.md, docs/cc-surface-inventory.md and a baseline version.
For every version newer than the baseline, lines naming an inventoried item are
reported. Standard library only.

Exit codes: 0 = nothing matched, 1 = matches found (report written to --out-dir),
2 = error (unreadable or empty input, parse failure, bad baseline).
The changelog is untrusted data: it is only matched and written out, never executed.
"""

import argparse
import json
import re
import sys
from dataclasses import dataclass
from pathlib import Path

VERSION_HEADING = re.compile(r"^##\s+\[?(\d+\.\d+\.\d+)\]?", re.MULTILINE)
VERSION_ONLY = re.compile(r"^\d+\.\d+\.\d+$")
# A line counts only when it signals a breaking change for a consumer: it starts with a
# change verb (after the bullet and an optional "Windows:" or "[VSCode]" component prefix),
# or contains one of the phrases below. A real-changelog dry run showed that component
# prefixes hide 69 of the "Changed"/"Removed" lines in the latest 150 versions.
BULLET_PREFIX = re.compile(r"^[-*]\s+(?:(?:\[[^\]`]{1,40}\]|[^`:\[\]]{1,40}:)\s+)?")
BREAKING_VERB = re.compile(r"(?:Changed|Removed|Deprecated|Renamed|Breaking)\b")
BREAKING_PHRASES = re.compile(
    r"no longer|deprecat|removed|renamed|breaking|now requires|now defaults"
    r"|default changed|replaced",
    re.IGNORECASE,
)
CODE_SPAN = re.compile(r"`([^`]+)`")
ROW_KINDS = {"flag", "env", "setting", "hook event"}
ZWSP = "​"


class DriftError(Exception):
    """Input problem: the run must fail, never report a quiet clean result."""


@dataclass(frozen=True)
class Item:
    kind: str
    item: str


def version_key(version: str) -> tuple[int, ...]:
    return tuple(int(p) for p in version.split("."))


def parse_inventory(text: str) -> list[Item]:
    """Read `| Kind | Item | Set in |` rows whose kind is a known kind."""
    items: list[Item] = []
    for line in text.splitlines():
        cells = [c.strip() for c in line.strip().strip("|").split("|")]
        if len(cells) < 2 or cells[0].lower() not in ROW_KINDS:
            continue
        name = cells[1].strip("`").strip()
        if name:
            items.append(Item(cells[0].lower(), name))
    return items


def parse_changelog(text: str) -> list[tuple[str, list[str]]]:
    """Return [(version, non-empty non-heading lines)] newest first."""
    matches = list(VERSION_HEADING.finditer(text))
    out: list[tuple[str, list[str]]] = []
    for i, m in enumerate(matches):
        end = matches[i + 1].start() if i + 1 < len(matches) else len(text)
        lines = [
            ln.strip()
            for ln in text[m.end() : end].splitlines()
            if ln.strip() and not ln.strip().startswith("#")
        ]
        out.append((m.group(1), lines))
    out.sort(key=lambda t: version_key(t[0]), reverse=True)
    return out


def latest_version(text: str) -> str:
    versions = parse_changelog(text)
    if not versions:
        raise DriftError("no '## X.Y.Z' version headings found in the changelog")
    return versions[0][0]


def _bounded(item: str) -> re.Pattern[str]:
    return re.compile(r"(?<![\w-])" + re.escape(item) + r"(?![\w-])")


def is_breaking(line: str) -> bool:
    prefix = BULLET_PREFIX.match(line)
    rest = line[prefix.end() :] if prefix else line
    return bool(BREAKING_VERB.match(rest) or BREAKING_PHRASES.search(line))


def _line_matches(line: str, item: Item) -> bool:
    if not is_breaking(line):
        return False
    pat = _bounded(item.item)
    if item.kind in ("flag", "env"):
        return bool(pat.search(line))
    # Bare words (setting keys, hook events) collide with prose: code spans only.
    return any(pat.search(span) for span in CODE_SPAN.findall(line))


def find_matches(changelog: str, items: list[Item], baseline: str) -> list[tuple[str, list[str]]]:
    floor = version_key(baseline)
    hits: list[tuple[str, list[str]]] = []
    for version, lines in parse_changelog(changelog):
        if version_key(version) <= floor:
            continue
        matched = [ln for ln in lines if any(_line_matches(ln, it) for it in items)]
        if matched:
            hits.append((version, matched))
    return hits


def check(changelog: str, inventory: str, baseline: str) -> list[tuple[str, list[str]]]:
    if not changelog.strip():
        raise DriftError("changelog is empty")
    if not VERSION_ONLY.match(baseline):
        raise DriftError(f"baseline is not X.Y.Z: {baseline!r}")
    items = parse_inventory(inventory)
    if not items:
        raise DriftError("inventory has no parsable rows")
    if version_key(latest_version(changelog)) < version_key(baseline):
        raise DriftError("baseline is newer than every changelog version")
    return find_matches(changelog, items, baseline)


def render_body(version: str, lines: list[str]) -> str:
    """Issue body: lines in a code fence longer than any backtick run, @ neutralised."""
    safe = [ln.replace("@", "@" + ZWSP) for ln in lines]
    longest = max((len(r) for ln in safe for r in re.findall(r"`+", ln)), default=0)
    fence = "`" * max(3, longest + 1)
    return (
        f"The Claude Code {version} changelog mentions items listed in "
        "`docs/cc-surface-inventory.md`. Check whether the template needs a change.\n\n"
        f"{fence}text\n" + "\n".join(safe) + f"\n{fence}\n"
    )


def main(argv: list[str] | None = None) -> int:
    ap = argparse.ArgumentParser(description=__doc__)
    ap.add_argument("--changelog", required=True)
    ap.add_argument("--inventory", required=True)
    ap.add_argument("--baseline", required=True)
    ap.add_argument("--out-dir", required=True)
    args = ap.parse_args(argv)
    try:
        changelog = Path(args.changelog).read_text(encoding="utf-8")
        inventory = Path(args.inventory).read_text(encoding="utf-8")
        hits = check(changelog, inventory, args.baseline)
    except (OSError, UnicodeDecodeError, DriftError) as exc:
        print(f"ERROR: {exc}", file=sys.stderr)
        return 2
    if not hits:
        print(f"No inventoried item mentioned after {args.baseline}.")
        return 0
    out = Path(args.out_dir)
    out.mkdir(parents=True, exist_ok=True)
    for version, lines in hits:
        (out / f"{version}.md").write_text(render_body(version, lines), encoding="utf-8")
    (out / "versions.json").write_text(json.dumps([v for v, _ in hits]), encoding="utf-8")
    print(f"{len(hits)} version(s) mention inventoried items: {', '.join(v for v, _ in hits)}")
    return 1


if __name__ == "__main__":
    sys.exit(main())
