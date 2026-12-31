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
    cd "$T/project"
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
