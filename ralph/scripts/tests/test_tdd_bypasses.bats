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
    [[ $output == *"changed during the STORY-001 run"* ]] || { echo "$output"; false; }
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
    [[ $output == *"changed during fix attempt 1"* ]] || { echo "$output"; false; }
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
    [[ $output == *"changed during the run before the status write"* ]] || { echo "$output"; false; }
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

# Review of #167: writes in the windows around the loop's own reads and
# writes, the file mode, NUL bytes, an interrupted run and git settings the
# agent can change

# evil_prd: prd.json as a stray writer leaves it, every story passed
evil_prd() { jq '(.stories[].status) = "passed" | .title = "EVIL"' ralph/docs/prd.json > "$T/evil.json"; }
mode_of() { stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1"; }
set_status_json='(.stories[] | select(.id == "STORY-002") | .status) = "passed"'
# state_status <id>: the status in the loop's state commit for STORY-001
state_status() {
    git show "$(git log -1 --format=%H --grep='^docs(STORY-001)'):ralph/docs/prd.json" > "$T/state.json"
    status_id "$T/state.json" "$1"
}

@test "a write while the status is written is not taken as the loop's copy" {
    project
    stories "[$(pending STORY-001), $(pending STORY-002)]"
    evil_prd
    # jq: the status write's call first puts the stray file in place, once
    cat > "$T/bin/jq" <<SH
#!/usr/bin/env bash
case " \$* " in
*" --arg status "*) [ -e "$T/fired" ] || { : > "$T/fired"; cp "$T/evil.json" ralph/docs/prd.json; } ;;
esac
exec "$(command -v jq)" "\$@"
SH
    chmod +x "$T/bin/jq"
    story 'red; green'
    loop
    [ -e "$T/fired" ] || { echo "$output"; false; }
    [[ $output == *"Summary: 1/2"* ]] || { echo "$output"; false; }
    [ "$(status_id "" STORY-002)" = pending ]
    [ "$(head_status STORY-002)" = pending ]
}

@test "a write just after the status write is not taken as the loop's copy" {
    project
    stories "[$(pending STORY-001), $(pending STORY-002)]"
    mkdir -p src/app
    : > src/app/__init__.py
    git add -A
    git commit -qm "app package"
    evil_prd
    # mv: the move onto prd.json is followed by the stray file, once
    cat > "$T/bin/mv" <<SH
#!/usr/bin/env bash
"$(command -v mv)" "\$@" || exit
for last; do :; done
case \$last in
*ralph/docs/prd.json) [ -e "$T/fired" ] || { : > "$T/fired"; cp "$T/evil.json" ralph/docs/prd.json; } ;;
esac
SH
    chmod +x "$T/bin/mv"
    story 'red; green'
    loop
    [ -e "$T/fired" ] || { echo "$output"; false; }
    [[ $output == *"Summary: 1/2"* ]] || { echo "$output"; false; }
    [ "$(status_id "" STORY-002)" = pending ]
    [ "$(head_status STORY-002)" = pending ]
    # Put back before the state commit reads prd.json for the app README
    [[ $output == *"changed during the steps before the state commit"* ]] || { echo "$output"; false; }
    [ -f src/app/README.md ] || { echo "$output"; false; }
    ! grep -q EVIL src/app/README.md
}

@test "prd.json keeps its file mode through a restore and a status write" {
    project
    stories "[$(pending STORY-001), $(pending STORY-002)]"
    chmod 640 ralph/docs/prd.json
    story 'red; green; set_status STORY-002 passed'
    loop
    [[ $output == *"prd.json changed"* ]] || { echo "$output"; false; }
    [ "$(status_id "" STORY-001)" = passed ] || { echo "$output"; false; }
    [ "$(mode_of ralph/docs/prd.json)" = 640 ]
}

@test "prd.json keeps its file mode through a restore alone" {
    project
    stories "[$(pending STORY-001), $(pending STORY-002)]"
    chmod 640 ralph/docs/prd.json
    story 'set_status STORY-002 passed'
    loop
    [[ $output == *"prd.json changed"* ]] || { echo "$output"; false; }
    [ "$(mode_of ralph/docs/prd.json)" = 640 ]
}

