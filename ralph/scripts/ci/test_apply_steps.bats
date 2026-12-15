#!/usr/bin/env bats
# From the agent's artifact to an applied change: runs the commands that the PR text itself prints.

setup() {
  export GIT_CONFIG_GLOBAL="$BATS_TEST_TMPDIR/gitconfig" GIT_CONFIG_SYSTEM=/dev/null
  git config --global user.name t; git config --global user.email t@example.invalid
  O="$BATS_TEST_TMPDIR/origin"; mkdir -p "$O/ralph/scripts" "$O/docs"; cd "$O"; git init -q -b main
  printf '#!/bin/bash\n' > ralph/scripts/ralph.sh; chmod +x ralph/scripts/ralph.sh
  seq 1 30 > docs/guide.md; echo old > docs/old.md
  git add -A; git commit -qm base; BASE=$(git rev-parse HEAD)
  for c in agent subject pick; do git clone -q "$O" "$BATS_TEST_TMPDIR/$c"; done

  # The agent's change: an edit, an edited executable, a new file and a deletion
  cd "$BATS_TEST_TMPDIR/agent"
  sed -i 's/^5$/five/' docs/guide.md; echo 'echo x' >> ralph/scripts/ralph.sh; echo new > docs/new.md; rm docs/old.md
  git add -A; TREE=$(git write-tree)
  A="$BATS_TEST_TMPDIR/artifact"; mkdir "$A"; echo '{}' > "$A/summary.json"; git diff --cached --binary "$BASE" > "$A/candidate.patch"

  mkdir -p "$BATS_TEST_TMPDIR/consumer/upstream"
  bash "$BATS_TEST_DIRNAME/check_candidate.sh" "$A" "$BATS_TEST_TMPDIR/subject" "$BASE" "$BATS_TEST_TMPDIR/consumer/upstream/7.patch"
  bash "$BATS_TEST_DIRNAME/build_pr_body.sh" "$BATS_TEST_TMPDIR/subject" "$A/summary.json" "$BASE" upstream/7.patch https://example.invalid/7 "$BATS_TEST_TMPDIR/body.md"
  sed -n '/^```sh$/,/^```$/p' "$BATS_TEST_TMPDIR/body.md" | sed '/^```/d' > "$BATS_TEST_TMPDIR/steps"
  [ "$(wc -l < "$BATS_TEST_TMPDIR/steps")" -eq 2 ]
  sed -i "s|<branch>|pick|; s|<path to this repo>|$BATS_TEST_TMPDIR/consumer|" "$BATS_TEST_TMPDIR/steps"
  cd "$BATS_TEST_TMPDIR/pick"
}

# Commit stdin's version of docs/guide.md on the template's main and fetch it
move_template() { cat > "$O/docs/guide.md"; git -C "$O" commit -qam moved; git fetch -q; }

@test "the printed steps give exactly the agent's tree at the base commit" {
  bash -e "$BATS_TEST_TMPDIR/steps"
  [ "$(git write-tree)" = "$TREE" ]; git diff --quiet
}
@test "the printed steps work after the template has moved on" {
  seq 1 30 | sed 's/^25$/twenty-five/' | move_template
  bash -e "$BATS_TEST_TMPDIR/steps"; [ "$(git write-tree)" = "$TREE" ]
  git commit -qm picked; git merge -q origin/main -m m
  grep -q '^five$' docs/guide.md; grep -q '^twenty-five$' docs/guide.md
}
@test "the patch also applies straight on a moved template" {
  { echo zero; seq 1 30; } | move_template; git switch -q --detach origin/main
  git apply --3way --index "$BATS_TEST_TMPDIR/consumer/upstream/7.patch"
  grep -q '^five$' docs/guide.md; grep -q '^zero$' docs/guide.md
}
@test "a conflicting move is reported, not merged silently" {
  seq 1 30 | sed 's/^5$/FIVE/' | move_template; git switch -q --detach origin/main
  run git apply --3way --index "$BATS_TEST_TMPDIR/consumer/upstream/7.patch"
  [ "$status" -ne 0 ]; [ -n "$(git ls-files -u)" ]
}
