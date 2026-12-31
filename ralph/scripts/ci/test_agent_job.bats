#!/usr/bin/env bats
# The agent job from a pinned template checkout to its artifact, with a stub claude.
# The last word on the artifact belongs to check_candidate.sh, so the tests ask it.

bats_require_minimum_version 1.5.0

setup() {
  export GIT_CONFIG_GLOBAL="$BATS_TEST_TMPDIR/gitconfig" GIT_CONFIG_SYSTEM=/dev/null
  git config --global user.name t; git config --global user.email t@example.invalid
  T="$BATS_TEST_TMPDIR" ROOT="$(cd "$BATS_TEST_DIRNAME/../../.." && pwd)"
  unset "${!RALPH_@}" "${!COMPOUND_@}" VIBE_URL ANTHROPIC_API_KEY CLAUDE_CODE_SUBPROCESS_ENV_SCRUB

  # The consumer's pinned template as on a runner: shallow, detached, and its branch is not the pinned commit
  mkdir "$T/template"; cp -r "$ROOT"/{ralph,src,tests,Makefile,Makefile.ralph,.gitignore} "$T/template/"
  mkdir "$T/template/docs"; echo guide > "$T/template/docs/guide.md"
  git -C "$T/template" init -q -b main; git -C "$T/template" add -A
  git -C "$T/template" commit -qm one; git -C "$T/template" commit -qm two --allow-empty
  git clone -q --depth 1 "file://$T/template" "$T/runner"
  BASE=$(git -C "$T/runner" rev-parse HEAD)
  git -C "$T/runner" commit -qm "not pinned" --allow-empty; git -C "$T/runner" checkout -q --detach "$BASE"
  JOB="$T/runner/ralph/scripts/ci/agent_job.sh" SUBJECT="$T/work/subject" OUT="$T/artifact"
  mkdir -p "$T/work/feeds" "$T/bin"; echo news > "$T/work/feeds/digest.md"; echo "Write a PRD." > "$T/prompt.md"

  export CALLS="$T/calls" KEYS="$T/keys" PRD_FILE="$T/prd.md"; : > "$CALLS"; : > "$KEYS"
  export RALPH_CI_STATE_DIR="$T/state" RALPH_CI_TOOLS=Bash,Edit,Read RALPH_CI_ALLOWED_TOOLS=Read,Edit RALPH_CI_MAX_TURNS=40
  export RALPH_COST_LIMIT=2 RALPH_RUN_COST_LIMIT=10 RALPH_CI_PRD_COST_LIMIT=3 RALPH_CI_LOOP_COST_LIMIT=7
  write_prd; stubs; export PATH="$T/bin:$PATH"
}

write_prd() {
  cat > "$PRD_FILE" <<'PRD'
---
title: Test Sprint
description: One doc change
---

#### Feature 1: Guide

**Description**: Improve the guide.

**Acceptance Criteria**:

- [ ] The guide has a second line

**Files**:

- `docs/guide.md`

## Notes for Ralph Loop

Story Breakdown (1 stories total):

- **Feature 1 (Guide)** → STORY-001: Extend the guide
PRD
}

