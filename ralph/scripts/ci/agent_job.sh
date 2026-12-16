#!/usr/bin/env bash
# The agent job of an unattended run on this template: one subcommand per workflow step.
# docs/research/agentic-ci-hardening.md, sections 3.2 to 3.6.
#
#   agent_job.sh prepare SUBJECT                     clone this checkout's commit to SUBJECT and validate it
#   agent_job.sh prd SUBJECT READ_DIR PROMPT_FILE    claude writes docs/PRD.md          (needs the key)
#   agent_job.sh plan SUBJECT                        turn the PRD into prd.json
#   agent_job.sh loop SUBJECT ITERATIONS             run ralph.sh in SUBJECT            (needs the key)
#   agent_job.sh pack SUBJECT OUT_DIR                write candidate.patch and summary.json
#
# One loop per job: after it, prd, plan and loop refuse to run with the same state folder. They also refuse any
# SUBJECT but the one that prepare made. This guards against a workflow mistake, not against the agent, whose
# code can write that folder. The state folder must start empty, or pack can report an old loop's numbers.
#
# The scripts run from this checkout, the agent works on SUBJECT, a second one. READ_DIR is all that the PRD
# call can read; it has no tool to list files, so the list is added to its prompt.
#
# Environment: RALPH_CI_STATE_DIR (a folder for logs and costs), the settings that CI mode needs
# (lib/common.sh), and RALPH_RUN_COST_LIMIT split into two fixed parts, RALPH_CI_PRD_COST_LIMIT and
# RALPH_CI_LOOP_COST_LIMIT. What one part does not use is not passed on.
#
# Nothing here judges the agent's work. pack runs after agent-made code has run as the same user, so its
# output is untrusted; check_candidate.sh decides in the PR job. Never trace these steps (bash -x): a trace
# shows the key.
set -euo pipefail

RUNNER="$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)"
# shellcheck source=ralph/scripts/lib/common.sh
source "$RUNNER/ralph/scripts/lib/common.sh"
export RALPH_CI_MODE=true

die() { log_error "$1"; exit 1; }
usage() { sed -n '/^#   agent_job/s/^#   //p' "${BASH_SOURCE[0]}" >&2; exit 2; }

# The key belongs to the two steps that call claude
refuse_key() {
  [ -z "${ANTHROPIC_API_KEY:-}${RALPH_CI_API_KEY:-}" ] || die "$step runs without the API key: remove it from this step"
}

# Before the first call and again in each step that calls claude: the CI settings, and two fixed limits
# that fit into the run limit
check_settings() {
  local name
  ralph_ci_check || die "$step: the CI settings are not complete"
  for name in RALPH_CI_PRD_COST_LIMIT RALPH_CI_LOOP_COST_LIMIT; do
    is_positive_amount "${!name:-}" || die "$step needs $name, a positive USD amount (got: '${!name:-}')"
  done
  # Reason: the small tolerance is for sums such as 0.1 + 0.2, which floating point puts above 0.3
  jq -ne --arg p "$RALPH_CI_PRD_COST_LIMIT" --arg l "$RALPH_CI_LOOP_COST_LIMIT" --arg r "$RALPH_RUN_COST_LIMIT" \
    '($p | tonumber) + ($l | tonumber) <= ($r | tonumber) + 1e-9' > /dev/null ||
    die "RALPH_CI_PRD_COST_LIMIT plus RALPH_CI_LOOP_COST_LIMIT is more than RALPH_RUN_COST_LIMIT"
}

# prd, plan and loop need a subject that passed prepare and in which no loop has run. The loop runs agent-made
# code, and a later step would run files that this code left behind, some of them next to the key.
check_state() {
  [ ! -e "$state/loop_started" ] || die "$step: a loop has run with this state folder; start again in a new job"
  [ -s "$state/base" ] || die "$step: there is no prepared subject"
  [ "$(cat "$state/subject")" = "$subject" ] || die "$step: $subject is not the folder that prepare made"
}

