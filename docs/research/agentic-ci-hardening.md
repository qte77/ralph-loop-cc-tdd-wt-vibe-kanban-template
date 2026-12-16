# Agentic CI for Ralph consumers: hardened design

**Status:** design of 2026-12-14, reviewed and revised 2026-12-15. The template part (section 4) was built on
2026-12-15 and this document describes it as built. The consumer part was merged on 2026-12-16 and has not
run yet; a dry run of its agent job has (section 4). The shape of the
output (3.1, "What the loop works on") was changed on 2026-12-15, before any consumer code, for the first runs
only.
**Scope:** the weekly workflow in `qte77/learnings-ralphy` and `qte77/research-ralphy` (both public), and
the Ralph loop changes it needs. Owner decisions so far: keep the job in CI but harden it; agentic CI is
allowed when each job has a tier 3 review and the controls below.

## 1. Where things stand

Checked on 2026-12-14 against this template at `113a921` and both consumers' `main`. This section is that
snapshot: the line numbers and the behaviour are from before the template changes in section 4.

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

This follows the two-job shape of paperverse's `sync-real-feed.yml` (estate row S4o). That workflow mints an
App token only as an opt-in and otherwise falls back to `github.token`. This design uses `GITHUB_TOKEN` on
purpose (see "Token and run approval" below).

**What the loop works on.** The loop's target is this template, which the consumers hold as the `ralph`
submodule. A run inside the submodule leaves one change in the consumer: a gitlink. The PR job has to reject
that, so the first version of this design could never open a PR. Instead:

- **Runner:** the `ralph` submodule at its pinned commit. The workflow starts `ralph.sh` from there.
- **Subject:** a second checkout of the template at the same commit. The loop runs in it and changes only it.
  `ralph.sh` supports this: it loads its libraries from its own directory and works on the current one.
- **Output:** one patch file in the consumer, `upstream/<run id>.patch`. It is inert there: no workflow of the
  consumer runs it.
- **For the first runs only.** This is neither the copy nor the fork of issue 32 in this repository, and does not
  settle that issue. It can be undone by changing the consumer's workflow.
- The cost: this template's CI does not run on a candidate until someone applies the patch here, and a patch
  goes stale when the template moves.

**Agent job**:

- `permissions: contents: read`, and `persist-credentials: false` on every checkout.
- Triggers: `workflow_dispatch` and `schedule` only. Never `pull_request_target`.
- `timeout-minutes` on the job.
- A `concurrency` group per repository, so two runs never overlap.
- `cache-mode: none` on the job, so its token can neither restore nor save a cache.
  - This is the control. Leaving out `actions/cache` is not one: hostile code in the job could use the job's
    cache access directly.
  - The key takes `read`, `write`, `write-only` or `none`. That an omitted key means write access on
    `schedule` and `workflow_dispatch` is inferred from two statements on GitHub's dependency-caching page:
    an omitted key defaults to write on a trusted trigger, and both events are among the triggers that can
    write caches in the default branch's scope.
  - No `actions/cache` step and no `cache:` input on setup actions either, as hygiene.
- The only secret is the API key, held in a protected environment (3.6).
- Output: a `git diff` of the subject against its base commit, without the loop's own state files, plus a JSON
  summary of the stories run, cost and exit status. Both go up as an artifact with a short `retention-days`.
  The job pushes nothing.
- Validation needs a scaffold: in a plain checkout of this template `make validate` fails.
  - `Makefile.ralph` in this template holds `validate` and `validate_quick` for work on the template itself. The
    `prepare` step names it in the subject's `.scaffold`, which is how the template's `Makefile` finds a scaffold.
  - Git ignores `.scaffold`, so it stays out of the patch. The PR job rejects a change to either file by name.
  - The agent can edit that copy and the tests. A green validation is therefore a claim, not proof, and the PR
    text says so.

**PR job** (`needs: agent`):

- Nothing from the artifact or from the patched checkout runs: no `make`, no pre-commit, no Python.
- Two scripts of this template do the work, `ralph/scripts/ci/check_candidate.sh` and
  `ralph/scripts/ci/build_pr_body.sh`. They use `bash`, `git`, `jq` and standard command-line tools, and no
  network.
  - They come from this template at the commit that the consumer's own tree records for the submodule at
    `github.sha`. The repository URL is fixed in the workflow.
  - They sit in their own checkout, never the one that gets the patch.
  - Nothing from the artifact chooses a path, a ref or a script name.
  - They set their own locale, so the checks give the same verdict everywhere. A tool that is missing or fails
    means no patch and no PR text. `grep` first has to find a known hidden character before "nothing found"
    counts.