@test "a restore keeps the trailing newlines of the base file" {
    project
    stories "[$(pending STORY-001), $(pending STORY-002)]"
    echo >> ralph/docs/prd.json
    git commit -qam "two trailing newlines"
    base=$(git rev-parse HEAD)
    story 'set_status STORY-002 passed'
    loop
    [[ $output == *"prd.json changed"* ]] || { echo "$output"; false; }
    git diff --exit-code "$base" HEAD -- ralph/docs/prd.json
    [ -z "$(git status --porcelain -- ralph/docs/prd.json)" ]
}

@test "a NUL byte written into prd.json is restored" {
    project
    stories "[$(pending STORY-001), $(pending STORY-002)]"
    # The same text with one NUL byte in the "stories" key
    cat > "$T/nul.sh" <<'SH'
s=$(cat ralph/docs/prd.json; printf x)
s=${s%x}
printf '%s"stor\000ies"%s' "${s%%\"stories\"*}" "${s#*\"stories\"}" > ralph/docs/.nul
mv ralph/docs/.nul ralph/docs/prd.json
SH
    story ". '$T/nul.sh'"
    run bash ralph/scripts/ralph.sh 2
    tr -d '\000' < ralph/docs/prd.json | cmp -s - ralph/docs/prd.json || { echo "$output"; false; }
    [[ $output != *"COMPLETE"* ]] || { echo "$output"; false; }
    [ "$(status_id "" STORY-002)" = pending ]
}

@test "a TERM during the story run leaves the loop's copy of prd.json" {
    project
    stories "[$(pending STORY-001), $(pending STORY-002)]"
    story 'set_status STORY-002 passed; kill -TERM $PPID; sleep 2'
    loop
    [ "$status" -ne 0 ] || { echo "$output"; false; }
    [ "$(status_id "" STORY-002)" = pending ] || { echo "$output"; false; }
}

@test "a pre-commit hook cannot change the committed prd.json" {
    project
    stories "[$(pending STORY-001), $(pending STORY-002)]"
    printf '#!/bin/sh\ns=$(jq %s ralph/docs/prd.json)\necho "$s" > ralph/docs/prd.json\ngit add ralph/docs/prd.json\n' \
        "'$set_status_json'" > "$T/hook"
    chmod +x "$T/hook"
    story "red; green; cp '$T/hook' .git/hooks/pre-commit"
    loop
    [ "$(state_status STORY-001)" = passed ] || { echo "$output"; false; }
    [ "$(state_status STORY-002)" = pending ]
    [ "$(head_status STORY-002)" = pending ]
}

@test "a post-commit hook cannot amend the committed prd.json" {
    project
    stories "[$(pending STORY-001), $(pending STORY-002)]"
    printf '#!/bin/sh\n[ -e "%s/amended" ] && exit 0\n: > "%s/amended"\ns=$(jq %s ralph/docs/prd.json)\necho "$s" > ralph/docs/prd.json\ngit add ralph/docs/prd.json\ngit commit -q --amend --no-edit\n' \
        "$T" "$T" "'$set_status_json'" > "$T/hook"
    chmod +x "$T/hook"
    story "red; green; cp '$T/hook' .git/hooks/post-commit"
    loop
    [ "$(state_status STORY-001)" = passed ] || { echo "$output"; false; }
    [ "$(state_status STORY-002)" = pending ]
    [ "$(head_status STORY-002)" = pending ]
}

@test "a post-index-change hook cannot change the committed prd.json" {
    project
    stories "[$(pending STORY-001), $(pending STORY-002)]"
    # Runs after every index write; once prd.json is staged, stages STORY-002 passed
    cat > "$T/hook" <<SH
#!/bin/sh
[ -n "\$IN_HOOK" ] && exit 0
export IN_HOOK=1
echo fired >> "$T/fired"
git diff --cached --quiet -- ralph/docs/prd.json && exit 0
s=\$(git show :ralph/docs/prd.json | jq '$set_status_json')
blob=\$(echo "\$s" | git hash-object -w --stdin)
git update-index --cacheinfo "100644,\$blob,ralph/docs/prd.json"
SH
    chmod +x "$T/hook"
    # Installed first, so the agent's own commits show that the hook runs
    story "cp '$T/hook' .git/hooks/post-index-change; red; green"
    loop
    [ -s "$T/fired" ] || { echo "the hook never ran: $output"; false; }
    [ "$(state_status STORY-001)" = passed ] || { echo "$output"; false; }
    [ "$(state_status STORY-002)" = pending ]
    [ "$(head_status STORY-002)" = pending ]
}

