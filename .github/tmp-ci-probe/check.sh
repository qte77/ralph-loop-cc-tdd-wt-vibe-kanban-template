#!/usr/bin/env bash
# Does ralph_ci_check accept this runner?
set -uo pipefail
export RALPH_CI_MODE=true RALPH_CI_TOOLS=Bash RALPH_CI_ALLOWED_TOOLS=Read RALPH_CI_MAX_TURNS=1 \
  RALPH_COST_LIMIT=1 RALPH_RUN_COST_LIMIT=1
source ralph/scripts/lib/common.sh
source ralph/scripts/lib/run_cost.sh
if ralph_ci_check; then echo "check: accepted"; else echo "check: refused"; fi
