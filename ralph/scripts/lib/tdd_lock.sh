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
#   tdd_split_intact                    split mode, after the code agent: the test
#                                       agent's commits are still in the history
#   tdd_split_restore <story_id>        split mode, an attempt that failed: put
#                                       back tests the code agent changed
#   tdd_lock_start <story_id>           after it: find [RED], run its new tests
#   tdd_lock_verify <story_id>          after green/blue and after every fix
#                                       attempt; 0 unchanged, 1 changed and restored or no lock
#   tdd_lock_after_validation <story_id>  the same after the loop's own
#                                       validation, which is not the story's doing

# The lock names commits by hash, so a replace ref or a grafts file must not change
# what git reads for them. ralph.sh sets these too, before its first git call.
export GIT_NO_REPLACE_OBJECTS=1 GIT_GRAFT_FILE=/dev/null
TDD_LOCK_LIB_DIR=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
TDD_LOCK_COMMIT=""
TDD_LOCK_BASE=""
# Split mode: HEAD when the test agent returned; the lock is chosen up to it
TDD_SPLIT_HEAD=""
declare -gA TDD_LOCK_UNTRACKED=()
TDD_LOCK_ERROR=""

# Files that the runner of a new test is given
_tdd_is_test_file() {
    [[ ${1##*/} =~ ^(test_.*\.(py|c)|.*_test\.(py|c|go)|.*\.bats|.*\.(test|spec)\.[cm]?[jt]sx?)$ ]]
}

# Files that must not change after the red step
_tdd_is_protected() {
    _tdd_is_test_file "$1" && return 0
    [[ $1 =~ (^|/)(tests?|__tests__)/ ]] && return 0
    [[ ${1##*/} =~ ^(conftest\.py|\.?pytest\.(ini|toml)|tox\.ini|setup\.cfg|\.coveragerc|(jest|vitest)\.config\..*)$ ]]
}

# Whether a parent directory of the path is a symbolic link, which would take a
# read or a write to another place
_tdd_behind_link() {
    local dir="$1"
    while [[ $dir == */* ]]; do
        dir=${dir%/*}
        [ -L "$dir" ] && return 0
    done
    return 1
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

# The bytes on disk, without filters or line-ending and ident conversion: the
# attributes and config that drive them can be written by an agent
_tdd_hash() {
    if [ -L "$1" ]; then
        printf '%s' "$(readlink "$1")" | git hash-object --stdin
    else
        git hash-object --no-filters -- "$1"
    fi
}

# Protected files that git does not track, as NUL-ended "hash<TAB>path". Every
# list of paths here is NUL-delimited: a file name may hold a newline.
_tdd_untracked() {
    local path
    {
        git ls-files -z --others --exclude-standard
        # An ignore rule must not hide a new conftest.py or settings file
        git ls-files -z --others --ignored --exclude-standard -- \
            ':(glob)**/conftest.py' ':(glob)**/pytest.ini' ':(glob)**/tox.ini' \
            ':(glob)**/.pytest.ini' ':(glob)**/pytest.toml' ':(glob)**/.pytest.toml' \
            ':(exclude,glob)**/.venv/**' ':(exclude,glob)**/node_modules/**'
    } | while IFS= read -r -d '' path; do
        _tdd_is_protected "$path" || continue
        printf '%s\t%s\0' "$(_tdd_hash "$path")" "$path"
    done
}

tdd_lock_begin() {
    TDD_LOCK_COMMIT=""
    TDD_LOCK_ERROR=""
    TDD_LOCK_BASE=$(git rev-parse HEAD)
    TDD_SPLIT_HEAD=""
    TDD_LOCK_UNTRACKED=()
    local entry
    while IFS= read -r -d '' entry; do
        TDD_LOCK_UNTRACKED["$entry"]=1
    done < <(_tdd_untracked)
}

# Split mode: the test agent's commits must still be in the history after the
# code agent ran; a rewrite (reset, amend, rebase) could replace its tests
tdd_split_intact() {
    [ -n "$TDD_SPLIT_HEAD" ] || return 0
    git merge-base --is-ancestor "$TDD_SPLIT_HEAD" HEAD && return 0
    TDD_LOCK_ERROR="The test agent's commits are no longer in the history (${TDD_SPLIT_HEAD:0:7})"
    return 1
}

# Split mode, a failed attempt: the locked files are compared with the test
# agent's last [RED] commit and restored, so the next attempt does not start
# from tests the code agent changed. 0 unchanged or nothing to compare, 1 restored
# or the lock cannot be read
tdd_split_restore() {
    local story_id="$1" hash subject lock=""
    [ -n "$TDD_SPLIT_HEAD" ] || return 0
    while IFS=' ' read -r hash subject; do
        [[ $subject == *"[RED]"* ]] && lock="$hash"
    done < <(tdd_story_commits "$story_id" "$TDD_LOCK_BASE..$TDD_SPLIT_HEAD")
    # The test agent's [RED] was in this range when it returned: it is gone only
    # if an agent removed the commits or changed their history
    if [ -z "$lock" ]; then
        TDD_LOCK_ERROR="The test agent's [RED] commit cannot be read"
        log_error "$TDD_LOCK_ERROR"
        return 1
    fi
    TDD_LOCK_COMMIT="$lock"
    tdd_lock_verify "$story_id"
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
        # A smudge filter could write another test than the commit holds
        if [ "$(cd "$tree" && _tdd_hash "$file")" != "$(git rev-parse "$TDD_LOCK_COMMIT:$file")" ]; then
            TDD_LOCK_ERROR="$file differs from the [RED] commit after checkout (a filter or line-ending setting)"
            result=1
            break
        fi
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
    local hash subject path lock="" green=false
    local marker='\[(RED|GREEN|BLUE|REFACTOR)\]'
    local -a new_tests=() deleted=() links=()
    local entry

    # One phase per commit. The lock point is the last [RED] commit before the
    # first [GREEN] one; in split mode, the last one the test agent made, so a
    # [RED] commit from the code agent cannot become the lock.
    local -A by_test_agent=()
    if [ -n "$TDD_SPLIT_HEAD" ]; then
        while IFS= read -r hash; do
            by_test_agent["$hash"]=1
        done < <(git rev-list "$TDD_LOCK_BASE..$TDD_SPLIT_HEAD")
    fi
    TDD_LOCK_COMMIT=""
    while IFS=' ' read -r hash subject; do
        if [[ $subject =~ $marker.*$marker ]]; then
            TDD_LOCK_ERROR="Commit ${hash:0:7} has more than one phase marker"
            return 1
        fi
        if [[ $subject == *"[RED]"* ]] && ! $green; then
            [ -z "$TDD_SPLIT_HEAD" ] || [ -n "${by_test_agent[$hash]:-}" ] || continue
            lock="$hash"
        elif [[ $subject == *"[GREEN]"* ]]; then
            if [ -z "$lock" ]; then
                TDD_LOCK_ERROR="Commit ${hash:0:7} is a [GREEN] before the first [RED]"
                return 1
            fi
            green=true
        fi
    done < <(tdd_story_commits "$story_id" "$TDD_LOCK_BASE..HEAD")
    if [ -z "$lock" ]; then
        TDD_LOCK_ERROR="No [RED] commit in this run"
        return 1
    fi
    TDD_LOCK_COMMIT="$lock"

    # Only the target path of a link is compared, so what it points to could
    # change without the lock noticing
    while IFS= read -r -d '' entry; do
        path=${entry#*$'\t'}
        [[ $entry == 120000\ * ]] && _tdd_is_protected "$path" && links+=("$path")
    done < <(git ls-tree -r -z "$TDD_LOCK_COMMIT")
    if [ "${#links[@]}" -gt 0 ]; then
        TDD_LOCK_ERROR="Locked paths are symbolic links:$(printf ' %q' "${links[@]}")"
        return 1
    fi

    while IFS= read -r -d '' path; do
        _tdd_is_protected "$path" && deleted+=("$path")
    done < <(git diff -z --name-only --no-renames --diff-filter=D "$TDD_LOCK_BASE" "$TDD_LOCK_COMMIT")
    if [ "${#deleted[@]}" -gt 0 ]; then
        TDD_LOCK_ERROR="Locked files deleted up to [RED]:$(printf ' %q' "${deleted[@]}")"
        return 1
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

# Protected paths that differ from the [RED] commit, NUL-ended
_tdd_changed() {
    local commit path entry meta mode blob

    # Commits after the red one, so that a change that was undone later counts
    for commit in $(git rev-list "$TDD_LOCK_COMMIT..HEAD"); do
        while IFS= read -r -d '' path; do
            if _tdd_is_protected "$path"; then
                printf '%s\0' "$path"
            elif [ "$path" = pyproject.toml ] &&
                [ "$(git show "$commit:$path" 2> /dev/null | _tdd_test_settings)" != \
                    "$(git show "$TDD_LOCK_COMMIT:$path" 2> /dev/null | _tdd_test_settings)" ]; then
                printf '%s\0' "$path"
            fi
        done < <(git diff-tree -r -z --no-commit-id --name-only --no-renames "$commit")
    done

    # The working tree
    while IFS= read -r -d '' entry; do
        meta=${entry%%$'\t'*}
        path=${entry#*$'\t'}
        _tdd_is_protected "$path" || continue
        read -r mode _ blob <<< "$meta"
        if _tdd_behind_link "$path" || { [ ! -e "$path" ] && [ ! -L "$path" ]; }; then
            printf '%s\0' "$path"
        elif { [ "$mode" = 120000 ] && [ ! -L "$path" ]; } || { [ "$mode" != 120000 ] && [ -L "$path" ]; }; then
            printf '%s\0' "$path"
        elif [ "$(_tdd_hash "$path")" != "$blob" ]; then
            printf '%s\0' "$path"
        fi
    done < <(git ls-tree -r -z "$TDD_LOCK_COMMIT")

    if [ -f pyproject.toml ] &&
        [ "$(_tdd_test_settings < pyproject.toml)" != \
            "$(git show "$TDD_LOCK_COMMIT:pyproject.toml" 2> /dev/null | _tdd_test_settings)" ]; then
        printf 'pyproject.toml\0'
    fi

    # Files added since: tracked ones, then untracked ones that are new or edited
    while IFS= read -r -d '' path; do
        _tdd_is_protected "$path" && ! git cat-file -e "$TDD_LOCK_COMMIT:$path" 2> /dev/null &&
            printf '%s\0' "$path"
    done < <(git ls-files -z --cached)
    while IFS= read -r -d '' entry; do
        [ -z "${TDD_LOCK_UNTRACKED[$entry]:-}" ] || continue
        path=${entry#*$'\t'}
        git cat-file -e "$TDD_LOCK_COMMIT:$path" 2> /dev/null || printf '%s\0' "$path"
    done < <(_tdd_untracked)
    return 0
}

# Put the listed paths back to the [RED] commit and commit that. A copy of what
# was there stays under RALPH_TMP_DIR. Only locked paths inside the project are
# touched.
_tdd_restore() {
    local story_id="$1"
    shift
    local backup path
    local -a safe=() paths=()
    local -x GIT_LITERAL_PATHSPECS=1

    for path in "$@"; do
        if [[ $path == /* || /$path/ == */../* ]] ||
            { [ "$path" != pyproject.toml ] && ! _tdd_is_protected "$path"; }; then
            log_warn "Not restoring $(printf '%q' "$path")"
            continue
        fi
        safe+=("$path")
    done

    mkdir -p "$RALPH_TMP_DIR"
    backup=$(mktemp -d "$RALPH_TMP_DIR/locked_${story_id}.XXXXXX")
    # All copies and removals first: a file written back by git below must not be
    # copied through a link that was saved into the backup
    for path in "${safe[@]}"; do
        _tdd_behind_link "$path" && continue
        if [ -f "$path" ] || [ -L "$path" ]; then
            mkdir -p "$backup/$(dirname "$path")"
            cp -P "$path" "$backup/$path"
            rm -f "$path"
        fi
    done

    for path in "${safe[@]}"; do
        if [ "$(git cat-file -t "$TDD_LOCK_COMMIT:$path" 2> /dev/null)" = blob ]; then
            # git replaces a linked parent directory and never writes through it
            git checkout -q "$TDD_LOCK_COMMIT" -- "$path"
            paths+=("$path")
        else
            git update-index --force-remove -- "$path"
            git cat-file -e "HEAD:$path" 2> /dev/null && paths+=("$path")
        fi
    done

    if [ "${#paths[@]}" -gt 0 ] && ! git diff --cached --quiet -- "${paths[@]}"; then
        git commit -q -m "revert($story_id): restore locked tests" -- "${paths[@]}" ||
            log_warn "Could not commit the restored tests"
    fi
    log_info "Copy of the changed files: $backup"
}

tdd_lock_verify() {
    local story_id="$1"
    local -a changed=()

    if [ -z "$TDD_LOCK_COMMIT" ]; then
        TDD_LOCK_ERROR="No [RED] commit is locked"
        return 1
    fi
    mapfile -d '' -t changed < <(_tdd_changed | sort -zu)
    [ "${#changed[@]}" -gt 0 ] || return 0

    TDD_LOCK_ERROR="Locked test files changed after [RED]:$(printf ' %q' "${changed[@]}")"
    log_error "$TDD_LOCK_ERROR"
    _tdd_restore "$story_id" "${changed[@]}"
    return 1
}

# The story and fix calls are checked before the loop validates, so a change found
# after validation is validation's (a formatter, say)
tdd_lock_after_validation() {
    # STORY-000 has no lock
    [ -n "$TDD_LOCK_COMMIT" ] || return 0
    tdd_lock_verify "$1" || log_warn "Validation changed locked files; restored them"
}
