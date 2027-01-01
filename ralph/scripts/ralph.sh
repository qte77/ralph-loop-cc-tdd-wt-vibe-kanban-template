#!/bin/bash
#
# Ralph Loop - Autonomous iteration script
#
# Usage: ./ralph/scripts/ralph.sh [MAX_ITERATIONS]
#        make ralph_run [ITERATIONS=25]
#
# This script orchestrates autonomous task execution by:
# 1. Reading prd.json for incomplete stories
# 2. Executing single story via Claude Code (with TDD workflow)
# 3. Verifying TDD commits (RED + GREEN phases) and locking the red tests
# 4. Running quality checks (make validate)
# 5. Updating prd.json status on success
# 6. Appending learnings to progress.txt
# 7. Generating application documentation (README.md, example.py)
#
# TDD Workflow Enforcement:
# - Agent must make separate commits for RED (tests) and GREEN (implementation)
# - Script verifies at least 2 commits were made during execution
# - Checks for [RED] and [GREEN] markers in commit messages
#
# Commit Architecture:
# - Agent commits (story.prompt.md): tests [RED], implementation [GREEN], refactoring [REFACTOR]
# - Script commits (commit_story_state): prd.json, progress.txt, README.md, example.py
# - Both required: Agent commits prove TDD compliance, script commits track progress
#

set -euo pipefail

# The TDD checks name commits by hash: a replace ref or a grafts file made by an
# agent must not change what git reads for them
export GIT_NO_REPLACE_OBJECTS=1 GIT_GRAFT_FILE=/dev/null

# Get script directory
SCRIPT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"

# Source libraries
source "$SCRIPT_DIR/lib/common.sh"
ralph_ci_hold_key # before config.sh, which runs git
source "$SCRIPT_DIR/lib/config.sh"
source "$SCRIPT_DIR/lib/adapter.sh"
source "$SCRIPT_DIR/lib/validate_json.sh"
source "$SCRIPT_DIR/lib/generate_app_docs.sh"

# Load Vibe Kanban environment using specific RUN_ID
if [ -n "${RALPH_RUN_ID:-}" ] && [ -f "$RALPH_TMP_DIR/vibe-${RALPH_RUN_ID}.env" ]; then
    source "$RALPH_TMP_DIR/vibe-${RALPH_RUN_ID}.env"
fi

source "$SCRIPT_DIR/lib/vibe.sh"
source "$SCRIPT_DIR/lib/compound.sh"
source "$SCRIPT_DIR/lib/run_cost.sh"
source "$SCRIPT_DIR/lib/tdd_lock.sh"

# Configuration (import from config.sh with CLI/env overrides)
MAX_ITERATIONS=${1:-$RALPH_MAX_ITERATIONS}
MAX_FIX_ATTEMPTS="$RALPH_MAX_FIX_ATTEMPTS"
VALIDATION_TIMEOUT=${VALIDATION_TIMEOUT:-$RALPH_VALIDATION_TIMEOUT}
FIX_TIMEOUT=${FIX_TIMEOUT:-$RALPH_FIX_TIMEOUT}
MAX_LOG_FILES="$RALPH_MAX_LOG_FILES"

# Convenience aliases (used frequently: PRD_JSON 16x, PROGRESS_FILE 9x, PROMPT_FILE 2x)
PRD_JSON="$RALPH_PRD_JSON"
PROGRESS_FILE="$RALPH_PROGRESS_FILE"
PROMPT_FILE="$RALPH_PROMPT_FILE"
BRANCH_PREFIX="$RALPH_STORY_BRANCH_PREFIX"
LOG_DIR="$RALPH_LOOP_LOG_DIR"

# Model configuration (local aliases for readability)
DEFAULT_MODEL="$RALPH_DEFAULT_MODEL"
SIMPLE_MODEL="$RALPH_SIMPLE_MODEL"
FIX_MODEL="$RALPH_FIX_MODEL"
FIX_ERROR_THRESHOLD="$RALPH_FIX_ERROR_THRESHOLD"
SIMPLE_PATTERNS="$RALPH_SIMPLE_PATTERNS"
DOCS_PATTERNS="$RALPH_DOCS_PATTERNS"

# Initialize log directory
init_log_dir() {
    mkdir -p "$LOG_DIR"
    # Rotate old logs (keep last MAX_LOG_FILES)
    local old_logs=$(ls -t "$LOG_DIR"/validate_*.log 2>/dev/null | tail -n +$((MAX_LOG_FILES + 1)))
    if [ -n "$old_logs" ]; then
        rm -f $old_logs
    fi
}

# Generate timestamped log filename
get_log_filename() {
    local story_id="$1"
    local phase="$2"  # "validate" or "fix_N"
    echo "$LOG_DIR/${story_id}_${phase}_$(date +%Y%m%d_%H%M%S).log"
}

# Extract error count from validation log (multi-tool parsing)
count_validation_errors() {
    local log_file="$1"
    local type_errors=0
    local test_failures=0

    # Type checker errors: pyright ("N errors") or gcc ("N error(s)")
    if grep -qE "[0-9]+ errors?[,.]" "$log_file" 2>/dev/null; then
        type_errors=$(grep -oE "^[0-9]+ errors?" "$log_file" | grep -oE "[0-9]+" | tail -1)
    fi

    # Test failures: "FAILED <name>" markers (pytest, ctest, etc.)
    if grep -q "FAILED\|failed" "$log_file" 2>/dev/null; then
        test_failures=$(grep -cE "^FAILED |failed" "$log_file" || echo 0)
    fi

    echo "$((${type_errors:-0} + ${test_failures:-0}))"
}

# Smart model selection router - classify story complexity
# Returns model based on configuration (DEFAULT_MODEL or SIMPLE_MODEL)
classify_story() {
    local title="$1"
    local description="$2"
    local combined="$title $description"

    # Use SIMPLE_MODEL for simple tasks; -w so that "fixture" is not "fix"
    if echo "$combined" | grep -qiwE "$SIMPLE_PATTERNS"; then
        echo "$SIMPLE_MODEL"
        return 0
    fi

    # Use SIMPLE_MODEL for documentation-only changes
    if echo "$combined" | grep -qiwE "$DOCS_PATTERNS"; then
        echo "$SIMPLE_MODEL"
        return 0
    fi

    # Use DEFAULT_MODEL for everything else (new features, refactoring, tests)
    echo "$DEFAULT_MODEL"
}

