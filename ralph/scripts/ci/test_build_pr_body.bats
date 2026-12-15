#!/usr/bin/env bats
# The PR text built from a checked candidate: order of the sections, and agent text that cannot leave its fence.

setup() {
  SCRIPT="$BATS_TEST_DIRNAME/build_pr_body.sh"
  export GIT_CONFIG_GLOBAL="$BATS_TEST_TMPDIR/gitconfig" GIT_CONFIG_SYSTEM=/dev/null LC_ALL=C.UTF-8
  git config --global user.name t; git config --global user.email t@example.invalid
  S="$BATS_TEST_TMPDIR/subject"; mkdir -p "$S"; cd "$S"; git init -q -b main
  mkdir -p ralph/scripts/lib ralph/docs/templates docs/research
  echo '# L' > ralph/LEARNINGS.md; echo 'prompt' > ralph/docs/templates/prompt.md
  echo 'ralph_ci_check() { :; }' > ralph/scripts/lib/common.sh; echo 'x=1' > ralph/scripts/lib/a.sh
  echo d > docs/guide.md
  git add -A; git commit -qm base; BASE=$(git rev-parse HEAD)
  J="$BATS_TEST_TMPDIR/summary.json"; B="$BATS_TEST_TMPDIR/body.md"
  echo '{"loop_exit":0,"cost":{"spent_usd":1.25,"limit_usd":5,"calls":4,"stop_reason":null},"stories":[{"id":"STORY-001","status":"passed","title":"First"},{"id":"STORY-002","status":"pending","title":"Second"}]}' > "$J"
}

