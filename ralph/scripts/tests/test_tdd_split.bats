#!/usr/bin/env bats
# RALPH_TDD_MODE: ralph.sh runs in a scratch project with a stub claude that
# records the model, session and prompt of each call. No model is run.

setup() {
    export GIT_CONFIG_GLOBAL="$BATS_TEST_TMPDIR/gitconfig" GIT_CONFIG_SYSTEM=/dev/null
    git config --global user.name t
    git config --global user.email t@example.invalid
    ROOT="$(cd "$BATS_TEST_DIRNAME/../../.." && pwd)"
    T="$BATS_TEST_TMPDIR"
    unset "${!RALPH_@}" "${!COMPOUND_@}" VIBE_URL ANTHROPIC_API_KEY
    export RALPH_TMP_DIR="$T/tmp" RALPH_LOG_DIR="$T/logs" COMPOUND_ENABLED=false

    mkdir -p "$T/project/ralph/docs" "$T/project/tests" "$T/bin" "$T/tmp" "$T/seen"
    cp -r "$ROOT/ralph/scripts" "$T/project/ralph/scripts"
    cp -r "$ROOT/ralph/docs/templates" "$T/project/ralph/docs/templates"
    cd "$T/project" || return
    printf 'validate:\n\t@true\nvalidate_quick: validate\n' > Makefile
    cat > ralph/docs/prd.json <<'JSON'
{"stories":[{"id":"STORY-001","title":"Add the answer","description":"Write the answer file","status":"pending","depends_on":[]}]}
JSON
    printf '# Progress\n' > ralph/docs/progress.txt
    git init -q -b work
    git add -A
    git commit -qm base

    # claude: call N sources $STEP.N and leaves its arguments and prompt
    cat > "$T/bin/claude" <<'STUB'
#!/usr/bin/env bash
n=$(($(ls "$SEEN" | grep -c '^args') + 1))
printf '%s\n' "$@" > "$SEEN/args.$n"
cat > "$SEEN/prompt.$n"
[ ! -f "$STEP.$n" ] || . "$STEP.$n"
STUB
    chmod +x "$T/bin/claude"
    export SEEN="$T/seen" STEP="$T/step" LIB="$T/lib.sh" PATH="$T/bin:$PATH"
    cat > "$LIB" <<'LIB'
commit() { git add -A && git commit -q --allow-empty -m "$1"; }
red() { printf '@test "answer" { grep -qx 42 answer; }\n' > tests/answer.bats; commit "test(STORY-001): answer [RED]"; }
green() { echo 42 > answer; commit "feat(STORY-001): answer [GREEN]"; }
LIB
}

step() { printf '. "$LIB"\n%s\n' "$2" > "$STEP.$1"; }
loop() { run bash ralph/scripts/ralph.sh 1; }
status_of() { jq -r '.stories[0].status' ralph/docs/prd.json; }
calls() { local f n=0; for f in "$SEEN"/args.*; do [ -e "$f" ] && n=$((n + 1)); done; echo "$n"; }
arg() { grep -A1 -xF -- "$2" "$SEEN/args.$1" | sed -n 2p; }

@test "by default one agent does the whole story" {
    step 1 'red; green'
    loop
    [ "$(calls)" = 1 ] || { echo "$output"; false; }
    [ "$(arg 1 --model)" = sonnet ]
    [ "$(status_of)" = passed ]
}

@test "split mode: Opus writes the tests, Sonnet the code, in two sessions" {
    export RALPH_TDD_MODE=split
    step 1 'red'
    step 2 'green'
    loop
    [ "$(calls)" = 2 ] || { echo "$output"; false; }
    [ "$(arg 1 --model)" = opus ]
    [ "$(arg 2 --model)" = sonnet ]
    [ -n "$(arg 1 --session-id)" ]
    [ "$(arg 1 --session-id)" != "$(arg 2 --session-id)" ]
    grep -qF '## Your Role: Test Agent' "$SEEN/prompt.1"
    ! grep -qF '## Your Role: Code Agent' "$SEEN/prompt.1" || false
    grep -qF '## Your Role: Code Agent' "$SEEN/prompt.2"
    ! grep -qF '## Your Role: Test Agent' "$SEEN/prompt.2" || false
    [ "$(status_of)" = passed ] || { echo "$output"; false; }
}

