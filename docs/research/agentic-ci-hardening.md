# Agentic CI for Ralph consumers: hardened design

**Status:** design for a tier 3 review, 2026-12-14. No workflow code until it is reviewed.
**Scope:** the weekly workflow in `qte77/learnings-ralphy` and `qte77/research-ralphy` (both public), and
the Ralph loop changes it needs. Owner decisions so far: keep the job in CI but harden it; agentic CI is
allowed when each job has a tier 3 review and the controls below.

## 1. Where things stand

Checked on 2026-12-14 against this template at `113a921` and both consumers' `main`.

- **Inert today.** Neither consumer has an `ANTHROPIC_API_KEY` secret, the schedule is commented out, and
  only `workflow_dispatch` remains.
- **One job does everything.** It has `contents: write` and `pull-requests: write`, and checkout keeps
  credentials. It runs these steps in order:
  1. Installs Claude Code 2.1.310 through the install script.
  2. Moves the `ralph` submodule to template HEAD (`git submodule update --remote`) and commits that.
  3. Runs `claude -p` on `config/prd-generation-prompt.md` with `--permission-mode bypassPermissions`.
  4. Runs `source config/compound.env` and `make ralph_run ITERATIONS=25` with the key in the environment.
  5. Pushes a branch and opens a PR with `GITHUB_TOKEN`.
- **Pinned vs run code.** Both consumers pin the submodule at `e76dd22`, which still has
  `--dangerously-skip-permissions` and `eval`. Because of `--remote`, CI runs template HEAD instead.
  - Today HEAD builds every loop call from `lib/common.sh:91-99`, so each one gets
    `--permission-mode ${RALPH_PERMISSION_MODE:-auto} --permission-prompts none`.
  - `--max-budget-usd` is added only when `RALPH_COST_LIMIT` is set, and the cap is per call
    (`lib/config.sh:59`).
- **The inputs exist only in the dev environment.**
  - The prompt calls `/cc-meta:distilling-plan-learnings` and `/cc-meta:synthesizing-cc-bigpicture`.
    Both read `~/.claude/plans` and `~/.claude/projects` (their `SKILL.md`).
  - `config/compound.env` points at `/workspaces/...` and `~/.claude/...` paths.
  - On a runner none of these exist. The env file also has no `export`, so its values never reach `make`.
- **The loop runs repo code next to the key.**
  - `run_quality_checks` runs `make validate` (`ralph.sh:419`), and the fix loop runs `make validate_quick`
    (`ralph.sh:501`). Both run in the process that holds `ANTHROPIC_API_KEY`.
  - The agent can edit tests, the Makefile and `pyproject.toml`, so anything it writes runs with the key.
- **Agent-written files feed later prompts.**
  - Every story prompt appends `ralph/LEARNINGS.md` (`ralph.sh:311-315`).
  - It also appends `ralph/REQUESTS.md` under the heading `## Human Requests` (`ralph.sh:325-329`).
  - The agent can write both files, and a merged PR carries them into every later run.
- **`make ralph_run` goes through `parallel_ralph.sh`** (`Makefile:186`). That path also calls
  `/review-learnings` and, when enabled, `/security-review` and the judge, each a separate `claude -p`.

## 2. Premise: the job is the boundary

- Claude Code's permission rules cannot hold here.
  - The vendor docs say Bash allow rules are not a security boundary.
  - A TDD loop has to run an interpreter or a build tool, so the agent can run any code it can write.
- Workflow-level flags do not bound the loop: the `claude -p` calls inside `make ralph_run` do not inherit
  them.
- So the controls below assume the agent job runs hostile code. They make sure that code can reach as
  little as possible:
  - no write token, no other secret and no cache;
  - a key that is dedicated to this job and has a spend limit;
  - output that a second job treats as data.

## 3. Design

### 3.1 Two jobs

This follows the two-job shape of paperverse's `sync-real-feed.yml` (estate row S4o).

**Agent job**:

- `permissions: contents: read`, and `persist-credentials: false` on every checkout.
- Triggers: `workflow_dispatch` and `schedule` only. Never `pull_request_target`.
- `timeout-minutes` on the job.
- A `concurrency` group per repository, so two runs never overlap.
- No `actions/cache` and no `cache:` input on setup actions, so a run cannot poison a cache that another
  workflow reads.
- The only secret is the API key, held in a protected environment (3.6).
- Output: a binary `git diff` against the base commit, plus a JSON summary of the stories run, cost and
  exit status. Both go up as an artifact. The job pushes nothing.

**PR job** (`needs: agent`):

