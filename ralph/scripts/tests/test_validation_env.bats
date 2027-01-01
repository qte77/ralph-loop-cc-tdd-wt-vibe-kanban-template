#!/usr/bin/env bats
# The loop's own validation runs project code (tests, build scripts) that an
# agent may have written, so it must not see ANTHROPIC_API_KEY.
#
# `make` is a stub on PATH that records its target and the key it can see.
# Run from project root: bats ralph/scripts/tests/test_validation_env.bats
# shellcheck disable=SC2034,SC2317  # settings and stubs are used by the functions extracted from ralph.sh
load test_helper/fail

setup() {
    BATS_TEST_TMP_DIR="$(mktemp -d)"
    export BATS_TEST_TMP_DIR
    export SEEN_FILE="$BATS_TEST_TMP_DIR/seen"
    mkdir -p "$BATS_TEST_TMP_DIR/bin"
    cat > "$BATS_TEST_TMP_DIR/bin/make" <<'STUB'
#!/usr/bin/env bash
echo "$1 key=${ANTHROPIC_API_KEY-unset} other=${PROJECT_SETTING-unset}" >> "$SEEN_FILE"
exit "${MAKE_RC:-0}"
STUB
    cat > "$BATS_TEST_TMP_DIR/bin/claude" <<'STUB'
#!/usr/bin/env bash
echo "claude key=${ANTHROPIC_API_KEY-unset}" >> "$SEEN_FILE"
cat > /dev/null
STUB
    chmod +x "$BATS_TEST_TMP_DIR/bin/make" "$BATS_TEST_TMP_DIR/bin/claude"
    export PATH="$BATS_TEST_TMP_DIR/bin:$PATH"
    export ANTHROPIC_API_KEY="dummy-key" PROJECT_SETTING="kept"

    # shellcheck source=ralph/scripts/lib/common.sh
    source ralph/scripts/lib/common.sh
    # shellcheck source=ralph/scripts/lib/run_cost.sh
    source ralph/scripts/lib/run_cost.sh
    local fn func_src
    for fn in build_claude_args run_quality_checks fix_validation_errors; do
        func_src=$(sed -n "/^${fn}() {/,/^}/p" ralph/scripts/ralph.sh)
        [ -n "$func_src" ] || fail "could not extract $fn from ralph.sh"
        eval "$func_src"
    done
    log_info() { :; }
    log_warn() { :; }
    log_error() { :; }
    inject_shared_prompt_sections() { :; }
    adapter_env_setup() { :; }
    count_validation_errors() { echo 1; }
    prd_restore() { :; }

    RALPH_TMP_DIR="$BATS_TEST_TMP_DIR"
    PROMPT_FILE="$BATS_TEST_TMP_DIR/prompt.md"
    echo "prompt" > "$PROMPT_FILE"
    echo "error" > "$BATS_TEST_TMP_DIR/validate.log"
    VALIDATION_TIMEOUT=30
    FIX_TIMEOUT=30
    FIX_ERROR_THRESHOLD=10
    DEFAULT_MODEL="sonnet"
    FIX_MODEL="haiku"
    unset RALPH_MODEL RALPH_PERMISSION_MODE RALPH_COST_LIMIT RALPH_DESLOPIFY RALPH_CI_MODE
}

teardown() {
    [ -d "$BATS_TEST_TMP_DIR" ] && rm -rf "$BATS_TEST_TMP_DIR"
}

@test "run_quality_checks hides ANTHROPIC_API_KEY from make and keeps the rest of the environment" {
    run_quality_checks "$BATS_TEST_TMP_DIR/out.log"
    [ "$(cat "$SEEN_FILE")" = "validate key=unset other=kept" ] || fail "$(cat "$SEEN_FILE")"
}

@test "run_quality_checks still fails when make validate fails" {
    set -o pipefail
    export MAKE_RC=2
    run run_quality_checks "$BATS_TEST_TMP_DIR/out.log"
    [ "$status" -ne 0 ]
}

@test "the quick and full validation after a fix hide the key, the fix call keeps it" {
    fix_validation_errors "STORY-001" "Title|Description" "$BATS_TEST_TMP_DIR/validate.log" 2
    local expected
    expected=$'claude key=dummy-key\nvalidate_quick key=unset other=kept\nvalidate key=unset other=kept'
    [ "$(cat "$SEEN_FILE")" = "$expected" ] || fail "$(cat "$SEEN_FILE")"
}
