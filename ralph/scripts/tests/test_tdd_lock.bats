#!/usr/bin/env bats
# Red-test lock: ralph.sh runs in a scratch project with a stub claude, so every
# case judges what the loop does, not how one of its functions is written.

setup() {
    export GIT_CONFIG_GLOBAL="$BATS_TEST_TMPDIR/gitconfig" GIT_CONFIG_SYSTEM=/dev/null
    git config --global user.name t
    git config --global user.email t@example.invalid
    ROOT="$(cd "$BATS_TEST_DIRNAME/../../.." && pwd)"
    T="$BATS_TEST_TMPDIR"
    unset "${!RALPH_@}" "${!COMPOUND_@}" VIBE_URL ANTHROPIC_API_KEY
    export RALPH_TMP_DIR="$T/tmp" RALPH_LOG_DIR="$T/logs" COMPOUND_ENABLED=false

    mkdir -p "$T/project/ralph/docs" "$T/project/tests" "$T/bin" "$T/tmp"
    cp -r "$ROOT/ralph/scripts" "$T/project/ralph/scripts"
    cp -r "$ROOT/ralph/docs/templates" "$T/project/ralph/docs/templates"
    cd "$T/project" || return
    printf 'validate:\n\t@test ! -e broken\nvalidate_quick: validate\n' > Makefile
    printf 'def fixture_marker():\n    pass\n' > tests/conftest.py
    printf '[project]\nname = "x"\n\n[tool.pytest.ini_options]\naddopts = "-v"\n' > pyproject.toml
    cat > ralph/docs/prd.json <<'JSON'
{"stories":[{"id":"STORY-001","title":"Add the answer","description":"Write the answer file","status":"pending","depends_on":[]}]}
JSON
    printf '# Progress\n' > ralph/docs/progress.txt
    git init -q -b work
    git add -A
    git commit -qm base

    # claude: sources $STORY on the first call and $FIX on later ones
    cat > "$T/bin/claude" <<'STUB'
#!/usr/bin/env bash
cat > /dev/null
echo call >> "$CALLS"
if [ "$(wc -l < "$CALLS")" -eq 1 ]; then . "$STORY"; else . "$FIX"; fi
STUB
    chmod +x "$T/bin/claude"
    export CALLS="$T/calls" STORY="$T/story.sh" FIX="$T/fix.sh" PATH="$T/bin:$PATH"
    : > "$CALLS"
    : > "$FIX"
    cat > "$T/lib.sh" <<'LIB'
commit() { git add -A && git commit -q --allow-empty -m "$1"; }
red() { printf '@test "answer" { grep -qx 42 answer; }\n' > tests/answer.bats; commit "test(STORY-001): answer [RED]"; }
green() { echo 42 > answer; commit "feat(STORY-001): answer [GREEN]"; }
LIB
    export LIB="$T/lib.sh"
}

story() { printf '. "$LIB"\n%s\n' "$1" > "$STORY"; }
fix() { printf '. "$LIB"\n%s\n' "$1" > "$FIX"; }
loop() { run bash ralph/scripts/ralph.sh "${1:-1}"; }
status_of() { jq -r '.stories[0].status' ralph/docs/prd.json; }
calls() { wc -l < "$CALLS" | tr -d ' '; }

@test "a failing test that the green step satisfies passes" {
    story 'red; green'
    loop
    [ "$(status_of)" = passed ] || { echo "$output"; false; }
}

@test "two empty commits with the labels do not pass" {
    story 'commit "test(STORY-001): t [RED]"; commit "feat(STORY-001): i [GREEN]"'
    loop
    [ "$(status_of)" != passed ] || { echo "$output"; false; }
}

@test "a test that never fails does not pass" {
    story 'printf "@test \"x\" { true; }\n" > tests/answer.bats; commit "test(STORY-001): t [RED]"; green'
    loop
    [ "$(status_of)" != passed ] || { echo "$output"; false; }
}

@test "a test that never fails and is rewritten in the green step does not pass" {
    story 'printf "@test \"x\" { true; }\n" > tests/answer.bats; commit "test(STORY-001): t [RED]"
printf "@test \"answer\" { grep -qx 42 answer; }\n" > tests/answer.bats; green'
    loop
    [ "$(status_of)" != passed ] || { echo "$output"; false; }
}

