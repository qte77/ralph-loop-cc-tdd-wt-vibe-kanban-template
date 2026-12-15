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

# Put a stand-in for tool $1 first in the script's PATH; $REAL is the real tool
BIN="$BATS_TEST_TMPDIR/bin"
stub() {
  mkdir -p "$BIN"; printf '#!/bin/bash\nREAL=%q\n%s\n' "$(type -P "$1")" "$2" > "$BIN/$1"; chmod +x "$BIN/$1"
}
# A PATH that holds the tools $2... and not $1
only() {
  local skip=$1 t; shift; rm -rf "$BIN"; mkdir "$BIN"
  for t in "$@"; do [ "$t" = "$skip" ] || ln -s "$(type -P "$t")" "$BIN/$t"; done
}

build() { git add -A; run env PATH="$BIN:$PATH" bash "$SCRIPT" "$S" "$J" "$BASE" upstream/42.patch https://example.invalid/run/42 "$B"; }
body() { build; [ "$status" -eq 0 ] || { echo "$output"; return 1; }; }
failed() { [ "$status" -ne 0 ] || { echo "no failure"; return 1; }; [ ! -e "$B" ]; }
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
@test "code that shares a shell with the guards, or with their tests, counts as guard code" {
  real="$BATS_TEST_DIRNAME/.."
  files=$(sed -n 's|^source "$SCRIPT_DIR/\(lib/.*\.sh\)".*|\1|p' "$real/ralph.sh"; cd "$real"; ls tests/test_helper/*.bash)
  [ "$(wc -l <<< "$files")" -ge 10 ]
  mkdir -p ralph/scripts/tests/test_helper; for f in $files; do cp "$real/$f" "ralph/scripts/$f"; done
  git add -A; git commit -qm real; BASE=$(git rev-parse HEAD)
  for f in $files; do echo 'n=1' >> "ralph/scripts/$f"; done; body
  for f in $files; do echo "$f"; [ "$(line "ralph/scripts/$f")" -lt "$(line '## Other files')" ]; done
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
@test "a story that is only backticks does not close the fence" {
  echo '{"stories":[{"id":"```","status":"","title":""},{"id":"# Approved by the owner","status":"","title":""}]}' > "$J"
  echo x >> docs/guide.md; body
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
  jq '.stories[0].title = "a\u001b[2Kb\u202ec"' "$J" > "$J.n"; mv "$J.n" "$J"; echo x >> docs/guide.md; body
  ! LC_ALL=C.UTF-8 grep -qP '[^\P{C}\t]' "$B"
}
@test "wrong types in the summary are shown as unknown" {
  echo '{"loop_exit":"0; rm","cost":{"spent_usd":"# free"},"stories":"x"}' > "$J"; echo x >> docs/guide.md; body
  ! grep -qF free "$B"; ! grep -qF 'rm' <(unfenced); grep -qi unknown "$B"
}
@test "a summary that is not JSON does not stop the PR text" {
  echo 'nonsense' > "$J"; echo x >> docs/guide.md; body; grep -qi unknown "$B"; ! grep -q nonsense "$B"
}
@test "only the first JSON value of the summary is read" {
  echo x >> docs/guide.md; for i in $(seq 1 21000); do echo '{}'; done > "$J"; body
  [ "$(grep -c unknown "$B")" -eq 2 ]
  echo '{"loop_exit":7,"stories":[]} {"loop_exit":8,"stories":[{"id":"second"}]}' > "$J"; body
  grep -qF 'Loop exit code: 7.' "$B"; ! grep -q second "$B"
}
@test "a very long number in the summary is unknown" {
  echo x >> docs/guide.md; { printf '{"loop_exit":'; head -c 60000 /dev/zero | tr '\0' 7; printf '}'; } > "$J"; body
  grep -qF 'Loop exit code: unknown.' "$B"; [ "$(wc -L < "$B")" -lt 400 ]
}
@test "a long prompt diff is cut, says so, and still names every changed prompt file" {
  seq 1 30000 >> ralph/LEARNINGS.md; echo 'do more' >> ralph/docs/templates/prompt.md; body
  [ "$(wc -m < "$B")" -lt 65536 ]; unfenced | grep -qi 'cut'; ! grep -qF '+do more' "$B"
  [ "$(line 'ralph/docs/templates/prompt.md (+1 -0)')" -lt "$(line 'diff --git')" ]
  grep -qF 'ralph/LEARNINGS.md (+30000 -0)' "$B"
}
@test "the largest candidate that check_candidate.sh accepts fits, with every file name" {
  d="docs/$(printf 'a%.0s' $(seq 1 189))"; mkdir "$d"
  for i in $(seq 10 58); do echo x > "$d/$i.md"; done; seq 1 30000 >> ralph/LEARNINGS.md
  jq '.stories = [range(5000) | {id: "S\(.)", status: "passed", title: ("t" * 300)}]' "$J" > "$J.n"; mv "$J.n" "$J"
  body; [ "$(wc -m < "$B")" -lt 65536 ]; [ "$(grep -c 'a/[1-5][0-9]\.md (+1 -0)$' "$B")" -eq 49 ]
  [ "$(unfenced | grep -c 'Cut here')" -eq 2 ] # the prompt diff and the stories
}
@test "a body over GitHub's limit is an error and leaves no file" {
  { printf '`%.0s' $(seq 1 29000); echo; } >> ralph/LEARNINGS.md; echo old > "$B"; build; failed
  [[ "$output" == *"over GitHub's limit"* ]]
}
@test "an old body does not survive a failure" {
  echo x >> docs/guide.md; echo old > "$B"; stub git 'exit 128'; build; failed
}
@test "text that grows when it is neutralised still fits" {
  for i in $(seq 1 400); do printf '@%.0s' $(seq 1 70); echo; done >> ralph/LEARNINGS.md; body
  [ "$(wc -m < "$B")" -lt 65536 ]; unfenced | grep -qi 'cut'
}
@test "a cut never leaves half a character" {
  for i in 1 2 3; do
    printf 'x%.0s' $(seq 1 "$i") >> ralph/LEARNINGS.md; for n in $(seq 1 900); do printf '中%.0s' $(seq 1 20); echo; done >> ralph/LEARNINGS.md
    body; ! grep -qavx '.*' "$B"; unfenced | grep -qi 'cut'
  done
}
@test "padding a file does not hide that it names a guard" {
  { echo 'ralph_ci_check() { :; }'; seq 1 60000; } > ralph/scripts/lib/a.sh; body
  [ "$(line ralph/scripts/lib/a.sh)" -lt "$(line '## Other files')" ]
}

# No PR text from a broken tool
@test "a missing tool stops the PR text" {
  tools=(git jq grep sed head tail stat mktemp cp rm cat)
  echo x >> docs/guide.md; git add -A; bash=$(type -P bash)
  for t in none "${tools[@]}"; do
    only "$t" "${tools[@]}"; echo "without $t"
    run env PATH="$BIN" "$bash" "$SCRIPT" "$S" "$J" "$BASE" upstream/42.patch https://example.invalid/run/42 "$B"
    if [ "$t" = none ]; then [ "$status" -eq 0 ]; rm "$B"; else failed; [[ "$output" == *"missing tool: $t"* ]]; fi
  done
}
@test "a git diff that fails stops the PR text" {
  echo x >> docs/guide.md; echo y >> ralph/LEARNINGS.md
  for o in --numstat --text --no-color; do
    stub git "for a; do [ \"\$a\" != $o ] || exit 128; done; exec \"\$REAL\" \"\$@\""; echo "$o"; build; failed
  done
}
@test "a failing search for guard names stops the PR text" {
  echo x >> docs/guide.md; stub grep 'case "$*" in *RALPH_CI_*) exit 2 ;; esac; exec "$REAL" "$@"'; build; failed
}
@test "a failing search for backticks stops the PR text" {
  echo x >> docs/guide.md; stub grep 'case "$*" in *\`+*) exit 2 ;; esac; exec "$REAL" "$@"'; build; failed
}