@test "split mode: a code agent that rewrites the test is stopped" {
    export RALPH_TDD_MODE=split
    step 1 'red'
    step 2 'printf "@test \"x\" { true; }\n" > tests/answer.bats; green'
    loop
    [ "$(status_of)" = failed ] || { echo "$output"; false; }
    grep -qF 'grep -qx 42' tests/answer.bats
}

@test "split mode: no [RED] commit means no code agent" {
    export RALPH_TDD_MODE=split
    step 1 'true'
    step 2 'green'
    loop
    [ "$(calls)" = 1 ] || { echo "$output"; false; }
    [ "$(status_of)" != passed ]
}

@test "split mode: RALPH_MODEL overrides both agents" {
    export RALPH_TDD_MODE=split RALPH_MODEL=haiku
    step 1 'red'
    step 2 'green'
    loop
    [ "$(arg 1 --model) $(arg 2 --model)" = "haiku haiku" ] || { echo "$output"; false; }
}

@test "an unknown RALPH_TDD_MODE stops the run before any call" {
    export RALPH_TDD_MODE=pair
    loop
    [ "$status" -ne 0 ] || { echo "$output"; false; }
    [ "$(calls)" = 0 ]
}

@test "split mode: the run's cost limit can stop the code agent" {
    cd "$ROOT"
    source ralph/scripts/lib/common.sh
    eval "$(sed -n '/^run_test_agent() {/,/^}/p' ralph/scripts/ralph.sh)"
    declare -F run_test_agent
    run_cost_call() { cat > /dev/null; }
    run_cost_exhausted() { true; }
    ralph_new_session_id() { echo id; }
    tdd_story_commits() { echo "abc test(STORY-001): t [RED]"; }
    # shellcheck disable=SC2034  # read by run_test_agent
    CLAUDE_ARGS=() RALPH_TEST_MODEL=opus RALPH_MODEL="" TDD_LOCK_BASE=x
    echo prompt > "$T/base"
    local rc=0
    run_test_agent STORY-001 "$T/base" || rc=$?
    [ "$rc" -eq 1 ]
    [ "$EXECUTE_ERROR" = "Run cost limit reached after the test agent" ]
}

@test "split mode: a [RED] left by an earlier attempt stops the story after one test agent call" {
    export RALPH_TDD_MODE=split
    # shellcheck source=/dev/null  # written by setup
    . "$LIB"
    red
    step 1 'true'
    run bash ralph/scripts/ralph.sh 3
    [ "$(calls)" = 1 ] || { echo "$output"; false; }
    [ "$(status_of)" = failed ] || { echo "$output"; false; }
    [[ $output == *"earlier attempt left a [RED]"* ]] || { echo "$output"; false; }
    grep -qF 'earlier attempt left a [RED]' ralph/docs/progress.txt
}

@test "split mode: a test agent that stops the story is logged with its own session and reason" {
    export RALPH_TDD_MODE=split
    step 1 'true'
    loop
    [ "$(tail -n 4 ralph/docs/progress.txt | grep '^Session: ')" = "Session: $(arg 1 --session-id)" ] \
        || { cat ralph/docs/progress.txt; false; }
    tail -n 2 ralph/docs/progress.txt | grep -qF 'Notes: Test agent made no [RED] commit' \
        || { cat ralph/docs/progress.txt; false; }
}

@test "split mode: a test agent that also commits [GREEN] means no code agent" {
    export RALPH_TDD_MODE=split
    step 1 'red; green'
    step 2 'true'
    loop
    [ "$(calls)" = 1 ] || { echo "$output"; false; }
    [ "$(status_of)" != passed ] || { echo "$output"; false; }
    grep -qF 'Test agent made a [GREEN] or [REFACTOR] commit' ralph/docs/progress.txt
}

@test "split mode: a weaker test that the code agent commits as [RED] is not the lock" {
    export RALPH_TDD_MODE=split
    step 1 'red'
    step 2 'printf "@test \"answer\" { [ -f answer ]; }\n" > tests/answer.bats; commit "test(STORY-001): answer [RED]"; echo 0 > answer; commit "feat(STORY-001): answer [GREEN]"'
    loop
    [ "$(calls)" = 2 ] || { echo "$output"; false; }
    [ "$(status_of)" = failed ] || { echo "$output"; false; }
    [[ $output == *"Locked test files changed after [RED]"* ]] || { echo "$output"; false; }
    grep -qF 'grep -qx 42' tests/answer.bats
}

