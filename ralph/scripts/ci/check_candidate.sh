#!/usr/bin/env bash
# Judge the agent job's output and write a fresh patch from the checked result.
#
# Usage: check_candidate.sh ARTIFACT_DIR SUBJECT_DIR BASE_SHA OUT_PATCH
#   ARTIFACT_DIR  downloaded artifact: candidate.patch and summary.json, nothing else
#   SUBJECT_DIR   clean template checkout at BASE_SHA
# Exit: 0 accepted and OUT_PATCH written, 1 rejected, 3 the agent changed nothing.
#
# Everything in ARTIFACT_DIR is untrusted. The rules look at git's own parse of the applied patch, never
# at the patch text, and agent-made names are printed with %q only. A tool that is missing or fails rejects.
set -euo pipefail
export LC_ALL=C.UTF-8 # the same verdict whatever the caller's locale is

artifact=$1 subject=$2 base=$3 out=$4
max_patch=262144 max_summary=65536 # bytes
max_files=50 max_path=200 # so that build_pr_body.sh can name every file without a cut
allowed=(ralph/scripts/ ralph/docs/templates/ docs/)
allowed_files=(ralph/LEARNINGS.md)
denied=(docs/plans/ ralph/scripts/ci/) # beats an allow; lower case, compared without regard to case

reject() { printf 'REJECTED %s\n' "$1" >&2; exit 1; }
g() { git -C "$subject" -c core.hooksPath=/dev/null -c core.fsmonitor=false -c core.quotePath=true -c diff.ignoreSubmodules=none "$@"; }

rm -f "$out" || reject "tools: rm is missing or cannot remove an old $out"

for t in git grep sed head stat realpath mktemp cp rm; do
  command -v "$t" > /dev/null || reject "tools: $t is missing"
done
raw=$(mktemp); trap 'rm -f "$raw"' EXIT

# Number of the first line in $raw that matches "grep $@", empty if none. Only grep's 1 means no match.
first_line() {
  local rc=0 hit
  hit=$(grep -a -n -m1 "$@" "$raw") || rc=$?
  [ "$rc" -le 1 ] || return "$rc"
  printf '%s' "${hit%%:*}"
}

# Characters that a viewer hides or that reorder text: control, format and unassigned characters except tab,
# line separators, variation selectors, blank fillers
hidden='[^\P{C}\t]|[\p{Zl}\p{Zp}\x{034F}\x{115F}\x{1160}\x{17B4}\x{17B5}\x{180B}-\x{180F}\x{2800}\x{3164}\x{FFA0}\x{FE00}-\x{FE0F}\x{E0100}-\x{E01EF}]'

# Finding nothing only counts if grep finds a known case here, in this locale
printf '+a\tb\n+a\xe2\x80\x8bb\n' > "$raw"
[ "$(first_line -P "^\+.*(?:$hidden)")" = 2 ] || reject "tools: grep does not find hidden characters"
printf '+a\n+a\xff\n' > "$raw"
[ "$(first_line -v -x '.*')" = 2 ] || reject "tools: grep does not find invalid UTF-8"