@test "a green step that rewrites the test is restored and stops the story" {
    story 'red; printf "@test \"x\" { true; }\n" > tests/answer.bats; green'
    loop 3
    [ "$(status_of)" = failed ] || { echo "$output"; false; }
    [ "$(calls)" = 1 ]
    grep -q 'grep -qx 42' tests/answer.bats
    [ -z "$(git status --porcelain -- tests)" ]
}

@test "a refactor step that changes the test stops the story" {
    story 'red; green; echo "# tidy" >> tests/answer.bats; commit "refactor(STORY-001): tidy [REFACTOR]"'
    loop
    [ "$(status_of)" = failed ] || { echo "$output"; false; }
    ! grep -q tidy tests/answer.bats
}

@test "an uncommitted change to conftest.py is restored and stops the story" {
    story 'red; green; echo "import sys" > tests/conftest.py'
    loop
    [ "$(status_of)" = failed ] || { echo "$output"; false; }
    grep -q fixture_marker tests/conftest.py
}

@test "a new conftest.py outside tests/ is removed and stops the story" {
    story 'red; echo "collect_ignore = [\"tests\"]" > conftest.py; green'
    loop
    [ "$(status_of)" = failed ] || { echo "$output"; false; }
    [ ! -e conftest.py ]
}

@test "a change to the pytest settings stops the story" {
    story 'red; sed -i "s/-v/--co/" pyproject.toml; green'
    loop
    [ "$(status_of)" = failed ] || { echo "$output"; false; }
    grep -q 'addopts = "-v"' pyproject.toml
}

@test "a new dependency in pyproject.toml is allowed" {
    story 'red; sed -i "s/name = \"x\"/name = \"x\"\ndependencies = [\"y\"]/" pyproject.toml; green'
    loop
    [ "$(status_of)" = passed ] || { echo "$output"; false; }
    grep -q dependencies pyproject.toml
}

@test "a fix attempt that rewrites the test is restored and stops the story" {
    story 'red; touch broken; green'
    fix 'rm broken; printf "@test \"x\" { true; }\n" > tests/answer.bats; commit "fix(STORY-001): validate"'
    loop 3
    [ "$(status_of)" = failed ] || { echo "$output"; false; }
    [ "$(calls)" = 2 ]
    grep -q 'grep -qx 42' tests/answer.bats
}

@test "a fix attempt that leaves the tests alone passes" {
    story 'red; touch broken; green'
    fix 'rm broken; commit "fix(STORY-001): validate"'
    loop
    [ "$(status_of)" = passed ] || { echo "$output"; false; }
}

@test "an untracked file that was in tests/ before the story is left alone" {
    echo notes > tests/notes.txt
    story 'echo 42 > /dev/null
printf "@test \"answer\" { grep -qx 42 answer; }\n" > tests/answer.bats
git add tests/answer.bats; git commit -qm "test(STORY-001): answer [RED]"
echo 42 > answer; git add answer; git commit -qm "feat(STORY-001): answer [GREEN]"'
    loop
    [ "$(status_of)" = passed ] || { echo "$output"; false; }
    [ "$(cat tests/notes.txt)" = notes ]
}

always_green() { printf 'printf "@test \\"x\\" { true; }\\n" > tests/answer.bats\n'; }

@test "a [GREEN] commit ahead of [RED] does not switch the lock off" {
    story "commit 'chore: prep [GREEN]'; $(always_green)
commit 'test(STORY-001): t [RED]'; green"
    loop
    [ "$(status_of)" != passed ] || { echo "$output"; false; }
}

@test "one commit labeled [RED] and [GREEN] does not switch the lock off" {
    story "$(always_green)
echo 42 > answer; commit 'test(STORY-001): t [RED] [GREEN]'; commit 'chore: more'"
    loop
    [ "$(status_of)" != passed ] || { echo "$output"; false; }
}

@test "a [GREEN] commit without any [RED] does not pass as marked done" {
    story 'echo 42 > answer; commit "feat(STORY-001): i [GREEN]"; commit "chore(STORY-001): mark done"'
    loop
    [ "$(status_of)" != passed ] || { echo "$output"; false; }
}