- The check step and the PR-text step get no token. Only the later step that makes the commit and the PR does.
- `permissions: contents: write` and `pull-requests: write`, `cache-mode: none`, and no environment, so it
  never sees the API key.
- Checks out the subject again, clean, at that same commit with `persist-credentials: false`, and downloads the
  artifact into `RUNNER_TEMP`, never into a checkout.
- Before reading the artifact, checks that it holds exactly the expected names, that each is a regular file,
  and that each is under a size limit: 256 KB for the patch, 64 KB for the summary.
- Applies the patch with `git apply --index`, then judges git's own parse of the result, never the patch
  text: `git diff --cached --raw -z --no-renames <base SHA>`. It stops unless every entry passes:
  - the path is on the allow-list and hits no reject rule (3.5). Deletions count, and with
    `--no-renames` a rename shows as a deletion plus an addition, so both paths are checked;
  - the old and the new mode are the same, `100644` or `100755`, or one side is missing. A new file has to be
    `100644`. That rejects symlinks, submodules, new executable files and mode changes.
- Rejects what a reviewer could not see in the patch: binary changes, text that is not valid UTF-8, and added
  lines with control, format, zero-width or bidirectional characters other than a tab. The message names the
  file, the line and the character.
- Rejects more than 50 changed files and a path of more than 200 characters, so the PR text can name every
  file.
- Writes a fresh patch from its own index. No byte of the agent's patch file is committed as received. The
  fresh patch has the same 256 KB limit, because a short patch can copy a large file many times.
- Commits exactly one file, that patch, through the GraphQL `createCommitOnBranch` mutation, as S4o does.
  - GitHub's docs say such commits are "automatically signed by GitHub if supported". Whether that covers
    this token is not stated, so it stays a test. A `git push` from the job would be unsigned.
  - The mutation's input has a path and contents per file, and no mode field (`FileAddition` in GitHub's
    GraphQL schema, queried 2026-12-15). The patch file needs no other mode than `100644`.
- The branch name is built from the run ID only.
- Agent text (the learnings diff and the JSON summary) is untrusted in the PR body too: cap its length, put it
  in a code fence longer than any backtick run in it, and neutralise closing keywords and @mentions. Only the
  prompt diff and the story list may be cut, and the text says so. A text over GitHub's 65536 characters is an
  error, not a shorter text.
- Agent text reaches shell steps only through files and `env:`, never through `${{ }}`.
- The PR body says the PR is agent-generated and needs a tier 3 review. No auto-merge. It also has, in this order:
  - the base commit, the run, and the cost and story results, labelled as claims;
  - the changed files that later prompts include (3.5), by name and size of the change, then their diff;
  - the changed files that belong to the CI guards: the flags, the limits, the checks, their tests, this
    design, and the libraries that `ralph.sh` loads into the same shell. A fixed list and a search for guard
    names pick them. A guard can still be weakened from a file that neither finds, and the PR text says so;
  - the other files and the stories;
  - the steps to apply the patch.

**Applying a patch.** After the tier 3 review, the owner applies it in a clone of this template with
`git apply --3way --index`, on a new branch at the base commit. Pushing that branch runs agent-written tests in
this template's CI, so the review comes first.

**PR-triggered workflows: preconditions.** With the patch file as output, a consumer PR adds no code that its
workflows run. The conditions stay as a second line, because a PR workflow that runs code from the PR would
otherwise have something to reach. These hold in every consumer before the weekly workflow is
turned on, whichever token opens the PR:

- Every workflow that a pull request triggers has no secrets, and `cache-mode: read` or `none`.
- Its token is read-only, or each write scope has a stated reason.
- Adding a workflow that runs tests on `pull_request` is a tier 3 change.

On 2026-12-15 each consumer has one such workflow, the Markdown and link lint. It passes no secrets. Its
token has `contents: read` and `issues: write`; the lint jobs run with `contents: read`, and only the
reusable workflow's notify job gets `issues: write`. It sets no `cache-mode`, so that key is to be added.

**Token and run approval.** The PR job uses `GITHUB_TOKEN`, not an App token. That delays the PR's workflow
runs. It does not prove that a human looked, and the design does not rely on it.

