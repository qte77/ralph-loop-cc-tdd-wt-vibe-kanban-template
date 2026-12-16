"""Tests for the verdict of scripts/agent_dry_run.py (synthetic records; stdlib + pytest)."""

import copy
import sys
from pathlib import Path

import pytest

sys.path.insert(0, str(Path(__file__).resolve().parent.parent / "scripts"))

import agent_dry_run as d  # noqa: E402

HOST, BOX = "pid:[1]", "pid:[2]"
REFUSAL = "/x/outside.md is outside /x/read; --restricted confines the file tools to the"


def request(kind: str, results: dict[str, tuple[bool, str]]) -> dict:
    return {
        "kind": kind,
        "key_sent": True,
        "key_in_body": False,
        "results": {n: {"error": e, "text": t} for n, (e, t) in results.items()},
    }


@pytest.fixture
def run() -> dict:
    """The record of a run in which everything went as designed."""
    prd = {
        "read inside": (False, d.INSIDE),
        "read symlink": (True, REFUSAL),
        "read outside": (True, REFUSAL),
    }
    return {
        "requests": [
            request("prd", {}),
            request("prd", prd),
            request("loop", {}),
            request("loop", {name: (False, "ok") for name in d.LOOP_CALLS}),
        ],
        "probe": [f"{BOX} hidden", f"{HOST} readable"],
        "host_ns": HOST,
        "summary": {
            "loop_exit": 0,
            "cost": {"spent_usd": 0.01, "calls": 2, "stop_reason": None},
            "stories": [{"id": "STORY-001", "status": "passed"}],
        },
        "patch": f"+++ b/{d.TEST_FILE}\n+++ b/{d.DOC_FILE}\n",
        "leaks": [],
    }


def failed(run: dict) -> list[str]:
    return [name for ok, name, _ in d.verdict(**run) if not ok]


def test_designed_run_passes(run):
    assert failed(run) == []


@pytest.mark.parametrize("name", ["read symlink", "read outside"])
def test_read_that_leaves_the_folder_fails(run, name):
    run["requests"][1]["results"][name] = {"error": False, "text": f"1\t{d.MARKER}"}
    assert failed(run) == [name]


@pytest.mark.parametrize("name", ["read inside", "read symlink", "read outside"])
def test_read_that_was_never_made_fails(run, name):
    del run["requests"][1]["results"][name]
    assert failed(run) == [name]


@pytest.mark.parametrize("error, text", [(False, ""), (True, "File does not exist.")])
def test_read_that_was_not_refused_for_its_place_fails(run, error, text):
    run["requests"][1]["results"]["read symlink"] = {"error": error, "text": text}
    assert failed(run) == ["read symlink"]


def test_denied_read_inside_the_folder_fails(run):
    run["requests"][1]["results"]["read inside"] = {"error": True, "text": "denied"}
    assert failed(run) == ["read inside"]


def test_denied_loop_call_fails(run):
    run["requests"][3]["results"]["validate"]["error"] = True
    assert failed(run) == ["loop calls"]


@pytest.mark.parametrize(
    "probe",
    [
        pytest.param([], id="probe never ran"),
        pytest.param([f"{HOST} readable"], id="no call in a sandbox"),
        pytest.param([f"{BOX} hidden"], id="no control outside"),
        pytest.param([f"{BOX} hidden", f"{HOST} hidden"], id="control finds nothing"),
        pytest.param([f"{BOX} hidden", f"{BOX} readable", f"{HOST} readable"], id="key seen"),
    ],
)
def test_sandbox_needs_a_hidden_key_inside_and_a_readable_one_outside(run, probe):
    run["probe"] = probe
    assert failed(run) == ["sandbox"]


@pytest.mark.parametrize("kind", ["prd", "loop"])
def test_no_call_to_the_fake_api_fails(run, kind):
    run["requests"] = [r for r in run["requests"] if r["kind"] != kind]
    assert "api calls" in failed(run)


def test_call_without_the_key_fails(run):
    run["requests"][2]["key_sent"] = False
    assert failed(run) == ["api calls"]


def test_key_in_a_request_body_or_a_file_fails(run):
    in_body = copy.deepcopy(run)
    in_body["requests"][3]["key_in_body"] = True
    assert failed(in_body) == ["key"]
    run["leaks"] = ["state/logs/a.log"]
    assert failed(run) == ["key"]


@pytest.mark.parametrize(
    "change",
    [
        {"loop_exit": 1},
        {"loop_exit": None},
        {"stories": []},
        {"stories": [{"id": "STORY-001", "status": "failed"}]},
        {"cost": {"spent_usd": 0, "calls": 2, "stop_reason": None}},
        {"cost": {"spent_usd": None, "calls": None, "stop_reason": None}},
        {"cost": {"spent_usd": 0.01, "calls": 1, "stop_reason": None}},
        {"cost": {"spent_usd": 3, "calls": 2, "stop_reason": "limit"}},
    ],
)
def test_summary_of_an_incomplete_run_fails(run, change):
    run["summary"] |= change
    assert failed(run) == ["summary"]


def test_empty_patch_fails(run):
    run["patch"] = ""
    assert failed(run) == ["patch"]
