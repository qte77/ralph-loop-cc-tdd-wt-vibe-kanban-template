#!/usr/bin/env bash
# Write the PR text for a candidate that check_candidate.sh has accepted.
#
# Usage: build_pr_body.sh SUBJECT_DIR SUMMARY_JSON BASE_SHA PATCH_PATH RUN_URL OUT_BODY
#   SUBJECT_DIR  the checkout whose index check_candidate.sh has just judged
#   PATCH_PATH   where the PR adds the patch, for the apply steps
#
# Diffs and story titles are agent text. They only appear in a fence longer than any backtick run in them,
# with mentions, issue references and links broken up. A tool that is missing or fails, or a text over
# GitHub's limit, stops the script, and then there is no OUT_BODY.
set -euo pipefail
export LC_ALL=C.UTF-8

subject=$1 summary=$2 base=$3 patch_path=$4 run_url=$5 out=$6
max_diff=30000 max_stories=8000 max_body=65536 # bytes; GitHub's limit for a PR body is 65536 characters
# A file belongs to the CI guards if it names one of these before or after the change, or is on the list
guard='RALPH_CI_|ralph_ci_|RALPH_PERMISSION_MODE|claude_(ci|permission|budget)_flags|COST_LIMIT|run_cost|ralph_refuse_ci_mode|ENV_SCRUB|check_candidate|build_pr_body|tdd_lock'

g() { git -C "$subject" -c core.hooksPath=/dev/null -c core.fsmonitor=false -c core.quotePath=true -c diff.ignoreSubmodules=none "$@"; }

rm -f "$out" || { echo "missing tool: rm, or it cannot remove an old $out" >&2; exit 1; }
for t in git jq grep sed head tail stat mktemp cp rm cat; do
  command -v "$t" > /dev/null || { echo "missing tool: $t" >&2; exit 1; }
done
work=$(mktemp -d); trap 'rm -rf "$work"' EXIT

# Print file $1 in a fence, cut to whole lines within $2 bytes. File lists get no $2: check_candidate.sh
# limits the number of files and the length of a path.
fenced() {
  local text="$work/fenced" cut="$work/cut" max=${2:-$max_body} size last runs run rc=0 mark='```'
  sed -E 's/@/(at)/g; s/#([0-9])/(no.)\1/g; s/([Gg][Hh])-([0-9])/\1 \2/g; s|://|:(slashes)|g' "$1" > "$text"
  size=$(stat -c %s "$text")
  if [ "$size" -gt "$max" ]; then head -c "$max" "$text" > "$cut"; sed '$d' "$cut" > "$text"; fi
  runs=$(grep -a -oE '`+' "$text") || rc=$?
  [ "$rc" -le 1 ] || { echo "the search for backticks failed" >&2; return 1; } # 1 means none
  while read -r run; do [ "${#run}" -lt "${#mark}" ] || mark="$run\`"; done <<< "$runs"
  printf '%stext\n' "$mark"; cat "$text"
  last=$(tail -c 1 "$text")
  [ -z "$last" ] || echo
  printf '%s\n' "$mark"
  if [ "$size" -gt "$max" ]; then printf '\n**Cut here.** The rest is only in the patch file.\n'; fi
}

# ralph.sh loads the libraries into one shell, so each of them can redefine a guard
guard_files=(
  ralph/scripts/lib/{common,config,adapter,validate_json,generate_app_docs,vibe,compound,run_cost,tdd_lock,scaffold_test}.sh
  ralph/scripts/tests/test_helper/{common-setup,fail}.bash
  ralph/scripts/tests/test_{ci_mode,claude_args,cost_cap,permission_mode,run_cost,tdd_lock,validate_gate,validation_env}.bats
  docs/research/agentic-ci-hardening.md
)

# 0 for a guard file, 1 for another, 2 or more for an error. Searches the whole file, old and new.
is_guard() {
  local f
  for f in "${guard_files[@]}"; do [ "$1" != "$f" ] || return 0; done
  g diff --cached --text -U1000000 --no-renames --no-ext-diff --no-textconv "$base" -- "$1" > "$work/both" || return 2
  grep -qaE "$guard" "$work/both"
}