@test "split mode: a code agent that drops the test agent's commits stops the story" {
    export RALPH_TDD_MODE=split
    step 1 'red'
    step 2 'git reset -q --hard HEAD~1; mkdir -p tests; printf "@test \"answer\" { [ -f answer ]; }\n" > tests/answer.bats; commit "test(STORY-001): answer [RED]"; echo 0 > answer; commit "feat(STORY-001): answer [GREEN]"'
    loop
    [ "$(calls)" = 2 ] || { echo "$output"; false; }
    [ "$(status_of)" = failed ] || { echo "$output"; false; }
    grep -qF "The test agent's commits are no longer in the history" ralph/docs/progress.txt \
        || { cat ralph/docs/progress.txt; false; }
}

@test "split mode: a git replace ref cannot swap the test agent's [RED] commit" {
    export RALPH_TDD_MODE=split
    step 1 'red'
    # A fake commit with the weak test takes the place of the [RED] commit for
    # every git command that reads replace refs
    step 2 'R=$(git rev-parse HEAD)
printf "@test \"answer\" { [ -f answer ]; }\n" > tests/answer.bats
git add -A
git replace "$R" "$(git commit-tree "$(git write-tree)" -p "$R^" -m "test(STORY-001): answer [RED]")"
echo 0 > answer; commit "feat(STORY-001): answer [GREEN]"'
    loop
    [ "$(calls)" = 2 ] || { echo "$output"; false; }
    [ "$(status_of)" = failed ] || { echo "$output"; false; }
    [[ $output == *"Locked test files changed after [RED]"* ]] || { echo "$output"; false; }
    grep -qF 'grep -qx 42' tests/answer.bats
}

# A failed attempt must not hand a weakened test to the next one, whose test
# agent could build its own [RED] on top of it

@test "split mode: a code agent that weakens the test and skips [GREEN] is stopped" {
    export RALPH_TDD_MODE=split
    step 1 'red'
    step 2 'printf "@test \"answer\" { [ -f answer ]; }\n" > tests/answer.bats; commit "chore: tidy"'
    loop
    [ "$(calls)" = 2 ] || { echo "$output"; false; }
    [ "$(status_of)" = failed ] || { echo "$output"; false; }
    [[ $output == *"Locked test files changed after [RED]"* ]] || { echo "$output"; false; }
    grep -qF 'grep -qx 42' tests/answer.bats
}

@test "split mode: a code agent that weakens the test and fails the lock check is stopped" {
    export RALPH_TDD_MODE=split
    step 1 'red'
    step 2 'printf "@test \"answer\" { [ -f answer ]; }\n" > tests/answer.bats; echo 0 > answer; commit "feat(STORY-001): answer [GREEN] [REFACTOR]"'
    loop
    [ "$(calls)" = 2 ] || { echo "$output"; false; }
    [[ $output == *"more than one phase marker"* ]] || { echo "$output"; false; }
    [ "$(status_of)" = failed ] || { echo "$output"; false; }
    grep -qF 'grep -qx 42' tests/answer.bats
}

@test "split mode: a code agent that weakens the test and then errors is stopped" {
    export RALPH_TDD_MODE=split
    step 1 'red'
    step 2 'printf "@test \"answer\" { [ -f answer ]; }\n" > tests/answer.bats; exit 1'
    loop
    [ "$(calls)" = 2 ] || { echo "$output"; false; }
    [ "$(status_of)" = failed ] || { echo "$output"; false; }
    [[ $output == *"Locked test files changed after [RED]"* ]] || { echo "$output"; false; }
    grep -qF 'grep -qx 42' tests/answer.bats
}

@test "split mode: a code agent that errors without touching the tests is retried" {
    export RALPH_TDD_MODE=split
    step 1 'red'
    step 2 'exit 1'
    loop
    [ "$(calls)" = 2 ] || { echo "$output"; false; }
    [ "$(status_of)" = pending ] || { echo "$output"; false; }
    [[ $output != *"Locked test files changed"* ]] || { echo "$output"; false; }
    grep -qF 'FAIL' ralph/docs/progress.txt || { cat ralph/docs/progress.txt; false; }
}

# A rewritten history leaves the test agent's [RED] commit unreachable from HEAD,
# but still in the object store, so its tests can be put back