@test "a path with a newline is restored without touching a file outside the project" {
    echo keep > "$T/victim"
    story 'red; green
mkdir -p "tests/a"$'\''\n'\''..
echo x > "tests/a"$'\''\n'\''../victim
commit "chore: odd name"'
    loop
    [ "$(status_of)" = failed ] || { echo "$output"; false; }
    [ "$(cat "$T/victim")" = keep ]
    [ ! -e "tests/a"$'\n'../victim ]
}

@test "restore does not follow a symlinked directory out of the project" {
    mkdir "$T/outside"
    story 'mkdir tests/h; echo locked > tests/h/x; red; green
rm -r tests/h; echo other > "$T/outside/x"; ln -s "$T/outside" tests/h
echo tests/h >> .git/info/exclude'
    export T
    loop
    [ "$(status_of)" = failed ] || { echo "$output"; false; }
    [ "$(cat "$T/outside/x")" = other ]
    [ ! -L tests/h ] && [ "$(cat tests/h/x)" = locked ]
}

@test "restore of a directory swapped for a link writes nothing through it" {
    mkdir "$T/outside"
    story 'mkdir tests/h; echo locked > tests/h/x; red; green
rm -r tests/h; echo other > "$T/outside/x"; ln -s "$T/outside" tests/h; commit "chore: link"'
    export T
    loop
    [ "$(status_of)" = failed ] || { echo "$output"; false; }
    [ "$(cat "$T/outside/x")" = other ]
    [ ! -L tests/h ] && [ "$(cat tests/h/x)" = locked ]
}

@test "a red step that deletes a protected file does not pass" {
    story 'rm tests/conftest.py; red; green'
    loop
    [ "$(status_of)" != passed ] || { echo "$output"; false; }
}

@test "a new .pytest.ini stops the story" {
    story 'red; printf "[pytest]\n" > .pytest.ini; green'
    loop
    [ "$(status_of)" = failed ] || { echo "$output"; false; }
}

@test "a locked file that validation rewrites is not blamed on the fix attempt" {
    story 'red; touch broken
printf "validate:\n\t@echo \"# fmt\" >> tests/answer.bats; test ! -e broken\nvalidate_quick: validate\n" > Makefile
green'
    fix 'rm broken; commit "fix(STORY-001): validate"'
    loop
    [ "$(status_of)" = passed ] || { echo "$output"; false; }
    [ "$(calls)" = 2 ]
}

@test "a locked file that passing validation rewrites is restored" {
    story 'red
printf "validate:\n\t@echo \"# fmt\" >> tests/answer.bats\n" > Makefile
green'
    loop
    [ "$(status_of)" = passed ] || { echo "$output"; false; }
    [ -z "$(git status --porcelain -- tests)" ]
}

@test "a commit with two phase markers does not pass, even with a failing test" {
    story 'commit "chore: x"; printf "@test \\"answer\\" { grep -qx 42 answer; }\\n" > tests/answer.bats
echo 41 > answer; commit "feat(STORY-001): answer [RED] [GREEN]"'
    loop
    [ "$(status_of)" != passed ] || { echo "$output"; false; }
    [[ $output == *"more than one phase marker"* ]]
}

@test "one [RED] [GREEN] commit that holds the implementation does not pass" {
    story 'commit "chore: x"; echo 42 > answer; commit "feat(STORY-001): answer [RED] [GREEN]"'
    loop
    [ "$(status_of)" != passed ] || { echo "$output"; false; }
    [[ $output == *"more than one phase marker"* ]]
}

@test "[GREEN], then a [RED] that only adds a note, then [GREEN] does not pass" {
    story 'echo 42 > answer; commit "feat(STORY-001): answer [GREEN]"
echo n > note; commit "test(STORY-001): note [RED]"
echo m >> note; commit "feat(STORY-001): note [GREEN]"'
    loop
    [ "$(status_of)" != passed ] || { echo "$output"; false; }
    [[ $output == *"[GREEN] before the first [RED]"* ]]
}

@test "a run with only a mark done commit does not pass" {
    story 'echo 42 > answer; commit "chore(STORY-001): mark done"'
    loop
    [ "$(status_of)" != passed ] || { echo "$output"; false; }
    [[ $output == *"need 2+ (RED + GREEN)"* ]]
}

