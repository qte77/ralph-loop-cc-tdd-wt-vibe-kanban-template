#!/usr/bin/env bash
# Write the PR text for a candidate that check_candidate.sh has accepted.
#
# Usage: build_pr_body.sh SUBJECT_DIR SUMMARY_JSON BASE_SHA PATCH_PATH RUN_URL OUT_BODY
#   SUBJECT_DIR  the checkout whose index check_candidate.sh has just judged
#   PATCH_PATH   where the PR adds the patch, for the apply steps
#
# Diffs and story titles are agent text. They only appear in a fence longer than any backtick run in them,
# with mentions, issue references and links broken up.
set -euo pipefail

subject=$1 summary=$2 base=$3 patch_path=$4 run_url=$5 out=$6
max_diff=30000 max_list=8000 # bytes; GitHub's limit for a PR body is 65536 characters
# A file belongs to the CI guards if it names one of these before or after the change, or is on the list
guard='RALPH_CI_|ralph_ci_|RALPH_PERMISSION_MODE|claude_(ci|permission|budget)_flags|COST_LIMIT|run_cost|ralph_refuse_ci_mode|ENV_SCRUB|check_candidate|build_pr_body'

g() { git -C "$subject" -c core.hooksPath=/dev/null -c core.quotePath=true "$@"; }
work=$(mktemp -d); trap 'rm -rf "$work"' EXIT

# Print file $1 in a fence, cut to $2 bytes
fenced() {
  local text="$work/fenced" longest
  head -c "$2" "$1" | iconv -c -f UTF-8 -t UTF-8 |
    sed -E 's/@/(at)/g; s/#([0-9])/(no.)\1/g; s/([Gg][Hh])-([0-9])/\1 \2/g; s|://|:(slashes)|g' > "$text" || true
  longest=$({ grep -oE '`+' "$text" || true; } | LC_ALL=C sort -r | head -n 1)
  local mark='```'
  [ "${#longest}" -lt 3 ] || mark="$longest\`"
  printf '%stext\n' "$mark"; cat "$text"
  [ -z "$(tail -c 1 "$text")" ] || echo
  printf '%s\n' "$mark"
  if [ "$(stat -c %s "$1")" -gt "$2" ]; then printf '\n**Cut here.** The rest is only in the patch file.\n'; fi
}

guard_files=(
  ralph/scripts/lib/common.sh ralph/scripts/lib/run_cost.sh
  ralph/scripts/tests/test_{ci_mode,claude_args,cost_cap,permission_mode,run_cost,validate_gate,validation_env}.bats
  docs/research/agentic-ci-hardening.md
)

is_guard() {
  local f
  for f in "${guard_files[@]}"; do [ "$1" != "$f" ] || return 0; done
  g show ":$1" 2> /dev/null | grep -qaE "$guard" && return 0
  g show "$base:$1" 2> /dev/null | grep -qaE "$guard"
}

: > "$work/guard"; : > "$work/other"; prompts=()
while IFS=$'\t' read -r -d '' added removed path; do
  case $path in
    ralph/LEARNINGS.md | ralph/docs/templates/*) prompts+=("$path"); continue ;;
  esac
  list=other; if is_guard "$path"; then list=guard; fi
  printf '%s (+%s -%s)\n' "$path" "$added" "$removed" >> "$work/$list"
done < <(g diff --cached --numstat -z --no-renames --no-ext-diff --no-textconv "$base")

# Numbers and stories from the agent's summary; anything of another type is "unknown"
number() { jq -r "try ($1 | if type == \"number\" then tostring else \"unknown\" end) catch \"unknown\"" "$summary" 2> /dev/null || echo unknown; }
jq -r 'try (.stories | if type == "array" then .[] else empty end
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
    fenced "$work/prompts" "$max_diff"
  else
    echo None.
  fi
  printf '\n## Changes to the guard code\n\nThese files hold CI-mode checks, cost limits, or their tests and design. Check that nothing got weaker.\n\n'
  if [ -s "$work/guard" ]; then fenced "$work/guard" "$max_list"; else echo None.; fi
  printf '\n## Other files\n\nNo known guard name was found in these. That does not mean they are safe: a guard can be weakened from any script.\n\n'
  if [ -s "$work/other" ]; then fenced "$work/other" "$max_list"; else echo None.; fi
  printf '\n## Stories, as the run reports them\n\n'
  fenced "$work/stories" "$max_list"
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
} > "$out"