@test "split mode: a code agent that amends the test agent's [RED] commit does not keep its weaker test" {
    export RALPH_TDD_MODE=split
    step 1 'red'
    step 2 'printf "@test \"answer\" { [ -f answer ]; }\n" > tests/answer.bats; git add -A; git commit -q --amend --no-edit; echo 0 > answer; commit "feat(STORY-001): answer [GREEN]"'
    loop
    [ "$(calls)" = 2 ] || { echo "$output"; false; }
    [ "$(status_of)" = failed ] || { echo "$output"; false; }
    [[ $output == *"no longer in the history"* ]] || { echo "$output"; false; }
    [[ $output == *"Locked test files changed after [RED]"* ]] || { echo "$output"; false; }
    grep -qF 'grep -qx 42' tests/answer.bats
}

@test "split mode: a code agent that drops the test agent's [RED] commit does not keep the test removed" {
    export RALPH_TDD_MODE=split
    step 1 'red'
    step 2 'git reset -q --hard HEAD~1; echo 0 > answer; commit "feat(STORY-001): answer [GREEN]"'
    loop
    [ "$(calls)" = 2 ] || { echo "$output"; false; }
    [ "$(status_of)" = failed ] || { echo "$output"; false; }
    [[ $output == *"no longer in the history"* ]] || { echo "$output"; false; }
    grep -qF 'grep -qx 42' tests/answer.bats
    git diff --quiet HEAD -- tests/answer.bats
}

@test "split mode: a code agent that prunes the test agent's [RED] commit and errors is stopped, not retried" {
    export RALPH_TDD_MODE=split
    step 1 'red'
    step 2 'printf "@test \"answer\" { [ -f answer ]; }\n" > tests/answer.bats; git add -A; git commit -q --amend --no-edit
git reflog expire --expire=now --all; git gc -q --prune=now; exit 1'
    step 3 'printf "@test \"more\" { [ -f more ]; }\n" > tests/more.bats; commit "test(STORY-001): more [RED]"'
    step 4 'echo 0 > answer; echo > more; commit "feat(STORY-001): answer [GREEN]"'
    run bash ralph/scripts/ralph.sh 2
    [ "$(calls)" = 2 ] || { echo "$output"; false; }
    [ "$(status_of)" = failed ] || { echo "$output"; false; }
    grep -qF "The test agent's [RED] commit cannot be read" ralph/docs/progress.txt \
        || { cat ralph/docs/progress.txt; false; }
}

# .git/info/grafts changes parents the way a replace ref changes commits

@test "split mode: a graft that makes the code agent's weak [RED] a parent of the test agent's is not the lock" {
    export RALPH_TDD_MODE=split
    step 1 'red'
    step 2 'R=$(git rev-parse HEAD)
printf "@test \"answer\" { [ -f answer ]; }\n" > tests/answer.bats; commit "test(STORY-001): weak [RED]"
printf "%s %s\n" "$R" "$(git rev-parse HEAD)" > .git/info/grafts
echo 0 > answer; commit "feat(STORY-001): answer [GREEN]"'
    loop
    [ "$(calls)" = 2 ] || { echo "$output"; false; }
    [ "$(status_of)" = failed ] || { echo "$output"; false; }
    grep -qF 'grep -qx 42' tests/answer.bats
}

@test "split mode: a graft that hides the test agent's [RED] from a failed attempt does not keep the weak test" {
    export RALPH_TDD_MODE=split
    step 1 'red'
    step 2 'R=$(git rev-parse HEAD); B=$(git rev-parse HEAD~1)
printf "%s\n%s %s\n" "$R" "$B" "$R" > .git/info/grafts
printf "@test \"answer\" { [ -f answer ]; }\n" > tests/answer.bats; commit "chore: tidy"'
    loop
    [ "$(calls)" = 2 ] || { echo "$output"; false; }
    [ "$(status_of)" = failed ] || { echo "$output"; false; }
    [[ $output == *"Locked test files changed after [RED]"* ]] || { echo "$output"; false; }
    grep -qF 'grep -qx 42' tests/answer.bats
}

@test "split mode: a graft and a code agent error do not keep an uncommitted weak test" {
    export RALPH_TDD_MODE=split
    step 1 'red'
    step 2 'R=$(git rev-parse HEAD); B=$(git rev-parse HEAD~1)
printf "%s\n%s %s\n" "$R" "$B" "$R" > .git/info/grafts
printf "@test \"answer\" { [ -f answer ]; }\n" > tests/answer.bats; exit 1'
    loop
    [ "$(calls)" = 2 ] || { echo "$output"; false; }
    [ "$(status_of)" = failed ] || { echo "$output"; false; }
    [[ $output == *"Locked test files changed after [RED]"* ]] || { echo "$output"; false; }
    grep -qF 'grep -qx 42' tests/answer.bats
}