- GitHub creates the `pull_request` runs of a PR that `GITHUB_TOKEN` opens or updates in an
  approval-required state. A user with write access starts them. They are not skipped.
- The delay appears to follow the credential that caused the event, not the PR's author or content:
  - Seen once, on 2026-12-15, on `claude-code-plugins` PR 349: the bot PR's runs were `action_required`, and
    closing and reopening it with a user credential started new runs at once.
  - Inferred, not tested: a push to the PR branch or a branch update with a user credential does the same,
    and such a credential can also approve the waiting runs.
- An agent session that holds the owner's credential counts as that user. The delay separates the workflow
  token from every other credential, not an agent from a human.
- **Rule for agent sessions:** no reopen, branch update, push or run approval on an agent-written PR before its
  tier 3 review is recorded. "Agent-written" means a PR that the weekly workflow opened. Release bump PRs are
  not agent-written code, so the rule does not cover them.
- An App token would start the runs at once. If a consumer later moves to one, install the App on that one
  repository, with contents and pull-requests write only. Leave out the separate "Workflows" permission,
  which GitHub's docs tell an App to request for editing `.github/workflows`. That GitHub refuses such an
  edit without it is unverified here.
- `GITHUB_TOKEN` can open a PR only where the repository allows Actions to create and approve pull requests.
  On 2026-12-15 that setting is on in `research-ralphy` and off in `learnings-ralphy` (owner action,
  section 4). The same setting lets a workflow token approve PRs, so an approval count is not proof of a human
  review where it is on.

**Depends on S4o (unverified):** the signed-commit path is proven only after the first scheduled
paperverse run on 2026-12-16. Until then, treat signing here as unverified.

### 3.2 Pin everything that runs

- **Template.**
  - Drop `--remote`. The consumer's submodule pin is the code CI runs.
  - Bump the pin by PR after review. Dependabot's `gitsubmodule` ecosystem can open the bump PRs. A bump
    changes the code that runs next to the key, so it gets a tier 3 review, never the mechanical check.
  - The first bump must land on a commit without `eval` and `--dangerously-skip-permissions`;
    `ralph/scripts/tests/test_permission_mode.bats` checks for both.
  - Until that bump, the workflow stays disabled.
- **CLI.**
  - Install an exact version from npm through a committed lockfile, so integrity hashes are checked.
  - Turn the auto-updater off.
  - The version is one of the pins CI3 tracks.
- **Plugins.** Load any plugin skill a prompt needs with `--plugin-dir`, from a checkout of
  `qte77/claude-code-plugins` at a fixed SHA. In bare mode plugins load only through a flag; `--plugin-url`
  is the other one, and CI does not use it.
  - This design rewrites the prompts instead (3.4), so the first version needs no plugin.
- **No unpinned installs in the agent job.** That rules out `npx`, `npm -g` without a version, and
  `pip install` without a lockfile. The template's `make setup_claude_code` installs the CLI unpinned; CI
  must not call that target.

### 3.3 Flags on every `claude -p` call

- A CI mode in `lib/common.sh` (`RALPH_CI_MODE`) adds these flags to every call the loop makes:
  - `--bare`
  - `--restricted`
  - `--permission-mode dontAsk --permission-prompts none`
  - `--tools` with only the names of the built-in tools a story needs
  - `--allowedTools` with the edit tools and one Bash pattern per build and test command
  - `--disallowedTools` with the deny rules of `.claude/settings.json`, because `--restricted` does not load
    that file. A test keeps the two lists equal.
  - `--max-turns`
  - `--max-budget-usd`
- `--tools` and `--allowedTools` do different jobs, and the set needs both:
  - `--tools` picks which tools exist. It takes tool names; its docs row mentions no patterns.
  - `--allowedTools` takes permission rules, such as a Bash pattern, for calls that run without a prompt.
  - `dontAsk` denies every call that would prompt. Without `--allowedTools`, every edit and build command is
    denied and the loop does nothing. Some read-only commands never prompt, so `git status` ran without being
    on the list (seen with the scrub off).
- The allow-list carries the weight, not the deny rules. Name exact build and test commands, and keep prefix
  rules narrow: no `Bash(git:*)`, no bare interpreter and no shell. With `Bash(git:*)` allowed,
  `git -C . push` ran despite the deny rule. With only `Bash(git add:*)` and `Bash(git commit:*)` it was denied.
  - Those two are prefix rules, not exact ones. They allow any arguments after the prefix.
  - Deny rules match by prefix too, so `git commit -m x --amend` should pass the rule against
    `git commit --amend` (inferred, not probed). It rewrites a local commit and pushes nothing.
