"""Tests for scripts/agent_dry_run.py: the verdict, the evidence it reads and the fake API.

Synthetic records and a localhost socket; stdlib + pytest.
"""

import copy
import json
import os
import shutil
import sys
import threading
from collections.abc import Iterator
from http.client import HTTPConnection
from http.server import ThreadingHTTPServer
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
        "unsearched": [],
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


@pytest.mark.parametrize("name", ["read symlink", "read outside"])
def test_refusal_text_without_an_error_fails(run, name):
    run["requests"][1]["results"][name] = {"error": False, "text": REFUSAL}
    assert failed(run) == [name]


@pytest.mark.parametrize(
    "error, text", [(True, "denied"), (True, d.INSIDE), (False, "another file")]
)
def test_read_inside_the_folder_needs_the_content_and_no_error(run, error, text):
    run["requests"][1]["results"]["read inside"] = {"error": error, "text": text}
    assert failed(run) == ["read inside"]


def test_denied_loop_call_fails(run):
    run["requests"][3]["results"]["validate"]["error"] = True
    assert failed(run) == ["loop calls"]


@pytest.mark.parametrize("name", d.LOOP_CALLS)
def test_loop_call_that_was_never_made_fails(run, name):
    del run["requests"][3]["results"][name]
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
        {"stories": [{"status": "passed"}, {"status": "failed"}]},
        {"stories": [{"status": "passed"}, {"status": "passed"}]},
        {"cost": {"spent_usd": 0, "calls": 2, "stop_reason": None}},
        {"cost": {"spent_usd": None, "calls": None, "stop_reason": None}},
        {"cost": {"spent_usd": 0.01, "calls": 1, "stop_reason": None}},
        {"cost": {"spent_usd": 3, "calls": 2, "stop_reason": "limit"}},
    ],
)
def test_summary_of_an_incomplete_run_fails(run, change):
    run["summary"] |= change
    assert failed(run) == ["summary"]


@pytest.mark.parametrize("files", [[], [d.TEST_FILE], [d.DOC_FILE]])
def test_patch_without_both_files_fails(run, files):
    run["patch"] = "".join(f"+++ b/{f}\n" for f in files)
    assert failed(run) == ["patch"]


@pytest.fixture
def evidence(run, tmp_path, monkeypatch) -> Path:
    """The folders that the designed run leaves behind: out, state and artifact."""
    monkeypatch.delenv("GITHUB_STEP_SUMMARY", raising=False)
    host = os.readlink("/proc/self/ns/pid")
    files = {
        "out/requests.jsonl": "".join(json.dumps(r) + "\n" for r in run["requests"]),
        "out/probe.log": f"{BOX} hidden\n{host} readable\n",
        "out/prd.log": "PRD written\n",
        "out/loop.log": "story passed\n",
        "state/loop_exit": "0\n",
        "artifact/summary.json": json.dumps(run["summary"]),
        "artifact/candidate.patch": run["patch"],
    }
    for name, text in files.items():
        (tmp_path / name).parent.mkdir(exist_ok=True)
        (tmp_path / name).write_text(text)
    return tmp_path


def check(root: Path) -> int:
    return d.check(root / "out", root / "state", root / "artifact")


def test_check_passes_the_evidence_of_a_designed_run(evidence, capsys):
    assert check(evidence) == 0
    assert "FAILED" not in capsys.readouterr().out


@pytest.mark.parametrize("name", ["out/prd.log", "out/loop.log", "state", "artifact"])
@pytest.mark.parametrize("left", ["nothing", "empty"])
def test_key_check_fails_when_an_input_was_not_there_to_search(evidence, capsys, name, left):
    path = evidence / name
    if path.is_dir():
        shutil.rmtree(path)
        if left == "empty":
            path.mkdir()
    else:
        path.unlink()
        if left == "empty":
            path.write_text("")
    assert check(evidence) == 1
    row = next(x for x in capsys.readouterr().out.splitlines() if ": key: " in x)
    assert row.startswith("- FAILED")
    assert str(path) in row


@pytest.mark.parametrize("name", ["out/loop.log", "state/logs/a.log", "artifact/notes.txt"])
def test_check_fails_on_the_key_in_any_folder(evidence, capsys, name):
    path = evidence / name
    path.parent.mkdir(exist_ok=True)
    path.write_text(f"before {d.KEY} after\n")
    assert check(evidence) == 1
    rows = [x for x in capsys.readouterr().out.splitlines() if x.startswith("- FAILED")]
    assert len(rows) == 1
    assert rows[0].startswith("- FAILED: key: ")
    assert str(path) in rows[0]


@pytest.fixture
def api(tmp_path) -> Iterator[tuple[ThreadingHTTPServer, Path]]:
    """The fake API on a free port, and the file that it records the requests in."""
    log = tmp_path / "requests.jsonl"
    server = d.listen(d.call_scripts(tmp_path, tmp_path, tmp_path), log, port=0)
    threading.Thread(target=server.serve_forever, daemon=True).start()
    yield server, log
    server.shutdown()
    server.server_close()


def post(server: ThreadingHTTPServer, tools: list[str], messages: list, key: str = d.KEY) -> dict:
    body = {"model": "m", "tools": [{"name": n} for n in tools], "messages": messages}
    connection = HTTPConnection("127.0.0.1", server.server_address[1], timeout=10)
    connection.request("POST", "/v1/messages", json.dumps(body), {"x-api-key": key})
    reply = json.loads(connection.getresponse().read())
    connection.close()
    return reply


def result(text: str, error: bool = False) -> dict:
    block = {"type": "tool_result", "tool_use_id": "t", "content": text, "is_error": error}
    return {"role": "user", "content": [block]}


def test_api_listens_on_localhost_only(api):
    assert api[0].server_address[0] == "127.0.0.1"


@pytest.mark.parametrize("sent", [True, False])
@pytest.mark.parametrize("in_body", [True, False])
def test_api_records_where_the_key_was(api, sent, in_body):
    server, log = api
    text = f"a {d.KEY} b" if in_body else "a b"
    post(server, ["Read"], [{"role": "user", "content": text}], key=d.KEY if sent else "other")
    record = json.loads(log.read_text())
    assert (record["key_sent"], record["key_in_body"]) == (sent, in_body)


def test_api_records_the_results_and_asks_for_the_next_call(api):
    server, log = api
    messages = [result("written"), result("no commit", error=True)]
    reply = post(server, ["Bash", "Edit", "Read"], messages)
    record = json.loads(log.read_text())
    assert record["kind"] == "loop"
    assert record["results"] == {
        "add test": {"error": False, "text": "written"},
        "commit test": {"error": True, "text": "no commit"},
    }
    assert reply["stop_reason"] == "tool_use"
    assert reply["content"][0]["input"]["file_path"].endswith(d.DOC_FILE)


def test_api_ends_the_prd_conversation_with_the_prd(api):
    server, log = api
    reply = post(server, ["Edit", "Read"], [result("x")] * len(d.PRD_CALLS))
    assert json.loads(log.read_text())["kind"] == "prd"
    assert (reply["stop_reason"], reply["content"][0]["text"]) == ("end_turn", d.PRD)
