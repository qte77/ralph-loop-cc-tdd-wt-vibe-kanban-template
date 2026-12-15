#!/bin/bash
# Ralph Loop - cost limit for a whole ralph.sh run (CI mode only)
#
# Each claude call reports total_cost_usd in its JSON result. The sum is kept
# here and in $RALPH_TMP_DIR/run_cost.json; ralph.sh starts no new call once
# it reaches RALPH_RUN_COST_LIMIT. A call that is already running is not
# interrupted, so a run can cost up to the limit plus one call's
# RALPH_COST_LIMIT (plus the little that claude itself overshoots).
#
# Outside CI mode every function does nothing: calls then print text, not
# JSON, and ralph_ci_check refuses a RALPH_RUN_COST_LIMIT.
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

# Add the cost of the call whose complete output is in file $1.
# Reason: a call that was killed or printed no usable result may have cost
# anything up to its cap. It counts as the cap and stops the run.
run_cost_add() {
  ralph_ci_mode || return 0
  local cost
  cost=$(jq -nRr '[inputs | fromjson? | objects | select(.type == "result") | .total_cost_usd]
    | if length == 1 and (.[0] | type) == "number" and .[0] >= 0 then .[0] else empty end' \
    "$1" 2>/dev/null) || cost=""
  if [ -z "$cost" ]; then
    log_error "No readable cost in $1: counting the per-call cap ($RALPH_COST_LIMIT USD) and stopping the run"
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