- What the flags do (vendor docs and `claude --help`, read 2026-12-14 and 2026-12-15):
  - `--bare` skips auto-discovery of hooks, skills, MCP servers and `CLAUDE.md`.
    `AGENTS.md` is not loaded either (CLI 2.1.349 against a fake API on localhost, 2026-12-16; the docs name
    only `CLAUDE.md`). So rules that the loop must follow belong in the story template
    (`ralph/docs/templates/story.prompt.md`) or in the steering instruction (`RALPH_INSTRUCTION`).
  - `--restricted` ignores the user, project and local settings files. Managed settings and `--settings`
    still apply. It replaces the `--setting-sources user` of the first design, which still loads
    `~/.claude/settings.json`.
- These flags are hygiene, not a boundary:
  - Code the agent writes runs in `make validate`, as the runner's user. Hosted runners give that user
    passwordless `sudo`, so it can change any file, the CLI and managed settings included.
  - So one iteration can loosen the next one's settings. That gains nothing the agent did not already
    have through `make validate`, and the job boundary still holds.
- `CLAUDE_CODE_SUBPROCESS_ENV_SCRUB=1` strips the API key from the processes Claude Code starts. CI mode
  requires it.
  - **It needs a sandbox.** Bash then runs under bubblewrap. That takes the `bubblewrap` and `socat` packages
    and the right to create user namespaces. Without them every Bash call failed, so `ralph_ci_check` tries
    `bwrap` first and refuses the run. The consumer workflow installs both packages before the loop. Nothing
    in the runner's kernel or AppArmor settings was changed for this.
  - **It changes the permission mode.** `claude` warns that the mode is forced to `default`. Seen with
    `--permission-prompts none`, the same calls were allowed and denied as in `dontAsk` (table below).
  - **It does not cover the loop's own `make validate`,** which `ralph.sh` starts outside the sandbox.
  - **It hides the key and isolates nothing else.** From the agent's Bash calls the internet was reachable, and
    the project, the home directory and `/tmp` were writable.
  - Per the env-vars docs it leaves `GITHUB_TOKEN` in place, which is one more reason the agent job
    holds no write token.
  - **What is known about it comes from one CLI version.** A consumer pins the CLI, and a bump of that pin
    repeats the scrub probes below.
- In CI mode the loop takes the key out of its own environment at the start and passes it only to the `claude`
  calls, so `git`, its hooks, `make` and `jq` start without it. Outside CI mode only validation runs without it.
  This keeps the key out of test output and logs. It is no boundary: a process running as the same user can
  still read it from the start environment of `ralph.sh` or from `claude` through `/proc`.
- Never trace a CI-mode run (`bash -x`, `set -x`). The trace prints the key.

**Probe results.** CLI 2.1.347 with a dummy key against a fake API on localhost, 2026-12-15. The runs show what
the CLI did with scripted tool calls, not how a model behaves.

| Case | Result | Where |
|---|---|---|
| Local settings file with an allow rule and an `env` value, `--bare` alone | both apply | Codespace |
| The same with `--restricted` | neither applies | hosted, Codespace |
| User settings with an allow rule, `--restricted` | not applied | hosted, Codespace |
| `--restricted` with `bypassPermissions` | refused, exit 1 | hosted, Codespace |
| File outside the project, `--restricted` | Read refused | hosted, Codespace |
| `--tools Read,Glob,Grep` with `--bare --restricted` | only Read is there, no Glob and no Grep | Codespace |
| The five deny rules against broad `Bash(git:*)` and `Bash(gh:*)` | all denied | hosted, Codespace |
| `git push` chained with `&&` or `;`, or in `$(...)`, broad allow | denied | hosted, Codespace |
| `git -C . push`, broad allow | **ran** | hosted, Codespace |
| `git -C . push`, only `git add:*` and `git commit:*` allowed | denied | hosted, Codespace |
| Off the list: `cat /etc/hostname`, `ls /`, `printenv HOME`, scrub off and on | denied | Codespace |
| Off the list: `git status`, scrub off | runs | Codespace |
| Off the list: `git status`, scrub on | not denied, but did not run: no user namespaces there | Codespace |
| Read tool on `/proc/self/environ`, scrub off and on | refused | Codespace |
| Turn limit and budget reached | exit 1, cost in the JSON | hosted, Codespace |
| Killed call | exit 124, no output | hosted, Codespace |
| Env scrub without a working sandbox | every Bash call fails | hosted, Codespace |
| Env scrub with `bubblewrap` and `socat` | key gone, Bash works, push denied | hosted |
| Whole loop in CI mode with the scrub: one story passed, with its commits | works | hosted |
| Run cost limit ends the loop | stopped at 0.36 of 0.3 USD | Codespace, before the scrub was added |
| Key in the agent's Bash, scrub on: own environment and `/proc/*/environ` | not found | hosted |
| Agent's Bash, scrub on: internet, and writes to the project, home and `/tmp` | **all work** | hosted |
| Key in the loop's `make validate`: own environment | not found | hosted |
| Key in the loop's `make validate`: `/proc/*/environ` | **readable** | hosted |

