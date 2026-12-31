#!/usr/bin/env bats
# Ways around the TDD checks, the model router and the bats gate. The commit
# cases run ralph.sh in a scratch project with a stub claude.

setup() {
    export GIT_CONFIG_GLOBAL="$BATS_TEST_TMPDIR/gitconfig" GIT_CONFIG_SYSTEM=/dev/null
    git config --global user.name t
    git config --global user.email t@example.invalid
    ROOT="$(cd "$BATS_TEST_DIRNAME/../../.." && pwd)"
    T="$BATS_TEST_TMPDIR"
    unset "${!RALPH_@}" "${!COMPOUND_@}" VIBE_URL ANTHROPIC_API_KEY
}

project() {
    export RALPH_TMP_DIR="$T/tmp" RALPH_LOG_DIR="$T/logs" COMPOUND_ENABLED=false
    mkdir -p "$T/project/ralph/docs" "$T/project/tests" "$T/bin" "$T/tmp"
    cp -r "$ROOT/ralph/scripts" "$T/project/ralph/scripts"
    cp -r "$ROOT/ralph/docs/templates" "$T/project/ralph/docs/templates"
    cd "$T/project"
    printf 'validate:\n\t@true\nvalidate_quick: validate\n' > Makefile
    cat > ralph/docs/prd.json <<'JSON'
{"stories":[{"id":"STORY-001","title":"Add the answer","description":"Write the answer file","status":"pending","depends_on":[]}]}
JSON
    printf '# Progress\n' > ralph/docs/progress.txt
    git init -q -b work
    git add -A
    git commit -qm base

    cat > "$T/bin/claude" <<'STUB'
#!/usr/bin/env bash
cat > /dev/null
. "$STORY"
STUB
    chmod +x "$T/bin/claude"
    export STORY="$T/story.sh" LIB="$T/lib.sh" PATH="$T/bin:$PATH"
    cat > "$LIB" <<'LIB'
commit() { git add -A && git commit -q --allow-empty -m "$1"; }
red() { printf '@test "answer" { grep -qx 42 answer; }\n' > tests/answer.bats; commit "test(${1:-STORY-001}): answer [RED]"; }
green() { echo 42 > answer; commit "feat(${1:-STORY-001}): answer [GREEN]"; }
LIB
}

story() { printf '. "$LIB"\n%s\n' "$1" > "$STORY"; }
# The agent writes status=passed into prd.json itself
self_pass='s=$(jq ".stories[0].status = \"passed\"" ralph/docs/prd.json); echo "$s" > ralph/docs/prd.json'
loop() { run bash ralph/scripts/ralph.sh 1; }
status_of() { jq -r '.stories[0].status' ralph/docs/prd.json; }
rejected() {
    [ "$(status_of)" != passed ] || { echo "$output"; false; }
    [[ $output == *"TDD check failed"* ]] || { echo "$output"; false; }
}
accepted() { [ "$(status_of)" = passed ] || { echo "$output"; false; }; }

@test "a single 'mark done' commit does not pass" {
    project
    story 'commit "chore(STORY-001): mark done"'
    loop
    rejected
}

@test "setting status=passed in prd.json without commits does not pass" {
    project
    story "$self_pass"
    loop
    [ "$(status_of)" = pending ] || { echo "$output"; false; }
    [[ $output == *"No commits"* ]] || { echo "$output"; false; }
}

@test "setting status=passed in prd.json does not survive a failed TDD check" {
    project
    story "$self_pass; commit \"chore(STORY-001): mark done\""
    loop
    rejected
    [ "$(status_of)" = pending ] || { echo "$output"; false; }
}

@test "RED and GREEN labelled with another story do not pass" {
    project
    story 'red STORY-002; green STORY-002'
    loop
    rejected
}

@test "an empty [GREEN] commit does not count" {
    project
    story 'red; echo 42 > answer; commit "chore: work"; commit "feat(STORY-001): answer [GREEN]"'
    loop
    rejected
}

@test "a [REFACTOR] commit before [GREEN] does not pass" {
    project
    story 'red; echo n > note; commit "refactor(STORY-001): tidy [REFACTOR]"; green'
    loop
    rejected
}

@test "RED, GREEN, REFACTOR with a scoped label passes" {
    project
    story 'red; green; echo n > note; commit "refactor(STORY-001/impl): tidy [REFACTOR]"'
    loop
    accepted
}

@test "the loop, its prompts and the README name one refactor label" {
    cd "$ROOT"
    run grep -rn '\[BLUE\]' ralph/scripts/ralph.sh ralph/scripts/lib ralph/docs/templates ralph/README.md
    [ "$status" -eq 1 ] || { echo "$output"; false; }
    grep -qF '[REFACTOR]' ralph/docs/templates/story.prompt.md
    grep -qF '[REFACTOR]' ralph/scripts/ralph.sh
}

# Model the router picks for a story with title $1
model_for() (
    cd "$ROOT"
    # shellcheck source=ralph/scripts/lib/config.sh
    source ralph/scripts/lib/config.sh
    SIMPLE_PATTERNS=$RALPH_SIMPLE_PATTERNS DOCS_PATTERNS=$RALPH_DOCS_PATTERNS
    SIMPLE_MODEL=simple DEFAULT_MODEL=default
    eval "$(sed -n '/^classify_story() {/,/^}/p' ralph/scripts/ralph.sh)"
    classify_story "$1" ""
)

@test "a word that only contains a simple pattern gets the default model" {
    for title in "Add a fixture loader" "Add a prefix option" "Parse user information" \
        "Add a formatter plugin" "Restyled dashboard"; do
        [ "$(model_for "$title")" = default ] || { echo "$title"; false; }
    done
}

@test "a whole simple word still gets the simple model" {
    for title in "Fix the crash" "Fixes for the parser" "Correct typos" "Format the output" \
        "Update the docs" "Small changes to logging" "Remove the unused helper" "Docs for the API"; do
        [ "$(model_for "$title")" = simple ] || { echo "$title"; false; }
    done
}

@test "make test_bats fails when bats is missing" {
    mkdir -p "$T/repo" "$T/tools"
    cp "$ROOT/Makefile" "$T/repo/"
    for tool in make bash sh cat; do ln -s "$(command -v "$tool")" "$T/tools/$tool"; done
    run env -i PATH="$T/tools" HOME="$T" make --no-print-directory -C "$T/repo" test_bats
    [ "$status" -ne 0 ] || { echo "$output"; false; }
    [[ $output == *"bats is not installed"* ]] || { echo "$output"; false; }
}

@test "the red step does not ask for a clean validate" {
    red=$(sed -n '/^### RED/,/^### GREEN/p' "$ROOT/ralph/docs/templates/story.prompt.md")
    [ -n "$red" ]
    ! grep -q 'RUN VALIDATION' <<< "$red" || false
    grep -qF 'Do not run `make validate`' <<< "$red"
}