# Validate environment
validate_environment() {
    log_info "Validating environment..."

    if [ ! -f "$PRD_JSON" ]; then
        log_error "prd.json not found at $PRD_JSON"
        log_info "Run 'claude -p /generating-prd-json-from-prd-md' or 'make ralph_init_loop'"
        exit 1
    fi

    if [ ! -f "$PROGRESS_FILE" ]; then
        log_warn "progress.txt not found, creating..."
        mkdir -p "$(dirname "$PROGRESS_FILE")"
        echo "# Ralph Loop Progress" > "$PROGRESS_FILE"
        echo "Started: $(date)" >> "$PROGRESS_FILE"
        echo "" >> "$PROGRESS_FILE"
    fi

    case "${RALPH_TDD_MODE:-single}" in
        single | split) ;;
        *)
            log_error "RALPH_TDD_MODE must be 'single' or 'split', not '$RALPH_TDD_MODE'"
            exit 1
            ;;
    esac

    if ! command -v jq &> /dev/null; then
        log_error "jq is required but not installed"
        exit 1
    fi

    # Git state check - prevents conflicts
    if ! git diff --quiet 2>/dev/null || ! git diff --staged --quiet 2>/dev/null; then
        log_warn "Uncommitted changes detected - consider committing first"
    fi

    # Branch protection - prevents accidents on main/master
    current_branch=$(git symbolic-ref --short HEAD 2>/dev/null || echo "")
    if [ "$current_branch" = "main" ] || [ "$current_branch" = "master" ]; then
        log_error "Running on protected branch: $current_branch"
        log_info "Create a feature branch: git checkout -b feat/your-feature"
        exit 1
    fi

    log_info "Environment validated successfully"
}

# Stories that this run does not try again (their locked tests were changed,
# or a stale [RED] blocks split mode)
STOPPED_STORIES=" "

stop_story() {
    local iteration="$1"
    local story_id="$2"
    local reason="${3:-$TDD_LOCK_ERROR}"
    update_story_status "$story_id" "failed"
    kanban_update "$story_id" "todo" "$reason"
    log_progress "$iteration" "$story_id" "FAIL" "$reason" "$STORY_SESSION_ID"
    STOPPED_STORIES+="$story_id "
    log_error "Story $story_id stopped"
}

# Split mode, an attempt that failed: if the code agent changed the locked
# tests, restore them and stop the story (returns 0); else return 1
stop_if_split_tests_changed() {
    tdd_split_restore "$2" && return 1
    stop_story "$1" "$2"
}

# Get next story with resolved dependencies (execute deps first)
get_next_story() {
    # Get all incomplete stories
    local incomplete=$(jq -r '.stories[] | select(.status != "passed") | .id' "$PRD_JSON")

    for story_id in $incomplete; do
        [[ $STOPPED_STORIES == *" $story_id "* ]] && continue
        # Check if all dependencies are complete
        local deps=$(jq -r --arg id "$story_id" \
            '.stories[] | select(.id == $id) | .depends_on // [] | .[]' \
            "$PRD_JSON" 2>/dev/null)

        local deps_met=true
        for dep in $deps; do
            local dep_status=$(jq -r --arg id "$dep" \
                '.stories[] | select(.id == $id) | .status' "$PRD_JSON")
            if [ "$dep_status" != "passed" ]; then
                deps_met=false
                break
            fi
        done

        # Return first story with all deps satisfied
        if [ "$deps_met" = "true" ]; then
            echo "$story_id"
            return 0
        fi
    done

    # No story with satisfied deps found
    echo ""
}

# Status of a story in prd.json
story_status() {
    jq -r --arg sid "$1" '.stories[] | select(.id == $sid) | .status' "$PRD_JSON"
}

# The loop's own copy of prd.json. Only the loop sets story statuses, but an
# agent, a validation run or a process either leaves running can write the
# file. The loop puts its copy back before it reads or writes prd.json, so
# only its own writes count. A variable, because an agent can rewrite any
# file, a copy under RALPH_TMP_DIR included.
PRD_TRUSTED=""
PRD_MODE=644

# Read prd.json into PRD_READ byte for byte: a sentinel keeps the trailing
# newlines that $() drops, and a NUL byte, which a variable cannot hold,
# becomes \001, so it still differs from the loop's copy
prd_read() {
    PRD_READ=$(tr '\000' '\001' < "$PRD_JSON" && printf x) || true
    case $PRD_READ in *x) PRD_READ=${PRD_READ%x}; return 0 ;; esac
    PRD_READ=""
    return 1
}

# Take prd.json as it is now as the loop's copy
prd_trust() {
    if ! prd_read; then
        log_error "Cannot read $PRD_JSON"
        exit 1
    fi
    PRD_TRUSTED=$PRD_READ
    # The file's mode, for the temporary files that replace it (mktemp makes
    # them 600). GNU stat first, then BSD stat; 644 if neither gives one.
    PRD_MODE=$(stat -c %a "$PRD_JSON" 2>/dev/null || stat -f %Lp "$PRD_JSON" 2>/dev/null) || PRD_MODE=644
    case $PRD_MODE in
        [0-7][0-7][0-7] | [0-7][0-7][0-7][0-7]) ;;
        *) PRD_MODE=644 ;;
    esac
}

# A temporary file next to prd.json, so the final move is a rename
prd_tmp() {
    mktemp "$(dirname "$PRD_JSON")/.prd.json.XXXXXX"
}