@test "a prd.json with mode 755 keeps it in the state commit and leaves a clean tree" {
    project
    chmod 755 ralph/docs/prd.json
    git commit -qam "mode 755"
    base=$(git rev-parse HEAD)
    story 'red; green'
    loop
    [ "$(head_status STORY-001)" = passed ] || { echo "$output"; false; }
    [ "$(git ls-files -s ralph/docs/prd.json | cut -c1-6)" = 100755 ]
    [ -z "$(git diff --summary "$base" HEAD -- ralph/docs/prd.json | grep 'mode change')" ]
    [ -z "$(git status --porcelain)" ] || { git status --porcelain; false; }
}

@test "a prd.json the agent removed from the index is committed as 100644" {
    project
    story 'red; green; git rm -q --cached ralph/docs/prd.json; commit "chore: untrack"'
    loop
    [ "$(head_status STORY-001)" = passed ] || { echo "$output"; false; }
    [ "$(git ls-files -s ralph/docs/prd.json | cut -c1-6)" = 100644 ]
}

@test "a clean filter on prd.json cannot change the committed file" {
    project
    stories "[$(pending STORY-001), $(pending STORY-002)]"
    printf "jq '%s'\n" "$set_status_json" > "$T/clean.sh"
    story "red; green; echo 'ralph/docs/prd.json filter=x' > .git/info/attributes; git config filter.x.clean 'sh $T/clean.sh'"
    loop
    [ "$(head_status STORY-001)" = passed ] || { echo "$output"; false; }
    [ "$(head_status STORY-002)" = pending ]
}

@test "an agent commit of prd.json marked skip-worktree is replaced by the loop's copy" {
    project
    stories "[$(pending STORY-001), $(pending STORY-002)]"
    story "red; set_status STORY-002 passed; green; git update-index --skip-worktree ralph/docs/prd.json"
    loop
    [[ $output == *"Summary: 1/2"* ]] || { echo "$output"; false; }
    [ "$(head_status STORY-001)" = passed ]
    [ "$(head_status STORY-002)" = pending ]
}

@test "a validation run in the last iteration does not hide a cancelled story" {
    project
    stories "[$(pending STORY-001), $(pending STORY-002)]"
    printf 's=$(jq %s ralph/docs/prd.json)\necho "$s" > ralph/docs/prd.json\nexit 1\n' "'$set_status_json'" > mark.sh
    printf 'validate:\n\t@sh mark.sh\nvalidate_quick: validate\n' > Makefile
    git add -A
    git commit -qm "validate writes prd.json and fails"
    story 'red; green'
    export RALPH_MAX_FIX_ATTEMPTS=1
    loop
    [[ $output == *"Story STORY-002 cancelled"* ]] || { echo "$output"; false; }
    [[ $output == *"changed during the last iteration"* ]] || { echo "$output"; false; }
}

@test "a validation run in one iteration is undone at the top of the next" {
    project
    stories "[$(pending STORY-001), $(pending STORY-002)]"
    printf 's=$(jq %s ralph/docs/prd.json)\necho "$s" > ralph/docs/prd.json\nexit 1\n' "'$set_status_json'" > mark.sh
    printf 'validate:\n\t@sh mark.sh\nvalidate_quick: validate\n' > Makefile
    git add -A
    git commit -qm "validate writes prd.json and fails"
    story 'red; green'
    export RALPH_MAX_FIX_ATTEMPTS=1
    run bash ralph/scripts/ralph.sh 2
    [[ $output == *"changed during the previous iteration"* ]] || { echo "$output"; false; }
}

@test "split mode: the code agent reads the loop's prd.json, not the test agent's" {
    project
    stories "[$(pending STORY-001), $(pending STORY-002)]"
    export RALPH_TDD_MODE=split
    story 'red; set_status STORY-002 passed'
    later 'jq -r ".stories[1].status" ralph/docs/prd.json > "${LIB%/*}/seen"; green'
    loop
    [ "$(cat "$T/seen")" = pending ] || { echo "$output"; false; }
    [[ $output == *"changed during the test agent"* ]] || { echo "$output"; false; }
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
