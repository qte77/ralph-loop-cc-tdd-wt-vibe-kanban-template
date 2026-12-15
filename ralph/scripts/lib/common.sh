#!/bin/bash
#
# Ralph Loop - Shared utilities library
#
# Provides ANSI colors, UTC timestamps, elapsed time formatting,
# logging with timestamps, CC-prefixed variants, and command checking.
#
# Source this file in Ralph scripts:
#   SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
#   source "$SCRIPT_DIR/lib/common.sh"

# =================================================
# ANSI Color Codes
# =================================================
RED='\033[0;31m'
GREEN='\033[0;32m'
BLUE='\033[0;34m'
YELLOW='\033[1;33m'
MAGENTA='\033[0;35m'
NC='\033[0m' # No Color

# =================================================
# Utility Functions
# =================================================

# Returns current UTC timestamp in ISO 8601 format
_ts() {
  date -u '+%Y-%m-%dT%H:%M:%SZ'
}

# Convert seconds to human-readable "Xm Ys" format
# Usage: fmt_elapsed 125  # => "2m 5s"
fmt_elapsed() {
  local total_seconds="${1:-0}"
  local minutes=$((total_seconds / 60))
  local seconds=$((total_seconds % 60))
  if [ "$minutes" -gt 0 ]; then
    echo "${minutes}m ${seconds}s"
  else
    echo "${seconds}s"
  fi
}

# =================================================
# Standard Logging Functions
# All output goes to stderr with timestamps
# =================================================

log_info() {
  echo -e "${GREEN}[INFO]${NC} $(_ts) $1" >&2
}

log_warn() {
  echo -e "${YELLOW}[WARN]${NC} $(_ts) $1" >&2
}

log_error() {
  echo -e "${RED}[ERROR]${NC} $(_ts) $1" >&2
}

log_success() {
  echo -e "${GREEN}[SUCCESS]${NC} $(_ts) $1" >&2
}

# =================================================
# CC-Prefixed Logging (Claude Code agent output)
# Used when relaying agent log lines to avoid
# double-prefixing with standard log levels
# =================================================

log_cc() {
  echo -e "${MAGENTA}[CC]${NC} $(_ts) $1" >&2
}

log_cc_warn() {
  echo -e "${MAGENTA}[CC]${NC} ${YELLOW}[WARN]${NC} $(_ts) $1" >&2
}

log_cc_error() {
  echo -e "${MAGENTA}[CC]${NC} ${RED}[ERROR]${NC} $(_ts) $1" >&2
}

log_cc_success() {
  echo -e "${MAGENTA}[CC]${NC} ${GREEN}[SUCCESS]${NC} $(_ts) $1" >&2
}

# =================================================
# Claude CLI Shared Flags
# =================================================

# Build the permission flags for every `claude -p` call: --permission-mode
# (RALPH_PERMISSION_MODE, default "auto") plus --permission-prompts none,
# so anything that would otherwise prompt is denied automatically instead
# of hanging the unattended loop. Deny rules in .claude/settings.json still
# apply in every permission mode and are the backstop for actions the loop
# must never take; this flag alone is not a security boundary. CI mode uses
# dontAsk whatever RALPH_PERMISSION_MODE says, and passes the deny rules
# itself (claude_ci_flags), because --restricted ignores the settings file.
claude_permission_flags() {
  local mode="${RALPH_PERMISSION_MODE:-auto}"
  if ralph_ci_mode; then
    mode="dontAsk"
  fi
  echo "--permission-mode $mode --permission-prompts none"
}

# =================================================
# CI Mode (docs/research/agentic-ci-hardening.md, 3.3)
# =================================================

# The deny rules of .claude/settings.json, comma-separated for
# --disallowedTools. test_ci_mode.bats keeps the two lists equal.
RALPH_CI_DENY_RULES='Bash(git push:*),Bash(gh pr merge:*),Bash(git reset --hard:*),Bash(git rebase:*),Bash(git commit --amend:*)'

# True when RALPH_CI_MODE holds anything but nothing or "false", so a typo
# such as "True" or "1" turns the stricter mode on, never off.
ralph_ci_mode() {
  [ -n "${RALPH_CI_MODE:-}" ] && [ "$RALPH_CI_MODE" != "false" ]
}

# Fill the CLAUDE_CI_FLAGS array with the extra flags for a `claude -p` call
# in CI mode; empty outside it. The permission mode and the budget come from
# claude_permission_flags and claude_budget_flags.
# Reason: an array, because the allow-list holds rules with spaces and must
# reach claude as one argument.
# shellcheck disable=SC2034  # CLAUDE_CI_FLAGS is read by the callers in ralph.sh
claude_ci_flags() {
  CLAUDE_CI_FLAGS=()
  if ralph_ci_mode; then
    CLAUDE_CI_FLAGS=(
      --bare --restricted
      --tools "$RALPH_CI_TOOLS"
      --allowedTools "$RALPH_CI_ALLOWED_TOOLS"
      --disallowedTools "$RALPH_CI_DENY_RULES"
      --max-turns "$RALPH_CI_MAX_TURNS"
      --output-format json
    )
  fi
}

# True for a plain positive decimal such as 2 or 0.50
is_positive_amount() {
  [[ "$1" =~ ^[0-9]+(\.[0-9]+)?$ && "$1" =~ [1-9] ]]
}

