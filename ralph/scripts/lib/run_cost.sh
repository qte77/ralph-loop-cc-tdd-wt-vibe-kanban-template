#!/bin/bash
# Ralph Loop - cost limit for a whole ralph.sh run (CI mode only)
#
# Each claude call reports total_cost_usd in its JSON result. The sum is kept
# here and in $RALPH_TMP_DIR/run_cost.json; ralph.sh starts no new call once
# it reaches RALPH_RUN_COST_LIMIT. A call that is already running is not
# interrupted, so a run can cost up to the limit plus one call's
# RALPH_COST_LIMIT (plus the little that claude itself overshoots).
#
# The limit guards against runaway cost, not against hostile code: validation
# runs agent-written code as the same user, outside the sandbox. The hard bound
# is the spend limit of the API key.
#
# Outside CI mode nothing is counted: calls then print text, not JSON, and
# ralph_ci_check refuses a RALPH_RUN_COST_LIMIT.
# Requires common.sh.

# Start counting. Call once, after ralph_ci_check.
run_cost_init() {
  ralph_ci_mode || return 0
  RUN_COST_SPENT=0
  RUN_COST_CALLS=0
  RUN_COST_STOP_REASON=""
  mkdir -p "$RALPH_TMP_DIR"
  _run_cost_save
}

# Run the claude call "$2 ..." with its output on stdout and in the log $1, and
# return its exit code (needs pipefail). In CI mode, add its cost and give it the
# key that ralph_ci_hold_key took out of the environment.
# Reason: the cost comes from the call's own output stream. The log is in a
# directory that the agent can write to, so it is never read back.
# Reason: opening a planted named pipe would hang until the job's timeout, and a link would send the
# output elsewhere. The check leaves a gap between two commands; the job's timeout covers that.
run_cost_call() {
  local log="$1" output rc=0
  shift
  if ! ralph_ci_mode; then
    "$@" 2>&1 | tee "$log"
    return
  fi
  if [ "$log" != /dev/null ] && { [ -L "$log" ] || { [ -e "$log" ] && [ ! -f "$log" ]; }; }; then
    log_error "Not a regular file: $log. No call started, stopping the run"
    RUN_COST_STOP_REASON="unsafe log path"
    _run_cost_save
    return 1
  fi
  output=$(
    {
      [ -z "${RALPH_CI_API_KEY:-}" ] || export ANTHROPIC_API_KEY="$RALPH_CI_API_KEY"
      "$@"
    } 2>&1 | tee "$log"
  ) || rc=$?
  printf '%s\n' "$output"
  run_cost_add "$output"
  return "$rc"
}

# Add the cost of the call whose complete output is $1.
# Reason: a call that was killed or printed no usable result may have cost
# anything up to its cap. It counts as the cap and stops the run.
run_cost_add() {
  ralph_ci_mode || return 0
  local cost
  cost=$(printf '%s\n' "$1" | jq -nRr '[inputs | fromjson? | objects | select(.type == "result") | .total_cost_usd]
    | if length == 1 and (.[0] | type) == "number" and .[0] >= 0 then .[0] else empty end' \
    2>/dev/null) || cost=""
  if [ -z "$cost" ]; then
    log_error "No readable cost in the output of the call: counting the per-call cap ($RALPH_COST_LIMIT USD) and stopping the run"
    cost="$RALPH_COST_LIMIT"
    RUN_COST_STOP_REASON="unreadable cost"
  fi
  RUN_COST_SPENT=$(jq -nr --arg a "$RUN_COST_SPENT" --arg b "$cost" '($a | tonumber) + ($b | tonumber)')
  RUN_COST_CALLS=$((RUN_COST_CALLS + 1))
  _run_cost_save
  log_info "Run cost so far: $RUN_COST_SPENT of $RALPH_RUN_COST_LIMIT USD ($RUN_COST_CALLS calls)"
}

# True when no further claude call may start. Anything but a clear "below the
# limit" counts as true.
run_cost_exhausted() {
  ralph_ci_mode || return 1
  if [ -z "$RUN_COST_STOP_REASON" ]; then
    if jq -ne --arg a "$RUN_COST_SPENT" --arg b "$RALPH_RUN_COST_LIMIT" \
      '($a | tonumber) < ($b | tonumber)' > /dev/null 2>&1; then
      return 1
    fi
    RUN_COST_STOP_REASON="limit reached"
    _run_cost_save
  fi
  log_warn "Run stopped: $RUN_COST_STOP_REASON ($RUN_COST_SPENT of $RALPH_RUN_COST_LIMIT USD)"
}

_run_cost_save() {
  jq -n --arg spent "$RUN_COST_SPENT" --arg limit "$RALPH_RUN_COST_LIMIT" \
    --arg calls "$RUN_COST_CALLS" --arg reason "$RUN_COST_STOP_REASON" \
    '{spent_usd: ($spent | tonumber), limit_usd: ($limit | tonumber), calls: ($calls | tonumber),
      stop_reason: (if $reason == "" then null else $reason end)}' \
    > "$RALPH_TMP_DIR/run_cost.json"
}