# Move $1 onto prd.json. A symbolic link at that path is removed, not followed;
# a directory there stops the loop.
prd_replace() {
    local tmp="$1"
    chmod "$PRD_MODE" "$tmp" 2>/dev/null || true
    [ ! -L "$PRD_JSON" ] || rm -f "$PRD_JSON"
    if [ -d "$PRD_JSON" ] || ! mv -f "$tmp" "$PRD_JSON"; then
        rm -f "$tmp"
        log_error "Cannot write $PRD_JSON"
        exit 1
    fi
}

# Put the loop's copy back if prd.json differs from it. $1 names what ran
# last, for the warning.
prd_restore() {
    local who="${1:-the run}" now="" changed="" tmp
    if [ -f "$PRD_JSON" ] && [ ! -L "$PRD_JSON" ] && prd_read; then
        now=$PRD_READ
        [ "$now" = "$PRD_TRUSTED" ] && return 0
    fi
    # Stories whose status differs, from the text read above: the path is not
    # opened again, since a link, named pipe or device there could block.
    # Empty when prd.json was not a regular file or no longer parses.
    if [ -n "$now" ]; then
        changed=$(printf '%s\n%s\n' "$PRD_TRUSTED" "$now" | jq -rs \
            '.[1] as $now | [.[0].stories[] as $s | select(([$now.stories[]? | select(.id == $s.id) | .status] | first) != $s.status) | $s.id] | join(" ")' \
            2>/dev/null) || changed=""
    fi
    log_warn "prd.json changed during ${who}${changed:+ (status of $changed)}; restored the loop's copy"
    tmp=$(prd_tmp)
    printf '%s' "$PRD_TRUSTED" > "$tmp"
    prd_replace "$tmp"
}

# Stage the loop's copy of prd.json itself. Not `git add`: it reads the
# working file through filters and attributes the agent can set, and refuses
# a path the agent marked skip-worktree.
prd_stage() {
    local blob mode
    blob=$(printf '%s' "$PRD_TRUSTED" | git hash-object -w --no-filters --stdin) || return 1
    state_git update-index --no-skip-worktree --no-assume-unchanged -- "$PRD_JSON" 2>/dev/null || true
    # Keep the mode of the index entry; init.sh copies an executable template
    mode=$(git ls-files -s -- "$PRD_JSON" | cut -c1-6)
    [ "$mode" = 100755 ] || mode=100644
    state_git update-index --add --cacheinfo "$mode,$blob,$PRD_JSON"
}

# git without hooks, for every call that stages or makes a state commit: the
# agent can install hooks, and a pre-commit, post-commit or post-index-change
# hook could change what a state commit records
state_git() {
    git -c core.hooksPath=/dev/null "$@"
}

# Get story details
get_story_details() {
    local story_id="$1"
    jq -r --arg id "$story_id" '.stories[] | select(.id == $id) | "\(.title)|\(.description)"' "$PRD_JSON"
}

