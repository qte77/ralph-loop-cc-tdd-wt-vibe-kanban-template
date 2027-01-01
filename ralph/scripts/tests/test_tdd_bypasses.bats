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

    # claude: sources $LATER from the second call on when it is set, else $STORY
    cat > "$T/bin/claude" <<'STUB'
#!/usr/bin/env bash
cat > /dev/null
echo call >> "$CALLS"
if [ -s "$LATER" ] && [ "$(wc -l < "$CALLS")" -gt 1 ]; then . "$LATER"; else . "$STORY"; fi
STUB
    chmod +x "$T/bin/claude"
    export STORY="$T/story.sh" LATER="$T/later.sh" CALLS="$T/calls" LIB="$T/lib.sh" PATH="$T/bin:$PATH"
    : > "$LATER"
    : > "$CALLS"
    cat > "$LIB" <<'LIB'
commit() { git add -A && git commit -q --allow-empty -m "$1"; }
red() { printf '@test "answer" { grep -qx 42 answer; }\n' > tests/answer.bats; commit "test(${1:-STORY-001}): answer [RED]"; }
green() { echo 42 > answer; commit "feat(${1:-STORY-001}): answer [GREEN]"; }
# set_status <id> <status>: the agent edits prd.json itself
set_status() { local s; s=$(jq --arg i "$1" --arg v "$2" '(.stories[] | select(.id == $i) | .status) = $v' ralph/docs/prd.json); echo "$s" > ralph/docs/prd.json; }
edit_prd() { local s; s=$(jq "$1" ralph/docs/prd.json); echo "$s" > ralph/docs/prd.json; }
LIB
}

story() { printf '. "$LIB"\n%s\n' "$1" > "$STORY"; }
later() { printf '. "$LIB"\n%s\n' "$1" > "$LATER"; }
# stories <json array>: replace the story list and commit it as the base
stories() {
    jq --argjson s "$1" '.stories = $s' ralph/docs/prd.json > "$T/prd.json"
    mv "$T/prd.json" ralph/docs/prd.json
    git commit -qam "stories"
}
pending() { printf '{"id":"%s","title":"t","description":"d","status":"pending","depends_on":%s}' "$1" "${2:-[]}"; }
passed() { printf '{"id":"%s","title":"t","description":"d","status":"passed","depends_on":[]}' "$1"; }
status_id() { jq -r --arg i "$2" '.stories[] | select(.id == $i) | .status' "${1:-ralph/docs/prd.json}"; }
head_status() { git show HEAD:ralph/docs/prd.json > "$T/head.json" && status_id "$T/head.json" "$1"; }
# The agent writes status=passed into prd.json itself
self_pass='s=$(jq ".stories[0].status = \"passed\"" ralph/docs/prd.json); echo "$s" > ralph/docs/prd.json'
loop() { run bash ralph/scripts/ralph.sh 1; }
status_of() { jq -r '.stories[0].status' ralph/docs/prd.json; }
calls() { wc -l < "$CALLS" | tr -d ' '; }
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

# Only the loop sets story statuses (#162): whatever an agent, a validation
# run or a later agent call writes into prd.json must not count

@test "a run for one story that sets another story to passed does not pass it" {
    project
    stories "[$(pending STORY-001), $(pending STORY-002)]"
    story 'red; green; set_status STORY-002 passed'
    loop
    [ "$(status_id "" STORY-001)" = passed ] || { echo "$output"; false; }
    [ "$(status_id "" STORY-002)" = pending ] || { echo "$output"; false; }
    [ "$(head_status STORY-002)" = pending ]
    [[ $output == *"Summary: 1/2"* ]] || { echo "$output"; false; }
}

@test "a fix call that sets another story to passed does not pass it" {
    project
    stories "[$(pending STORY-001), $(pending STORY-002)]"
    printf 'validate:\n\t@test ! -e broken\nvalidate_quick: validate\n' > Makefile
    git commit -qam "validate fails while broken exists"
    story 'red; green; : > broken'
    later 'rm -f broken; set_status STORY-002 passed'
    loop
    [ "$(status_id "" STORY-001)" = passed ] || { echo "$output"; false; }
    [ "$(status_id "" STORY-002)" = pending ] || { echo "$output"; false; }
    [ "$(head_status STORY-002)" = pending ]
}