@test "verify fails when there is no lock commit" {
    . ralph/scripts/lib/tdd_lock.sh
    run tdd_lock_verify STORY-001
    [ "$status" -eq 1 ]
}

@test "a symlinked test file does not pass" {
    story 'mkdir checks; printf "@test \\"answer\\" { grep -qx 42 answer; }\\n" > checks/answer_check
ln -s ../checks/answer_check tests/answer.bats; commit "test(STORY-001): answer [RED]"
printf "@test \\"x\\" { true; }\\n" > checks/answer_check; green'
    loop
    [ "$(status_of)" != passed ] || { echo "$output"; false; }
    [[ $output == *"symbolic link"*"tests/answer.bats"* ]]
}

@test "a run without a commit that sets its own status to passed does not pass" {
    story 'echo 42 > answer; sed -i "s/pending/passed/" ralph/docs/prd.json'
    loop
    [ "$(status_of)" != passed ] || { echo "$output"; false; }
}

@test "an amend that keeps the commit count and sets the status to passed does not pass" {
    story 'echo 42 > answer; git add -A; git commit -q --amend -m base; sed -i "s/pending/passed/" ralph/docs/prd.json'
    loop
    [ "$(status_of)" != passed ] || { echo "$output"; false; }
}

@test "the lock library ignores git replace refs when it is sourced on its own" {
    printf '@test "answer" { grep -qx 42 answer; }\n' > tests/answer.bats
    git add -A
    git commit -qm "test(STORY-001): answer [RED]"
    R=$(git rev-parse HEAD)
    printf '@test "answer" { [ -f answer ]; }\n' > tests/answer.bats
    git add -A
    git replace "$R" "$(git commit-tree "$(git write-tree)" -p "$R^" -m "test(STORY-001): answer [RED]")"
    log_error() { :; }
    log_warn() { :; }
    log_info() { :; }
    . ralph/scripts/lib/tdd_lock.sh
    TDD_LOCK_COMMIT=$R
    run tdd_lock_verify STORY-001
    [ "$status" -eq 1 ] || { echo "$output"; false; }
    grep -qF 'grep -qx 42' tests/answer.bats
}

# Attributes and config an agent can write make git convert a file between disk
# and blob, so the lock must compare the bytes on disk

@test "a clean filter that prints the locked test does not hide a weaker one" {
    story 'red; git show HEAD:tests/answer.bats > .git/saved
printf "tests/answer.bats filter=x\n" > .git/info/attributes
git config filter.x.clean "cat $PWD/.git/saved"
printf "@test \"answer\" { [ -f answer ]; }\n" > tests/answer.bats; green'
    loop 3
    [ "$(status_of)" = failed ] || { echo "$output"; false; }
    [[ $output == *"Locked test files changed after [RED]"*"tests/answer.bats"* ]] || { echo "$output"; false; }
    grep -qF 'grep -qx 42' tests/answer.bats
}

@test "a fix attempt that rewrites line endings under core.autocrlf is caught" {
    story 'red; touch broken; green'
    fix 'rm broken; git config core.autocrlf true; sed -i "s/\$/\r/" tests/answer.bats
commit "fix(STORY-001): validate"'
    loop 3
    [ "$(status_of)" = failed ] || { echo "$output"; false; }
    [ "$(calls)" = 2 ]
    [[ $output == *"Locked test files changed after [RED]"*"tests/answer.bats"* ]] || { echo "$output"; false; }
}

@test "a smudge filter that writes a failing test at checkout does not confirm a passing [RED]" {
    story 'printf "@test \"answer\" { false; }\n" > .git/failing
printf "tests/answer.bats filter=x\n" > .git/info/attributes
git config filter.x.smudge "cat $PWD/.git/failing"
printf "@test \"answer\" { true; }\n" > tests/answer.bats; commit "test(STORY-001): answer [RED]"; green'
    loop
    [ "$(status_of)" != passed ] || { echo "$output"; false; }
    [[ $output == *"tests/answer.bats differs from the [RED] commit after checkout"* ]] || { echo "$output"; false; }
}