# Update story status in prd.json
update_story_status() {
    local story_id="$1"
    local new_status="$2"  # "passed" or "failed"
    local timestamp=$(date -u +"%Y-%m-%dT%H:%M:%SZ")
    local tmp

    prd_restore "the run before the status write"
    # From the loop's copy, not from the file: a process left running could
    # write it between the restore and the read
    local new
    new=$(printf '%s' "$PRD_TRUSTED" | jq --arg id "$story_id" \
       --arg status "$new_status" \
       --arg timestamp "$timestamp" \
       '(.stories[] | select(.id == $id) | .status) = $status |
        (.stories[] | select(.id == $id) | .completed_at) = (if $status == "passed" then $timestamp else null end)') || return 1
    tmp=$(prd_tmp)
    printf '%s\n' "$new" > "$tmp"

    if ! validate_prd_json "$tmp"; then
        rm -f "$tmp"
        return 1
    fi
    PRD_TRUSTED="$new"$'\n'
    prd_replace "$tmp"
}

# Append to progress log
# $5 (optional): the story execution's --session-id, so an interrupted
# story can be resumed with `claude -p --resume <uuid>`
log_progress() {
    local iteration="$1"
    local story_id="$2"
    local status="$3"
    local notes="$4"
    local session_id="${5:-}"

    {
        echo "## Iteration $iteration - $(date)"
        echo "Story: $story_id"
        if [ -n "$session_id" ]; then
            echo "Session: $session_id"
        fi
        echo "Status: $status"
        echo "Notes: $notes"
        echo ""
    } >> "$PROGRESS_FILE"
}

# Distill durable patterns from progress.txt into LEARNINGS.md
# Runs after every 3rd completed story — the self-evolving mechanism
compress_progress() {
    local completed
    completed=$(jq '[.stories[] | select(.status == "passed")] | length' "$PRD_JSON")
    [[ "$completed" -lt 3 ]] && return 0
    [[ $((completed % 3)) -ne 0 ]] && return 0
    run_cost_exhausted && return 0

    log_info "Compressing progress into LEARNINGS.md (${completed} stories completed)..."

    local compress_prompt
    compress_prompt=$(cat <<COMPRESS_EOF
Review the recent run history below. Extract patterns that should become
permanent learnings. For each pattern seen 2+ times, append ONE concise entry
to ralph/LEARNINGS.md in the appropriate section (Validation Fixes, Code Patterns,
Common Mistakes, or Testing Strategies). Do NOT add entries for one-off events.
Do NOT duplicate existing entries. If no patterns qualify, do nothing.

Recent run history:
$(tail -100 "$PROGRESS_FILE")

Current LEARNINGS.md:
$(cat "$RALPH_LEARNINGS_FILE" 2>/dev/null || echo "(empty)")
COMPRESS_EOF
    )

    # Flags in an array, as in build_claude_args: no word splitting on
    # expansion and no globbing
    local -a claude_args
    claude_ci_flags
    read -ra claude_args <<< "$(claude_permission_flags) $(claude_budget_flags)"
    claude_args+=(${CLAUDE_CI_FLAGS[@]+"${CLAUDE_CI_FLAGS[@]}"})
    # No pipe into the call: it would run in a subshell and lose the added cost
    run_cost_call /dev/null claude -p --model haiku "${claude_args[@]}" \
        <<< "$compress_prompt" >> "$RALPH_TMP_DIR/compress_progress.log" || true
}

# Build extra claude CLI flags from config (RALPH_DESLOPIFY, RALPH_COST_LIMIT)
# Fill the CLAUDE_ARGS array with the flags shared by the story and fix
# calls: permission mode, the optional RALPH_DESLOPIFY system prompt, the
# RALPH_COST_LIMIT budget cap and, in CI mode, the claude_ci_flags.
# Reason: an array keeps each value one argument without eval, so values
# from the environment are never parsed as shell code and the system prompt
# is not split into words. read -ra splits on whitespace only (no globbing).
build_claude_args() {
    CLAUDE_ARGS=()
    local -a split
    read -ra split <<< "$(claude_permission_flags)"
    CLAUDE_ARGS+=("${split[@]}")
    if [ "${RALPH_DESLOPIFY:-}" = "true" ]; then
        CLAUDE_ARGS+=(--append-system-prompt "Produce clean, production-quality code. No shortcuts, no placeholders, no TODOs. Every function must have proper error handling, types, and docstrings.")
    fi
    local budget_flags
    budget_flags=$(claude_budget_flags)
    if [ -n "$budget_flags" ]; then
        read -ra split <<< "$budget_flags"
        CLAUDE_ARGS+=("${split[@]}")
    fi
    claude_ci_flags
    CLAUDE_ARGS+=(${CLAUDE_CI_FLAGS[@]+"${CLAUDE_CI_FLAGS[@]}"})
}

# Shared prompt sections appended by both execute_story() and
# fix_validation_errors(): accumulated learnings, human requests, recent
# run history, and an ad-hoc steering instruction. Call this inside a
# `{ ... } >> file` group whose stdout is redirected to the prompt file.
inject_shared_prompt_sections() {
    # Inject accumulated learnings
    if [[ -f "$RALPH_LEARNINGS_FILE" ]]; then
        echo ""
        echo "## Agent Learnings"
        echo ""
        cat "$RALPH_LEARNINGS_FILE"
    fi

    # Inject cross-repo compound learning context (written by compound_aggregate)
    if [[ -f "$COMPOUND_CONTEXT_FILE" ]]; then
        echo ""
        cat "$COMPOUND_CONTEXT_FILE"
    fi

    # Inject human requests (never in CI mode: nobody edits the file during
    # the run, so whatever it holds came with the checkout)
    if [[ -f "$RALPH_REQUESTS_FILE" && "${RALPH_REQUESTS_ENABLED:-true}" == "true" ]] && ! ralph_ci_mode; then
        echo ""
        echo "## Human Requests"
        echo ""
        cat "$RALPH_REQUESTS_FILE"
    fi

    # Inject recent run history for self-correction
    if [[ -f "$PROGRESS_FILE" ]]; then
        local recent_progress
        recent_progress=$(tail -50 "$PROGRESS_FILE")
        if [[ -n "$recent_progress" ]]; then
            echo ""
            echo "## Recent Run History"
            echo ""
            echo "$recent_progress"
        fi
    fi

    # Inject ad-hoc steering instruction
    if [ -n "${RALPH_INSTRUCTION}" ]; then
        echo ""
        echo "## Steering Instruction"
        echo ""
        echo "$RALPH_INSTRUCTION"
    fi
}

# True if the story's last TDD marker before this run is [RED]: an earlier
# attempt left tests that the test agent will not write again
_stale_red() {
    local story_id="$1" subject last=""
    while IFS=' ' read -r _ subject; do
        [[ $subject == *"[RED]"* ]] && last=red
        [[ $subject == *"[GREEN]"* || $subject == *"[REFACTOR]"* ]] && last=green
    done < <(tdd_story_commits "$story_id" "$TDD_LOCK_BASE")
    [ "$last" = red ]
}

# Split mode: the test agent's own call and session, before the code agent's.
# Returns 1 if no code agent call may follow, 2 if the story must stop. Sets
# TEST_SESSION_ID and, on failure, EXECUTE_ERROR. Needs CLAUDE_ARGS.
run_test_agent() {
    local story_id="$1" base_prompt="$2"
    local log="$RALPH_TMP_DIR/execute_${story_id}_tests.log"
    local model="${RALPH_MODEL:-$RALPH_TEST_MODEL}" prompt commits rc=0
    TEST_SESSION_ID=$(ralph_new_session_id)
    local session="$TEST_SESSION_ID"
    prompt=$(mktemp) || return 1
    {
        cat "$base_prompt"
        echo ""
        echo "## Your Role: Test Agent"
        echo ""
        echo "This replaces the workflow above where they differ. Do the RED step only:"
        echo "write the tests, commit them with the [RED] marker and stop. Another agent"
        echo "writes the code. Do not write or change implementation code."
    } > "$prompt"

    log_info "Test agent: model $model, session $session"
    run_cost_call "$log" \
        claude -p --model "$model" --session-id "$session" "${CLAUDE_ARGS[@]}" < "$prompt" || rc=$?
    rm "$prompt"
    if [ "$rc" -ne 0 ]; then
        EXECUTE_ERROR="Test agent error"
        log_error "Test agent failed, log saved: $log"
        return 1
    fi
    commits=$(tdd_story_commits "$story_id" "$TDD_LOCK_BASE..HEAD")
    if [[ $commits != *"[RED]"* ]]; then
        if _stale_red "$story_id"; then
            # Reason: the retry would call the test agent again for nothing
            EXECUTE_ERROR="Test agent made no [RED] commit; an earlier attempt left a [RED] without [GREEN]. Reset the story's commits by hand"
            log_error "$EXECUTE_ERROR"
            return 2
        fi
        EXECUTE_ERROR="Test agent made no [RED] commit"
        log_error "$EXECUTE_ERROR - code agent not started"
        return 1
    fi
    if [[ $commits == *"[GREEN]"* || $commits == *"[REFACTOR]"* ]]; then
        EXECUTE_ERROR="Test agent made a [GREEN] or [REFACTOR] commit"
        log_error "$EXECUTE_ERROR - code agent not started"
        return 1
    fi
    if run_cost_exhausted; then
        EXECUTE_ERROR="Run cost limit reached after the test agent"
        return 1
    fi
    # Reason: the lock is chosen up to here, not from the code agent's commits
    # shellcheck disable=SC2034  # TDD_SPLIT_HEAD is read by lib/tdd_lock.sh
    TDD_SPLIT_HEAD=$(git rev-parse HEAD)
}

# Execute single story via Claude Code
execute_story() {
    local story_id="$1"
    local details="$2"
    local title=$(echo "$details" | cut -d'|' -f1)
    local description=$(echo "$details" | cut -d'|' -f2)

    log_info "Executing story: $story_id - $title"
    kanban_update "$story_id" "inprogress"

    # Aggregate cross-repo compound learning context for this story
    compound_aggregate "$story_id" "$title" "$description"

    # Fresh session id for this story execution (not `local`: the caller
    # reads it afterward to record it in progress.txt for resume)
    STORY_SESSION_ID=$(ralph_new_session_id)
    EXECUTE_ERROR=""

    # STORY-000 has no TDD steps to split
    local split_mode=false
    [ "${RALPH_TDD_MODE:-single}" != split ] || [ "$story_id" = "STORY-000" ] || split_mode=true

    # Model selection: explicit override, split mode or smart classification
    local model
    if [ -n "${RALPH_MODEL}" ]; then
        model="$RALPH_MODEL"
        log_info "Using model: $model (explicit override via RALPH_MODEL)"
    elif [ "$split_mode" = true ]; then
        model="$RALPH_CODE_MODEL"
        log_info "Using model: $model (code agent, split mode)"
    else
        model=$(classify_story "$title" "$description")
        log_info "Using model: $model (based on story complexity)"
    fi

    # Create prompt for this iteration
    local iteration_prompt=$(mktemp)
    cat "$PROMPT_FILE" > "$iteration_prompt"
    {
        echo ""
        echo "## Current Story"
        echo "**ID**: $story_id"
        echo "**Title**: $title"
        echo "**Description**: $description"
        echo ""
        echo "Read prd.json for full acceptance criteria and expected files."

        inject_shared_prompt_sections
    } >> "$iteration_prompt"

    # Execute via Claude Code with selected model
    # Set up scaffold environment (e.g., PYTHONPATH for Python projects)
    adapter_env_setup
    build_claude_args
    if [ "$split_mode" = true ]; then
        local test_rc=0
        run_test_agent "$story_id" "$iteration_prompt" || test_rc=$?
        if [ "$test_rc" -ne 0 ]; then
            # The code agent's session was never used
            STORY_SESSION_ID="$TEST_SESSION_ID"
            rm "$iteration_prompt"
            return "$test_rc"
        fi
        # The code agent reads prd.json for the acceptance criteria
        prd_restore "the test agent"
        {
            echo ""
            echo "## Your Role: Code Agent"
            echo ""
            echo "This replaces the workflow above where they differ. The tests are committed"
            echo "[RED] and locked. Do the GREEN step, then REFACTOR if needed. Do not write"
            echo "or change tests."
        } >> "$iteration_prompt"
    fi
    log_info "Running Claude Code with story context..."
    if run_cost_call "$RALPH_TMP_DIR/execute_${story_id}.log" \
        claude -p --model "$model" --session-id "$STORY_SESSION_ID" "${CLAUDE_ARGS[@]}" < "$iteration_prompt"; then
        log_info "Execution log saved: $RALPH_TMP_DIR/execute_${story_id}.log"
        rm "$iteration_prompt"
        return 0
    else
        log_error "Execution failed, log saved: $RALPH_TMP_DIR/execute_${story_id}.log"
        rm "$iteration_prompt"
        return 1
    fi
}

# Run quality checks
run_quality_checks() {
    local error_log="${1:-$RALPH_TMP_DIR/validate.log}"
    > "$error_log"  # Truncate file first (defensive)
    log_info "Running quality checks (timeout: ${VALIDATION_TIMEOUT}s)..."

    # Set up scaffold environment for validation
    adapter_env_setup
    # Reason: validation runs project code an agent may have written, and it
    # does not need the API key. This covers the loop's own validation only;
    # commands the agent runs itself still see the key.
    if timeout "$VALIDATION_TIMEOUT" env -u ANTHROPIC_API_KEY make validate 2>&1 | tee "$error_log"; then
        log_info "Quality checks passed"
        return 0
    else
        local exit_code=$?
        if [ "$exit_code" -eq 124 ]; then
            log_error "Validation timed out after ${VALIDATION_TIMEOUT}s"
        else
            log_error "Quality checks failed (exit code: $exit_code)"
        fi
        cat "$error_log"
        return 1
    fi
}

# Fix validation errors by re-invoking agent with error details
fix_validation_errors() {
    local story_id="$1"
    local details="$2"
    local error_log="$3"
    local max_attempts="$4"

    log_info "Attempting to fix validation errors (max $max_attempts attempts)..."

    local title=$(echo "$details" | cut -d'|' -f1)
    local description=$(echo "$details" | cut -d'|' -f2)

    # Track error count for trend monitoring
    local prev_error_count=$(count_validation_errors "$error_log")
    log_info "Initial error count: $prev_error_count"

    local attempt=1
    while [ $attempt -le $max_attempts ]; do
        run_cost_exhausted && return 1
        log_info "Fix attempt $attempt/$max_attempts"
        [ -z "${TDD_LOCK_COMMIT:-}" ] || tdd_lock_after_validation "$story_id"

        # Model selection: explicit override or smart fix routing
        local model
        if [ -n "${RALPH_MODEL}" ]; then
            model="$RALPH_MODEL"
            log_info "Using model: $model (explicit override via RALPH_MODEL)"
        elif [ "$prev_error_count" -gt "$FIX_ERROR_THRESHOLD" ]; then
            model="$DEFAULT_MODEL"
            log_info "Using $model for complex fixes (error count: $prev_error_count, threshold: $FIX_ERROR_THRESHOLD)"
        else
            model="$FIX_MODEL"
            log_info "Using model: $model (validation fix)"
        fi

        # Reuse main prompt with story details + validation errors
        local fix_prompt=$(mktemp)
        cat "$PROMPT_FILE" > "$fix_prompt"
        {
            echo ""
            echo "## Current Story"
            echo "**ID**: $story_id"
            echo "**Title**: $title"
            echo "**Description**: $description"
            echo ""
            echo "## VALIDATION ERRORS TO FIX"
            echo ""
            echo "The story implementation has validation errors. Fix them:"
            echo ""
            echo '```'
            cat "$error_log"
            echo '```'
            echo ""
            echo "Fix all errors and run \`make validate\` to verify."
            echo "Do not edit test files, conftest.py or test settings: they are locked."

            inject_shared_prompt_sections
        } >> "$fix_prompt"

        # Execute fix via Claude Code with timeout
        adapter_env_setup
        build_claude_args
        local fix_rc=0
        run_cost_call "$RALPH_TMP_DIR/fix_${story_id}_${attempt}.log" \
            timeout "$FIX_TIMEOUT" claude -p --model "$model" "${CLAUDE_ARGS[@]}" < "$fix_prompt" || fix_rc=$?
        prd_restore "fix attempt $attempt"
        # Also after a failed call: it may have edited before it stopped
        if [ -n "${TDD_LOCK_COMMIT:-}" ] && ! tdd_lock_verify "$story_id"; then
            rm "$fix_prompt"
            return 2
        fi
        if [ "$fix_rc" -eq 0 ]; then
            log_info "Fix attempt log saved: $RALPH_TMP_DIR/fix_${story_id}_${attempt}.log"
            rm "$fix_prompt"

            # Use quick validation (no coverage) for intermediate attempts to save time, full validation on last attempt
            local retry_log="$RALPH_TMP_DIR/validate_fix_${attempt}.log"
            if [ $attempt -lt $max_attempts ]; then
                log_info "Running quick validation (attempt $attempt/$max_attempts)..."
                if env -u ANTHROPIC_API_KEY make validate_quick 2>&1 | tee "$retry_log"; then
                    # Quick validation passed, run full validation to confirm
                    if run_quality_checks "$retry_log"; then
                        log_info "Full validation passed after fix attempt $attempt"
                        return 0
                    fi
                else
                    log_warn "Quick validation still failing after fix attempt $attempt"
                    # Check error trend
                    local current_errors=$(count_validation_errors "$retry_log")
                    if [ "$current_errors" -ge "$prev_error_count" ]; then
                        log_warn "Errors not decreasing ($prev_error_count -> $current_errors)"
                    fi
                    prev_error_count=$current_errors
                    error_log="$retry_log"  # Use new errors for next attempt
                fi
            else
                # Last attempt - run full validation directly
                log_info "Running full validation (final attempt)..."
                if run_quality_checks "$retry_log"; then
                    log_info "Validation passed after fix attempt $attempt"
                    return 0
                else
                    log_warn "Validation still failing after fix attempt $attempt"
                    error_log="$retry_log"  # Use new errors for next attempt
                fi
            fi
        else
            log_error "Fix execution failed, log saved: $RALPH_TMP_DIR/fix_${story_id}_${attempt}.log"
            rm "$fix_prompt"
            return 1
        fi

        attempt=$((attempt + 1))
    done

    log_error "Failed to fix validation errors after $max_attempts attempts"
    return 1
}

# Commit story state files after successful completion
commit_story_state() {
    local story_id="$1"
    local message="$2"

    # Before generate_app_readme, which reads the title from prd.json
    prd_restore "the steps before the state commit"

    # Generate/update application documentation
    # Reason: not in CI mode. They are files under src/ that no story asked for,
    # and the PR job rejects any change there.
    local app_readme="" app_example=""
    if ! ralph_ci_mode; then
        app_readme=$(generate_app_readme)
        app_example=$(generate_app_example)
    fi

    # Commit state files (prd.json, progress.txt, README.md, example.py)
    log_info "Committing state files..."
    if ! prd_stage; then
        log_error "Cannot stage $PRD_JSON"
        return 1
    fi
    state_git add "$PROGRESS_FILE"
    [ -n "$app_readme" ] && state_git add "$app_readme"
    [ -n "$app_example" ] && state_git add "$app_example"

    if ! state_git commit -m "docs($story_id): $message"; then
        log_warn "No state changes to commit"
        return 1
    fi

    return 0
}

# Check that TDD commits were made during story execution
# Verify TDD commit order: [RED] must be committed BEFORE [GREEN]
# In git log output, older commits appear on higher line numbers
# Sets TDD_ERROR_MSG global variable with detailed error message
check_tdd_commits() {
    local story_id="$1"
    local commits_before="$2"

    # Skip TDD verification for STORY-000 (foundation story - establishes baseline)
    if [ "$story_id" = "STORY-000" ]; then
        log_info "Skipping TDD verification for STORY-000 (foundation story)"
        return 0
    fi

    log_info "Checking TDD commits..."
    TDD_ERROR_MSG=""  # Reset error message

    # Count commits made during story execution
    local commits_after=$(git rev-list --count HEAD)
    local new_commits=$((commits_after - commits_before))

    # If no commits made during this execution, skip verification
    if [ $new_commits -eq 0 ]; then
        log_warn "No commits made - skipping TDD verification"
        TDD_ERROR_MSG="No commits made during execution"
        return 2  # Return code 2 = skip (not fail)
    fi

    # Verify commits mention the story ID or phases
    local recent_commits=$(git log --oneline -n $new_commits)
    log_info "Recent commits:"
    echo "$recent_commits"

    if [ $new_commits -lt 2 ]; then
        TDD_ERROR_MSG="Found $new_commits commit(s), need 2+ (RED + GREEN)"
        log_error "TDD check failed: $TDD_ERROR_MSG"
        return 1
    fi

    # Get commits in chronological order (oldest first), extract phase markers
    # Only this story's commits that change a file count
    local phases=$(tdd_story_commits "$story_id" -n "$new_commits" | grep -o "\[RED\]\|\[GREEN\]\|\[REFACTOR\]" | tr '\n' ' ')

    # Check required phases exist
    if ! echo "$phases" | grep -q "\[RED\]" || ! echo "$phases" | grep -q "\[GREEN\]"; then
        TDD_ERROR_MSG="Missing [RED] or [GREEN] commit with changes for $story_id"
        log_error "TDD check failed: $TDD_ERROR_MSG"
        return 1
    fi

    # Verify chronological order: RED → GREEN (→ REFACTOR optional)
    if echo "$phases" | grep -q "\[REFACTOR\]"; then
        if [[ $phases == *"[REFACTOR]"*"[GREEN]"* ]] || ! echo "$phases" | grep -qE "\[RED\].*\[GREEN\].*\[REFACTOR\]"; then
            TDD_ERROR_MSG="Invalid phase order: must be RED → GREEN → REFACTOR"
            log_error "TDD check failed: $TDD_ERROR_MSG"
            return 1
        fi
        log_info "TDD phases verified: RED → GREEN → REFACTOR"
    else
        if ! echo "$phases" | grep -qE "\[RED\].*\[GREEN\]"; then
            TDD_ERROR_MSG="Invalid phase order: must be RED → GREEN"
            log_error "TDD check failed: $TDD_ERROR_MSG"
            return 1
        fi
        log_info "TDD phases verified: RED → GREEN"
    fi

    return 0
}

# Main loop
main() {
    log_info "Starting Ralph Loop (max iterations: $MAX_ITERATIONS)"
    ralph_ci_check || exit 1

    # Legacy guard: detect old "passes" boolean schema
    if jq -e '.stories[0] | has("passes")' "$PRD_JSON" &>/dev/null; then
        log_error "prd.json uses legacy 'passes' field. Run: python3 ralph/scripts/generate_prd_json.py"
        exit 1
    fi

    validate_environment
    prd_trust
    # Also when the loop is stopped by a signal it can catch (TERM, INT, HUP)
    trap 'prd_restore "the run before the loop exited"' EXIT
    init_log_dir
    run_cost_init

    local iteration=0
    # Track attempts per story (associative array)
    declare -A story_attempts

    while [ $iteration -lt $MAX_ITERATIONS ]; do
        iteration=$((iteration + 1))
        log_info "===== Iteration $iteration/$MAX_ITERATIONS ====="

        prd_restore "the previous iteration"

        # Get next incomplete story
        local story_id=$(get_next_story)

        if [ -z "$story_id" ] && [ "$STOPPED_STORIES" != " " ]; then
            log_warn "No runnable stories left; stopped:${STOPPED_STORIES}"
            break
        fi

        if [ -z "$story_id" ]; then
            log_info "No incomplete stories found"
            log_info "<promise>COMPLETE</promise>"
            break
        fi

        # CI mode: stories are left, but the run's cost limit is reached
        run_cost_exhausted && break

        local details=$(get_story_details "$story_id")
        local title=$(echo "$details" | cut -d'|' -f1)

        # Track story attempts
        story_attempts[$story_id]=$((${story_attempts[$story_id]:-0} + 1))
        local attempt_num=${story_attempts[$story_id]}
        export STORY_ATTEMPT_NUM="$attempt_num"  # Make available to kanban_update
        log_info "Story attempt $attempt_num"

        # Record commit count and story status before execution
        local commits_before=$(git rev-list --count HEAD)
        local status_before
        status_before=$(story_status "$story_id")

        # Record LEARNINGS.md hash before execution (compound learning check)
        local learnings_hash_before=""
        if [[ -f "$RALPH_LEARNINGS_FILE" ]]; then
            learnings_hash_before=$(sha256sum "$RALPH_LEARNINGS_FILE" | cut -d' ' -f1)
        fi

        tdd_lock_begin

        # Execute story
        local execute_rc=0
        execute_story "$story_id" "$details" || execute_rc=$?
        prd_restore "the $story_id run"
        if [ $execute_rc -eq 0 ]; then
            log_info "Story execution completed"

            # Check if agent updated LEARNINGS.md (compound learning discipline)
            if [[ -f "$RALPH_LEARNINGS_FILE" ]]; then
                local learnings_hash_after
                learnings_hash_after=$(sha256sum "$RALPH_LEARNINGS_FILE" | cut -d' ' -f1)
                if [[ "$learnings_hash_before" == "$learnings_hash_after" ]]; then
                    log_warn "LEARNINGS.md not updated during $story_id — COMPOUND phase skipped"
                fi
            fi

            if [ "${RALPH_DRY_RUN}" = "true" ]; then
                # Dry-run: skip TDD verification and quality checks
                log_info "DRY_RUN: skipping TDD verification and quality checks"
                update_story_status "$story_id" "passed"
                kanban_update "$story_id" "done"
                log_progress "$iteration" "$story_id" "PASS" "Completed (dry-run, no validation)" "$STORY_SESSION_ID"
                commit_story_state "$story_id" "dry-run completion (no validation)"
            else
                # Split mode: the code agent must not have rewritten the test agent's commits
                if ! tdd_split_intact; then
                    local rewritten="$TDD_LOCK_ERROR"
                    log_error "TDD check failed: $rewritten"
                    # The test agent's commits are still in the object store
                    tdd_split_restore "$story_id" || true
                    stop_story "$iteration" "$story_id" "$rewritten"
                    continue
                fi

                # Verify TDD commits were made (capture return code without triggering set -e)
                local tdd_check_result=0
                check_tdd_commits "$story_id" "$commits_before" || tdd_check_result=$?

                if [ $tdd_check_result -eq 2 ]; then
                    # No commits made - check if story was already complete before the run
                    if [ "$status_before" == "passed" ]; then
                        # Story was verified as complete (no new work needed)
                        kanban_update "$story_id" "done"
                        log_progress "$iteration" "$story_id" "PASS" "Verified as already complete" "$STORY_SESSION_ID"
                        log_info "Story $story_id was already complete - marked as PASSING"

                        # Commit state files
                        commit_story_state "$story_id" "verified story was already complete"
                        continue
                    else
                        # Story incomplete, retry
                        log_info "No commits - retrying story"
                        log_progress "$iteration" "$story_id" "RETRY" "$TDD_ERROR_MSG" "$STORY_SESSION_ID"
                        continue
                    fi
                elif [ $tdd_check_result -ne 0 ]; then
                    # TDD verification failed
                    stop_if_split_tests_changed "$iteration" "$story_id" && continue
                    kanban_update "$story_id" "todo" "TDD verification failed: $TDD_ERROR_MSG"
                    log_progress "$iteration" "$story_id" "FAIL" "TDD verification failed: $TDD_ERROR_MSG" "$STORY_SESSION_ID"
                    continue
                fi

                # The new tests must fail at [RED] and be unchanged since
                if [ "$story_id" != "STORY-000" ]; then
                    if ! tdd_lock_start "$story_id"; then
                        log_error "TDD check failed: $TDD_LOCK_ERROR"
                        stop_if_split_tests_changed "$iteration" "$story_id" && continue
                        kanban_update "$story_id" "todo" "TDD verification failed: $TDD_LOCK_ERROR"
                        log_progress "$iteration" "$story_id" "FAIL" "TDD verification failed: $TDD_LOCK_ERROR" "$STORY_SESSION_ID"
                        continue
                    fi
                    if ! tdd_lock_verify "$story_id"; then
                        stop_story "$iteration" "$story_id"
                        continue
                    fi
                fi

                # Run quality checks
                kanban_update "$story_id" "inreview"
                local validation_log="$RALPH_TMP_DIR/validate_${story_id}.log"
                if run_quality_checks "$validation_log"; then
                    # Mark as passing
                    update_story_status "$story_id" "passed"
                    kanban_update "$story_id" "done"
                    log_progress "$iteration" "$story_id" "PASS" "Completed successfully with TDD commits" "$STORY_SESSION_ID"
                    log_info "Story $story_id marked as PASSING"
                    compound_writeback_if_due "$PRD_JSON"

                    # Commit state files with documentation
                    commit_story_state "$story_id" "update state and documentation after completion"
                else
                    log_warn "Story completed but quality checks failed - attempting fixes"

                    # Attempt to fix validation errors
                    local fix_result=0
                    fix_validation_errors "$story_id" "$details" "$validation_log" "$MAX_FIX_ATTEMPTS" || fix_result=$?
                    if [ "$fix_result" -eq 0 ]; then
                        # Mark as passing after successful fixes
                        update_story_status "$story_id" "passed"
                        kanban_update "$story_id" "done"
                        log_progress "$iteration" "$story_id" "PASS" "Completed after fixing validation errors" "$STORY_SESSION_ID"
                        log_info "Story $story_id marked as PASSING after fixes"
                        compound_writeback_if_due "$PRD_JSON"

                        # Commit state files with documentation
                        commit_story_state "$story_id" "update state and documentation after fixing validation errors"
                    elif [ "$fix_result" -eq 2 ]; then
                        stop_story "$iteration" "$story_id"
                    else
                        kanban_update "$story_id" "todo" "Quality checks failed after $MAX_FIX_ATTEMPTS fix attempts"
                        log_error "Failed to fix validation errors"
                        log_progress "$iteration" "$story_id" "FAIL" "Quality checks failed after $MAX_FIX_ATTEMPTS fix attempts" "$STORY_SESSION_ID"
                    fi
                fi
                # The last validation run may have rewritten locked files
                tdd_lock_after_validation "$story_id"
            fi
        elif [ $execute_rc -eq 2 ]; then
            stop_story "$iteration" "$story_id" "$EXECUTE_ERROR"
        elif ! stop_if_split_tests_changed "$iteration" "$story_id"; then
            kanban_update "$story_id" "todo" "Story execution failed - ${EXECUTE_ERROR:-Claude returned error}"
            log_error "Story execution failed"
            log_progress "$iteration" "$story_id" "FAIL" "${EXECUTE_ERROR:-Execution error}" "$STORY_SESSION_ID"
        fi

        echo ""
    done

    # Before the max-iterations block, which reads the statuses
    prd_restore "the last iteration"

    if [ $iteration -eq $MAX_ITERATIONS ]; then
        log_warn "Reached maximum iterations ($MAX_ITERATIONS)"

        # Mark incomplete stories as cancelled (preserve 'done' status for passing stories)
        while IFS= read -r story; do
            local id=$(echo "$story" | jq -r '.id')
            local status=$(echo "$story" | jq -r '.status')

            # Skip stories that passed - they're already marked "done"
            if [ "$status" == "passed" ]; then
                continue
            fi

            local reason="Max iterations ($MAX_ITERATIONS) reached - story incomplete"
            kanban_update "$id" "cancelled" "$reason"
            log_warn "Story $id cancelled: $reason"
        done < <(jq -c '.stories[]' "$PRD_JSON")
    fi

    # Commit any remaining uncommitted tracking files
    # Staged first and compared in the index, so a filter on the working
    # file cannot hide a change
    prd_stage || log_error "Cannot stage $PRD_JSON"
    state_git add "$PROGRESS_FILE"
    if ! git diff --cached --quiet -- "$PRD_JSON" "$PROGRESS_FILE" 2>/dev/null; then
        log_info "Committing final tracking file changes..."

        local total=$(jq '.stories | length' "$PRD_JSON")
        local passing=$(jq '[.stories[] | select(.status == "passed")] | length' "$PRD_JSON")

        state_git commit -m "docs(ralph): update progress after loop completion

Summary: $passing/$total stories passing"
    fi

    # Distill learnings from run history (self-evolving loop)
    compress_progress
    prd_restore "the progress compress call"

    # Summary
    local total=$(jq '.stories | length' "$PRD_JSON")
    local passing=$(jq '[.stories[] | select(.status == "passed")] | length' "$PRD_JSON")

    log_info "Summary: $passing/$total stories passing"
}

# Run main
main