- Runs only `git`, `jq` and `gh`. It runs nothing from the repo or the artifact: no `make`, no
  pre-commit, no Python.
- Checks out the base commit with `persist-credentials: false` and downloads the artifact into
  `RUNNER_TEMP`, never into the checkout.
- Accepts the patch only if all of these hold:
  - `git apply --check` passes;
  - every path is on an allow-list (3.5);
  - there are no symlinks, no mode changes and no submodule changes;
  - the patch is under a size limit.
- Commits through the GraphQL `createCommitOnBranch` mutation, as S4o does, so the commit is signed. An
  App token is preferred: a PR opened with `GITHUB_TOKEN` is unsigned, and per the GitHub docs it does not
  start the checks, which is unverified here.
- Agent text reaches shell steps only through files and `env:`, never through `${{ }}`.
- The PR body says the PR is agent-generated and needs a tier 3 review. No auto-merge.

**Depends on S4o (unverified):** the signed-commit path is proven only after the first scheduled
paperverse run on 2026-12-16. Until then, treat signing here as unverified.

### 3.2 Pin everything that runs

- **Template.**
  - Drop `--remote`. The consumer's submodule pin is the code CI runs.
  - Bump the pin by PR after review. Dependabot's `gitsubmodule` ecosystem can open the bump PRs.
  - The first bump must land on a commit without `eval` and `--dangerously-skip-permissions`;
    `ralph/scripts/tests/test_permission_mode.bats` checks for both.
  - Until that bump, the workflow stays disabled.
- **CLI.**
  - Install an exact version from npm through a committed lockfile, so integrity hashes are checked.
  - Turn the auto-updater off.
  - The version is one of the pins CI3 tracks.
- **Plugins.** Load any plugin skill a prompt needs with `--plugin-dir`, from a checkout of
  `qte77/claude-code-plugins` at a fixed SHA. In bare mode plugins load only that way.
  - This design rewrites the prompts instead (3.4), so the first version needs no plugin.
- **No unpinned installs in the agent job.** That rules out `npx`, `npm -g` without a version, and
  `pip install` without a lockfile. The template's `Makefile:90` installs the CLI unpinned; CI must not
  call that target.

### 3.3 Flags on every `claude -p` call

- A CI mode in `lib/common.sh` adds these flags to every call the loop makes:
  - `--bare`
  - `--setting-sources user`
  - `--permission-mode dontAsk --permission-prompts none`
  - `--tools` with only the tools a story needs
  - `--max-turns`
  - `--max-budget-usd`
- The tool list allows Bash only as patterns for the build and test commands.
- What the flags do (vendor docs, read 2026-12-14):
  - `--bare` skips auto-discovery of hooks, skills, MCP servers and `CLAUDE.md`.
  - `--setting-sources` picks which setting files load. That `user` alone keeps project and local
    settings out is inferred from the flag's description, not stated in the docs. The implementation
    needs a test that writes a local settings file with an allow rule and an `env` value, and checks
    that neither applies.
- These flags are hygiene, not a boundary:
  - Code the agent runs can write `~/.claude/settings.json` or any other file. Hosted runners give
    passwordless `sudo`.
  - So one iteration can loosen the next one's settings. That gains nothing the agent did not already
    have through `make validate`, and the job boundary still holds.
- `CLAUDE_CODE_SUBPROCESS_ENV_SCRUB=1` strips the API key from the processes Claude Code starts. Two
  limits:
  - It does not cover `make validate`, which `ralph.sh` starts.
  - Per the env-vars docs it leaves `GITHUB_TOKEN` in place, which is one more reason the agent job
    holds no write token.
- Running validation with `env -u ANTHROPIC_API_KEY` keeps the key out of test output and logs. It is no
  boundary either: a process running as the same user can still read the parent's environment.

### 3.4 Inputs from the repo or public sources only

- **Prompts.**
  - Rewrite both prompts to read only the checkout, plus public inputs that the agent job checks out
    read-only at a recorded SHA. Today those are `qte77/ai-agents-research` and the registry in
    `qte77/qte77`, both public.
  - Drop the two cc-meta skills: on a runner they would find no session data.
- **Compound learning.**
  - Set the values in the workflow's `env:` block and do not source `config/compound.env`.
  - Point `COMPOUND_LEARNINGS_PATH` at the read-only public checkout, or set `COMPOUND_ENABLED=false`.
  - Turn write-back off: its target is another repository, and the job has no token for it.
- **Fetched text is data.** `lib/compound.sh` already quotes each line, caps the size and labels the
  block as reference data, not instructions.

### 3.5 Agent-written prompt text

