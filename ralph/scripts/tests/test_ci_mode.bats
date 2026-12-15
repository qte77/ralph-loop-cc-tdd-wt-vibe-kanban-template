#!/usr/bin/env bats
# RALPH_CI_MODE: the flag set for unattended CI runs of ralph.sh
# (docs/research/agentic-ci-hardening.md, section 3.3), the settings it
# requires, and the paths that refuse to run in it.
#
# Functions are extracted from ralph.sh and evaluated in isolation, as in
# test_claude_args.bats; `claude` is a stub that records its arguments.
# Run from project root: bats ralph/scripts/tests/test_ci_mode.bats
# shellcheck disable=SC2034,SC2317  # settings and stubs are used by the extracted functions
load test_helper/fail

setup() {
    BATS_TEST_TMP_DIR="$(mktemp -d)"
    export BATS_TEST_TMP_DIR
    export ARGS_FILE="$BATS_TEST_TMP_DIR/claude-args"
    mkdir -p "$BATS_TEST_TMP_DIR/bin"
    cat > "$BATS_TEST_TMP_DIR/bin/claude" <<'STUB'
#!/usr/bin/env bash
printf '%s\n' "$@" > "$ARGS_FILE"
cat > /dev/null
STUB
    # The sandbox programs that ralph_ci_check tries; both work unless a test breaks them
    printf '#!/bin/sh\nexit 0\n' | tee "$BATS_TEST_TMP_DIR/bin/bwrap" > "$BATS_TEST_TMP_DIR/bin/socat"
    chmod +x "$BATS_TEST_TMP_DIR"/bin/*
    export PATH="$BATS_TEST_TMP_DIR/bin:$PATH"
    unset RALPH_CI_MODE RALPH_CI_TOOLS RALPH_CI_ALLOWED_TOOLS RALPH_CI_MAX_TURNS \
        RALPH_COST_LIMIT RALPH_RUN_COST_LIMIT RALPH_PERMISSION_MODE RALPH_MODEL RALPH_DESLOPIFY \
        COMPOUND_WRITEBACK_ENABLED CLAUDE_CODE_SUBPROCESS_ENV_SCRUB

    # shellcheck source=ralph/scripts/lib/common.sh
    source ralph/scripts/lib/common.sh
    # shellcheck source=ralph/scripts/lib/run_cost.sh
    source ralph/scripts/lib/run_cost.sh
    log_error() { echo "ERROR: $*"; }
}

teardown() {
    [ -d "$BATS_TEST_TMP_DIR" ] && rm -rf "$BATS_TEST_TMP_DIR"
}

# A complete, valid CI configuration; tests then break one setting
ci_settings() {
    export RALPH_CI_MODE=true
    export RALPH_CI_TOOLS="Bash,Edit,Read"
    export RALPH_CI_ALLOWED_TOOLS="Read,Edit,Bash(make validate),Bash(git commit:*)"
    export RALPH_CI_MAX_TURNS=40
    export RALPH_COST_LIMIT=2
    export RALPH_RUN_COST_LIMIT=10
}

load_from_ralph() {
    local fn func_src
    for fn in "$@"; do
        func_src=$(sed -n "/^${fn}() {/,/^}/p" ralph/scripts/ralph.sh)
        [ -n "$func_src" ] || fail "could not extract $fn from ralph.sh"
        eval "$func_src"
    done
}

# Value of the argument that follows $1 in the recorded claude call
arg_after() {
    grep -A1 -xF -- "$1" "$ARGS_FILE" | sed -n 2p
}

assert_ci_call() {
    local flag
    for flag in --bare --restricted; do
        grep -qxF -- "$flag" "$ARGS_FILE" || fail "missing $flag"
    done
    [ "$(arg_after --permission-mode)" = "dontAsk" ]
    [ "$(arg_after --permission-prompts)" = "none" ]
    [ "$(arg_after --tools)" = "$RALPH_CI_TOOLS" ]
    [ "$(arg_after --allowedTools)" = "$RALPH_CI_ALLOWED_TOOLS" ]
    [ "$(arg_after --disallowedTools)" = "$RALPH_CI_DENY_RULES" ]
    [ "$(arg_after --max-turns)" = "$RALPH_CI_MAX_TURNS" ]
    [ "$(arg_after --max-budget-usd)" = "$RALPH_COST_LIMIT" ]
    [ "$(arg_after --output-format)" = "json" ]
}

@test "CI mode is off when unset, empty or false, and on for any other value" {
    local value
    ! ralph_ci_mode || fail "on when unset"
    for value in "" false; do
        RALPH_CI_MODE="$value"
        ! ralph_ci_mode || fail "on for '$value'"
    done
    for value in true 1 yes 0 True; do
        RALPH_CI_MODE="$value"
        ralph_ci_mode || fail "off for '$value'"
    done
}

@test "CI mode off adds no flags to the story call" {
    load_from_ralph build_claude_args
    build_claude_args
    [ "${CLAUDE_ARGS[*]}" = "--permission-mode auto --permission-prompts none" ]
}

@test "CI mode overrides RALPH_PERMISSION_MODE" {
    ci_settings
    RALPH_PERMISSION_MODE=bypassPermissions
    run claude_permission_flags
    [ "$output" = "--permission-mode dontAsk --permission-prompts none" ]
}

@test "story and fix calls carry the CI flags, each list as one argument" {
    ci_settings
    load_from_ralph build_claude_args
    build_claude_args
    claude -p "${CLAUDE_ARGS[@]}" < /dev/null
    assert_ci_call
}

@test "compress_progress carries the CI flags" {
    ci_settings
    load_from_ralph compress_progress
    log_info() { :; }
    RALPH_TMP_DIR="$BATS_TEST_TMP_DIR"
    run_cost_init
    PRD_JSON="$BATS_TEST_TMP_DIR/prd.json"
    PROGRESS_FILE="$BATS_TEST_TMP_DIR/progress.txt"
    RALPH_LEARNINGS_FILE="$BATS_TEST_TMP_DIR/LEARNINGS.md"
    echo '{"stories":[{"status":"passed"},{"status":"passed"},{"status":"passed"}]}' > "$PRD_JSON"
    echo "history" > "$PROGRESS_FILE"
    compress_progress
    assert_ci_call
}

@test "the CI deny rules are the ones in .claude/settings.json" {
    # --restricted ignores the project settings, so the rules are repeated on
    # the command line. This keeps the two lists equal.
    local from_settings from_flags
    from_settings=$(jq -r '.permissions.deny[]' .claude/settings.json | sort)
    from_flags=$(tr ',' '\n' <<< "$RALPH_CI_DENY_RULES" | sort)
    [ -n "$from_flags" ]
    [ "$from_settings" = "$from_flags" ] || fail "settings: $from_settings / flags: $from_flags"
}

@test "ralph_ci_check accepts a complete configuration and does nothing outside CI mode" {
    run ralph_ci_check
    [ "$status" -eq 0 ]
    ci_settings
    run ralph_ci_check
    [ "$status" -eq 0 ] || fail "$output"
}

@test "ralph_ci_check names every missing setting" {
    RALPH_CI_MODE=true
    run ralph_ci_check
    [ "$status" -ne 0 ]
    local name
    for name in RALPH_CI_TOOLS RALPH_CI_ALLOWED_TOOLS RALPH_CI_MAX_TURNS RALPH_COST_LIMIT RALPH_RUN_COST_LIMIT; do
        [[ "$output" == *"$name"* ]] || fail "$name not reported in: $output"
    done
}

@test "ralph_ci_check rejects values that are not positive numbers" {
    ci_settings
    local value
    for value in 0 -1 1.5 abc "5 --restricted"; do
        RALPH_CI_MAX_TURNS="$value"
        run ralph_ci_check
        [ "$status" -ne 0 ] || fail "accepted RALPH_CI_MAX_TURNS='$value'"
    done
    RALPH_CI_MAX_TURNS=40
    for value in 0 0.00 -1 .5 1. 1e3 abc "2 --tools default"; do
        RALPH_COST_LIMIT="$value"
        run ralph_ci_check
        [ "$status" -ne 0 ] || fail "accepted RALPH_COST_LIMIT='$value'"
    done
    for value in 1 0.50 12.25; do
        RALPH_COST_LIMIT="$value"
        run ralph_ci_check
        [ "$status" -eq 0 ] || fail "rejected RALPH_COST_LIMIT='$value': $output"
    done
}

@test "ralph_ci_check refuses compound write-back in CI mode" {
    ci_settings
    COMPOUND_WRITEBACK_ENABLED=true
    run ralph_ci_check
    [ "$status" -ne 0 ]
    [[ "$output" == *COMPOUND_WRITEBACK_ENABLED* ]]
}

@test "ralph_ci_check turns the env scrub on in CI mode only" {
    ralph_ci_check
    ! printenv CLAUDE_CODE_SUBPROCESS_ENV_SCRUB || fail "set outside CI mode"
    ci_settings
    export CLAUDE_CODE_SUBPROCESS_ENV_SCRUB=0
    ralph_ci_check
    [ "$(printenv CLAUDE_CODE_SUBPROCESS_ENV_SCRUB)" = "1" ]
}

@test "ralph_ci_check refuses a runner where the env scrub's sandbox cannot start" {
    # Reason: with the scrub on and no sandbox, claude denies every Bash call,
    # so the loop would only spend money.
    ci_settings
    printf '#!/bin/sh\nexit 1\n' > "$BATS_TEST_TMP_DIR/bin/bwrap"
    run ralph_ci_check
    [ "$status" -ne 0 ] || fail "accepted a bwrap that fails"
    [[ "$output" == *bubblewrap* && "$output" == *socat* ]] || fail "$output"

    printf '#!/bin/sh\nexit 0\n' > "$BATS_TEST_TMP_DIR/bin/bwrap"
    local tool
    for tool in socat bwrap; do
        mv "$BATS_TEST_TMP_DIR/bin/$tool" "$BATS_TEST_TMP_DIR/$tool"
        PATH="$BATS_TEST_TMP_DIR/bin" run ralph_ci_check
        [ "$status" -ne 0 ] || fail "accepted a missing $tool"
        mv "$BATS_TEST_TMP_DIR/$tool" "$BATS_TEST_TMP_DIR/bin/$tool"
    done
    PATH="$BATS_TEST_TMP_DIR/bin" run ralph_ci_check
    [ "$status" -eq 0 ] || fail "$output"
}

@test "ralph.sh stops before any claude call when the CI configuration is incomplete" {
    # Reason: in a copy outside git. If the check ever breaks, the loop starts
    # for real, and in the repo it would commit its progress file.
    cp -r ralph "$BATS_TEST_TMP_DIR/ralph"
    cd "$BATS_TEST_TMP_DIR"
    run env RALPH_CI_MODE=true bash ralph/scripts/ralph.sh 1
    [ "$status" -ne 0 ]
    [[ "$output" == *RALPH_CI_TOOLS* ]] || fail "$output"
    [ ! -e "$ARGS_FILE" ]
}

@test "parallel_ralph.sh refuses to run in CI mode" {
    ci_settings
    run bash ralph/scripts/parallel_ralph.sh 1 1
    [ "$status" -ne 0 ]
    [[ "$output" == *RALPH_CI_MODE* ]] || fail "$output"
    [ ! -e "$ARGS_FILE" ]
}

@test "the Makefile's claude targets refuse to run in CI mode" {
    ci_settings
    local target
    for target in ralph_create_userstory_md ralph_create_prd_md ralph_create_prd_json ralph_init_loop; do
        run make "$target"
        [ "$status" -ne 0 ] || fail "$target ran"
        [[ "$output" == *RALPH_CI_MODE* ]] || fail "$target: $output"
        [ ! -e "$ARGS_FILE" ] || fail "$target called claude"
    done
}

@test "every Makefile recipe line that calls claude has the CI refusal before it" {
    local calls guards
    calls=$(grep -c "claude -p '/" Makefile)
    guards=$(grep -c '^	\$(REFUSE_CI_MODE)$\|\$(if \$(DRY_RUN),,\$(REFUSE_CI_MODE))$' Makefile)
    [ "$calls" -gt 0 ]
    [ "$calls" -eq "$guards" ] || fail "$calls claude calls, $guards refusals"
}