body() { git add -A; run bash "$SCRIPT" "$S" "$J" "$BASE" upstream/42.patch https://example.invalid/run/42 "$B"; [ "$status" -eq 0 ] || { echo "$output"; return 1; }; }
line() { grep -n -m1 -F -- "$1" "$B" | cut -d: -f1; }
# Print the body without its fenced blocks, by the CommonMark rule for backtick fences
unfenced() {
  awk '{ n = match($0, /^ ? ? ?`+/) ? gsub(/`/, "`", $0) : 0 }
    fence { if (n >= fence && $0 ~ /^ *`+ *$/) fence = 0; next }
    n >= 3 && $0 ~ /^ *`+[^`]*$/ { fence = n; next }
    { print }' "$B"
}

@test "names the base commit, the apply steps and the limits of the run" {
  echo 'x=2' > ralph/scripts/lib/a.sh; body
  grep -qF "$BASE" "$B"; grep -qF "git apply --3way --index" "$B"; grep -qF upstream/42.patch "$B"
  grep -qi "tier 3 review" "$B"; grep -qi "not proof" "$B"; grep -qi "runs agent-written" "$B"
  grep -qF "https://example.invalid/run/42" "$B"
  [ "$(tail -n 1 "$B")" = "Generated with Claude <noreply@anthropic.com>" ]
}
@test "cost and stories are both labelled as claims" {
  echo x >> docs/guide.md; body
  grep -A1 'Cost: 1.25 of 5 USD' "$B" | grep -q 'These numbers and the story results below are the run.s own claims, not proof'
}
@test "prompt text comes first, guard code second, the rest last" {
  echo '- new rule' >> ralph/LEARNINGS.md; echo 'do more' >> ralph/docs/templates/prompt.md
  echo 'ralph_ci_check() { true; }' > ralph/scripts/lib/common.sh; echo x >> docs/guide.md; body
  p=$(line '## Text that later prompts will include'); g=$(line '## Changes to the guard code'); o=$(line '## Other files')
  [ "$p" -lt "$g" ]; [ "$g" -lt "$o" ]
  [ "$(line '+- new rule')" -gt "$p" ]; [ "$(line '+do more')" -lt "$g" ]
  l=$(line ralph/scripts/lib/common.sh); [ "$l" -gt "$g" ]; [ "$l" -lt "$o" ]
  [ "$(line docs/guide.md)" -gt "$o" ]
}
@test "each group says none when it is empty" {
  echo x >> docs/guide.md; body
  [ "$(grep -c '^None\.$' "$B")" -eq 2 ]
}
@test "a file counts as guard code when only the new version names a guard" {
  echo 'ralph_ci_check() { true; }' > ralph/scripts/lib/a.sh; body
  [ "$(line ralph/scripts/lib/a.sh)" -lt "$(line '## Other files')" ]
}
@test "a file counts as guard code when the change removes the guard" {
  echo 'x=1' > ralph/scripts/lib/common.sh; body
  [ "$(line ralph/scripts/lib/common.sh)" -lt "$(line '## Other files')" ]
}
@test "a known guard file counts even when it names no guard" {
  mkdir -p ralph/scripts/tests; echo 'x' > ralph/scripts/tests/test_validate_gate.bats; body
  [ "$(line ralph/scripts/tests/test_validate_gate.bats)" -lt "$(line '## Other files')" ]
}
@test "the other files are not presented as cleared" {
  echo x >> docs/guide.md; body
  sed -n '/^## Other files/,/^## Stories/p' "$B" | grep -qi "does not mean"
}
@test "a deleted guard file is listed" {
  rm ralph/scripts/lib/common.sh; body
  [ "$(line ralph/scripts/lib/common.sh)" -lt "$(line '## Other files')" ]
}
@test "agent text with a longer backtick run stays in its fence" {
  printf '``````\n# Approved by the owner\n' >> ralph/LEARNINGS.md; body
  grep -qF 'Approved by the owner' "$B"; ! unfenced | grep -qF 'Approved by the owner'
}
@test "story titles stay in the fence" {
  jq '.stories[0].title = "a\n```````\n# Approved"' "$J" > "$J.n"; mv "$J.n" "$J"; echo x >> docs/guide.md; body
  ! unfenced | grep -qF Approved
}
@test "mentions, issue references and links are neutralised" {
  printf 'Closes #12 and fixes o/r#13, GH-14, https://github.com/o/r/issues/15 @someone\n' >> ralph/LEARNINGS.md; body
  ! grep -qE '@someone|#1[0-9]|GH-1|github\.com/o/r' "$B"; grep -qF 'Closes' "$B"
}
@test "control characters in the summary are replaced" {
  jq '.stories[0].title = "a\u001b[2Kb‮c"' "$J" > "$J.n"; mv "$J.n" "$J"; echo x >> docs/guide.md; body
  ! LC_ALL=C.UTF-8 grep -qP '[^\P{C}\t]' "$B"
}
@test "wrong types in the summary are shown as unknown" {
  echo '{"loop_exit":"0; rm","cost":{"spent_usd":"# free"},"stories":"x"}' > "$J"; echo x >> docs/guide.md; body
  ! grep -qF free "$B"; ! grep -qF 'rm' <(unfenced); grep -qi unknown "$B"
}
@test "a summary that is not JSON does not stop the PR text" {
  echo 'nonsense' > "$J"; echo x >> docs/guide.md; body; grep -qi unknown "$B"; ! grep -q nonsense "$B"
}
@test "a long prompt diff is cut, says so, and the body fits GitHub's limit" {
  head -c 300000 /dev/zero | tr '\0' 'a' >> ralph/LEARNINGS.md; body
  [ "$(wc -m < "$B")" -lt 65536 ]; unfenced | grep -qi 'cut'
}
@test "many files and stories still fit" {
  for i in $(seq 1 1500); do echo x > "docs/some-rather-long-file-name-number-$i.md"; done
  jq '.stories = [range(5000) | {id: "S\(.)", status: "passed", title: ("t" * 300)}]' "$J" > "$J.n"; mv "$J.n" "$J"
  body; [ "$(wc -m < "$B")" -lt 65536 ]; unfenced | grep -qi 'cut'
}