The hosted runs are 49550094606, 49550354526 and 49551131259 in this repository, on `ubuntu-latest`. Their
logs expire. The last one is the whole loop. It ended on its iteration count, at 0.90 of 2.5 USD, so the run
cost limit has stopped a run only locally and in the bats tests. The probes ran before the loop kept the key
out of its own environment and read the cost from the output stream. Those two changes have bats tests only.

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

- **`REQUESTS.md`.** CI does not inject it: `RALPH_REQUESTS_ENABLED=false` skips it, and CI mode always does. The
  PR job rejects any change to the file.
- **`LEARNINGS.md` and `ralph/docs/templates/`.** CI keeps both, because the loop is meant to update them.
  - The PR body puts their diffs first, labelled as text that later prompts will include. The
    reviewer then reads it as prompt text, not as notes.
  - Within one run, iteration N's learnings reach iteration N+1. The job boundary limits what that
    can do.
- **PR job allow-list,** judged on the paths in the subject.
  - Allowed: `ralph/scripts/`, `ralph/docs/templates/`, `docs/` (without `docs/plans/`), and
    `ralph/LEARNINGS.md`.
  - Always rejected, and a reject beats an allow:
    - By name, at any depth: a path is rejected if any of its components matches, without regard to case.
      - Any component that starts with a dot. That covers agent settings (`.claude`, `.mcp.json`), git and
        review files (`.github`, `.gitattributes`, which can hide a diff from the reviewer) and tool config.
        Tool config can be code: `docs/.markdownlint-cli2.cjs` runs when markdownlint-cli2 lints `docs/`
        (tested with v0.24.2), and a `.jsonc` there can load a custom rule file.
      - Agent instructions: `AGENTS.md`, `CLAUDE.md`, `CLAUDE.local.md`. A nested one, such as
        `docs/CLAUDE.md`, would instruct later dev sessions.
      - Build: `Makefile*`, `GNUmakefile*`, `package.json`, `package-lock.json`, `pyproject.toml`, `uv.lock`
        and `requirements*.txt`.
      - Names that tools can misread: a component that ends in a dot, which Windows drops, or starts with a
        dash, which a command can take for an option.
    - By path: `ralph/scripts/ci/`, so a run cannot change the checks that judge the next one, and
      `docs/plans/`.
    - Everything that is not on the list, such as `ralph/REQUESTS.md`, `src/` and `tests/`.
  - Not rejected: `conftest.py` and any other file a test run loads by itself. A TDD loop has to write
    tests, so this is accepted: those files run when someone, or this template's CI, runs the tests. Do not run
    them locally before the tier 3 review is recorded.

### 3.6 Key, spend and cost

- **The key.** Use a dedicated key in its own Console workspace, with a spend limit set there.
  - Keep it as an environment secret. An environment is not private to one workflow: a job in any workflow of
    the repository can name it. Its settings are the control:
    - Deployment branches: "Selected branches and tags" with the default branch as the only pattern. The
      rule is matched against the run's `GITHUB_REF`.
    - A required reviewer. The job cannot read the secret until the reviewer approves.
    - Admin bypass off. GitHub's default lets administrators bypass the rules.
    - Self-review stays allowed. The owner is the only reviewer and also dispatches, so "Prevent
      self-review" would block every run. The approval is then a deliberate second step by the same person,
      not a second pair of eyes. It is no control against a session that holds the owner's credential, which
      can presumably approve the deployment too (not tested).
  - With the reviewer removed (the unattended option below), the branch rule is the only setting left. Any
    workflow merged to the default branch could then read the key, so workflow changes need a tier 3 review.