# 1. Exactly the two expected regular files, each within its size limit
shopt -s nullglob dotglob
entries=("$artifact"/*)
[ "${#entries[@]}" -eq 2 ] || reject "artifact: expected 2 files, found ${#entries[@]}"
for f in candidate.patch summary.json; do
  if [ ! -f "$artifact/$f" ] || [ -L "$artifact/$f" ]; then reject "artifact: $f is missing or not a regular file"; fi
done
[ "$(stat -c %s "$artifact/candidate.patch")" -le "$max_patch" ] || reject "size: candidate.patch"
[ "$(stat -c %s "$artifact/summary.json")" -le "$max_summary" ] || reject "size: summary.json"
[ -s "$artifact/candidate.patch" ] || { echo "no change"; exit 3; }

# 2. Apply to the index of a clean checkout of the base commit
[ "$(g rev-parse HEAD)" = "$base" ] || reject "base: subject is not at the base commit"
state=$(g status --porcelain --ignored) || reject "base: git status failed"
[ -z "$state" ] || reject "base: subject is not clean"
g apply --index --whitespace=nowarn "$(realpath "$artifact/candidate.patch")" > /dev/null 2>&1 ||
  reject "apply: git does not accept the patch"

# 3. Judge every entry of git's own diff
judge_path() {
  local path=$1 lower=${1,,} ok=false p part
  [[ $path =~ ^[A-Za-z0-9._/-]+$ ]] || { echo characters; return; }
  [ "${#path}" -le "$max_path" ] || { echo size; return; }
  for p in "${allowed[@]}"; do [[ $path == "$p"* ]] && ok=true; done
  for p in "${allowed_files[@]}"; do [[ $path == "$p" ]] && ok=true; done
  for p in "${denied[@]}"; do [[ $lower == "$p"* ]] && ok=false; done
  $ok || { echo path; return; }
  local -a parts
  IFS=/ read -ra parts <<< "$lower" || { echo name; return; }
  for part in "${parts[@]}"; do
    case $part in
      .* | *. | -* | agents.md | claude.md | claude.local.md | makefile* | gnumakefile* | package.json | \
        package-lock.json | pyproject.toml | uv.lock | requirements*.txt) echo name; return ;;
    esac
  done
}

judge_mode() { # old, new
  case "$1 $2" in
    "100644 100644" | "100755 100755" | "000000 100644" | "100644 000000" | "100755 000000") ;;
    *) echo mode ;;
  esac
}

g diff --cached --raw -z --no-renames --no-ext-diff "$base" > "$raw" || reject "git: diff --raw failed"
count=0 bad=0
while IFS= read -r -d '' meta && IFS= read -r -d '' path; do
  count=$((count + 1)); [ "$count" -le "$max_files" ] || reject "size: more than $max_files files"
  read -r old new _ <<< "${meta#:}"
  why=$(judge_path "$path"); why=${why:-$(judge_mode "$old" "$new")}
  if [ -n "$why" ]; then bad=$((bad + 1)); printf 'REJECTED %s: %q (%s to %s)\n' "$why" "$path" "$old" "$new" >&2; fi
done < "$raw"
[ "$bad" -eq 0 ] || exit 1
[ "$count" -gt 0 ] || { echo "no change"; exit 3; }

# A reviewer cannot read a binary change; numstat shows it as "-	-"
g diff --cached --numstat --no-renames --no-ext-diff --no-textconv "$base" > "$raw" || reject "git: diff --numstat failed"
n=$(first_line '^-') || reject "binary: the search for binary files failed"
[ -z "$n" ] || reject "binary: the patch changes a binary file"

# 4. The committed patch comes from this index, not from the agent's file
g diff --cached --full-index --no-renames --no-ext-diff --no-textconv --no-color --src-prefix=a/ --dst-prefix=b/ "$base" > "$raw" ||
  reject "git: diff failed"
# A short patch can copy a large file many times
[ "$(stat -c %s "$raw")" -le "$max_patch" ] || reject "size: the written patch"

# Print "file line N" for the added line at line $1 of the checked patch. Counts each hunk's lines, so an
# added line that looks like a file header is not taken for one.
locate() {
  local target=$1 n=0 file='' old=0 new=0 at=0 text
  while IFS= read -r text; do
    n=$((n + 1))
    if [ "$old" -gt 0 ] || [ "$new" -gt 0 ]; then
      [ "$n" -lt "$target" ] || { printf '%q line %s' "$file" "$at"; return; }
      case $text in
        +*) new=$((new - 1)); at=$((at + 1)) ;;
        -*) old=$((old - 1)) ;;
        ' '*) old=$((old - 1)); new=$((new - 1)); at=$((at + 1)) ;;
      esac
    elif [[ $text == '+++ b/'* ]]; then
      file=${text#+++ b/}
    elif [[ $text =~ ^@@\ -[0-9]+(,([0-9]+))?\ \+([0-9]+)(,([0-9]+))?\ @@ ]]; then
      old=${BASH_REMATCH[2]:-1} at=${BASH_REMATCH[3]} new=${BASH_REMATCH[5]:-1}
    fi
  done < "$raw"
}

# The patch is all the reviewer sees, so an added line must not hold hidden text. Lines that are not valid
# UTF-8 do not match ".*".
n=$(first_line -v -x '.*') || reject "text: the check for invalid UTF-8 failed"
[ -z "$n" ] || reject "text: $(LC_ALL=C locate "$n"): invalid UTF-8"
n=$(first_line -P "^\+.*(?:$hidden)") || reject "text: the check for hidden characters failed"
if [ -n "$n" ]; then
  char=$(sed -n "${n}p" "$raw" | grep -a -o -P "$hidden" | head -n 1) || true
  reject "text: $(LC_ALL=C locate "$n"): U+$(printf '%04X' "'$char")"
fi

cp "$raw" "$out"
echo "accepted: $count files"
