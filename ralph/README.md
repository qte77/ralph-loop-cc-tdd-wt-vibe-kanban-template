# Ralph Loop - Autonomous TDD Development with Claude Code

Autonomous AI development loop that iteratively implements stories
until all acceptance criteria pass.

## What is Ralph?

Named after Ralph Wiggum from The Simpsons, this technique by
Geoffrey Huntley implements self-referential AI development loops.
The agent sees its own previous work in files and git history,
iteratively improving until completion.

**Core Loop:**

```text
while stories remain:
  1. Read prd.json, pick next story (status: "pending"/"failed")
  2. Mark story "in_progress", implement (TDD: red → green → refactor)
  3. Run typecheck + tests
  4. If passing: mark "passed", commit, log learnings
  5. On max retries: mark "failed"
  6. Repeat until all pass (or context limit)
```

**Memory persists only through:**

- `prd.json` — Task status and acceptance criteria
- `progress.txt` — Execution log
- `ralph/LEARNINGS.md` — Accumulated agent knowledge (compound engineering)
- `ralph/REQUESTS.md` — Human-to-agent communication channel
- Git commits — Code changes

## Prerequisites

Ralph Loop requires the following system dependencies:

- **Bash** — Shell interpreter (pre-installed on Linux/macOS)
- **Claude Code CLI** — `claude` command ([installation guide](https://github.com/anthropics/claude-code))
- **jq** — JSON processor
  - Linux: `apt-get install jq` or `yum install jq`
  - macOS: `brew install jq`
  - Verify: `jq --version`
- **git** — Version control (required for worktrees)
- **make** — Build automation tool

Run `make ralph_init_loop` to validate all prerequisites are installed.

## Quick Start

```bash
make ralph_run [ITERATIONS=25]              # Single loop (isolated via worktree)
make ralph_run N_WT=5 ITERATIONS=25         # 5 parallel loops
make ralph_run DEBUG=1 N_WT=3               # Debug mode (watch, persist)
```

See [TEMPLATE_USAGE.md](../docs/TEMPLATE_USAGE.md) for full setup guide
and [CONTRIBUTING.md](CONTRIBUTING.md) for command reference.

### Visual Monitoring with Vibe Kanban

```bash
# Start Vibe Kanban UI
make vibe_start          # Start on port 5173
make vibe_status         # Check if running
make vibe_cleanup        # Remove all tasks
make vibe_stop_all       # Stop all Vibe Kanban instances

# Run Ralph (auto-syncs in real-time)
make ralph_run N_WT=3
```

Ralph auto-detects Vibe Kanban on configured port and syncs status in
real-time. See [docs/UI.md](docs/UI.md) for details.

### Optional: Visual Workflow Design

[CC Workflow Studio](https://github.com/breaking-brake/cc-wf-studio)
provides a drag-and-drop VS Code extension for designing Claude Code
agent workflows visually. Useful for creating `.claude/skills/` and
`.claude/commands/` files.

Install from VS Code Marketplace: `breaking-brake.cc-wf-studio`

### Compound Engineering - Knowledge Management

Ralph implements compound engineering: each solved problem makes future
work easier through systematic knowledge capture.

```bash
# Agents automatically append learnings after each story completion
# LEARNINGS.md accumulates: validation fixes, code patterns, common mistakes

# Periodically review and prune (recommended: every 5-10 stories)
claude -p /review-learnings
```

**Files:**

- `ralph/LEARNINGS.md` — Accumulated knowledge (read before each story)
- `ralph/REQUESTS.md` — Human-to-agent guidance (edit while Ralph runs)

**Workflow:** Plan -> Work (TDD) -> Compound (append learning) -> Review
(prune/declutter)

## Design Principles

### TDD Enforcement (Red-Green-Refactor)

1. **Red** — Write failing test (commit with `[RED]` marker)
2. **Green** — Implement until tests pass (commit with `[GREEN]` marker)
3. **Refactor** — Clean up (optional, commit with `[REFACTOR]` marker)

### Effective Agent Harnesses

Follows [Anthropic's production harness patterns](https://www.anthropic.com/engineering/effective-harnesses-for-long-running-agents):

1. **Incremental Boundaries** — Story-by-story execution; one feature per
   session, commit before moving on
2. **State Management** — prd.json (task status) + progress.txt
   (learnings) + git history (code); each session reads prior context
   before acting
3. **Checkpointing** — Git commits per story enable resumption from
   known-good states
4. **Error Recovery** — `git reset --hard` recovers failed stories without
   manual intervention
5. **Human-in-the-Loop** — Structured prompts: read progress -> select
   story -> implement -> test -> commit

### Compound Engineering

Learnings compound over time: **Plan** -> **Work** -> **Assess** ->
**Compound**

Source: [Compound Engineering](https://every.to/chain-of-thought/compound-engineering-how-every-codes-with-agents)

### Context Engineering (ACE-FCA)

Context window management for quality output.
See `.claude/rules/context-management.md`.

Source: [ACE-FCA](https://github.com/humanlayer/advanced-context-engineering-for-coding-agents/blob/main/ace-fca.md)

## How It Works

```text
parallel_ralph.sh (orchestrator - always used, even N_WT=1)
  |-> creates N_WT git worktrees (isolated environments)
  |-> runs ralph.sh in each worktree (background jobs)
  |   +-> ralph.sh (worker):
  |       |-> reads prd.json (incomplete stories)
  |       |-> builds prompt from templates/story.prompt.md + story details
  |       |-> invokes: claude -p --permission-mode auto --permission-prompts none
  |       |   +-> Agent follows TDD workflow:
  |       |       |- RED: write failing tests -> commit [RED]
  |       |       |- GREEN: implement code -> commit [GREEN]
  |       |       +- REFACTOR: clean up -> commit [REFACTOR]
  |       |-> verifies TDD commits ([RED] and [GREEN] markers)
  |       |-> runs the new tests at the [RED] commit (must fail), checks they are unchanged
  |       |-> runs: make validate
  |       |   |- If pass: mark story complete
  |       |   +- If fail: invoke fix loop (max 3 attempts)
  |       |-> generates docs (README.md, example.py)
  |       |-> commits state: prd.json, progress.txt, docs
  |       +-> repeats until no incomplete stories or max iterations
  |-> waits for all worktrees to complete
  |-> N_WT=1: merges result (no scoring overhead)
  |-> N_WT>1: scores all, merges best result
  +-> cleans up worktrees
```

## Architecture

Ralph leverages Claude Code features (rules, skills, prompts) for
optimal agent guidance:

```text
+-------------------------------------------+
| .claude/rules/core-principles.md          | <- Auto-applied globally
| (KISS, DRY, YAGNI, user-centric)         |    Project-wide principles
+-------------------------------------------+
           | References

+-------------------------------------------+
| .claude/skills/implementing-python/       | <- Invokable by agents
| .claude/skills/reviewing-code/            |    Specialized workflows
| .claude/skills/designing-backend/         |
+-------------------------------------------+
           | Listed in

+-------------------------------------------+
| ralph/docs/templates/story.prompt.md      | <- Piped to claude -p
| + LEARNINGS.md (accumulated knowledge)    |    Ralph-specific instructions
| + REQUESTS.md (human guidance)            |    Runtime content injection
| + Story details (prd.json)                |
+-------------------------------------------+
```

**Design rationale:**

- **Rules**: Global principles (auto-applied, all Claude sessions)
- **Skills**: Invokable workflows (agent decides when to use)
- **Prompts**: Scoped instructions (Ralph-only, supports dynamic content)

## Structure

```text
ralph/
├── CHANGELOG.md               # Version history
├── CONTRIBUTING.md             # Command reference
├── LEARNINGS.md               # Accumulated agent knowledge
├── README.md                  # This file
├── REQUESTS.md                # Human-to-agent communication
├── docs/
│   ├── FAILURE_MODES.md       # Teams mode failure analysis
│   ├── prd.json               # Story definitions and status
│   ├── progress.txt           # Execution log
│   ├── UI.md                  # Vibe Kanban documentation
│   └── templates/
│       ├── prompt.md              # Upstream agent prompt
│       ├── story.prompt.md        # Local agent prompt (TDD workflow)
│       ├── judge.prompt.md        # Judge evaluation prompt
│       ├── prd.json.template
│       ├── prd.md.template
│       ├── progress.txt.template
│       └── userstory.md.template
└── scripts/
    ├── parallel_ralph.sh      # Orchestrator: worktree management, scoring
    ├── ralph.sh               # Worker: TDD loop execution
    ├── ralph-in-worktree.sh   # Git worktree launcher
    ├── generate_prd_json.py   # PRD.md -> prd.json parser
    ├── init.sh                # Environment initialization
    ├── archive.sh             # Archive current run state
    ├── abort.sh               # Terminate running loops
    ├── clean.sh               # Clean Ralph state
    ├── stop.sh                # Stop running loops
    ├── vibe.sh                # Vibe Kanban management
    ├── watch.sh               # Live log monitoring
    ├── ci/                    # The two jobs of the consumers' CI workflow, with their tests
    │   ├── agent_job.sh           # Agent job: prepare, prd, plan, loop, pack
    │   ├── check_candidate.sh     # Judge an agent-made patch, write a checked one
    │   └── build_pr_body.sh       # Write the PR text for a checked patch
    └── lib/
        ├── config.sh              # Centralized configuration
        ├── common.sh              # Shared utilities (logging, colors)
        ├── run_cost.sh            # Cost limit for a whole run (CI mode)
        ├── judge.sh               # Claude-as-Judge evaluation
        ├── vibe.sh                # Vibe Kanban REST API
        ├── validate_json.sh       # JSON validation utilities
        ├── cleanup_worktrees.sh   # Worktree cleanup
        ├── stop_ralph_processes.sh # Process cleanup
        └── generate_app_docs.sh   # README/example generation
```

## Commit Architecture

**Agent commits** (during story execution):

- `test(STORY-XXX): ... [RED]` — Failing tests
- `feat(STORY-XXX): ... [GREEN]` — Implementation
- `refactor(STORY-XXX): ... [REFACTOR]` — Cleanup

**Script commits** (after validation passes):

- `docs(STORY-XXX): update state and documentation` — State files

**Why both?** Agent commits prove TDD compliance. Script commits track
progress.

## Validation & Fixes

1. **Initial validation**: `make validate` after story execution
2. **If fails**: Auto-retry loop (MAX_FIX_ATTEMPTS=3)
   - Re-invokes agent with error output
   - Re-runs `make validate`
   - Continues until pass or max attempts
3. **If passes**: Mark story complete, generate docs, commit state

## Configuration

Centralized in `ralph/scripts/lib/config.sh`:

**Execution:**

- `RALPH_MAX_ITERATIONS=25` — Loop iterations
- `RALPH_MAX_FIX_ATTEMPTS=3` — Fix attempts
- `RALPH_VALIDATION_TIMEOUT=300` — Validation timeout (5 min)
- `RALPH_FIX_TIMEOUT=300` — Fix timeout (5 min)
- `RALPH_COST_LIMIT` (unset by default) — USD cap per `claude -p` call, passed
  as `--max-budget-usd`. Unset means no cap (today's behavior). Applies to
  every claude invocation in `ralph.sh`, `parallel_ralph.sh`, and
  `lib/judge.sh`. Tracks per-call spend only; [CI mode](#ci-mode) adds a limit for
  the whole run. Totals outside CI mode are still open, see the
  [backlog plan](../docs/plans/2026-11-17-0001-template-backlog.md)
- `RALPH_REQUESTS_ENABLED=true` — Add `ralph/REQUESTS.md` to story and fix
  prompts. Always off in CI mode

**Models (Automatic Routing):**

- `RALPH_DEFAULT_MODEL="sonnet"` — Story implementation (complex logic)
- `RALPH_SIMPLE_MODEL="haiku"` — Simple changes (docs, typos, formatting)
- `RALPH_TEST_MODEL="opus"`, `RALPH_CODE_MODEL="sonnet"` — The two agents of
  [split TDD mode](#split-tdd-mode)
- `RALPH_FIX_MODEL="haiku"` — Validation error fixes
- `RALPH_JUDGE_MODEL="sonnet"` — Claude-as-Judge evaluation

Story complexity detection: checks title/description for whole words like
"fix", "typo", "doc", "format". Judge uses specified model for worktree
comparison (N_WT>1).

**Compound learning (cross-repo context, off until a path is set):**

- `COMPOUND_LEARNINGS_PATH`, `COMPOUND_MEMORY_PATH`, `COMPOUND_PLANS_PATH`
  (unset by default) — directories of `*.md` notes from other projects (the
  first two searched recursively, plans top level only). Before each story,
  `lib/compound.sh` keeps the lines that match any of up to 20 words of 4+
  characters from the story title and description (with 2 lines of context) and appends them to
  the prompt under `## Compound Learnings`, labelled as reference data, not
  instructions. Each line is quoted with a leading `>` (so a heading in a note cannot
  open a prompt section) and cut at 500 bytes, after control characters and the
  Unicode line breaks U+2028, U+2029 and U+0085 are removed. A path that is a
  symlink to a directory is followed. Any matching line in these directories can reach the agent's
  prompt, so point them only at notes you trust and that hold nothing private
- `COMPOUND_MAX_LINES=50` — cap on injected lines per story (each line is
  also cut at 500 bytes; a value that is not a positive integer of at most six
  digits is logged and replaced by 50)
- `COMPOUND_ENABLED=true` — set `false` to skip aggregation entirely; this also
  removes the context file an earlier run left in `RALPH_TMP_DIR`. The context
  file and its cache hash are named per worktree
  (`compound-context-<worktree-dir>.md`), so parallel workers (`N_WT` > 1) never
  read each other's context. Each run's worktrees leave one small pair of
  files behind; they stay in `RALPH_TMP_DIR` until it is cleared
- `COMPOUND_WRITEBACK_ENABLED=false` — opt-in: every
  `COMPOUND_WRITEBACK_INTERVAL=5` passed stories (a value that is not a
  positive integer of at most six digits is logged and replaced by 5), `COMPOUND_MODEL` (default
  `RALPH_SIMPLE_MODEL`) extracts new patterns from `ralph/LEARNINGS.md` and
  appends them to `<COMPOUND_WRITEBACK_TARGET>/<repo-name>.md`. `<repo-name>` is
  the last path part of `remote.origin.url` (without `.git`) when it is set,
  otherwise the main repository's directory name (needs git 2.31+), even when
  Ralph runs in a linked worktree. Two repositories with the same name share
  one hub file. Each of `LEARNINGS.md` and the hub file goes into the extraction
  prompt whole when it is at most 32 KB. A larger file keeps its headings, the
  first line of every entry and the newest lines of each section, within 32 KB,
  so new entries in any section and the titles already in the hub stay
  visible. Nothing is
  appended when the call fails, and a failed append is logged without stopping
  the loop. The extraction
  runs with no tools (`--tools ""`, `--strict-mcp-config`) plus the usual
  permission and budget flags. Its output is appended unreviewed, and other
  repos may read that directory as their `COMPOUND_LEARNINGS_PATH`, so review
  the target before relying on it

**Override hierarchy:**

1. CLI: `./ralph.sh 50`
2. Env: `VALIDATION_TIMEOUT=600 ./ralph.sh`
3. Config: `ralph/scripts/lib/config.sh`

See `config.sh` header for complete list.

## Execution Modes

**All execution uses git worktrees** (even N_WT=1) for safety and
isolation.

### Create New Run

```bash
# Single loop (N_WT=1, default)
make ralph_run [ITERATIONS=25]         # Isolated in worktree, no scoring

# Parallel loops (N_WT>1)
make ralph_run N_WT=5 ITERATIONS=25    # 5 worktrees, scores, merges best
```

### Resume Paused Run

**Automatic resume detection**: If existing worktrees are found (not
locked), `make ralph_run` automatically resumes them:

```bash
make ralph_run                         # Auto-resumes existing worktrees
```

**Story-level skip**: `get_next_story()` only considers stories whose
`status` isn't `"passed"`, so a resumed loop skips every story already
completed and continues from the next pending one — no flag needed.

**Resuming an interrupted story's conversation**: Each story execution
gets a fresh `--session-id <uuid>`, recorded as `Session: <uuid>` in
`ralph/docs/progress.txt`. If that story's claude call crashed or timed
out mid-run, continue the exact same conversation instead of starting
the story over:

```bash
cd <worktree>  # the directory the session originally ran in
claude -p --resume <uuid> "Continue the story"
```

This resumes the single story's conversation; it does not resume a
whole `ralph_run` — use `make ralph_run` for that (see above).

### Monitoring

```bash
make ralph_status                      # Progress summary with timestamp
make ralph_watch                       # Process tree + live tail all logs
make ralph_get_log WT=2                # View specific worktree
```

**DEBUG Mode:**

```bash
make ralph_run DEBUG=1 N_WT=3          # Starts worktrees + watches logs
```

When DEBUG=1:

- Automatically starts log watching (like `make ralph_watch`)
- Worktrees run in background and persist after Ctrl+C
- No automatic scoring or merging
- Use `make ralph_status` to check progress later

### Control

```bash
make ralph_stop                        # Stop loops (keep worktrees)
make ralph_clean                       # Clean worktrees + local state
                                       # (requires double confirmation)
```

### Execution States

- **Active (locked)**: Ralph loop running — `make ralph_run` aborts with
  error, use `make ralph_stop` first
- **Paused (unlocked)**: Ralph loop stopped/interrupted —
  `make ralph_run` auto-resumes
- **Clean**: No worktrees exist — `make ralph_run` creates new run

### Interrupt Handling

- **Ctrl+C during execution**: Background processes persist (detached via
  `disown`), worktrees unlocked but preserved for resume
- **Successful completion**: Worktrees are cleaned up automatically
  (after merging best result)
- **Merge failure**: Worktrees are unlocked but preserved (for debugging)

### Background Process Persistence

All worktrees run as detached background processes (via `disown`):

- Survive Ctrl+C interrupts
- Survive terminal disconnects
- Survive parent shell exit
- Check progress: `make ralph_status`
- Stop manually: `make ralph_stop`

### Safety Features

- `ralph_clean` requires double confirmation:
  1. Type `'yes'` to confirm
  2. Type `'YES'` (uppercase) to proceed
- Shows what will be deleted before asking for confirmation
- Cannot be undone — use with caution

### Judge-Based Selection (Optional)

Enable LLM-based worktree evaluation for quality-focused selection:

```bash
# Basic judge mode (autonomous)
RALPH_JUDGE_ENABLED=true make ralph_run N_WT=3

# With security review
RALPH_JUDGE_ENABLED=true RALPH_SECURITY_REVIEW=true make ralph_run N_WT=2

# Human-in-the-loop (interactive merge approval)
RALPH_JUDGE_ENABLED=true RALPH_MERGE_INTERACTIVE=true make ralph_run N_WT=2
```

**How it works:**

- Judge evaluates: **correctness > test quality > code clarity**
- Falls back to metrics if N_WT > `RALPH_JUDGE_MAX_WT` or on timeout
- Autonomous by default (no human approval required)
- Optional security review via `/security-review` skill
- Optional interactive approval before final commit

**Scoring** (N_WT>1 only): `base + coverage_bonus - penalties`

- base = `(stories x 10) + test_count + validation_bonus`
- coverage_bonus = `coverage% / 2` (0-50 points)
- penalties = `(ruff x 2) + (pyright_err x 5) + (pyright_warn x 1) +
  (churn / 100)`

### Sprint-Specific PRD Management

Each sprint gets its own PRD file. Ralph reads only `prd.json` — the PRD
markdown is human-facing input to `generate_prd_json.py`.

```text
docs/PRD.md                    # Parser input (or symlink to active sprint)
ralph/docs/prd.json            # Ralph reads this
```

Optionally, symlink `docs/PRD.md` to the active sprint file so the
parser always reads the right one without arguments:

```bash
cd docs && ln -sf sprints/PRD-SprintN.md PRD.md
```

**Switching sprints:**

```bash
# Archive current sprint
git tag sprint-N-complete -a -m "Sprint N complete"
mkdir -p ralph/archive/sprintN/
cp ralph/docs/{prd.json,progress.txt} ralph/archive/sprintN/

# Point parser at next sprint and regenerate
make ralph_prd_json
make ralph_run
```

**Why separate files?**

- Single PRD with 50+ stories across sprints overwhelms Ralph's context
- Completed sprint details pollute active sprint focus
- Each sprint PRD stays at 10-20 stories (manageable scope)
- Historical PRDs preserved as immutable records

**Story IDs**: Sequential across sprints (STORY-001... STORY-011 in
Sprint 2, STORY-012... in Sprint 3). Unique IDs across project lifetime.

**prd.json**: Fresh start per sprint. Archive before transition.

### Git Worktree Workflow

Run Ralph in an isolated worktree to keep the source branch clean.

**Setup and run:**

```bash
make ralph_worktree BRANCH=ralph/<branch-name>
```

This creates a sibling worktree at `../<branch-basename>`, symlinks
`.venv` from the source repo, and starts Ralph. Reuses an existing
branch and worktree if one exists.

**Directory layout** (sibling pattern):

```text
parent-dir/
├── your-project/                   # Source repo (working branch)
│   ├── .venv/                      # Shared virtual environment
│   └── ralph/docs/prd.json
└── <branch-basename>/              # Worktree (ralph branch)
    ├── .venv → ../your-project/.venv   # Symlinked, not copied
    └── ralph/docs/prd.json
```

**Key practices:**

- **One worktree per sprint branch** — keeps TDD noise off the source
  branch
- **`.venv` is symlinked**, not duplicated — never run `uv sync` in the
  worktree
- **Don't edit overlapping files** in the source repo while Ralph runs —
  files listed in `prd.json` `files` arrays belong to the worktree
- **Clean up when done** — use `git worktree remove`, not `rm -rf`

**Configuration** (same env vars as `ralph_run`):

```bash
make ralph_worktree BRANCH=ralph/<name> TEAMS=true MAX_ITERATIONS=50 MODEL=opus
```

**Sandbox note:** If your environment restricts writes outside the repo
directory (e.g., DevContainers), add the parent directory to the sandbox
write allowlist so worktrees can be created as siblings.

### Merging Back

Squash merge from source repo (not worktree). TDD commits are
implementation noise — final state is what matters.

```bash
git merge --squash ralph/<branch>
git commit -m "feat(sprintN): implement stories via Ralph"
git worktree remove ../<worktree-dir>
git branch -d ralph/<branch>
```

**Conflict prevention**: Don't edit files in `prd.json` `files` arrays
on the source branch while Ralph runs.

**Conflict resolution**: Especially relevant for worktree branches that
diverge from the source branch during long-running Ralph sessions.
`-X ours`/`-X theirs` is relative to the checked-out branch
(`ours` = branch you're on, `theirs` = branch being merged in):

- On main, merging Ralph in: `-X theirs` keeps Ralph's version
- On feat branch, merging main in: `-X ours` keeps feat's version

**Protected main with conflicting PR** (only valid when feat branch is
the single source of truth and main's conflicting changes are already
incorporated or superseded):

```bash
# Merge main into feat, resolve conflicts keeping ours
git fetch origin
git checkout <branch>
git merge -X ours origin/main
git push origin <branch>
gh pr merge <pr-number> --squash
```

If the feat branch itself is blocked, create a new one as fallback:

```bash
git checkout -b <branch>-v2 origin/<branch>
git merge -X ours origin/main
git push -u origin <branch>-v2
gh pr close <old-number> -c "Superseded by new PR"
gh pr create --title "feat: ..." --body "Supersedes #<old>."
gh pr merge --squash
```

**`modify/delete` conflicts**: `-X ours` won't auto-resolve when ours
deleted a file that theirs modified. Fix with `git rm <files>` then
commit — ours (delete) wins. Untracked files blocking merge need
`rm -rf` before `git merge`.

**`-X ours` does NOT delete files added by theirs**: Files that exist
only on the branch being merged in (e.g., `main` added files that
`feat` never had) are not conflicts — git auto-merges them as
additions. After `git merge -X ours origin/main`, diff against the
pre-merge feat branch and `git rm` any files that shouldn't be there:

```bash
# After merge, find files main added that feat didn't have
git diff HEAD <feat-branch-pre-merge-sha> --name-only --diff-filter=A
# Delete them
git diff HEAD <feat-branch-pre-merge-sha> --name-only --diff-filter=A \
  | xargs git rm
git commit --amend --no-edit
```

## Security

**Ralph runs with `--permission-mode auto --permission-prompts none` by
default** (`RALPH_PERMISSION_MODE`, default `auto`; see `claude --help`
for the other `--permission-mode` choices). `--permission-prompts none`
means anything that would otherwise prompt is denied automatically
instead of hanging the unattended loop — the permission mode still
decides everything else. This has not been exercised end-to-end against
an unmodified scaffold; if a run fails because an action it needs gets
auto-denied, override with `RALPH_PERMISSION_MODE=bypassPermissions`
(equivalent to the previous `--dangerously-skip-permissions` default)
while the policy is tuned.

`.claude/settings.json` ships `permissions.deny` rules for actions Ralph
must never take: `git push`, `gh pr merge`, `git reset --hard`,
`git rebase`, and `git commit --amend` (amend would otherwise let a
story's own commits mask RED/GREEN TDD verification). **Deny rules apply
in every permission mode, including `bypassPermissions`, as long as the
settings file is loaded** — they are the backstop, not a replacement for
isolation. `--restricted` and `--setting-sources user` leave the project's
settings file out, deny rules included, so [CI mode](#ci-mode) passes the same
rules on the command line. They are also not a full security boundary: an
equivalent command invoked differently (e.g. `git -C . push`) is not matched by
a prefix-based rule.

`ralph.sh` runs `make validate` and `make validate_quick` without
`ANTHROPIC_API_KEY`, which keeps the key out of test output and logs. This is
no boundary either: code that runs there can read the key from the environment
of `ralph.sh`, and outside CI mode the agent's own Bash calls see the key too.

**Only use in:** Isolated environments (DevContainers, VMs).

For network isolation, see Claude Code's
[reference devcontainer](https://github.com/anthropics/claude-code/tree/main/.devcontainer)
with iptables firewall.

## Output Files

- `prd.json` — Updated with completion timestamps
- `progress.txt` — Iteration log (PASS/FAIL/RETRY status)
- `src/*/README.md` — Generated application documentation
- `src/*/example.py` — Generated usage example

## Quality Gates

All stories must pass:

- Code formatting (ruff)
- Type checking (pyright)
- Cognitive complexity (complexipy)
- All tests (pytest)

Via: `make validate`

## Split TDD Mode

`RALPH_TDD_MODE=single` (default): one agent per story does RED, GREEN and
REFACTOR.

`RALPH_TDD_MODE=split`: a test agent (Opus) writes and commits the failing
tests, then a code agent (Sonnet) writes the code and refactors. Each runs in
its own session. The TDD checks and the red test lock apply as in single mode.

- The code agent is not started if the test agent fails, makes no `[RED]`
  commit, also commits `[GREEN]` or `[REFACTOR]`, or uses up the run's cost
  limit (CI mode). `progress.txt` names the reason.
- If an earlier attempt left a `[RED]` without a `[GREEN]`, the test agent
  writes no new one. The story then stops after the test agent's call instead
  of retrying; reset the story's commits by hand.
- The lock point is the test agent's last `[RED]` commit, recorded when the
  test agent returns. A `[RED]` commit from the code agent is not a lock point,
  so its test changes are restored and the story stops. If the test agent's
  commits are no longer in the history after the code agent (reset, amend or
  rebase), the story stops with that reason, and test changes are restored
  from the test agent's last `[RED]` commit while git still has it.
- If the attempt fails after the code agent ran (the TDD check, the lock check
  or the code agent's call), the locked files are compared with the test
  agent's last `[RED]` commit. A change is restored and the story stops, so the
  next attempt does not start from changed tests. An attempt that left them as
  they were is retried. If that `[RED]` commit can no longer be read (for
  example, it was pruned), the story stops.
- The loop runs git with `GIT_NO_REPLACE_OBJECTS=1` and `GIT_GRAFT_FILE=/dev/null`,
  so a replace ref or a `.git/info/grafts` file made by an agent does not change
  what the loop reads for the test agent's commits.
- The code agent can change Makefile targets and scaffold adapters, which are
  not locked (see [TDD Verification](#tdd-verification)).
- A story takes two calls, each under its own `RALPH_COST_LIMIT`.
- `RALPH_MODEL` overrides both agents. Story complexity routing is not used.
- STORY-000 runs with one agent.
- The roles are prompt instructions, not permissions. The lock restores test
  changes; nothing stops the test agent from changing implementation code in a
  `[RED]` commit.
- `progress.txt` records the session id of the last agent that ran: the test
  agent's if the code agent was not started, otherwise the code agent's.

## TDD Verification

Script enforces:

- Minimum 2 commits per story
- [RED] marker present (tests committed first)
- Only commits labelled with the story id that change a file count
- [GREEN] marker present (implementation committed second)
- Correct commit order (RED before GREEN, then REFACTOR if any); a [GREEN] after a
  [REFACTOR] is rejected, so a second RED, GREEN, REFACTOR cycle in one run fails

Skipped for STORY-000 (foundation story — see `ralph.sh`'s
`check_tdd_commits()`).

### Red test lock

`ralph/scripts/lib/tdd_lock.sh`, after the commit checks:

- One phase per commit: a subject with more than one phase marker is rejected.
  The lock point is the last `[RED]` commit before the first `[GREEN]` one. A run
  that adds to the commit count but has no `[RED]` commit is rejected (also one
  with only a "mark done" commit), as is one with a `[GREEN]` before the first
  `[RED]`, and one that deletes (or renames) a locked file up to the lock point.
  A symbolic link at a locked path in the `[RED]` commit is rejected, because
  only the link itself could be compared.
- Each test file that the story added or changed up to its `[RED]` commit is run
  on that commit, in a temporary worktree, and must fail. `*.bats` files run with
  `bats`; other files with the scaffold adapter's `_scaffold_test <file>`, and
  `*.py` files without one with `uv run pytest` or `python3 -m pytest`. A file
  with no runner does not count as failing. The check also fails when the
  checkout writes a new test file differently from its blob (a smudge filter or a
  line-ending setting). As after any failed check here, the story does not pass:
  it stays pending and the agent is called again in the next iteration.
- From then on test files, everything under `tests/`, `test/` or `__tests__/`,
  `conftest.py`, the test settings files and the pytest and coverage tables of
  `pyproject.toml` are locked at that commit. Later commits and the working tree are compared after
  the story call and after every fix attempt. A change is restored (a copy stays
  under `RALPH_TMP_DIR`), the story is marked `failed` and this run does not try
  it again.
- A locked file that validation itself changed (a formatter with `--fix`, a
  generated file under `tests/`) is restored before the next fix call and after
  the last validation run, and the story goes on. A copy stays under
  `RALPH_TMP_DIR`.

Limits:

- The check is per test file, not per test case.
- A run that does not raise the commit count (no new commit, or an amend) skips
  these checks, and the story is tried again; it does not pass that way.
  The loop keeps its own copy of `prd.json` and puts it back at the top of each
  iteration, before each status write and each state commit, before the reads at
  max iterations, after the story run, the test agent in split mode, each fix
  call and the progress compress call, and when the loop exits (TERM and INT
  included). It computes each status write from its copy, and stages its copy
  for the state commits itself (so a clean filter or a skip-worktree flag does
  not apply), with the mode of the index entry. The state commits
  (`docs(<story>)` and the final progress commit) and the calls that stage for
  them run without the repository's git hooks (pre-commit, commit-msg,
  post-commit, post-index-change), because the agent can install a hook that
  stages, rewrites or amends what they record; `--no-verify` would still run
  post-commit. Other commits the loop makes, such as the commit that restores
  locked tests, still run the hooks. So a status (or any other change) that an
  agent, a validation run, the compress call or a person writes into
  `prd.json` during a run does not count; it is put back with a warning.
  What remains: a process the agent leaves running can still write the working
  file between a restore and the next read (the max-iterations block, the count
  in the final commit message, the Summary line, the next story pick and the
  compound write-back count read the file). Its text is never taken as the
  loop's copy, but it can also write the index or the branch: a blob it stages
  between the loop's staging and the state commit is what that commit records,
  and it can amend the commit afterwards. On TERM the exit restore runs at once,
  while the agent may still be running, so the agent can write the file after
  it; a KILL skips the exit restore. The next run takes the file as it finds
  it, so after an interrupted run check `git diff HEAD -- ralph/docs/prd.json`
  first (against `HEAD`, so a change in the index shows too). A
  commit by the agent that contains `prd.json` stays in history, with the
  loop's copy committed on top. The agent runs as the same user, so it can also
  change `ralph.sh` or the Makefile; these checks do not cover that.
- A test file that validation never collects (for example `sandbox/test_never.py`
  when `make validate` runs `pytest tests/`) is red at `[RED]` and never runs
  again, so it satisfies the check for good.
- Symbolic links at locked paths are rejected, also ones that were in the
  repository before the story. A submodule or link named `tests`, `test` or
  `__tests__` itself is not locked.
- A test that fails at `[RED]` for a reason other than the missing code (a missing
  tool or service in the temporary worktree) counts as red. `uv run pytest` syncs
  the environment first: a failed sync counts as red too, and a sync that runs
  into the timeout is reported as "does not fail".
- The lock point is per iteration, not per story. A story that is retried after
  failed validation still has its code on the branch, so the retry needs a new
  `[RED]` test that fails against that code; a retry that only repairs the code is
  rejected until the iteration limit. Up to its `[RED]` commit, a retry or a
  later story may change earlier tests and settings.
- Not locked: Makefile targets and scaffold adapters (they decide which tests
  `make validate` runs), Jest settings in `package.json`, a `pyproject.toml`
  below the project root, and a new git-ignored settings file other than
  `conftest.py` and the pytest and tox files.
- A change that the story or fix call makes to a locked file counts against the
  story, also when a formatter that the agent ran made it.
- A validation run that rewrites a locked file is judged on the rewritten file;
  it is restored only afterwards.
- Removing a protected file that git did not track before the story is not
  noticed.
- Locked files are compared by their bytes on disk, without git's filters or
  line-ending and `ident` conversion, because an agent can set the attributes and
  config that drive them. A project whose test files differ on disk from what git
  stores (Git LFS files under `tests/`, `core.autocrlf`, `eol=crlf`, `ident`,
  `working-tree-encoding`) cannot pass a story. A new test file that differs fails
  the red check, so the story is tried again in every iteration and the run spends
  its iterations; any other locked file that differs counts as changed, and the
  story is marked `failed`.
- The red check compares only the new test files of the temporary `[RED]`
  checkout with the commit. Other files there still go through the repository's
  filters, line-ending settings and sparse checkout: a smudge filter on a fixture
  or source file, `eol=crlf` on a fixture, a sparse-checkout pattern that leaves a
  file out, or a file that a filter writes as a side effect can make the test fail
  only in that checkout, so a `[RED]` test that passes against its commit counts as
  red. Tracked in #166.
- A restore checks the file out through the repository's attributes, so a smudge
  filter or line-ending setting still applies to what is written back; the story
  stops either way.

## Autonomous Operation

Runs without human approval:

- `--permission-mode auto --permission-prompts none` on all Claude
  invocations (override via `RALPH_PERMISSION_MODE`)
- Auto-commits state files
- Merges the best worktree's result into the local branch at completion
  (`merge_best()` in `parallel_ralph.sh`) — no `git push`; the merge
  commit stays local until pushed
- No interactive prompts

### CI Mode

`RALPH_CI_MODE=true` is for a run on a CI runner that nobody watches. Every
`claude -p` call in `ralph.sh` then gets a fixed, strict flag set. Any value but
empty or `false` turns it on. The reasons are in
[the design](../docs/research/agentic-ci-hardening.md).

```bash
export RALPH_CI_MODE=true
export RALPH_CI_TOOLS='Bash,Edit,Read'
export RALPH_CI_ALLOWED_TOOLS='Read,Edit,Bash(make validate),Bash(git add:*),Bash(git commit:*)'
export RALPH_CI_MAX_TURNS=40       # agent turns per claude call
export RALPH_COST_LIMIT=2          # USD per claude call
export RALPH_RUN_COST_LIMIT=10     # USD for the whole run
bash ralph/scripts/ralph.sh 5
```

The amounts are examples. None of these settings has a default in CI mode: the
run does not start while one is missing or invalid.

The run also needs `bubblewrap` and `socat`, and a system where `bwrap` may
create user namespaces. On GitHub's `ubuntu-latest`, seen 2026-12-15, installing
the two packages is enough.

- **Flags:** `--bare --restricted --permission-mode dontAsk
  --permission-prompts none`, plus `--tools`, `--allowedTools`, `--max-turns`
  and `--max-budget-usd` from the settings above, `--output-format json`, and
  `--disallowedTools` with the deny rules of `.claude/settings.json`.
- **Key:** `CLAUDE_CODE_SUBPROCESS_ENV_SCRUB=1` is always on, so the agent's Bash
  calls run in Claude Code's sandbox without the key. The run is refused where
  that sandbox cannot start, because `claude` then fails every Bash call. The
  sandbox hides the key and nothing else: from inside it, the network was open
  and the project, the home directory and `/tmp` were writable. `claude` also
  warns that the scrub forces the `default` permission mode; the probes saw the
  same calls allowed and denied as without it. Only the `claude` calls get the
  key in their environment; `git`, its hooks, `make` and `jq` start without it.
- **Allow-list:** name exact build and test commands, and keep prefix rules
  narrow. `Bash(make validate)` above is exact. `Bash(git add:*)` and
  `Bash(git commit:*)` are prefix rules: they allow any arguments after the
  prefix. A deny rule matches by prefix too, so `git commit -m x --amend` should
  pass the rule against `git commit --amend` (inferred, not tested). Do not allow
  `Bash(git:*)`, a bare interpreter (`Bash(python:*)`) or a shell: with
  `Bash(git:*)` allowed, `git -C . push` runs despite the deny rule. `claude` also
  runs some read-only commands that are not on the list, such as `git status`
  (seen without the scrub).
- **Run cost:** `ralph.sh` adds up the cost that each call reports and starts no
  new call at the limit. A call that is already running is not stopped, so a run
  can cost up to the run limit plus one call's limit, and slightly more where a
  call overshoots its own. A call with no readable cost counts as its full limit
  and ends the run. The limit guards against runaway cost, not against hostile
  code: validation runs agent-written code as the same user, outside the sandbox.
  The hard bound is the spend limit of the key. The result is in
  `$RALPH_TMP_DIR/run_cost.json`, which the agent can also write to; its
  `stop_reason` is `null` unless cost ended the run. Reaching the limit is exit
  code 0.
- **Left out:** `ralph/REQUESTS.md`, compound write-back, and the README and
  example that the loop otherwise writes under `src/` after each story.
- **Refused:** `parallel_ralph.sh` (so `make ralph_run` too) and the Makefile
  targets that run a slash skill, because `--bare` loads no skills. Call
  `ralph.sh` directly.
- **No story timeout:** set a timeout on the CI job.
- **Output:** what `claude` writes appears only after each call has ended.
- **No tracing:** never run CI mode with `bash -x` or `set -x`. The trace prints
  the key.

The flags and the scrub are hygiene, not a boundary. `ralph.sh` runs
`make validate` outside the sandbox, so code that the agent wrote can read the key
there from the environment of other processes, and the network is open. The CI job has to be the boundary: no write token,
no other secret, and a key with its own spend limit.

For an unattended run on this template itself, `ralph/scripts/ci/agent_job.sh`
wraps the loop in five workflow steps, from a fresh checkout to the patch that the
PR job judges. Its header lists the steps and settings. `prepare` first runs
`make validate` and refuses a base that fails it. One job runs one loop: after it, no
step of the script takes the key again. It splits the run limit
into two fixed parts, `RALPH_CI_PRD_COST_LIMIT` for the call that writes the PRD and
`RALPH_CI_LOOP_COST_LIMIT` for the loop. Each part can be overshot as described
under run cost, so the total can pass `RALPH_RUN_COST_LIMIT`.

## Known Failure Modes

See [docs/FAILURE_MODES.md](docs/FAILURE_MODES.md) for detailed root
cause analysis of teams mode cross-story interference (6 failure modes
with recommended solutions).

Additional worktree-related failure modes:

- **Worktree lock contention**: Two workers claim same story if
  prd.json read+write is not atomic. Mitigated by file locking.
- **Stale worktree after crash**: Worker dies mid-story, worktree
  remains locked. `make ralph_clean` handles cleanup.
- **Claude rate limits**: Parallel workers hit API limits. Workers
  retry with exponential backoff (configured in `config.sh`).
- **Disk space exhaustion**: Each worktree is a full checkout. Monitor
  with `df -h` when running N_WT>3 on constrained environments.

## TODO / Future Work

See the [backlog plan](../docs/plans/2026-11-17-0001-template-backlog.md) for the
consolidated backlog (bugs, cleanups, future work, monitored and deferred items).

## Troubleshooting

- **No commits made**: Agent didn't follow TDD workflow, story retries
- **TDD verification failed**: Missing [RED] or [GREEN] commit, retries
- **Quality checks failed**: Fix loop invoked (3 attempts), then FAIL
- **Max iterations reached**: Loop stops, check progress.txt
- **Ralph skips stories**: Check `depends_on` in prd.json

## Related Tools

- [JetBrains Air](https://air.dev) (public preview March 2026) — Agentic
  development environment for running multiple AI agents (Codex, Claude,
  Gemini, Junie) concurrently. Agent orchestrator with GUI; different focus
  from Ralph's autonomous TDD loop with story tracking and compound
  engineering.
- [devteam](https://github.com/agent-era/devteam) — Open-source TUI for
  running multiple coding agents in parallel via tmux.

## Sources

- [Ralph Wiggum technique](https://ghuntley.com/ralph/) — Geoffrey Huntley
- [Anthropic: Effective Harnesses](https://www.anthropic.com/engineering/effective-harnesses-for-long-running-agents)
- [Compound Engineering](https://every.to/chain-of-thought/compound-engineering-how-every-codes-with-agents)
- [ACE-FCA](https://github.com/humanlayer/advanced-context-engineering-for-coding-agents/blob/main/ace-fca.md)

---

See [CHANGELOG.md](CHANGELOG.md) for version history.