# Every stub logs the key under both names that the scripts use for it.
# claude: the PRD call prints PRD_FILE, a story call commits like an agent following story.prompt.md
stubs() {
  cat > "$T/bin/claude" <<'STUB'
#!/usr/bin/env bash
echo "claude key=${RALPH_CI_API_KEY-}${ANTHROPIC_API_KEY-unset}" >> "$KEYS"
unset ANTHROPIC_API_KEY # as the env scrub does for the agent's commands
printf '%s|' "$PWD" "$CLAUDE_CODE_SUBPROCESS_ENV_SCRUB" "$@" >> "$CALLS"; echo >> "$CALLS"
if [[ " $* " == *" --tools Read "* ]]; then
  cat > "$PRD_PROMPT_SEEN"
  jq -nc --rawfile r "$PRD_FILE" --argjson c "${PRD_COST:-1}" --argjson e "${PRD_ERROR:-false}" \
    '{type:"result",subtype:"success",is_error:$e,total_cost_usd:$c,result:$r}'
  exit "${PRD_RC:-0}"
fi
cat > /dev/null
echo '@test "x" { grep -q more docs/guide.md; }' > ralph/scripts/tests/test_new.bats; git add .; git commit -qm "test(STORY-001): add test [RED]"
echo more >> docs/guide.md; echo "- [STORY-001] learned" >> ralph/LEARNINGS.md; git add .; git commit -qm "feat(STORY-001): extend the guide [GREEN]"
echo half-done > docs/uncommitted.md
echo '{"type":"result","subtype":"success","is_error":false,"total_cost_usd":1.5,"result":"ok"}'
STUB
  export PRD_PROMPT_SEEN="$T/prompt-seen"
  local t
  for t in bwrap socat bats shellcheck; do printf '#!/bin/sh\nexit 0\n' > "$T/bin/$t"; done
  # One file is the loop's red run of the new test: it fails until the story is implemented
  printf '#!/bin/sh\n[ "$#" -ne 1 ] || grep -q more docs/guide.md\n' > "$T/bin/bats"
  for t in git jq make python3; do
    printf '#!/bin/sh\necho "%s key=${RALPH_CI_API_KEY-}${ANTHROPIC_API_KEY-unset}" >> "$KEYS"\nexec %s "$@"\n' "$t" "$(command -v "$t")" > "$T/bin/$t"
  done
  chmod +x "$T"/bin/*
}

prd() { ANTHROPIC_API_KEY=dummy-key bash "$JOB" prd "$SUBJECT" "$T/work" "$T/prompt.md"; }
loop() { ANTHROPIC_API_KEY=dummy-key bash "$JOB" loop "$SUBJECT" "${1:-3}"; }
# The PR job's verdict on the artifact
judge() {
  git clone -q "$T/template" "$T/judge-subject"
  bash "$ROOT/ralph/scripts/ci/check_candidate.sh" "$OUT" "$T/judge-subject" "$BASE" "$T/checked.patch"
}

@test "the whole job: the artifact is accepted and holds the committed change only" {
  bash "$JOB" prepare "$SUBJECT"; prd; bash "$JOB" plan "$SUBJECT"; loop; bash "$JOB" pack "$SUBJECT" "$OUT"
  judge
  [ "$(git -C "$T/judge-subject" diff --cached --name-only "$BASE" | paste -sd' ')" = \
    "docs/guide.md ralph/LEARNINGS.md ralph/scripts/tests/test_new.bats" ]
  jq -e '. == {loop_exit:0, cost:{spent_usd:2.5, limit_usd:10, calls:2, stop_reason:null},
    stories:[{id:"STORY-001", status:"passed", title:"Extend the guide"}]}' "$OUT/summary.json"
  bash "$ROOT/ralph/scripts/ci/build_pr_body.sh" "$T/judge-subject" "$OUT/summary.json" "$BASE" upstream/7.patch https://example.invalid/7 "$T/body.md"
  grep -q 'STORY-001' "$T/body.md"
  # Only the claude calls got the key, and every one ran with the env scrub and the CI flags
  [ "$(grep -v 'key=unset$' "$KEYS" | sort -u)" = "claude key=dummy-key" ]
  grep -q '^make key=unset$' "$KEYS"
  [ "$(grep -c -F '|1|' "$CALLS")" = 2 ]; [ "$(grep -c -F -e '--bare|--restricted|' "$CALLS")" = 2 ]
  run ! grep -rlF dummy-key "$T/state" "$OUT"
}

@test "prepare leaves every tracked file alone: without a loop the verdict is no change" {
  bash "$JOB" prepare "$SUBJECT"
  [ -z "$(git -C "$SUBJECT" status --porcelain)" ]; [ -z "$(git -C "$SUBJECT" remote)" ]
  [ "$(git -C "$SUBJECT" rev-parse HEAD)" = "$BASE" ]
  bash "$JOB" pack "$SUBJECT" "$OUT"
  run judge; [ "$status" -eq 3 ]
  jq -e '.loop_exit == null and .cost.calls == 0 and .stories == []' "$OUT/summary.json"
}

@test "prepare refuses a base whose own validation fails or takes too long, and no call is paid for" {
  local case
  for case in "shellcheck exit 1" "bats exit 127" "bats exec sleep 20"; do
    rm -rf "$T/state" "$SUBJECT"; printf "#!/bin/sh\nexit 0\n" | tee "$T/bin/shellcheck" > "$T/bin/bats"
    printf '#!/bin/sh\n%s\n' "${case#* }" > "$T/bin/${case%% *}"
    RALPH_VALIDATION_TIMEOUT=5 run bash "$JOB" prepare "$SUBJECT"
    [ "$status" -ne 0 ] || { echo "$case: prepare passed"; false; }
    [[ "$output" == *"make validate"* ]] || { echo "$case: $output"; false; }
    run prd; [ "$status" -ne 0 ] || { echo "$case: prd passed"; false; }
    # Nor with a PRD and a plan that this run did not make, as in a state folder that was used before
    mkdir -p "$SUBJECT/docs"; cp "$PRD_FILE" "$SUBJECT/docs/PRD.md"
    run bash "$JOB" plan "$SUBJECT"; [ "$status" -ne 0 ] || { echo "$case: plan passed"; false; }
    : > "$T/state/ready"; run loop; [ "$status" -ne 0 ] || { echo "$case: loop passed"; false; }
    [ ! -s "$CALLS" ] || { echo "$case: claude was called"; false; }
  done
}

@test "only the subject that prepare made is used, and no call is paid for on another folder" {
  local other="$T/work/other" case
  git clone -q "$T/template" "$other"; mkdir -p "$other/docs"; cp "$PRD_FILE" "$other/docs/PRD.md"
  bash "$JOB" prepare "$SUBJECT"
  for case in "never prepared" "refused by prepare"; do
    if [ "$case" = "refused by prepare" ]; then
      run bash "$JOB" prepare "$other"; [ "$status" -ne 0 ]; [[ "$output" == *"exists"* ]]
    fi
    SUBJECT="$other" run prd; [ "$status" -ne 0 ] || { echo "$case: prd passed"; false; }
    [[ "$output" == *"not the folder that prepare made"* ]] || { echo "$case: $output"; false; }
    run bash "$JOB" plan "$other"; [ "$status" -ne 0 ] || { echo "$case: plan passed"; false; }
    : > "$T/state/ready"; SUBJECT="$other" run loop; [ "$status" -ne 0 ] || { echo "$case: loop passed"; false; }
    rm -f "$T/state/ready"; [ ! -s "$CALLS" ] || { echo "$case: claude was called"; false; }
  done
}

@test "a second prepare of the same folder takes nothing over from the first" {
  bash "$JOB" prepare "$SUBJECT"; prd; bash "$JOB" plan "$SUBJECT"; rm -rf "$SUBJECT"; : > "$CALLS"
  bash "$JOB" prepare "$SUBJECT"
  run loop; [ "$status" -ne 0 ]; [[ "$output" == *"no plan"* ]] # the plan was the first subject's
  rm -rf "$SUBJECT"; printf '#!/bin/sh\nexit 1\n' > "$T/bin/shellcheck"
  run bash "$JOB" prepare "$SUBJECT"; [ "$status" -ne 0 ]
  run prd; [ "$status" -ne 0 ]; [[ "$output" == *"no prepared subject"* ]]
  [ ! -s "$CALLS" ]
}

@test "the PRD call runs in the read folder with only Read, its own cap and the file list" {
  bash "$JOB" prepare "$SUBJECT"; prd
  grep -q -F "$T/work|" "$CALLS"; grep -q -F -e '|--tools|Read|--allowedTools|Read|' "$CALLS"
  grep -q -F -e '|--max-budget-usd|3|' "$CALLS"
  head -1 "$PRD_PROMPT_SEEN" | grep -qx 'Write a PRD.'
  grep -qx 'feeds/digest.md' "$PRD_PROMPT_SEEN"; grep -qx 'subject/docs/guide.md' "$PRD_PROMPT_SEEN"
  run ! grep -q '\.git/' "$PRD_PROMPT_SEEN"
  cmp "$PRD_FILE" "$SUBJECT/docs/PRD.md"
}

@test "a failed PRD call, an unreadable cost or an empty PRD stops the run before the loop" {
  local case
  for case in PRD_RC=1 PRD_ERROR=true PRD_COST=null PRD_FILE=/dev/null; do
    rm -rf "$T/state" "$SUBJECT"; : > "$CALLS"
    bash "$JOB" prepare "$SUBJECT"
    export "${case?}"; run prd; unset PRD_RC PRD_ERROR PRD_COST; export PRD_FILE="$T/prd.md"
    [ "$status" -ne 0 ] || { echo "$case: prd passed"; false; }
    run bash "$JOB" plan "$SUBJECT"; [ "$status" -ne 0 ] || { echo "$case: plan passed"; false; }
    run loop; [ "$status" -ne 0 ] || { echo "$case: loop passed"; false; }
    [ "$(wc -l < "$CALLS")" -eq 1 ] || { echo "$case: $(wc -l < "$CALLS") calls"; false; }
  done
}

@test "a failed second PRD call leaves nothing of the first one to run" {
  bash "$JOB" prepare "$SUBJECT"; prd; bash "$JOB" plan "$SUBJECT"
  PRD_RC=1 run prd; [ "$status" -ne 0 ]
  run loop; [ "$status" -ne 0 ]; [ "$(wc -l < "$CALLS")" -eq 2 ]
}

@test "plan starts from fresh state and refuses a PRD without stories" {
  bash "$JOB" prepare "$SUBJECT"; prd; bash "$JOB" plan "$SUBJECT"
  jq -e '[.stories[].id] == ["STORY-001"] and .stories[0].title == "Extend the guide"' "$SUBJECT/ralph/docs/prd.json"
  run ! grep -q 'Iteration' "$SUBJECT/ralph/docs/progress.txt"
  echo "# No breakdown" > "$PRD_FILE"; prd
  run bash "$JOB" plan "$SUBJECT"; [ "$status" -ne 0 ]
  run loop; [ "$status" -ne 0 ]
}

@test "every step that calls claude, and prepare, refuse missing, invalid or oversubscribed limits" {
  bash "$JOB" prepare "$SUBJECT"; prd; bash "$JOB" plan "$SUBJECT"; : > "$CALLS"
  local case step
  for case in RALPH_CI_PRD_COST_LIMIT= RALPH_CI_PRD_COST_LIMIT=0 RALPH_CI_LOOP_COST_LIMIT=-1 RALPH_CI_LOOP_COST_LIMIT=abc \
    RALPH_CI_LOOP_COST_LIMIT=7.01 RALPH_RUN_COST_LIMIT=9.99 RALPH_RUN_COST_LIMIT= RALPH_COST_LIMIT= RALPH_CI_TOOLS=; do
    for step in "prepare $T/other" "prd $SUBJECT $T/work $T/prompt.md" "loop $SUBJECT 3"; do
      # shellcheck disable=SC2086  # a step is a command line
      run env "$case" bash "$JOB" $step
      [ "$status" -ne 0 ] || { echo "$step accepted $case"; false; }
      [[ "$output" == *"${case%%=*}"* || "$output" == *RALPH_RUN_COST_LIMIT* ]] || { echo "$step $case: $output"; false; }
    done
  done
  [ ! -s "$CALLS" ]; [ ! -e "$T/other" ]
}

@test "limits that add up to exactly the run limit are accepted, also as fractions" {
  RALPH_CI_PRD_COST_LIMIT=0.1 RALPH_CI_LOOP_COST_LIMIT=0.2 RALPH_RUN_COST_LIMIT=0.3 bash "$JOB" prepare "$SUBJECT"
}

@test "the loop stops at its own limit, whatever the PRD call left over" {
  bash "$JOB" prepare "$SUBJECT"; PRD_COST=0.01 prd; bash "$JOB" plan "$SUBJECT"
  # Validation never passes, so only the limit ends the loop
  printf '#!/bin/sh\nexit 1\n' > "$T/bin/shellcheck"
  RALPH_CI_LOOP_COST_LIMIT=3 loop 25
  [ "$(jq .calls "$T/state/loop/run_cost.json")" -eq 2 ]
  [ "$(jq .limit_usd "$T/state/loop/run_cost.json")" -eq 3 ]
}

@test "prepare, plan and pack refuse to run with the key" {
  local name step
  for name in ANTHROPIC_API_KEY RALPH_CI_API_KEY; do
    for step in "prepare $SUBJECT" "plan $SUBJECT" "pack $SUBJECT $OUT"; do
      # shellcheck disable=SC2086
      run env "$name=dummy-key" bash "$JOB" $step
      [ "$status" -ne 0 ]; [[ "$output" == *"without the API key"* ]] || { echo "$step: $output"; false; }
      [[ "$output" != *dummy-key* ]]
    done
  done
}

@test "a loop that fails keeps its exit code and can still be packed" {
  bash "$JOB" prepare "$SUBJECT"; prd; bash "$JOB" plan "$SUBJECT"
  printf '#!/bin/sh\nexit 1\n' > "$T/bin/bwrap"; run loop; [ "$status" -ne 0 ]; [ "$(wc -l < "$CALLS")" -eq 1 ]
  printf '#!/bin/sh\nexit 0\n' > "$T/bin/bwrap"
  echo 'exit 7' > "$T/runner/ralph/scripts/ralph.sh"; run loop; [ "$status" -eq 7 ]
  bash "$JOB" pack "$SUBJECT" "$OUT"; jq -e '.loop_exit == 7 and .cost.spent_usd == 1 and .cost.calls == 1' "$OUT/summary.json"
}

@test "after a loop no step gets the key again: it would load what the agent left in the subject" {
  bash "$JOB" prepare "$SUBJECT"; prd; bash "$JOB" plan "$SUBJECT"; loop
  mkdir -p "$SUBJECT/.scaffolds"; echo "echo loaded > '$T/adapter-loaded'" > "$SUBJECT/.scaffolds/ralph.sh"
  : > "$CALLS"
  run loop; [ "$status" -ne 0 ]; [[ "$output" == *"a loop has run"* ]]
  # Nor does plan run the generator from the subject, which the agent may have changed
  run prd; [ "$status" -ne 0 ]
  run bash "$JOB" plan "$SUBJECT"; [ "$status" -ne 0 ]; [[ "$output" == *"a loop has run"* ]]
  run loop; [ "$status" -ne 0 ]
  [ ! -s "$CALLS" ]; [ ! -e "$T/adapter-loaded" ]
}

@test "pack takes only a full commit ID as the base" {
  bash "$JOB" prepare "$SUBJECT"
  local base
  for base in "--output=$T/planted" "$BASE"$'\n'"--output=$T/planted" HEAD "${BASE:0:12}" "${BASE^^}" ""; do
    printf '%s\n' "$base" > "$T/state/base"
    run bash "$JOB" pack "$SUBJECT" "$OUT"
    [ "$status" -ne 0 ] || { echo "'$base': pack passed"; false; }
    [ ! -e "$T/planted" ]; [ ! -e "$OUT" ]
  done
  rm "$T/state/base"; run bash "$JOB" pack "$SUBJECT" "$OUT"; [ "$status" -ne 0 ]; [ ! -e "$OUT" ]
}

@test "pack copes with broken state files and refuses a used output folder" {
  bash "$JOB" prepare "$SUBJECT"; prd; bash "$JOB" plan "$SUBJECT"; loop
  echo '{"stories":[{"id":{"a":1},"title":["x"]},7' > "$SUBJECT/ralph/docs/prd.json"; echo junk > "$T/state/loop/run_cost.json"
  bash "$JOB" pack "$SUBJECT" "$OUT"
  jq -e '.stories == [] and .cost.spent_usd == null' "$OUT/summary.json"; judge
  run bash "$JOB" pack "$SUBJECT" "$OUT"; [ "$status" -ne 0 ]
}

@test "an unknown step or a wrong number of arguments is refused" {
  local args
  for args in "" "run $SUBJECT" "prepare" "prd $SUBJECT" "loop $SUBJECT 0" "loop $SUBJECT x" "pack $SUBJECT"; do
    # shellcheck disable=SC2086
    run bash "$JOB" $args; [ "$status" -eq 2 ] || { echo "'$args' gave $status: $output"; false; }
  done
}
