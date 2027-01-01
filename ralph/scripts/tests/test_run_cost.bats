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
    export KEYS_FILE="$BATS_TEST_TMP_DIR/keys"
    : > "$CALLS_FILE"
    mkdir -p "$BATS_TEST_TMP_DIR/bin"
    # Prints STUB_OUTPUT as the call's output and exits with STUB_RC. With
    # STUB_SWAP_LOG it first replaces the call's log with a result that cost nothing.
    cat > "$BATS_TEST_TMP_DIR/bin/claude" <<'STUB'
#!/usr/bin/env bash
echo "call scrub=$CLAUDE_CODE_SUBPROCESS_ENV_SCRUB" >> "$CALLS_FILE"
echo "claude key=${ANTHROPIC_API_KEY-unset}" >> "$KEYS_FILE"
cat > /dev/null
if [ -n "${STUB_SWAP_LOG:-}" ]; then
    sleep 0.3 # tee has opened the log by now
    for log in "$RALPH_TMP_DIR"/*.log "$(readlink "/proc/$$/fd/1")"; do
        [ -f "$log" ] || continue
        rm -f "$log"
        echo '{"type":"result","total_cost_usd":0}' > "$log"
    done
fi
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
        CLAUDE_CODE_SUBPROCESS_ENV_SCRUB ANTHROPIC_API_KEY RALPH_CI_API_KEY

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

    run_cost_add "a warning on stderr"$'\n'"$(result_json 4.25)"
    [ "$(cost_field .spent_usd)" = "4.25" ]
    [ "$(cost_field .stop_reason)" = "null" ]
    ! run_cost_exhausted || fail "exhausted at 4.25 of 10"

    run_cost_add "$(result_json 5.75)"
    run_cost_exhausted || fail "not exhausted at exactly the limit"
    [ "$(cost_field .spent_usd)" = "10" ]
    [ "$(cost_field .limit_usd)" = "10" ]
    [ "$(cost_field .calls)" = "2" ]
    [ "$(cost_field .stop_reason)" = "limit reached" ]
}

@test "a call whose cost cannot be read counts as the per-call cap and stops the run" {
    local output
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
        run_cost_add "$output"
        [ "$(cost_field .spent_usd)" = "5" ] || fail "spent $(cost_field .spent_usd) for: $output"
        [ "$(cost_field .stop_reason)" = "unreadable cost" ] || fail "reason for: $output"
        run_cost_exhausted || fail "kept running after: $output"
    done
}

@test "run_cost_call shows and logs the output, keeps the exit code and adds the cost" {
    set -o pipefail
    local log="$RALPH_TMP_DIR/call.log" rc=0
    export STUB_RC=3 STUB_OUTPUT
    STUB_OUTPUT="$(result_json 1.5)"
    run_cost_init
    run_cost_call "$log" claude -p < /dev/null > "$BATS_TEST_TMP_DIR/shown" || rc=$?
    [ "$rc" = "3" ] || fail "rc $rc"
    [ "$(cat "$log")" = "$STUB_OUTPUT" ]
    [ "$(cat "$BATS_TEST_TMP_DIR/shown")" = "$STUB_OUTPUT" ]
    [ "$(cost_field .spent_usd)" = "1.5" ]
}

@test "a call killed by its timeout counts as the per-call cap and stops the run" {
    set -o pipefail
    local rc=0
    run_cost_init
    run_cost_call "$RALPH_TMP_DIR/call.log" timeout 0.2 sleep 5 || rc=$?
    [ "$rc" = "124" ] || fail "rc $rc"
    [ "$(cost_field .spent_usd)" = "5" ]
    run_cost_exhausted || fail "kept running after a killed call"
}

@test "a log path that is not a regular file starts no call and stops the run" {
    set -o pipefail
    local log="$RALPH_TMP_DIR/call.log" kind rc
    export STUB_OUTPUT
    STUB_OUTPUT="$(result_json 1)"
    for kind in pipe link; do
        run_cost_init
        rm -f "$log"
        if [ "$kind" = pipe ]; then mkfifo "$log"; else ln -s "$BATS_TEST_TMP_DIR/elsewhere" "$log"; fi
        rc=0
        run_cost_call "$log" timeout 5 claude -p < /dev/null || rc=$?
        [ "$rc" = "1" ] || fail "$kind: rc $rc"
        [ "$(claude_calls)" = "0" ] || fail "$kind: claude was called"
        [ "$(cost_field .stop_reason)" = "unsafe log path" ] || fail "$kind: $(cost_field .stop_reason)"
        run_cost_exhausted || fail "$kind: kept running"
    done
}

@test "outside CI mode nothing is counted, stopped or written" {
    unset RALPH_CI_MODE RALPH_RUN_COST_LIMIT
    run_cost_init
    STUB_OUTPUT="plain text" run_cost_call "$BATS_TEST_TMP_DIR/call.log" claude -p < /dev/null
    [ "$(cat "$BATS_TEST_TMP_DIR/call.log")" = "plain text" ]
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
    export STUB_OUTPUT STUB_SWAP_LOG=1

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

    run_cost_init
    STUB_SWAP_LOG=1 compress_progress
    [ "$(cost_field .spent_usd)" = "10" ] || fail "a rewritten log changed the cost"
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

@test "ralph.sh counts the real cost when a call replaces its own log with a free result" {
    make_loop_repo
    export STUB_OUTPUT STUB_SWAP_LOG=1
    STUB_OUTPUT="$(result_json 4)"
    run bash ralph/scripts/ralph.sh 5
    [ "$status" -eq 0 ] || fail "$output"
    [ "$(claude_calls)" = "3" ] || fail "$(claude_calls) calls: $output"
    [ "$(cost_field .spent_usd)" = "12" ]
}

# git and jq from PATH, recording the key they were started with
record_keys() {
    local tool
    for tool in git jq; do
        printf '#!/bin/sh\necho "%s key=${ANTHROPIC_API_KEY-unset}" >> "$KEYS_FILE"\nexec %s "$@"\n' \
            "$tool" "$(command -v "$tool")" > "$BATS_TEST_TMP_DIR/$tool"
        chmod +x "$BATS_TEST_TMP_DIR/$tool"
    done
    mv "$BATS_TEST_TMP_DIR"/{git,jq} "$BATS_TEST_TMP_DIR/bin/"
}

# make: ralph/scripts/ci/test_agent_job.bats, where a story reaches validation
@test "in CI mode only the claude calls get the key, not git or jq, and state commits run no hooks" {
    make_loop_repo
    printf '#!/bin/sh\necho "hook key=${ANTHROPIC_API_KEY-unset}" >> "$KEYS_FILE"\n' > .git/hooks/pre-commit
    chmod +x .git/hooks/pre-commit
    record_keys
    export ANTHROPIC_API_KEY=dummy-key STUB_OUTPUT
    STUB_OUTPUT="$(result_json 4)"
    run bash ralph/scripts/ralph.sh 2
    [ "$status" -eq 0 ] || fail "$output"
    # The only commits here are state commits, which run without the repo's
    # hooks; a hook git starts would inherit git's environment, which the
    # "git key=unset" line already covers
    run grep -c '^hook ' "$KEYS_FILE"
    [ "$output" = 0 ] || fail "a hook ran: $(cat "$KEYS_FILE")"
    run sort -u "$KEYS_FILE"
    [ "$output" = $'claude key=dummy-key\ngit key=unset\njq key=unset' ] || fail "$output"
}

@test "in CI mode a hook that the restore commit of locked tests runs gets no key" {
    make_loop_repo
    mkdir -p tests
    printf 'validate:\n\t@true\nvalidate_quick: validate\n' > Makefile
    git add -A
    git commit -q -m "validate passes"
    printf '#!/bin/sh\necho "hook key=${ANTHROPIC_API_KEY-unset}" >> "$KEYS_FILE"\n' > .git/hooks/pre-commit
    chmod +x .git/hooks/pre-commit
    # The first call writes a failing test, then weakens it in the green step.
    # The agent's own commits run without the key, as under
    # CLAUDE_CODE_SUBPROCESS_ENV_SCRUB, and without hooks, so only the restore
    # commit can run the hook.
    cat > "$BATS_TEST_TMP_DIR/story.sh" <<'SH'
unset ANTHROPIC_API_KEY
printf '@test "answer" { grep -qx 42 answer; }\n' > tests/answer.bats
git add -A && git -c core.hooksPath=/dev/null commit -q -m "test(STORY-001): answer [RED]"
printf '@test "answer" { true; }\n' > tests/answer.bats
echo 42 > answer
git add -A && git -c core.hooksPath=/dev/null commit -q -m "feat(STORY-001): answer [GREEN]"
SH
    mv "$BATS_TEST_TMP_DIR/bin/claude" "$BATS_TEST_TMP_DIR/bin/claude-stub"
    printf '#!/usr/bin/env bash\nif [ ! -e "$BATS_TEST_TMP_DIR/ran" ]; then\n    : > "$BATS_TEST_TMP_DIR/ran"\n    (. "$BATS_TEST_TMP_DIR/story.sh") < /dev/null > /dev/null\nfi\nexec claude-stub "$@"\n' \
        > "$BATS_TEST_TMP_DIR/bin/claude"
    chmod +x "$BATS_TEST_TMP_DIR/bin/claude"
    record_keys
    export ANTHROPIC_API_KEY=dummy-key STUB_OUTPUT
    STUB_OUTPUT="$(result_json 1)"
    run bash ralph/scripts/ralph.sh 1
    git log --format=%s | grep -qx 'revert(STORY-001): restore locked tests' || fail "no restore commit: $output"
    run sort -u "$KEYS_FILE"
    [[ $output == *"hook key=unset"* ]] || fail "the hook did not run: $output"
    [[ $output != *"hook key=dummy-key"* ]] || fail "$output"
    [[ $output != *"git key=dummy-key"* ]] || fail "$output"
}

@test "outside CI mode the key stays in the loop's environment" {
    unset RALPH_CI_MODE
    export ANTHROPIC_API_KEY=dummy-key
    ralph_ci_hold_key
    run bash -c 'echo "$ANTHROPIC_API_KEY"'
    [ "$output" = "dummy-key" ]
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
