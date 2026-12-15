#!/usr/bin/env bats
# RALPH_RUN_COST_LIMIT: the cost limit for a whole ralph.sh run in CI mode
# (lib/run_cost.sh; docs/research/agentic-ci-hardening.md, section 3.6).
# A call whose cost cannot be read must stop the run, never count as free.
#
# Run from project root: bats ralph/scripts/tests/test_run_cost.bats
# shellcheck disable=SC2034,SC2317,SC2089,SC2090  # settings and stubs are used by the functions extracted from ralph.sh; the stub output is JSON, its quotes are meant literally
load test_helper/fail

setup() {
    BATS_TEST_TMP_DIR="$(mktemp -d)"
    export BATS_TEST_TMP_DIR
    export CALLS_FILE="$BATS_TEST_TMP_DIR/claude-calls"
    : > "$CALLS_FILE"
    mkdir -p "$BATS_TEST_TMP_DIR/bin"
    # Prints STUB_OUTPUT as the call's output and exits with STUB_RC
    cat > "$BATS_TEST_TMP_DIR/bin/claude" <<'STUB'
#!/usr/bin/env bash
echo "call scrub=$CLAUDE_CODE_SUBPROCESS_ENV_SCRUB" >> "$CALLS_FILE"
cat > /dev/null
printf '%s\n' "$STUB_OUTPUT"
exit "${STUB_RC:-0}"
STUB
    # The sandbox programs that ralph_ci_check tries; both work unless a test breaks them
    printf '#!/bin/sh\nexit 0\n' | tee "$BATS_TEST_TMP_DIR/bin/bwrap" > "$BATS_TEST_TMP_DIR/bin/socat"
    chmod +x "$BATS_TEST_TMP_DIR"/bin/*
    export PATH="$BATS_TEST_TMP_DIR/bin:$PATH"

    export RALPH_CI_MODE=true
    export RALPH_CI_TOOLS="Bash,Edit,Read"
    export RALPH_CI_ALLOWED_TOOLS="Read,Edit"
    export RALPH_CI_MAX_TURNS=40
    export RALPH_COST_LIMIT=5
    export RALPH_RUN_COST_LIMIT=10
    export RALPH_TMP_DIR="$BATS_TEST_TMP_DIR/ralph-tmp"
    unset RALPH_MODEL RALPH_PERMISSION_MODE RALPH_DESLOPIFY COMPOUND_WRITEBACK_ENABLED RALPH_DRY_RUN \
        CLAUDE_CODE_SUBPROCESS_ENV_SCRUB

    # shellcheck source=ralph/scripts/lib/common.sh
    source ralph/scripts/lib/common.sh
    # shellcheck source=ralph/scripts/lib/run_cost.sh
    source ralph/scripts/lib/run_cost.sh
}

teardown() {
    [ -d "$BATS_TEST_TMP_DIR" ] && rm -rf "$BATS_TEST_TMP_DIR"
}

# One line of `claude -p --output-format json` output with cost $1
result_json() {
    printf '{"type":"result","subtype":"success","total_cost_usd":%s,"result":"ok"}' "$1"
}

# Field $1 of the run's cost file
cost_field() {
    jq -r "$1" "$RALPH_TMP_DIR/run_cost.json"
}

claude_calls() {
    wc -l < "$CALLS_FILE" | tr -d ' '
}

load_from_ralph() {
    local fn func_src
    for fn in "$@"; do
        func_src=$(sed -n "/^${fn}() {/,/^}/p" ralph/scripts/ralph.sh)
        [ -n "$func_src" ] || fail "could not extract $fn from ralph.sh"
        eval "$func_src"
    done
}

@test "costs are added up and the run stops when they reach the limit" {
    run_cost_init
    ! run_cost_exhausted || fail "exhausted at the start"
    local log="$BATS_TEST_TMP_DIR/call.log"

    { echo "a warning on stderr"; result_json 4.25; echo; } > "$log"
    run_cost_add "$log"
    [ "$(cost_field .spent_usd)" = "4.25" ]
    [ "$(cost_field .stop_reason)" = "null" ]
    ! run_cost_exhausted || fail "exhausted at 4.25 of 10"

    result_json 5.75 > "$log"
    run_cost_add "$log"
    run_cost_exhausted || fail "not exhausted at exactly the limit"
    [ "$(cost_field .spent_usd)" = "10" ]
    [ "$(cost_field .limit_usd)" = "10" ]
    [ "$(cost_field .calls)" = "2" ]
    [ "$(cost_field .stop_reason)" = "limit reached" ]
}

@test "a call whose cost cannot be read counts as the per-call cap and stops the run" {
    local log="$BATS_TEST_TMP_DIR/call.log" output
    for output in \
        "" \
        "Killed" \
        '{"type":"result","subtype":"success"}' \
        "$(result_json '"1"')" \
        "$(result_json null)" \
        "$(result_json -3)" \
        "$(result_json nan)" \
        "$(result_json 1)"$'\n'"$(result_json 2)"
    do
        run_cost_init
        printf '%s\n' "$output" > "$log"
        run_cost_add "$log"
        [ "$(cost_field .spent_usd)" = "5" ] || fail "spent $(cost_field .spent_usd) for: $output"
        [ "$(cost_field .stop_reason)" = "unreadable cost" ] || fail "reason for: $output"
        run_cost_exhausted || fail "kept running after: $output"
    done

    run_cost_init
    run_cost_add "$BATS_TEST_TMP_DIR/no-such-log"
    run_cost_exhausted || fail "kept running without a log"
}

@test "outside CI mode nothing is counted, stopped or written" {
    unset RALPH_CI_MODE RALPH_RUN_COST_LIMIT
    run_cost_init
    run_cost_add "$BATS_TEST_TMP_DIR/no-such-log"
    ! run_cost_exhausted || fail "stopped outside CI mode"
    [ ! -e "$RALPH_TMP_DIR" ]
}

@test "fix_validation_errors starts no further attempt once the limit is reached" {
    load_from_ralph build_claude_args fix_validation_errors
    inject_shared_prompt_sections() { :; }
    adapter_env_setup() { :; }
    count_validation_errors() { echo 1; }
    run_quality_checks() { return 1; }
    make() { return 1; }
    env() { return 1; }
    set -o pipefail
    PROMPT_FILE="$BATS_TEST_TMP_DIR/prompt.md"
    echo "prompt" > "$PROMPT_FILE"
    echo "error" > "$BATS_TEST_TMP_DIR/validate.log"
    FIX_TIMEOUT=30 FIX_ERROR_THRESHOLD=10 DEFAULT_MODEL=sonnet FIX_MODEL=haiku
    STUB_OUTPUT="$(result_json 4)"
    export STUB_OUTPUT

    run_cost_init
    ! fix_validation_errors "STORY-001" "Title|Description" "$BATS_TEST_TMP_DIR/validate.log" 6 \
        || fail "reported success"
    # 4 + 4 + 4 = 12, the first sum that reaches 10
    [ "$(claude_calls)" = "3" ] || fail "$(claude_calls) calls"
    [ "$(cost_field .spent_usd)" = "12" ]
}

@test "compress_progress counts its call, keeps its log and is skipped at the limit" {
    load_from_ralph compress_progress
    PRD_JSON="$BATS_TEST_TMP_DIR/prd.json"
    PROGRESS_FILE="$BATS_TEST_TMP_DIR/progress.txt"
    RALPH_LEARNINGS_FILE="$BATS_TEST_TMP_DIR/LEARNINGS.md"
    echo '{"stories":[{"status":"passed"},{"status":"passed"},{"status":"passed"}]}' > "$PRD_JSON"
    echo "history" > "$PROGRESS_FILE"
    STUB_OUTPUT="$(result_json 10)"
    export STUB_OUTPUT STUB_RC=1

    run_cost_init
    compress_progress
    [ "$(cost_field .spent_usd)" = "10" ]
    grep -q '"total_cost_usd":10' "$RALPH_TMP_DIR/compress_progress.log"

    compress_progress
    [ "$(claude_calls)" = "1" ] || fail "called claude after the limit"
}

# A git repo with the loop, one open story and a claude that makes no commits
make_loop_repo() {
    local repo="$BATS_TEST_TMP_DIR/repo"
    mkdir -p "$repo"
    cp -r ralph Makefile "$repo/"
    cd "$repo" || return 1
    export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
    export GIT_AUTHOR_NAME=t GIT_AUTHOR_EMAIL=t@example.invalid
    export GIT_COMMITTER_NAME=t GIT_COMMITTER_EMAIL=t@example.invalid
    export RALPH_LOG_DIR="$BATS_TEST_TMP_DIR/logs"
    unset VIBE_URL RALPH_RUN_ID
    printf '%s\n' '{"project":"p","description":"d","source":"s","generated":"g","stories":[{"id":"STORY-001","title":"T","description":"D","acceptance":["a"],"files":[],"status":"pending","completed_at":null,"content_hash":"x","depends_on":[]}]}' \
        > ralph/docs/prd.json
    git init -q -b feat/test
    git add -A
    git commit -q -m init
}

@test "ralph.sh stops the whole run at the limit and exits 0" {
    make_loop_repo
    STUB_OUTPUT="$(result_json 4)"
    export STUB_OUTPUT
    run bash ralph/scripts/ralph.sh 25
    [ "$status" -eq 0 ] || fail "$output"
    [ "$(claude_calls)" = "3" ] || fail "$(claude_calls) calls: $output"
    [ "$(sort -u "$CALLS_FILE")" = "call scrub=1" ] || fail "a call ran without the env scrub"
    [ "$(cost_field .spent_usd)" = "12" ]
    [ "$(cost_field .stop_reason)" = "limit reached" ]
    [[ "$output" != *"<promise>COMPLETE</promise>"* ]]
}

@test "ralph.sh counts a story call that failed without output and stops" {
    make_loop_repo
    export STUB_OUTPUT="" STUB_RC=1
    run bash ralph/scripts/ralph.sh 25
    [ "$status" -eq 0 ] || fail "$output"
    [ "$(claude_calls)" = "1" ] || fail "$(claude_calls) calls: $output"
    [ "$(cost_field .stop_reason)" = "unreadable cost" ]
}

@test "CI mode needs a valid RALPH_RUN_COST_LIMIT" {
    local value
    for value in "" 0 -1 abc; do
        RALPH_RUN_COST_LIMIT="$value"
        run ralph_ci_check
        [ "$status" -ne 0 ] || fail "accepted '$value'"
        [[ "$output" == *RALPH_RUN_COST_LIMIT* ]] || fail "$output"
    done
}

@test "RALPH_RUN_COST_LIMIT without CI mode is refused, not ignored" {
    unset RALPH_CI_MODE
    run ralph_ci_check
    [ "$status" -ne 0 ]
    [[ "$output" == *RALPH_RUN_COST_LIMIT* ]]
    run bash ralph/scripts/parallel_ralph.sh 1 1
    [ "$status" -ne 0 ]
    [[ "$output" == *RALPH_RUN_COST_LIMIT* ]] || fail "$output"
    [ "$(claude_calls)" = "0" ]
}