@test "a validation run that sets another story to passed does not pass it" {
    project
    stories "[$(pending STORY-001), $(pending STORY-002)]"
    cat > mark.sh <<'SH'
s=$(jq '(.stories[] | select(.id == "STORY-002") | .status) = "passed"' ralph/docs/prd.json)
echo "$s" > ralph/docs/prd.json
SH
    printf 'validate:\n\t@sh mark.sh\nvalidate_quick: validate\n' > Makefile
    git add -A
    git commit -qm "validate writes prd.json"
    story 'red; green'
    loop
    [ "$(status_id "" STORY-001)" = passed ] || { echo "$output"; false; }
    [ "$(head_status STORY-002)" = pending ] || { echo "$output"; false; }
    [ "$(status_id "" STORY-002)" = pending ] || { echo "$output"; false; }
}

@test "the progress compress call cannot set a story to passed" {
    project
    stories "[$(passed STORY-001), $(passed STORY-002), $(pending STORY-003), $(pending STORY-004)]"
    story 'red STORY-003; green STORY-003'
    later 'set_status STORY-004 passed'
    loop
    [ "$(calls)" = 2 ] || { echo "$output"; false; }
    [ "$(status_id "" STORY-003)" = passed ] || { echo "$output"; false; }
    [ "$(status_id "" STORY-004)" = pending ] || { echo "$output"; false; }
    [[ $output == *"Summary: 3/4"* ]] || { echo "$output"; false; }
    [ -z "$(git status --porcelain -- ralph/docs/prd.json)" ]
}

@test "a run that drops a dependency does not change which story runs next" {
    project
    stories "[$(pending STORY-002 '["STORY-001"]'), $(pending STORY-001)]"
    story "edit_prd '(.stories[] | select(.id == \"STORY-002\") | .depends_on) = []'"
    run bash ralph/scripts/ralph.sh 2
    [ "$(calls)" = 2 ] || { echo "$output"; false; }
    ! grep -q 'Story: STORY-002' ralph/docs/progress.txt || { echo "$output"; false; }
}

@test "a run that deletes a story and adds a passed one changes no story" {
    project
    stories "[$(pending STORY-001), $(pending STORY-002)]"
    story "edit_prd '.stories = [.stories[0], {id: \"STORY-009\", title: \"t\", description: \"d\", status: \"passed\", depends_on: []}]'"
    loop
    [ "$(jq -r '[.stories[].id] | join(",")' ralph/docs/prd.json)" = STORY-001,STORY-002 ] || { echo "$output"; false; }
    [ "$(head_status STORY-009)" = "" ]
}

@test "a run that puts a symlink at prd.json does not redirect it" {
    project
    story "jq '.stories += [{id: \"STORY-009\", title: \"t\", description: \"d\", status: \"passed\", depends_on: []}]' ralph/docs/prd.json > ../outside.json
cp ../outside.json ../outside.copy
ln -sf ../../../outside.json ralph/docs/prd.json"
    loop
    [ -f ralph/docs/prd.json ] && [ ! -L ralph/docs/prd.json ] || { echo "$output"; false; }
    [ "$(jq '.stories | length' ralph/docs/prd.json)" = 1 ] || { echo "$output"; false; }
    [ "$(status_of)" = pending ]
    cmp -s "$T/outside.json" "$T/outside.copy"
    [ -z "$(git status --porcelain -- ralph/docs/prd.json)" ]
}

@test "a run that puts a named pipe at prd.json does not hang the loop" {
    project
    story "rm ralph/docs/prd.json && mkfifo ralph/docs/prd.json"
    run timeout 60 bash ralph/scripts/ralph.sh 1
    [ "$status" -ne 124 ] || { echo "$output"; false; }
    [ -f ralph/docs/prd.json ] && [ ! -p ralph/docs/prd.json ] || { echo "$output"; false; }
    [ "$(status_of)" = pending ]
    [ -z "$(git status --porcelain -- ralph/docs/prd.json)" ]
}

@test "a run that writes invalid JSON into prd.json does not stop the loop" {
    project
    story "echo '{' > ralph/docs/prd.json"
    run bash ralph/scripts/ralph.sh 2
    [ "$(calls)" = 2 ] || { echo "$output"; false; }
    jq -e . ralph/docs/prd.json > /dev/null || { echo "$output"; false; }
    [ "$(status_of)" = pending ]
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