# True when the programs of Claude Code's Linux sandbox are there and bwrap can
# make the namespaces. An approximation: claude itself decides at its first call.
_ralph_ci_sandbox_works() {
  command -v socat &>/dev/null &&
    bwrap --ro-bind / / --unshare-user --unshare-pid --unshare-net --proc /proc --dev /dev true &>/dev/null
}

# In CI mode, report every missing or invalid setting and return 1. There are
# no defaults: a CI run states its tools and limits or does not start.
# Also turns on CLAUDE_CODE_SUBPROCESS_ENV_SCRUB, which keeps the API key out of
# the agent's Bash calls, so call this in the shell that starts claude. The scrub
# runs Bash in a sandbox; where that cannot start, claude denies every Bash call
# and the loop would only spend money, so the run is refused.
# Outside CI mode, refuse a run cost limit, which would have no effect.
ralph_ci_check() {
  if ! ralph_ci_mode; then
    [ -z "${RALPH_RUN_COST_LIMIT:-}" ] && return 0
    log_error "RALPH_RUN_COST_LIMIT only works with RALPH_CI_MODE"
    return 1
  fi

  local failed=0 name
  for name in RALPH_CI_TOOLS RALPH_CI_ALLOWED_TOOLS; do
    if [ -z "${!name:-}" ]; then
      log_error "RALPH_CI_MODE needs $name (comma-separated)"
      failed=1
    fi
  done
  if [[ ! "${RALPH_CI_MAX_TURNS:-}" =~ ^[1-9][0-9]*$ ]]; then
    log_error "RALPH_CI_MODE needs RALPH_CI_MAX_TURNS, a positive whole number (got: '${RALPH_CI_MAX_TURNS:-}')"
    failed=1
  fi
  if ! is_positive_amount "${RALPH_COST_LIMIT:-}"; then
    log_error "RALPH_CI_MODE needs RALPH_COST_LIMIT, a positive USD amount per call (got: '${RALPH_COST_LIMIT:-}')"
    failed=1
  fi
  if ! is_positive_amount "${RALPH_RUN_COST_LIMIT:-}"; then
    log_error "RALPH_CI_MODE needs RALPH_RUN_COST_LIMIT, a positive USD amount per run (got: '${RALPH_RUN_COST_LIMIT:-}')"
    failed=1
  fi
  if [ "${COMPOUND_WRITEBACK_ENABLED:-false}" != "false" ]; then
    log_error "RALPH_CI_MODE does not allow COMPOUND_WRITEBACK_ENABLED"
    failed=1
  fi
  if ! _ralph_ci_sandbox_works; then
    log_error "RALPH_CI_MODE needs a working Claude Code sandbox: install bubblewrap and socat, on a system where bwrap may create user namespaces"
    failed=1
  fi
  export CLAUDE_CODE_SUBPROCESS_ENV_SCRUB=1
  return "$failed"
}

# In CI mode, move ANTHROPIC_API_KEY out of the environment into a shell variable
# that is not exported. run_cost_call passes it to claude; git, its hooks, jq and
# make start without it. No boundary: /proc/<pid>/environ of this shell still
# shows the key to every process of the same user.
# shellcheck disable=SC2034  # RALPH_CI_API_KEY is read by run_cost_call
ralph_ci_hold_key() {
  ralph_ci_mode || return 0
  unset RALPH_CI_API_KEY
  RALPH_CI_API_KEY="${ANTHROPIC_API_KEY:-}"
  unset ANTHROPIC_API_KEY
}

# Return 1 in CI mode, for entry points that have no CI flag set.
# Usage: ralph_refuse_ci_mode "parallel_ralph.sh" || exit 1
ralph_refuse_ci_mode() {
  if ralph_ci_mode; then
    log_error "$1 does not run with RALPH_CI_MODE; call ralph/scripts/ralph.sh directly"
    return 1
  fi
}

# =================================================
# Command Checker
# =================================================

# Verify a command exists in PATH. Exits with error if missing.
# Usage: require_command "jq" "apt-get install jq"
require_command() {
  local cmd="$1"
  local install_hint="${2:-}"

  if ! command -v "$cmd" &>/dev/null; then
    log_error "Required command not found: $cmd"
    if [ -n "$install_hint" ]; then
      log_error "Install with: $install_hint"
    fi
    return 1
  fi
}

# =================================================
# Claude CLI Shared Flags
# =================================================

# Build the --max-budget-usd flag for a `claude -p` call from RALPH_COST_LIMIT
# (USD per call). Echoes nothing when RALPH_COST_LIMIT is unset or blank, so
# unset means no cap and behavior is unchanged.
claude_budget_flags() {
  if [ -n "${RALPH_COST_LIMIT:-}" ]; then
    echo "--max-budget-usd ${RALPH_COST_LIMIT}"
  fi
}

# =================================================
# Session IDs
# =================================================

# Generate a fresh UUID for a `claude --session-id` call. Tries uuidgen
# first, falls back to the kernel RNG, then python3 — one of the three is
# present on every supported devcontainer/CI image.
ralph_new_session_id() {
  if command -v uuidgen &>/dev/null; then
    uuidgen
  elif [ -r /proc/sys/kernel/random/uuid ]; then
    cat /proc/sys/kernel/random/uuid
  else
    python3 -c 'import uuid; print(uuid.uuid4())'
  fi
}

# =================================================
# String Utilities
# =================================================

# Escape string for sed replacement (handles &, \, delimiter)
escape_sed() {
  printf '%s' "$1" | sed 's/[&\\/]/\\&/g'
}
