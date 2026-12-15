#!/usr/bin/env bats
# CodeFactor duplication fix: ralph.sh built the "Agent Learnings / Human
# Requests / Recent Run History / Steering Instruction" prompt sections
# twice (once in execute_story(), once in fix_validation_errors()). This
# extracts a single inject_shared_prompt_sections() function and verifies:
#   - the section-building code exists exactly once in the file (no
#     duplication left behind)
#   - both call sites use the shared function
#   - the function itself produces the right output when invoked in
#     isolation (same approach test_resume.bats uses for execute_story:
#     ralph.sh has no main guard and cannot be sourced directly)
# Run from project root: bats ralph/scripts/tests/test_prompt_sections.bats

load test_helper/fail

setup() {
    BATS_TEST_TMP_DIR="$(mktemp -d)"
    export BATS_TEST_TMP_DIR
    unset RALPH_CI_MODE RALPH_REQUESTS_ENABLED
    # shellcheck source=ralph/scripts/lib/common.sh
    source ralph/scripts/lib/common.sh  # ralph_ci_mode
}

teardown() {
    [ -d "$BATS_TEST_TMP_DIR" ] && rm -rf "$BATS_TEST_TMP_DIR"
}

@test "inject_shared_prompt_sections is defined exactly once in ralph.sh" {
    count=$(grep -c '^inject_shared_prompt_sections() {' ralph/scripts/ralph.sh)
    [ "$count" -eq 1 ]
}

@test "the four prompt sections are built in only one place (no duplication)" {
    # Each marker comment must appear exactly once now that both call sites
    # share one function, instead of twice (once per call site) before.
    for marker in \
        "# Inject accumulated learnings" \
        "# Inject human requests" \
        "# Inject recent run history for self-correction" \
        "# Inject ad-hoc steering instruction"
    do
        count=$(grep -c -- "$marker" ralph/scripts/ralph.sh)
        [ "$count" -eq 1 ] || \
            fail "marker '$marker' appears $count times, expected 1"
    done
}

@test "execute_story calls the shared prompt-section function" {
    awk '/^execute_story\(\)/{flag=1} flag{print} flag && /^}/{exit}' ralph/scripts/ralph.sh \
        | grep -q 'inject_shared_prompt_sections'
}

@test "fix_validation_errors calls the shared prompt-section function" {
    awk '/^fix_validation_errors\(\)/{flag=1} flag{print} flag && /^}/{exit}' ralph/scripts/ralph.sh \
        | grep -q 'inject_shared_prompt_sections'
}

@test "inject_shared_prompt_sections renders all four sections in order when sourced" {
    # Extract the real function body from ralph.sh and eval it in isolation,
    # same technique as test_resume.bats' log_progress test but against the
    # actual source instead of a hand-copied stand-in.
    func_src=$(sed -n '/^inject_shared_prompt_sections() {/,/^}/p' ralph/scripts/ralph.sh)
    [ -n "$func_src" ] || fail "could not extract inject_shared_prompt_sections from ralph.sh"

    RALPH_LEARNINGS_FILE="$BATS_TEST_TMP_DIR/LEARNINGS.md"
    RALPH_REQUESTS_FILE="$BATS_TEST_TMP_DIR/REQUESTS.md"
    PROGRESS_FILE="$BATS_TEST_TMP_DIR/progress.txt"
    echo "learning-marker" > "$RALPH_LEARNINGS_FILE"
    echo "request-marker" > "$RALPH_REQUESTS_FILE"
    echo "progress-marker" > "$PROGRESS_FILE"
    RALPH_INSTRUCTION="steering-marker"

    output=$(
        export RALPH_LEARNINGS_FILE RALPH_REQUESTS_FILE PROGRESS_FILE RALPH_INSTRUCTION
        eval "$func_src"
        inject_shared_prompt_sections
    )

    # All four markers present...
    [[ "$output" == *"learning-marker"* ]] || fail "missing learnings content"
    [[ "$output" == *"request-marker"* ]] || fail "missing requests content"
    [[ "$output" == *"progress-marker"* ]] || fail "missing progress content"
    [[ "$output" == *"steering-marker"* ]] || fail "missing steering instruction content"

    # ...in the documented order.
    order=$(echo "$output" | grep -nE '^## (Agent Learnings|Human Requests|Recent Run History|Steering Instruction)$' | cut -d: -f2)
    expected=$'## Agent Learnings\n## Human Requests\n## Recent Run History\n## Steering Instruction'
    [ "$order" = "$expected" ]
}

