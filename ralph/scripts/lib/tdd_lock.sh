#!/bin/bash
# Ralph Loop - Red test lock
#
# After the red step the new tests must really fail. The test files, conftest.py
# and the test settings are then fixed at the [RED] commit: every later commit
# and the working tree are compared with it, and a change is restored.
# The fingerprint lives in shell variables, out of reach of the agent's commands.
#
# Source order: common.sh → config.sh → adapter.sh → tdd_lock.sh
#
#   tdd_lock_begin                      before the story runs
#   tdd_lock_start <story_id>           after it: find [RED], run its new tests
#   tdd_lock_verify <story_id>          after green/blue and after every fix
#                                       attempt; 0 unchanged, 1 changed and restored

TDD_LOCK_LIB_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
TDD_LOCK_COMMIT=""
TDD_LOCK_BASE=""
TDD_LOCK_UNTRACKED=""
TDD_LOCK_ERROR=""

# Files that the runner of a new test is given
_tdd_is_test_file() {
    [[ ${1##*/} =~ ^(test_.*\.(py|c)|.*_test\.(py|c|go)|.*\.bats|.*\.(test|spec)\.[cm]?[jt]sx?)$ ]]
}

# Files that must not change after the red step
_tdd_is_protected() {
    _tdd_is_test_file "$1" && return 0
    [[ $1 =~ (^|/)(tests|__tests__)/ ]] && return 0
    [[ ${1##*/} =~ ^(conftest\.py|pytest\.ini|tox\.ini|setup\.cfg|\.coveragerc|(jest|vitest)\.config\..*)$ ]]
}

# The pytest and coverage tables of a pyproject.toml on stdin. Reason: the rest
# of the file may change, for example when a story adds a dependency.
_tdd_test_settings() {
    local line keep=false
    while IFS= read -r line || [ -n "$line" ]; do
        if [[ $line =~ ^\[ ]]; then
            keep=false
            [[ $line =~ ^\[\[?tool\.(pytest|coverage)[].] ]] && keep=true
        fi
        if $keep && [[ ! $line =~ ^[[:space:]]*(#.*)?$ ]]; then
            printf '%s\n' "$line"
        fi
    done
    return 0
}

_tdd_hash() {
    if [ -L "$1" ]; then
        printf '%s' "$(readlink "$1")" | git hash-object --stdin
    else
        git hash-object --path="$1" -- "$1"
    fi
}

# Protected files that git does not track, as "hash<TAB>path"
_tdd_untracked() {
    local path
    {
        git ls-files -z --others --exclude-standard
        # An ignore rule must not hide a new conftest.py or settings file
        git ls-files -z --others --ignored --exclude-standard -- \
            ':(glob)**/conftest.py' ':(glob)**/pytest.ini' ':(glob)**/tox.ini' \
            ':(exclude,glob)**/.venv/**' ':(exclude,glob)**/node_modules/**'
    } | while IFS= read -r -d '' path; do
        _tdd_is_protected "$path" || continue
        printf '%s\t%s\n' "$(_tdd_hash "$path")" "$path"
    done
}

tdd_lock_begin() {
    TDD_LOCK_COMMIT=""
    TDD_LOCK_ERROR=""
    TDD_LOCK_BASE=$(git rev-parse HEAD)
    TDD_LOCK_UNTRACKED=$(_tdd_untracked)
}

# Run one test file in the current directory
_tdd_run_test() {
    local file="$1"
    local limit="${VALIDATION_TIMEOUT:-300}"
    if [[ $file == *.bats ]]; then
        timeout "$limit" env -u ANTHROPIC_API_KEY bats "$file"
    elif type -t _scaffold_test &> /dev/null; then
        local scaffold
        scaffold=$(tr -d '[:space:]' < .scaffold)
        # A second script, because timeout cannot run a shell function
        timeout "$limit" env -u ANTHROPIC_API_KEY \
            bash "$TDD_LOCK_LIB_DIR/scaffold_test.sh" ".scaffolds/$scaffold.sh" "$file"
    elif [[ $file == *.py ]] && command -v uv > /dev/null; then
        timeout "$limit" env -u ANTHROPIC_API_KEY uv run pytest "$file"
    elif [[ $file == *.py ]]; then
        timeout "$limit" env -u ANTHROPIC_API_KEY python3 -m pytest "$file"
    else
        return 127
    fi
}

# A failure of the tests, not of the run: 3 to 5 are pytest's internal, usage
# and "no tests" codes, 124 and up mean that the command did not run to its end.
# 2 counts: pytest gives it when an import of the missing code fails.
_tdd_is_failure() {
    case "$1" in
        0 | 3 | 4 | 5) return 1 ;;
    esac
    [ "$1" -lt 124 ]
}

# Commits of one story that change a file, oldest first, as "<hash> <subject>".
# The story id must be in the subject's label: type(STORY-001): or
# type(STORY-001/impl): . Further arguments select the commits, as for git log.
tdd_story_commits() {
    local story_id=$1 hash subject
    shift
    local label="^[a-z]+\(([^)]*[ ,])?${story_id}([,/ ][^)]*)?\)!?:"
    while IFS=' ' read -r hash subject; do
        [[ $subject =~ $label ]] || continue
        [ -n "$(git diff-tree --no-commit-id --name-only -r "$hash")" ] || continue
        printf '%s %s\n' "$hash" "$subject"
    done < <(git log --reverse --format='%H %s' "$@")
}

# Run the new tests on the tree of the [RED] commit; each file must fail
_tdd_require_red() {
    local story_id="$1"
    shift
    local log="$RALPH_TMP_DIR/red_${story_id}.log"
    local dir tree file rc result=0

    dir=$(mktemp -d)
    tree="$dir/tree"
    mkdir -p "$RALPH_TMP_DIR"
    if ! git -c core.hooksPath=/dev/null worktree add --quiet --detach "$tree" "$TDD_LOCK_COMMIT"; then
        rm -rf "$dir"
        TDD_LOCK_ERROR="Cannot check out the [RED] commit"
        return 1
    fi
    # Untracked files that the test run needs
    [ -f .scaffold ] && cp .scaffold "$tree/"
    [ -d .scaffolds ] && cp -r .scaffolds "$tree/"
    [ -d node_modules ] && ln -s "$PWD/node_modules" "$tree/node_modules"

    : > "$log"
    for file in "$@"; do
        rc=0
        (
            cd "$tree" || exit 126
            unset PYTHONPATH VIRTUAL_ENV
            adapter_env_setup
            _tdd_run_test "$file"
        ) >> "$log" 2>&1 || rc=$?
        if ! _tdd_is_failure "$rc"; then
            TDD_LOCK_ERROR="$file does not fail at the [RED] commit (exit code $rc, see $log)"
            result=1
            break
        fi
        log_info "Red confirmed: $file (exit code $rc)"
    done

    git worktree remove --force "$tree"
    rm -rf "$dir"
    return "$result"
}

tdd_lock_start() {
    local story_id="$1"
    local hash subject path
    local -a new_tests=()

    # The lock point is the last [RED] commit before the first [GREEN] one
    TDD_LOCK_COMMIT=""
    while IFS=' ' read -r hash subject; do
        [[ $subject == *"[GREEN]"* ]] && break
        [[ $subject == *"[RED]"* ]] && TDD_LOCK_COMMIT="$hash"
    done < <(tdd_story_commits "$story_id" "$TDD_LOCK_BASE..HEAD")
    if [ -z "$TDD_LOCK_COMMIT" ]; then
        # Reason: check_tdd_commits lets some runs through without new commits
        log_info "No [RED] commit in this run - no tests to lock"
        return 0
    fi

    while IFS= read -r -d '' path; do
        _tdd_is_test_file "$path" && new_tests+=("$path")
    done < <(git diff -z --name-only --no-renames --diff-filter=AM "$TDD_LOCK_BASE" "$TDD_LOCK_COMMIT")
    if [ "${#new_tests[@]}" -eq 0 ]; then
        TDD_LOCK_ERROR="The [RED] commit adds or changes no test file"
        return 1
    fi

    _tdd_require_red "$story_id" "${new_tests[@]}"
}

# Protected paths that differ from the [RED] commit, one per line
_tdd_changed() {
    local commit path meta mode blob hash

    # Commits after the red one, so that a change that was undone later counts
    for commit in $(git rev-list "$TDD_LOCK_COMMIT..HEAD"); do
        while IFS= read -r -d '' path; do
            if _tdd_is_protected "$path"; then
                printf '%s\n' "$path"
            elif [ "$path" = pyproject.toml ] &&
                [ "$(git show "$commit:$path" 2> /dev/null | _tdd_test_settings)" != \
                    "$(git show "$TDD_LOCK_COMMIT:$path" 2> /dev/null | _tdd_test_settings)" ]; then
                printf '%s\n' "$path"
            fi
        done < <(git diff-tree -r -z --no-commit-id --name-only --no-renames "$commit")
    done

    # The working tree
    while IFS=$'\t' read -r -d '' meta path; do
        _tdd_is_protected "$path" || continue
        read -r mode _ blob <<< "$meta"
        if [ ! -e "$path" ] && [ ! -L "$path" ]; then
            printf '%s\n' "$path"
        elif { [ "$mode" = 120000 ] && [ ! -L "$path" ]; } || { [ "$mode" != 120000 ] && [ -L "$path" ]; }; then
            printf '%s\n' "$path"
        elif [ "$(_tdd_hash "$path")" != "$blob" ]; then
            printf '%s\n' "$path"
        fi
    done < <(git ls-tree -r -z "$TDD_LOCK_COMMIT")

    if [ -f pyproject.toml ] &&
        [ "$(_tdd_test_settings < pyproject.toml)" != \
            "$(git show "$TDD_LOCK_COMMIT:pyproject.toml" 2> /dev/null | _tdd_test_settings)" ]; then
        printf 'pyproject.toml\n'
    fi

    # Files added since: tracked ones, then untracked ones that are new or edited
    while IFS= read -r -d '' path; do
        _tdd_is_protected "$path" && ! git cat-file -e "$TDD_LOCK_COMMIT:$path" 2> /dev/null &&
            printf '%s\n' "$path"
    done < <(git ls-files -z --cached)
    while IFS=$'\t' read -r hash path; do
        [ -n "$path" ] || continue
        grep -qxF "$hash"$'\t'"$path" <<< "$TDD_LOCK_UNTRACKED" && continue
        git cat-file -e "$TDD_LOCK_COMMIT:$path" 2> /dev/null || printf '%s\n' "$path"
    done <<< "$(_tdd_untracked)"
    return 0
}

# Put the listed paths back to the [RED] commit and commit that. A copy of what
# was there stays under RALPH_TMP_DIR.
_tdd_restore() {
    local story_id="$1"
    local changed="$2"
    local backup path
    local -a paths=()

    mkdir -p "$RALPH_TMP_DIR"
    backup=$(mktemp -d "$RALPH_TMP_DIR/locked_${story_id}.XXXXXX")
    while IFS= read -r path; do
        if [ -e "$path" ] || [ -L "$path" ]; then
            mkdir -p "$backup/$(dirname "$path")"
            cp -P "$path" "$backup/$path"
            rm -f "$path"
        fi
        if git cat-file -e "$TDD_LOCK_COMMIT:$path" 2> /dev/null; then
            git checkout -q "$TDD_LOCK_COMMIT" -- "$path"
            paths+=("$path")
        elif git ls-files --error-unmatch -- "$path" &> /dev/null ||
            git cat-file -e "HEAD:$path" 2> /dev/null; then
            git rm -q --cached --ignore-unmatch -- "$path"
            paths+=("$path")
        fi
    done <<< "$changed"

    if [ "${#paths[@]}" -gt 0 ] && ! git diff --cached --quiet -- "${paths[@]}"; then
        git commit -q -m "revert($story_id): restore locked tests" -- "${paths[@]}" ||
            log_warn "Could not commit the restored tests"
    fi
    log_info "Copy of the changed files: $backup"
}

tdd_lock_verify() {
    local story_id="$1"
    local changed

    [ -n "$TDD_LOCK_COMMIT" ] || return 0
    changed=$(_tdd_changed | sort -u)
    [ -n "$changed" ] || return 0

    TDD_LOCK_ERROR="Locked test files changed after [RED]: $(paste -sd' ' <<< "$changed")"
    log_error "$TDD_LOCK_ERROR"
    _tdd_restore "$story_id" "$changed"
    return 1
}