- **`REQUESTS.md`.** CI does not inject it. A new switch skips `ralph.sh:325-329`, and the PR job rejects
  any change to the file.
- **`LEARNINGS.md`.** CI keeps it, because the loop is meant to update it.
  - The PR body puts its diff first, labelled as text that every later prompt will include. The
    reviewer then reads it as prompt text, not as notes.
  - Within one run, iteration N's learnings reach iteration N+1. The job boundary limits what that
    can do.
- **PR job allow-list.**
  - Allowed by default: `src/`, `tests/`, `docs/` (without `docs/plans/`), and the learnings file.
  - Each consumer can narrow this list.
  - Always rejected: `.github/`, `.claude/`, `.gitmodules`, the submodule pin, `Makefile*`, `config/`,
    `AGENTS.md`, `CLAUDE.md`, `.mcp.json`, lockfiles and dependency manifests.

### 3.6 Key, spend and cost

- **The key.** Use a dedicated key in its own Console workspace, with a spend limit set there.
  - Keep it as an environment secret, in an environment that has a required reviewer.
  - No other workflow can read that environment.
- **Cost bounds** (vendor docs):
  - `--max-budget-usd` stops one run once estimated spend reaches the amount, and spend can overshoot it.
  - It is per invocation, so it does not bound a loop of many calls.
  - The hard bounds are the Console spend limit and the job's `timeout-minutes`.
- **A run-wide limit in the loop.** Ralph has none today: `RALPH_COST_LIMIT` is per call.
  - In CI mode, each call writes its result as `--output-format json`.
  - The loop adds `total_cost_usd` after each call and stops at `RALPH_RUN_COST_LIMIT`.
  - CI needs no human-readable stream, which is what blocked this in #90.
- Start with fewer iterations than today's 25, and raise them only after reviewed runs.
- **Schedule.** A required reviewer turns a weekly schedule into a weekly approval.
  - Default: dispatch-only until two or three runs have been reviewed.
  - Then the owner chooses between keeping the reviewer and running unattended, which only the spend
    limit would bound.

### 3.7 Cut from CI

- `git submodule update --remote`, and any pin that still has `eval` or `--dangerously-skip-permissions`.
- Compound write-back and every dev-environment path, including `source config/compound.env`.
- The `## Human Requests` injection.
- `ralph_init_loop` and the Makefile's slash-skill calls.
- The parallel path: worktrees, judge, `/security-review` and `/review-learnings`.
  - CI calls the single-loop script directly instead of `make ralph_run`.
  - The implementation confirms that none of those calls is reached.
- Unpinned installs, and anything from `vibe.sh`.

## 4. Changes, after review

**This template**, each with bats tests:

1. A CI mode in `lib/common.sh` that adds the 3.3 flags to every `claude -p` call, the Makefile's
   included.
2. Validation runs without `ANTHROPIC_API_KEY` in its environment.
3. A switch that skips the `REQUESTS.md` injection.
4. A run-wide cost limit from JSON results.

**Each consumer:**

- The two-job workflow and the rewritten prompts.
- Dependabot `gitsubmodule` updates.
- A submodule bump to a commit that has the changes above.

**Owner actions** (outside the repos): a dedicated Console workspace and key with a spend limit; the
environment with a required reviewer and the secret; an App for signed commits, or the S4o App if it can
be shared; the schedule decision.

## 5. Residual risk for the owner to accept

- **Code the agent writes can read the key and send it anywhere.**
  - Hosted runners have open egress.
  - The spend limit and the dedicated workspace bound the damage. Rotate the key after any run that
    looks wrong.
  - Restricting egress needs a self-hosted runner or an egress-control action. That is not part of
    this design.
- **Public inputs can carry prompt injection.** The PR job's allow-list and the human tier 3 review of
  every PR bound it.
- **Signing rests on the S4o path,** which is unproven until 2026-12-16.

## 6. Sources

- **Code:** this template at `113a921`. Both consumers' workflow, prompt and `config/compound.env` on
  `main`. paperverse `.github/workflows/sync-real-feed.yml` on `main`. The cc-meta `SKILL.md` files in
  `qte77/claude-code-plugins`.
- **Vendor docs** (code.claude.com, read 2026-12-14): `cli-reference`, `env-vars`, `headless`,
  `permissions`. Plus `claude --help` for 2.1.347.
- **Not verified here:**
  - whether `--setting-sources user` alone keeps project and local settings out (3.3, test planned);
  - whether PRs opened with `GITHUB_TOKEN` skip checks (3.1);
  - the S4o signing path (3.1).