prepare() {
  local rc=0
  refuse_key
  check_settings
  [ ! -e "$subject" ] || die "prepare: $subject exists"
  rm -f "$state/base" "$state/ready"
  git clone -q --no-local "$RUNNER" "$subject"
  git -C "$subject" switch -q -C ralph/ci-run "$(git -C "$RUNNER" rev-parse HEAD)"
  git -C "$subject" remote remove origin
  git -C "$subject" config user.name ralph-ci
  git -C "$subject" config user.email ralph-ci@example.invalid
  git -C "$subject" config commit.gpgsign false
  echo ralph > "$subject/.scaffold" # ignored by git; selects Makefile.ralph for make validate

  # Reason: on a base that fails its own validation no story can pass, and the calls would still cost money
  # shellcheck source=ralph/scripts/lib/config.sh
  source "$RUNNER/ralph/scripts/lib/config.sh"
  timeout "${VALIDATION_TIMEOUT:-$RALPH_VALIDATION_TIMEOUT}" make -C "$subject" validate > "$state/validate.log" 2>&1 || rc=$?
  if [ "$rc" -ne 0 ]; then
    tail -n 40 "$state/validate.log" >&2
    die "prepare: make validate fails on the untouched subject (exit code $rc, 124 is a timeout), see $state/validate.log"
  fi
  printf '%s\n' "$subject" > "$state/subject"
  git -C "$subject" rev-parse HEAD > "$state/base"
}