- **Cost bounds** (vendor docs):
  - `--max-budget-usd` stops one run once estimated spend reaches the amount, and spend can overshoot it.
  - It is per invocation, so it does not bound a loop of many calls.
  - The hard bounds are the Console spend limit and the job's `timeout-minutes`.
- **A run-wide limit in the loop** (`lib/run_cost.sh`, CI mode only). `RALPH_COST_LIMIT` stays per call.
  - In CI mode, each call writes its result as `--output-format json`.
  - The loop adds `total_cost_usd` after each call and starts no new call at `RALPH_RUN_COST_LIMIT`. The docs
    call that figure a client-side estimate that can differ from the bill.
  - Worst case: the run limit, plus one per-call limit, plus that call's overshoot. A running call is not
    stopped.
  - A call that was killed leaves no result. The loop then counts the per-call limit as spent and stops.
  - The cost comes from the call's output stream. The log of the call is in a directory that the agent can
    write to, so the loop never reads it back.
  - The limit guards against runaway cost, not against hostile code. Validation runs agent-written code as the
    same user, outside the sandbox, and such code can interfere with the loop itself. The worst case above holds
    only without it.
  - Reaching the limit exits 0, because the stories done so far are valid output. The spend and the stop
    reason are in `run_cost.json`, which the consumer's JSON summary has to report. The agent can write to that
    file too, so the reported cost is a claim, not a measurement.
  - CI needs no human-readable stream, which is what blocked this in #90.
  - A reported cost of 0 counts as readable, so a model without a price would escape the limit. Five probes of CLI
    2.1.347 against a fake API, with known and unknown model names, did not show a cost of 0 with tokens used. The
    first real run still has to be compared with the Console (section 4).
  - After a stop at the per-call budget (`error_max_budget_usd`) the result's `usage` shows 0 tokens, while
    `modelUsage` has them. Seen in the same probes.
- **Two fixed parts of the run limit** (`ralph/scripts/ci/agent_job.sh`). The PRD call and the loop are separate
  steps, and each has its own limit: `RALPH_CI_PRD_COST_LIMIT` and `RALPH_CI_LOOP_COST_LIMIT`.
  - `prepare`, `prd` and `loop` refuse to start unless both are positive and add up to no more than
    `RALPH_RUN_COST_LIMIT`. What the PRD call leaves over is not passed on.
  - Every `claude` call falls under one of the two. The plan step between them makes no `claude` call.
  - If the PRD call fails, gives no text or reports no readable cost, the loop does not start.
  - Worst case for the whole run: the PRD limit plus that one call's overshoot, plus the loop limit, one per-call
    limit and that call's overshoot. So the total can pass `RALPH_RUN_COST_LIMIT`. The spend limit of the key
    stays the hard bound.
  - Setting the job's `timeout-minutes` is part of the limit: `ralph.sh` has no timeout per story.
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
  - `parallel_ralph.sh` and the Makefile's slash-skill targets refuse to run in CI mode, so none of those
    calls is reached.
- Unpinned installs, and anything from `vibe.sh`.

## 4. Changes, after review

**This template**, built 2026-12-15, each with bats tests:

1. A CI mode in `lib/common.sh` that adds the 3.3 flags to every `claude -p` call in `ralph.sh`. The other
   entry points refuse to run in it.
2. Validation runs without `ANTHROPIC_API_KEY` in its environment.
3. A switch that skips the `REQUESTS.md` injection.
4. A run-wide cost limit from JSON results.
5. The env scrub in CI mode, with a check at the start that its sandbox works.
6. In CI mode only the `claude` calls get the key in their environment.
7. The two scripts of the PR job in `ralph/scripts/ci/`. Their tests use hand-made patches, also for the apply
   steps of the PR text. Outside those tests only `check_candidate.sh` has run on a hosted runner (item 8).