@test "inject_shared_prompt_sections appends compound context after the learnings when present" {
    func_src=$(sed -n '/^inject_shared_prompt_sections() {/,/^}/p' ralph/scripts/ralph.sh)
    [ -n "$func_src" ] || fail "could not extract inject_shared_prompt_sections from ralph.sh"

    RALPH_LEARNINGS_FILE="$BATS_TEST_TMP_DIR/LEARNINGS.md"
    COMPOUND_CONTEXT_FILE="$BATS_TEST_TMP_DIR/compound-context.md"
    echo "learning-marker" > "$RALPH_LEARNINGS_FILE"
    printf '## Compound Learnings (cross-repo, read-only)\ncompound-marker\n' > "$COMPOUND_CONTEXT_FILE"

    output=$(
        export RALPH_LEARNINGS_FILE COMPOUND_CONTEXT_FILE
        eval "$func_src"
        inject_shared_prompt_sections
    )

    [[ "$output" == *"compound-marker"* ]] || fail "missing compound context"
    order=$(echo "$output" | grep -oE '^## (Agent|Compound) Learnings')
    expected=$'## Agent Learnings\n## Compound Learnings'
    [ "$order" = "$expected" ]
}

# Prompt sections rendered with only a learnings and a requests file present
render_with_requests() {
    local func_src
    func_src=$(sed -n '/^inject_shared_prompt_sections() {/,/^}/p' ralph/scripts/ralph.sh)
    [ -n "$func_src" ] || fail "could not extract inject_shared_prompt_sections from ralph.sh"
    echo "learning-marker" > "$BATS_TEST_TMP_DIR/LEARNINGS.md"
    echo "request-marker" > "$BATS_TEST_TMP_DIR/REQUESTS.md"
    (
        export RALPH_LEARNINGS_FILE="$BATS_TEST_TMP_DIR/LEARNINGS.md"
        export RALPH_REQUESTS_FILE="$BATS_TEST_TMP_DIR/REQUESTS.md"
        eval "$func_src"
        inject_shared_prompt_sections
    )
}

@test "REQUESTS.md is injected by default and with RALPH_REQUESTS_ENABLED=true" {
    output=$(render_with_requests)
    [[ "$output" == *"request-marker"* ]] || fail "not injected by default"
    output=$(RALPH_REQUESTS_ENABLED=true render_with_requests)
    [[ "$output" == *"request-marker"* ]] || fail "not injected with true"
}

@test "any other RALPH_REQUESTS_ENABLED value skips REQUESTS.md and keeps the learnings" {
    local value
    for value in false no 0 True; do
        output=$(RALPH_REQUESTS_ENABLED="$value" render_with_requests)
        [[ "$output" != *"request-marker"* ]] || fail "injected with '$value'"
        [[ "$output" != *"Human Requests"* ]] || fail "heading left with '$value'"
        [[ "$output" == *"learning-marker"* ]] || fail "learnings lost with '$value'"
    done
}

@test "CI mode never injects REQUESTS.md" {
    output=$(RALPH_CI_MODE=true RALPH_REQUESTS_ENABLED=true render_with_requests)
    [[ "$output" != *"request-marker"* ]] || fail "injected in CI mode"
    [[ "$output" == *"learning-marker"* ]] || fail "learnings lost in CI mode"
}