# One call, capped at the PRD limit. The script writes the file, so the call needs no tool but Read.
prd() {
  local read_dir=$1 prompt=$2 output="$state/prd/output.json" text
  local -a args
  check_state
  rm -rf "$state/ready" "$state/prd"
  rm -f "$subject/docs/PRD.md"
  check_settings
  export RALPH_TMP_DIR="$state/prd" RALPH_COST_LIMIT="$RALPH_CI_PRD_COST_LIMIT" RALPH_RUN_COST_LIMIT="$RALPH_CI_PRD_COST_LIMIT"
  export RALPH_CI_TOOLS=Read RALPH_CI_ALLOWED_TOOLS=Read
  # shellcheck source=ralph/scripts/lib/config.sh
  source "$RUNNER/ralph/scripts/lib/config.sh"
  # shellcheck source=ralph/scripts/lib/run_cost.sh
  source "$RUNNER/ralph/scripts/lib/run_cost.sh"
  run_cost_init

  {
    cat "$prompt"
    printf '\nThe files you can read, relative to the working folder:\n\n'
    (cd "$read_dir" && find . -name .git -prune -o -type f -printf '%P\n' | LC_ALL=C sort)
  } > "$state/prd/prompt.md"
  claude_ci_flags
  read -ra args <<< "$(claude_permission_flags) $(claude_budget_flags)"
  cd "$read_dir"
  run_cost_call "$state/prd/call.log" claude -p --model "${RALPH_MODEL:-$RALPH_DEFAULT_MODEL}" "${args[@]}" "${CLAUDE_CI_FLAGS[@]}" \
    < "$state/prd/prompt.md" > "$output" || die "prd: the claude call failed, see $state/prd/call.log"
  [ -z "$RUN_COST_STOP_REASON" ] || die "prd: $RUN_COST_STOP_REASON"
  text=$(jq -nRre '[inputs | fromjson? | objects | select(.type == "result")]
    | if length == 1 and .[0].subtype == "success" and .[0].is_error == false then .[0].result else empty end
    | strings | select(test("\\S"))' "$output") || die "prd: the call gave no PRD text"
  mkdir -p "$subject/docs"
  printf '%s\n' "$text" > "$subject/docs/PRD.md"
}

plan() {
  refuse_key
  check_state
  rm -f "$state/ready"
  [ -f "$subject/docs/PRD.md" ] || die "plan: there is no PRD"
  # Reason: the generator merges with an existing prd.json, and the tracked one is from an old sprint
  rm -f "$subject/ralph/docs/prd.json"
  printf '# Ralph Loop Progress\n\n' > "$subject/ralph/docs/progress.txt"
  # Reason: the generator writes to the project it lies in, so this one script runs from the subject. That is
  # safe only before the loop: until then nothing but the PRD has been written there.
  python3 "$subject/ralph/scripts/generate_prd_json.py" docs/PRD.md
  jq -e '.stories | length > 0' "$subject/ralph/docs/prd.json" > /dev/null || die "plan: the PRD has no stories"
  : > "$state/ready"
}

loop() {
  local iterations=$1 rc=0
  check_state
  check_settings
  [ -f "$state/ready" ] || die "loop: there is no plan from a PRD call of this run"
  cd "$subject"
  : > "$state/loop_started"
  ANTHROPIC_API_KEY="${RALPH_CI_API_KEY:-}" RALPH_RUN_COST_LIMIT="$RALPH_CI_LOOP_COST_LIMIT" \
    RALPH_TMP_DIR="$state/loop" RALPH_LOG_DIR="$state/logs" \
    bash "$RUNNER/ralph/scripts/ralph.sh" "$iterations" || rc=$?
  echo "$rc" > "$state/loop_exit"
  return "$rc"
}

# Committed work only: what a story left uncommitted has not passed validation. State files stay out.
pack() {
  local out=$1 base stories cost f LC_ALL=C # in some locales [a-f] matches upper case too
  local -a costs=()
  refuse_key
  # Reason: agent-made code can write this file, and git would take a line such as --output=FILE as an option
  base=$(cat "$state/base")
  [[ $base =~ ^([0-9a-f]{40}|[0-9a-f]{64})$ ]] || die "pack: the base is not a full commit ID"
  mkdir "$out" || die "pack: $out exists or cannot be made"
  git -C "$subject" -c core.hooksPath=/dev/null -c core.fsmonitor=false diff --binary --full-index --no-renames \
    --no-ext-diff --no-textconv --no-color --src-prefix=a/ --dst-prefix=b/ --end-of-options "$base" HEAD -- . \
    ':(exclude)docs/PRD.md' ':(exclude)ralph/docs/prd.json' ':(exclude)ralph/docs/progress.txt' > "$out/candidate.patch"

  # The stories of this run's plan, or none. Unreadable values become null, which the PR text shows as unknown.
  stories='[]'
  if [ -f "$state/ready" ]; then
    stories=$(jq -c '[.stories[:50][] | {id: .id[:40], status: .status[:20], title: .title[:200]}]' "$subject/ralph/docs/prd.json") || stories='[]'
  fi
  for f in "$state/prd/run_cost.json" "$state/loop/run_cost.json"; do [ ! -f "$f" ] || costs+=("$f"); done
  cost=$(cat /dev/null ${costs[@]+"${costs[@]}"} | jq -sc --arg limit "${RALPH_RUN_COST_LIMIT:-}" '{spent_usd: (map(.spent_usd) | add // 0), limit_usd: ($limit | tonumber? // null),
      calls: (map(.calls) | add // 0), stop_reason: (map(.stop_reason) | last)}') ||
    cost='{"spent_usd":null,"limit_usd":null,"calls":null,"stop_reason":null}'
  jq -n --arg rc "$(cat "$state/loop_exit" 2> /dev/null)" --argjson cost "$cost" --argjson stories "$stories" \
    '{loop_exit: ($rc | tonumber? // null), cost: $cost, stories: $stories}' > "$out/summary.json"
}

# =================================================

# First of all: no program below starts with the key in its environment
step="${1:-}"
case "$step" in prd | loop) ralph_ci_hold_key ;; esac

case "$step $#" in
  "prepare 2" | "plan 2" | "prd 4" | "pack 3") ;;
  "loop 3") [[ $3 =~ ^[1-9][0-9]*$ ]] || usage ;;
  *) usage ;;
esac
[ -n "${RALPH_CI_STATE_DIR:-}" ] || die "$step needs RALPH_CI_STATE_DIR"
mkdir -p "$RALPH_CI_STATE_DIR"
state=$(cd "$RALPH_CI_STATE_DIR" && pwd)
subject=$(realpath -m "$2")
shift 2
"$step" "$@"