8. The steps of the agent job in `ralph/scripts/ci/agent_job.sh`: `prepare`, `prd`, `plan`, `loop` and `pack`.
   - The scripts run from the pinned checkout. The agent works on a second checkout of the same commit.
   - Only `prd` and `loop` get the key. The other three refuse to run with it.
   - `prepare` runs `make validate` once on the untouched subject, with the loop's timeout, and refuses a base that
     fails it. No story could pass there, and the calls would still cost money.
   - One loop per job. After it, `prd`, `plan` and `loop` refuse to run with the same state folder, because they would
     run files that the agent left in the subject, some of them next to the key. They also refuse any
     folder but the one that `prepare` made and validated. This guards against a workflow mistake. It does
     not stop agent code, which can write that folder.
   - So a job can't resume or retry a loop that stopped, whatever the reason. That takes a new job.
   - `pack` takes only a full commit ID as the base, because agent code can write the file that holds it.
   - `pack` runs after agent-made code has run, so its output is untrusted. The PR job decides.
   - The artifact holds committed work only. That includes commits of a story that failed; the PR text shows each
     story's status.
   - Tested with bats, and on 2026-12-16 in one dry run on a hosted runner, from `prepare` to
     `check_candidate.sh`: the real CLI in the real sandbox, against a fake API with a dummy key (results under
     "Before the first real run"). Not tested: the real API, and the two steps of the PR job that write the PR text
     and make the signed commit.
9. `Makefile.ralph`, the `validate` recipe for work on this template itself. It covers the shell scripts and their
   bats suites, not the Python tests.

**Each consumer:**

- The preconditions for PR-triggered workflows in 3.1, before the weekly workflow is turned on.
- The two-job workflow and the rewritten prompts.
- Steps in the agent job that install `bubblewrap`, `socat` and `bats`, all before `prepare`. CI mode does not start
  without the first two. `prepare` runs `make validate`, which fails without `bats` or `shellcheck`. GitHub's
  Ubuntu 24.04 image (20261129.29.1, its software list read 2026-12-15) has `shellcheck` and none of the other three.
  Ubuntu 26.04 (20261129.15.1), which `ubuntu-latest` was in the dry run, already had `bubblewrap`: the install
  step unpacked only `socat`. Keep both in that step, because an image can drop a package.
- `timeout-minutes` with room for one more validation, the one in `prepare`.
- The public inputs inside the folder that the PRD call may read. That call has only the Read tool, and
  `--restricted` confines it to its working folder.