: > "$work/guard"; : > "$work/other"; : > "$work/prompt"; prompts=()
g diff --cached --numstat -z --no-renames --no-ext-diff --no-textconv "$base" > "$work/files"
while IFS=$'\t' read -r -d '' added removed path; do
  case $path in
    ralph/LEARNINGS.md | ralph/docs/templates/*) prompts+=("$path"); list=prompt ;;
    *)
      rc=0; is_guard "$path" || rc=$?
      case $rc in
        0) list=guard ;;
        1) list=other ;;
        *) echo "the search for guard names failed" >&2; exit 1 ;;
      esac ;;
  esac
  printf '%s (+%s -%s)\n' "$path" "$added" "$removed" >> "$work/$list"
done < "$work/files"

# Numbers and stories from the first JSON value of the agent's summary; anything else is "unknown"
number() {
  local n
  n=$(jq -nr "first(inputs) | $1 | numbers" "$summary" 2> /dev/null) || n=
  if [[ $n =~ ^-?[0-9]+(\.[0-9]+)?([eE][+-]?[0-9]+)?$ ]] && [ "${#n}" -le 24 ]; then echo "$n"; else echo unknown; fi
}
jq -nr 'first(inputs) | try (.stories | if type == "array" then .[] else empty end
    | [.id, .status, .title] | map(if type == "string" then gsub("[\\p{C}\\p{Z}]+"; " ")[0:100] else "unknown" end)
    | join("  ")) catch empty' "$summary" > "$work/stories" 2> /dev/null || : > "$work/stories"
[ -s "$work/stories" ] || echo unknown > "$work/stories"

{
  cat << TEXT
A Ralph loop run wrote this change. No person has read it yet. It needs a tier 3 review before anyone applies it.

- This PR adds one file, \`$patch_path\`. The patch is for the template repository at commit \`$base\`.
- Run: $run_url
- Loop exit code: $(number .loop_exit). Cost: $(number .cost.spent_usd) of $(number .cost.limit_usd) USD in $(number .cost.calls) calls, by the CLI's own estimate.
- These numbers and the story results below are the run's own claims, not proof. The agent could edit the checks that it ran and the files that these values come from.
- In the quoted text, mentions, issue numbers and links are broken up on purpose. The patch file has the exact text.

## Text that later prompts will include

Read this as instructions to the next run, not as notes.

TEXT
  if [ "${#prompts[@]}" -gt 0 ]; then
    g diff --cached --no-renames --no-ext-diff --no-textconv --no-color "$base" -- "${prompts[@]}" > "$work/prompts"
    fenced "$work/prompt"; echo; fenced "$work/prompts" "$max_diff"
  else
    echo None.
  fi
  printf '\n## Changes to the guard code\n\nThese files hold CI-mode checks, cost limits, or their tests and design, or share a shell with them. Check that nothing got weaker.\n\n'
  if [ -s "$work/guard" ]; then fenced "$work/guard"; else echo None.; fi
  printf '\n## Other files\n\nNo known guard name was found in these. That does not mean they are safe: a guard can be weakened from any script.\n\n'
  if [ -s "$work/other" ]; then fenced "$work/other"; else echo None.; fi
  printf '\n## Stories, as the run reports them\n\n'
  fenced "$work/stories" "$max_stories"
  cat << TEXT

## How to apply it, after the review

In a clone of the template, on a new branch at the commit named above:

\`\`\`sh
git switch -c <branch> $base
git apply --3way --index <path to this repo>/$patch_path
\`\`\`

Pushing that branch runs agent-written tests in the template's CI.

Generated with Claude <noreply@anthropic.com>
TEXT
} > "$work/body"
[ "$(stat -c %s "$work/body")" -le "$max_body" ] || { echo "the text is over GitHub's limit" >&2; exit 1; }
cp "$work/body" "$out"
