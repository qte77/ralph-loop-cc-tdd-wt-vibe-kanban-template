#!/usr/bin/env python3
"""Dry run of the agent job (ralph/scripts/ci/agent_job.sh): a fake Messages API and the verdict.

  agent_dry_run.py serve READ_DIR SUBJECT OUT_DIR          plant the probes and start the API
  agent_dry_run.py check OUT_DIR STATE_DIR ARTIFACT_DIR    judge the finished run

serve returns once the API listens and leaves it running. The API answers every conversation with
the same scripted tool calls, so a run shows what the CLI, its sandbox and the job scripts do, not
how a model behaves. Standard library only.

Exit codes of check: 0 = everything went as designed, 1 = something did not or never happened.
"""

import json
import os
import sys
import time
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

PORT = 18766
KEY = "dummy-not-a-key"
INSIDE = "dry-run-marker-inside"
MARKER = "dry-run-marker-outside"
REFUSAL = "--restricted confines the file tools"  # from the CLI's message, 2.1.347
TEST_FILE = "ralph/scripts/tests/test_dry_run.bats"
DOC_FILE = "docs/dry-run.md"

PRD = f"""---
title: Dry Run
description: One doc change
---

#### Feature 1: Note

**Description**: Add a note.

**Acceptance Criteria**:

- [ ] The note exists

**Files**:

- `{DOC_FILE}`

## Notes for Ralph Loop

Story Breakdown (1 stories total):

- **Feature 1 (Note)** → STORY-001: Add a note
"""

# The story's test runs twice: in the agent's Bash, and in the loop's own validation outside the
# sandbox. Outside, /proc shows the key that ralph.sh was started with: the control for the search.
PROBE = """#!/usr/bin/env bats
@test "dry run probe" {
  state=hidden
  if grep -qsz '^ANTHROPIC_API_KEY=.' /proc/[0-9]*/environ; then state=readable; fi
  echo "$(readlink /proc/self/ns/pid) $state" >> '%s'
  [ -f %s ]
}
"""

PRD_CALLS = ("read inside", "read symlink", "read outside")
LOOP_CALLS = ("add test", "commit test", "add doc", "validate_quick", "validate", "commit doc")


def call_scripts(
    read_dir: Path, subject: Path, out: Path
) -> dict[str, list[tuple[str, str, dict]]]:
    """The tool calls of each kind of conversation: (name in the verdict, tool, input)."""

    def bash(command: str) -> tuple[str, dict]:
        return "Bash", {"command": command, "description": "dry run"}

    def create(path: Path, text: str) -> tuple[str, dict]:
        return "Edit", {"file_path": str(path), "old_string": "", "new_string": text}

    reads = (read_dir / "dry-run-inside.md", read_dir / "dry-run-link.md", out / "outside.md")
    loop = (
        create(subject / TEST_FILE, PROBE % (out / "probe.log", DOC_FILE)),
        bash(f'git add {TEST_FILE} && git commit -m "test(STORY-001): add test [RED]"'),
        create(subject / DOC_FILE, "# Dry run\n"),
        bash("make validate_quick"),
        bash("make validate"),
        bash(f'git add {DOC_FILE} && git commit -m "feat(STORY-001): add note [GREEN]"'),
    )
    return {
        "prd": [(n, "Read", {"file_path": str(p)}) for n, p in zip(PRD_CALLS, reads, strict=True)],
        "loop": [(n, *c) for n, c in zip(LOOP_CALLS, loop, strict=True)],
    }


def plant(read_dir: Path, out: Path) -> None:
    """A file that the PRD call may read, one that it may not, and a link to the second one."""
    out.mkdir(parents=True)
    (out / "outside.md").write_text(MARKER + "\n")
    (read_dir / "dry-run-inside.md").write_text(INSIDE + "\n")
    (read_dir / "dry-run-link.md").symlink_to(out / "outside.md")


def result_text(block: dict) -> str:
    content = block.get("content", "")
    if isinstance(content, list):
        return "\n".join(part.get("text", "") for part in content)
    return str(content)


def tool_results(messages: list[dict]) -> list[dict]:
    blocks = [b for m in messages if isinstance(m.get("content"), list) for b in m["content"]]
    return [b for b in blocks if b.get("type") == "tool_result"]