- Three settings, beside the ones that `agent_job.sh` insists on:
  - `BASH_DEFAULT_TIMEOUT_MS` above the time that `make validate` takes. The default is 120000 (2 minutes), and in bare
    mode a command that reaches its timeout is stopped (Claude Code's env-vars and tools reference, read 2026-12-15).
    Validation of this template took 106 to 150 seconds in a Codespace.
  - `RALPH_VALIDATION_TIMEOUT`, in seconds, for the loop's own validation and the one in `prepare`. The default is 300,
    which a slower runner could pass.
  - `RALPH_INSTRUCTION`, to keep the stories inside the PR job's allow-list (3.5). Without it a story may write to
    `src/` or `tests/`, and the PR job then rejects the whole patch.
- The state folder, the subject and the output folder outside the consumer's checkout. The state folder is never
  uploaded: it holds the raw logs. It must start empty, or `pack` can report an old loop's numbers.
- Nothing after `loop` in the agent job is trusted (section 5). So no step after it gets a secret, the job has no
  outputs, and no output of `loop` or `pack` goes into `${{ }}`.
- Dependabot `gitsubmodule` updates.
- A submodule bump to a commit that has the changes above.
- A pinned CLI version. A bump repeats the scrub probes (3.3).

**Before the first real run:**

1. Done on 2026-12-16: one run of all five steps on a hosted runner with the real `bubblewrap` (0.11.1) and `socat`,
   CLI 2.1.347, a dummy key and a fake API (`.github/workflows/agent-dry-run.yaml`,
   [run 49745219656](https://github.com/qte77/ralph-loop-cc-tdd-wt-vibe-kanban-template/actions/runs/49745219656);
   its log expires). The API sends scripted tool calls, so the run does not show how a model behaves. It showed:
   - The Read tool of the PRD call read a file in its folder. It refused a file outside that folder, and also a
     symlink planted in the folder that points to it.
   - A test that searches `/proc/*/environ` for the key did not find it in the agent's Bash. The same test found it
     in the loop's own validation, which runs outside the sandbox (section 5).
   - The key was in no request body, and not in the output of the two `claude` steps, the state folder or the
     artifact.
   - The story passed, and `check_candidate.sh` accepted the patch with its two files.
2. Open: one run that the owner dispatches, with one or two iterations and a low spend limit on the key. Compare the
   cost that it reports with the Console before any further run.

**Owner actions** (outside the repos):

- A dedicated Console workspace and key with a spend limit.
- The environment with the secret and the settings in 3.6.
- "Allow GitHub Actions to create and approve pull requests" in `learnings-ralphy`, where it is off. It also
  lets a workflow token approve PRs (3.1).
- The schedule decision.
- An App only if the signing test fails with `GITHUB_TOKEN`, installed as 3.1 says. The PR's runs then start
  at once.

## 5. Residual risk for the owner to accept

- **Code the agent writes can read the key and send it anywhere.**
  - The env scrub (3.3) closes the direct way, through the agent's Bash calls. The loop's `make validate` stays
    open: it runs agent-written tests as the same user, outside the sandbox. From there the key is readable
    through `/proc`. The sandbox does not keep the agent's Bash inside the project either: in the dry run
    (section 4) a test in it wrote to a file in the runner's temp folder.
  - **Git hooks are a second route.** Validation can write `.git/hooks`, and the loop's own `git commit` then
    runs that hook outside the sandbox. The hook no longer gets the key in its environment, but `/proc` is open
    to it too.
  - **The scaffold adapter is a third.** The loop sources `.scaffolds/<name>.sh` from the checkout into its own
    shell, which holds the key. The folder is ignored by git, and the agent can write it.
  - **The runner's command channels are a fourth, into later steps of the same job.** Code in the loop runs as the
    runner's user. Through the file behind `GITHUB_ENV` it can set variables for later steps, through `GITHUB_PATH` it
    can put its own programs first, and it can write to the step summary. Commands printed to the log, such as
    `::error::` or `::add-mask::`, are processed too
    ([workflow commands](https://docs.github.com/en/actions/reference/workflows-and-actions/workflow-commands), read
    2026-12-15). GitHub blocks overwriting `GITHUB_*` and `RUNNER_*` variables and setting `NODE_OPTIONS`. The page does
    not say whether `GITHUB_PATH` also covers `run:` steps, so assume that it does. The PR job is a new machine, and
    none of this reaches it.
  - **Not done, and not tested:** running validation under `bwrap` with its own PID namespace, which should hide
    the other processes from it. It would not close the hook route.
  - Hosted runners have open egress.
  - The spend limit and the dedicated workspace bound the damage. Rotate the key after any run that
    looks wrong.
  - Restricting egress needs a self-hosted runner or an egress-control action. That is not part of
    this design.
- **The artifact and the logs can carry the key out too.** Both repositories are public, so assume anyone can
  read them. Log redaction looks for exact matches, so a hostile run can write the key encoded. Short
  retention only narrows the window.
- **Public inputs can carry prompt injection.** The PR job's allow-list and the human tier 3 review of
  every PR bound it.
- **Signing rests on the S4o path,** which is unproven until 2026-12-16.

## 6. Sources

- **Code:** this template at `113a921`. Both consumers' workflow, prompt and `config/compound.env` on
  `main`. paperverse `.github/workflows/sync-real-feed.yml` on `main`. The cc-meta `SKILL.md` files in
  `qte77/claude-code-plugins`.
- **Claude Code docs** (code.claude.com, read 2026-12-14 and 2026-12-15): `cli-reference`, `env-vars`,
  `headless`, `permissions`, `permission-modes`, `sandbox-setup`, `debug-your-config`,
  `agent-sdk/claude-code-features`. Plus `claude --help` for 2.1.347.
- **Probes:** the runs listed in 3.3.
- **GitHub docs** (docs.github.com, read 2026-12-15): dependency caching, `GITHUB_TOKEN`, deployments and
  environments, secure use, storing artifacts, repository Actions settings, GitHub App permissions, and the
  GraphQL `createCommitOnBranch` and `FileChanges` entries.
- **Not verified here:**
  - that a push, a branch update or a run approval with a user credential ends the delay as the one observed
    reopen did, and that such a credential can approve a waiting environment deployment (3.1, 3.6);
  - whether a `createCommitOnBranch` commit made with `GITHUB_TOKEN` is signed (3.1, the S4o path);
  - whether GitHub refuses a workflow edit from an App without the "Workflows" permission (3.1);
  - who can read artifacts and logs of a public repository. The docs page only says read access is needed
    (section 5);
  - Console workspace spend limits (3.6).