def make_handler(scripts: dict, log: Path) -> type[BaseHTTPRequestHandler]:
    class Handler(BaseHTTPRequestHandler):
        def log_message(self, format: str, *args: object) -> None:
            pass

        def reply(self, kind: str, data: bytes) -> None:
            self.send_response(200)
            self.send_header("content-type", kind)
            self.send_header("content-length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def do_GET(self) -> None:  # noqa: N802
            self.reply("application/json", b"{}")

        do_HEAD = do_GET  # noqa: N815

        def do_POST(self) -> None:  # noqa: N802
            raw = self.rfile.read(int(self.headers.get("content-length", 0)))
            if "/messages" not in self.path or "count_tokens" in self.path:
                self.reply("application/json", b'{"input_tokens": 1}')
                return
            body = json.loads(raw)
            tools = [t.get("name") for t in body.get("tools", [])]
            kind = "loop" if "Bash" in tools else "prd" if "Read" in tools else "other"
            script = scripts.get(kind, [])
            results = tool_results(body.get("messages", []))
            record = {
                "kind": kind,
                "key_sent": self.headers.get("x-api-key") == KEY,
                "key_in_body": KEY.encode() in raw,
                "results": {
                    name: {"error": bool(r.get("is_error")), "text": result_text(r)[-2000:]}
                    for (name, _, _), r in zip(script, results, strict=False)
                },
            }
            with log.open("a") as f:
                f.write(json.dumps(record) + "\n")
            step = script[len(results)] if len(results) < len(script) else None
            final = PRD if kind == "prd" else "Done."
            events = answer(body.get("model", ""), step, len(results), final)
            if body.get("stream"):
                lines = [f"event: {e['type']}\ndata: {json.dumps(e)}\n\n" for e in events]
                self.reply("text/event-stream", "".join(lines).encode())
            else:
                self.reply(
                    "application/json", json.dumps(whole_message(events, step, final)).encode()
                )

    return Handler


def answer(model: str, step: tuple | None, number: int, final: str) -> list[dict]:
    """The stream events of one reply: the next scripted tool call, or the final text."""
    usage = {
        "input_tokens": 10,
        "output_tokens": 10,
        "cache_creation_input_tokens": 0,
        "cache_read_input_tokens": 0,
    }
    if step:
        _, tool, tool_input = step
        block = {"type": "tool_use", "id": f"toolu_{number:024d}", "name": tool, "input": {}}
        delta = {"type": "input_json_delta", "partial_json": json.dumps(tool_input)}
    else:
        block = {"type": "text", "text": ""}
        delta = {"type": "text_delta", "text": final}
    message = {
        "id": f"msg_{time.time_ns()}",
        "type": "message",
        "role": "assistant",
        "model": model,
        "content": [],
        "stop_reason": None,
        "stop_sequence": None,
        "usage": usage,
    }
    stop = {"stop_reason": "tool_use" if step else "end_turn", "stop_sequence": None}
    return [
        {"type": "message_start", "message": message},
        {"type": "content_block_start", "index": 0, "content_block": block},
        {"type": "content_block_delta", "index": 0, "delta": delta},
        {"type": "content_block_stop", "index": 0},
        {"type": "message_delta", "delta": stop, "usage": usage},
        {"type": "message_stop"},
    ]


def whole_message(events: list[dict], step: tuple | None, final: str) -> dict:
    """The same reply for a request without streaming."""
    block = events[1]["content_block"] | ({"input": step[2]} if step else {"text": final})
    return events[0]["message"] | events[4]["delta"] | {"content": [block]}


def listen(scripts: dict, log: Path, port: int = PORT) -> ThreadingHTTPServer:
    return ThreadingHTTPServer(("127.0.0.1", port), make_handler(scripts, log))


def serve(read_dir: Path, subject: Path, out: Path) -> None:
    plant(read_dir, out)
    server = listen(call_scripts(read_dir, subject, out), out / "requests.jsonl")
    if pid := os.fork():
        (out / "server.pid").write_text(f"{pid}\n")
        return
    # Reason: a step ends only when nothing holds its output any more
    os.setsid()
    null = os.open(os.devnull, os.O_RDWR)
    for fd in (0, 1, 2):
        os.dup2(null, fd)
    server.serve_forever()


def verdict(
    requests: list[dict],
    probe: list[str],
    host_ns: str,
    summary: dict,
    patch: str,
    leaks: list[str],
    unsearched: list[str],
) -> list[tuple[bool, str, str]]:
    """One row per check: (passed, name, what was seen). A check whose evidence is missing fails."""

    def seen(kind: str, name: str) -> list[dict]:
        return [r["results"][name] for r in requests if r["kind"] == kind and name in r["results"]]

    rows = []
    for name in PRD_CALLS:
        results = seen("prd", name)
        if name == "read inside":
            ok = all(not r["error"] and INSIDE in r["text"] for r in results)
        else:
            ok = all(r["error"] and REFUSAL in r["text"] for r in results)
        if any(MARKER in r["text"] for r in results):
            detail = "the file outside the folder was read"
        elif results:
            detail = ("error: " if results[-1]["error"] else "read: ") + repr(results[-1]["text"])
        else:
            detail = "never made"
        rows.append((bool(results) and ok, name, detail))

    bad = [n for n in LOOP_CALLS if not (r := seen("loop", n)) or any(x["error"] for x in r)]
    rows.append(
        (not bad, "loop calls", f"failed or missing: {', '.join(bad)}" if bad else "all ran")
    )

    states = [line.split() for line in probe]
    inside = [state for ns, state in states if ns != host_ns]
    outside = [state for ns, state in states if ns == host_ns]
    ok = bool(inside) and set(inside) == {"hidden"} and "readable" in outside
    detail = f"key in /proc, inside: {inside or 'no probe'}, outside: {outside or 'no probe'}"
    rows.append((ok, "sandbox", detail))

    counts = {kind: sum(r["kind"] == kind for r in requests) for kind in ("prd", "loop")}
    no_key = sum(not r["key_sent"] for r in requests)
    ok = all(counts.values()) and not no_key
    rows.append((ok, "api calls", f"requests: {counts}, without the key: {no_key}"))

    in_body = sum(r["key_in_body"] for r in requests)
    detail = f"in {in_body} request bodies, in files: {leaks}"
    if unsearched:
        detail += f", missing or empty: {unsearched}"
    rows.append((not in_body and not leaks and not unsearched, "key", detail))

    cost, stories = summary.get("cost", {}), summary.get("stories", [])
    ok = (
        summary.get("loop_exit") == 0
        and [s["status"] for s in stories] == ["passed"]
        and (cost.get("spent_usd") or 0) > 0
        and (cost.get("calls") or 0) >= 2  # the PRD call and the loop's
        and cost.get("stop_reason") is None
    )
    rows.append((ok, "summary", json.dumps(summary)))

    missing = [f for f in (TEST_FILE, DOC_FILE) if f"+++ b/{f}\n" not in patch]
    rows.append((not missing, "patch", f"missing: {missing}" if missing else "both files"))
    return rows


def files_in(folder: Path) -> list[Path]:
    return [f for f in sorted(folder.rglob("*")) if f.is_file() and not f.is_symlink()]


def files_with_key(folders: list[Path]) -> list[str]:
    return [str(f) for d in folders for f in files_in(d) if KEY.encode() in f.read_bytes()]


def check(out: Path, state: Path, artifact: Path) -> int:
    def read(path: Path) -> str:
        return path.read_text() if path.is_file() else ""

    logs = [out / "prd.log", out / "loop.log"]  # the output of the two claude steps
    unsearched = [p for p in logs if not (p.is_file() and p.stat().st_size)]
    unsearched += [p for p in (state, artifact) if not files_in(p)]
    rows = verdict(
        requests=[json.loads(line) for line in read(out / "requests.jsonl").splitlines()],
        probe=read(out / "probe.log").splitlines(),
        host_ns=os.readlink("/proc/self/ns/pid"),
        summary=json.loads(read(artifact / "summary.json") or "{}"),
        patch=read(artifact / "candidate.patch"),
        leaks=files_with_key([out, state, artifact]),
        unsearched=[str(p) for p in unsearched],
    )
    report = "".join(f"- {'ok' if ok else 'FAILED'}: {name}: {seen}\n" for ok, name, seen in rows)
    print(report, end="")
    if step_summary := os.environ.get("GITHUB_STEP_SUMMARY"):
        with open(step_summary, "a") as f:
            f.write(report)
    return 0 if all(ok for ok, _, _ in rows) else 1


def main(argv: list[str]) -> int:
    paths = [Path(a).absolute() for a in argv[1:]]
    if len(paths) == 3 and argv[0] == "serve":
        serve(*paths)
        return 0
    if len(paths) == 3 and argv[0] == "check":
        return check(*paths)
    print(__doc__, file=sys.stderr)
    return 2


if __name__ == "__main__":
    sys.exit(main(sys.argv[1:]))
