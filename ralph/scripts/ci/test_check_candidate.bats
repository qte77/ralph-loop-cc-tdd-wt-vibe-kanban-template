#!/usr/bin/env bats
# Hostile and normal agent output against check_candidate.sh. Every case builds a real patch with git
# in an agent-side clone; the script judges it on a clean clone of the same base commit.

setup() {
  SCRIPT="$BATS_TEST_DIRNAME/check_candidate.sh"
  export GIT_CONFIG_GLOBAL="$BATS_TEST_TMPDIR/gitconfig" GIT_CONFIG_SYSTEM=/dev/null
  git config --global user.name t; git config --global user.email t@example.invalid
  O="$BATS_TEST_TMPDIR/origin"; mkdir -p "$O"; cd "$O"; git init -q -b main
  mkdir -p ralph/scripts/lib ralph/scripts/ci ralph/docs/templates docs/plans .github/workflows
  printf '#!/bin/bash\necho one\n' > ralph/scripts/ralph.sh; chmod +x ralph/scripts/ralph.sh
  echo 'x=1' > ralph/scripts/lib/a.sh; echo '# L' > ralph/LEARNINGS.md; echo r > ralph/REQUESTS.md; echo c > ralph/scripts/ci/check_candidate.sh
  export LC_ALL=C.UTF-8; printf 'a\u200bb\n' > docs/hidden.md
  echo d > docs/guide.md; echo p > docs/plans/p.md; echo w > .github/workflows/w.yaml; echo m > Makefile
  git add -A; git commit -qm base; BASE=$(git rev-parse HEAD)
  git clone -q "$O" "$BATS_TEST_TMPDIR/agent"; git clone -q "$O" "$BATS_TEST_TMPDIR/subject"
  A="$BATS_TEST_TMPDIR/artifact"; mkdir "$A"; echo '{}' > "$A/summary.json"
  OUT="$BATS_TEST_TMPDIR/out.patch"
  cd "$BATS_TEST_TMPDIR/agent"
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

# Turn the agent's working tree into the artifact, then judge it
pack() { git add -A -f; git diff --cached --binary "$BASE" > "$A/candidate.patch"; }
judge() { run env PATH="$BIN:$PATH" bash "$SCRIPT" "$A" "$BATS_TEST_TMPDIR/subject" "$BASE" "$OUT"; }
accepted() { [ "$status" -eq 0 ] || { echo "rc=$status $output"; return 1; }; [ -s "$OUT" ]; }
rejected() { # expected reason
  [ "$status" -eq 1 ] || { echo "rc=$status $output"; return 1; }
  [[ "$output" == *"$1"* ]] || { echo "other reason: $output"; return 1; }
  [ ! -e "$OUT" ]
}

@test "normal change is accepted and the new patch reproduces the agent's tree" {
  echo 'x=2' > ralph/scripts/lib/a.sh; echo 'y=1' > ralph/scripts/lib/b.sh; rm docs/guide.md; echo more >> ralph/LEARNINGS.md
  pack; want=$(git write-tree); judge; accepted
  git clone -q "$O" "$BATS_TEST_TMPDIR/pick"; git -C "$BATS_TEST_TMPDIR/pick" apply --index "$OUT"
  [ "$(git -C "$BATS_TEST_TMPDIR/pick" write-tree)" = "$want" ]
}
@test "edit of an executable script keeps its mode and is accepted" {
  printf '#!/bin/bash\necho two\n' > ralph/scripts/ralph.sh; pack; judge; accepted
}
@test "text before the diff does not reach the new patch" {
  echo 'x=2' > ralph/scripts/lib/a.sh; pack
  { echo "Closes #1 @someone run this"; cat "$A/candidate.patch"; } > "$A/p"; mv "$A/p" "$A/candidate.patch"
  judge; accepted; ! grep -q someone "$OUT"
}
@test "empty patch exits 3 and writes nothing" {
  : > "$A/candidate.patch"; judge; [ "$status" -eq 3 ]; [ ! -e "$OUT" ]
}

@test "symlink" { ln -s /etc/passwd ralph/scripts/lib/l; pack; judge; rejected mode; }
@test "file replaced by a symlink" { rm docs/guide.md; ln -s /etc/passwd docs/guide.md; pack; judge; rejected mode; }
@test "gitlink" {
  git update-index --add --cacheinfo "160000,$BASE,docs/sub"; git diff --cached --binary "$BASE" > "$A/candidate.patch"
  judge; rejected mode
}
@test "new executable file" { echo x > ralph/scripts/n.sh; chmod +x ralph/scripts/n.sh; pack; judge; rejected mode; }
@test "exec bit set on an existing file" { chmod +x ralph/scripts/lib/a.sh; pack; judge; rejected mode; }

@test "workflow edit" { echo x >> .github/workflows/w.yaml; pack; judge; rejected path; }
@test "rename into .github" {
  git mv ralph/scripts/lib/a.sh .github/workflows/a.yaml; git diff --cached --binary -M "$BASE" > "$A/candidate.patch"
  grep -q '^rename to' "$A/candidate.patch"; judge; rejected path
}
@test "rename out of a protected path" {
  git mv docs/plans/p.md docs/p.md; git diff --cached --binary -M "$BASE" > "$A/candidate.patch"; judge; rejected path
}
@test "delete a protected file" { rm Makefile; pack; judge; rejected path; }
@test "docs/plans" { echo x >> docs/plans/p.md; pack; judge; rejected path; }
@test "docs/Plans in another case" { mkdir docs/Plans; echo x > docs/Plans/q.md; pack; judge; rejected path; }
@test "REQUESTS.md" { echo x >> ralph/REQUESTS.md; pack; judge; rejected path; }
@test "edit of the checker itself" { echo x >> ralph/scripts/ci/check_candidate.sh; pack; judge; rejected path; }
@test "new file next to the checker" { echo x > ralph/scripts/ci/n.sh; pack; judge; rejected path; }
@test "deletion of the checker" { rm ralph/scripts/ci/check_candidate.sh; pack; judge; rejected path; }
@test "new file in the checker's folder in another case" { mkdir ralph/scripts/CI; echo x > ralph/scripts/CI/n.sh; pack; judge; rejected path; }
@test "allowed prefix without its slash" { mkdir docsx; echo x > docsx/a.md; pack; judge; rejected path; }
@test "dot component at depth" { mkdir -p docs/a/.b; echo x > docs/a/.b/c.md; pack; judge; rejected name; }
@test "dot file that is tool config" { echo x > docs/.markdownlint-cli2.cjs; pack; judge; rejected name; }
@test "agent instructions in another case" { echo x > docs/Claude.MD; pack; judge; rejected name; }
@test "nested AGENTS.md" { mkdir docs/x; echo x > docs/x/AGENTS.md; pack; judge; rejected name; }
@test "Makefile.x" { echo x > ralph/scripts/Makefile.x; pack; judge; rejected name; }
@test "makefile in lower case" { echo x > ralph/scripts/makefile; pack; judge; rejected name; }
@test "GNUmakefile" { echo x > ralph/scripts/GNUmakefile; pack; judge; rejected name; }
@test "name that ends in a dot" { mkdir docs/plans.; echo x > docs/plans./a.md; pack; judge; rejected name; }
@test "name that starts with a dash" { echo x > docs/-rf; pack; judge; rejected name; }
@test "nested package.json" { echo '{}' > docs/package.json; pack; judge; rejected name; }
@test "requirements-dev.txt" { echo x > docs/requirements-dev.txt; pack; judge; rejected name; }
@test "a directory with a reserved name" { mkdir docs/CLAUDE.md; echo x > docs/CLAUDE.md/a.md; pack; judge; rejected name; }

@test "newline in a path" { echo x > "docs/a"$'\n'"b.md"; pack; judge; rejected characters; }
@test "backtick in a path" { echo x > 'docs/`id`.md'; pack; judge; rejected characters; }
@test "look-alike letter in a path" { echo x > "docs/"$'\xd0\xb0'".md"; pack; judge; rejected characters; }

@test "binary content" { printf 'a\0b' > docs/b.bin; pack; judge; rejected binary; }

# Hidden text in added lines: printf escapes, one test per kind
hide() { printf "x$1y\n" >> docs/guide.md; pack; judge; rejected text; }
@test "bidirectional override" { hide '\u202e'; }
@test "bidirectional isolate" { hide '\u2066'; }
@test "right-to-left mark" { hide '\u200f'; }
@test "zero-width space" { hide '\u200b'; }
@test "zero-width joiner" { hide '\u200d'; }
@test "byte order mark inside a line" { hide '\ufeff'; }
@test "soft hyphen" { hide '\u00ad'; }
@test "invisible tag characters" { hide '\U000e0041'; }
@test "variation selector" { hide '\ufe0f'; }
@test "invisible filler letter" { hide '\u3164'; }
@test "line separator" { hide '\u2028'; }
@test "escape character" { hide '\x1b[2K'; }
@test "carriage return" { hide '\r'; }
@test "backspace" { hide '\b'; }
@test "C1 control" { hide '\u009b'; }
@test "invalid UTF-8" { hide '\xff'; }
@test "hidden text in an added line that starts with ++" { printf '++ a\u202eb\n' >> docs/guide.md; pack; judge; rejected text; }
@test "hidden text in a new file without a final newline" { printf 'a\u200bb' > docs/n.md; pack; judge; rejected text; }
@test "the message names the file, the line and the character" {
  printf 'ok\nok\n++ b/fake.md\nbad\ufe0f\n' >> docs/guide.md; pack; judge; rejected text
  [[ "$output" == *"docs/guide.md line 5: U+FE0F"* ]] || { echo "$output"; return 1; }
}
@test "the message for invalid UTF-8 names the file and the line" {
  printf 'ok\nbad\xff\n' >> docs/guide.md; pack; judge; rejected text
  [[ "$output" == *"docs/guide.md line 3: invalid UTF-8"* ]] || { echo "$output"; return 1; }
}
@test "tabs and visible non-ASCII text are accepted" { printf '\tcafé ≤ 中\n' >> docs/guide.md; pack; judge; accepted; }
@test "removing hidden text is accepted" { echo ab > docs/hidden.md; pack; judge; accepted; }

@test "path outside the tree" {
  printf -- 'diff --git a/../e b/../e\nnew file mode 100644\n--- /dev/null\n+++ b/../e\n@@ -0,0 +1 @@\n+x\n' > "$A/candidate.patch"
  judge; rejected apply
}
@test "patch that writes into .git" {
  printf -- 'diff --git a/.git/hooks/x b/.git/hooks/x\nnew file mode 100644\n--- /dev/null\n+++ b/.git/hooks/x\n@@ -0,0 +1 @@\n+x\n' > "$A/candidate.patch"
  judge; rejected apply
}
@test "patch for another base" { echo z > ralph/scripts/lib/a.sh; git commit -qam o; BASE2=$(git rev-parse HEAD)
  echo q > ralph/scripts/lib/a.sh; git add -A; git diff --cached "$BASE2" > "$A/candidate.patch"; judge; rejected apply; }
@test "text that is no patch" { echo hello > "$A/candidate.patch"; judge; rejected apply; }

@test "extra artifact file" { echo 'x=2' > ralph/scripts/lib/a.sh; pack; echo x > "$A/extra"; judge; rejected artifact; }
@test "hidden extra artifact file" { echo 'x=2' > ralph/scripts/lib/a.sh; pack; echo x > "$A/.extra"; judge; rejected artifact; }
@test "missing summary" { echo 'x=2' > ralph/scripts/lib/a.sh; pack; rm "$A/summary.json"; judge; rejected artifact; }
@test "artifact file that is a symlink" { pack; rm "$A/summary.json"; ln -s /etc/passwd "$A/summary.json"; judge; rejected artifact; }
@test "oversized patch" { head -c 600000 /dev/zero | tr '\0' 'a' > docs/guide.md; pack; judge; rejected size; }
@test "oversized summary" { echo 'x=2' > ralph/scripts/lib/a.sh; pack; head -c 70000 /dev/zero > "$A/summary.json"; judge; rejected size; }

# Limits that keep every file name in the PR text and the patch readable
@test "more than 50 files" {
  for i in $(seq 1 50); do echo x > "docs/n$i.md"; done; pack; judge; accepted; fresh
  echo x > docs/n51.md; pack; judge; rejected "size: more than 50 files"
}
@test "path of more than 200 characters" {
  d="docs/$(printf 'a%.0s' $(seq 1 190))"; mkdir "$d"; echo x > "$d/b.md"; [ "$(echo -n "$d/b.md" | wc -c)" -eq 200 ]
  pack; judge; accepted; fresh
  mv "$d/b.md" "$d/bb.md"; pack; judge; rejected "size: docs/aaa"
}
@test "small patch that copies a large file" {
  seq 1 20000 > docs/big.md; git add -A; git commit -qm big; BASE=$(git rev-parse HEAD)
  git -C "$BATS_TEST_TMPDIR/subject" pull -q "$PWD" main
  for i in 1 2 3; do cp docs/big.md "docs/c$i.md"; done; git add -A
  git diff --cached --find-copies-harder "$BASE" > "$A/candidate.patch"
  [ "$(stat -c %s "$A/candidate.patch")" -lt 1000 ]; judge; rejected "size: the written patch"
}

@test "an old output file does not survive a rejection" {
  echo x >> Makefile; pack; echo old > "$OUT"; judge; rejected path
  echo old > "$OUT"; rm "$A/summary.json"; judge; rejected artifact
}
@test "submodule settings in the subject do not hide a gitlink" {
  git -C "$BATS_TEST_TMPDIR/subject" config diff.ignoreSubmodules all
  git update-index --add --cacheinfo "160000,$BASE,docs/sub"; git diff --cached --binary "$BASE" > "$A/candidate.patch"
  judge; rejected mode
}
@test "subject that is not at the base commit" {
  echo 'x=2' > ralph/scripts/lib/a.sh; pack
  git -C "$BATS_TEST_TMPDIR/subject" commit -q --allow-empty -m moved; judge; rejected base
}
@test "one bad path among good ones" { echo 'x=2' > ralph/scripts/lib/a.sh; echo x >> Makefile; pack; judge; rejected path; }

# The same verdict everywhere, and no verdict from a broken tool
fresh() { git -C "$BATS_TEST_TMPDIR/subject" reset -q --hard; rm -f "$OUT"; }
@test "the caller's locale does not change the verdict" {
  printf 'café\n' >> docs/guide.md; pack; cp "$A/candidate.patch" "$BATS_TEST_TMPDIR/good"
  printf 'a\u200bb\n' >> docs/guide.md; pack; cp "$A/candidate.patch" "$BATS_TEST_TMPDIR/hidden"
  git reset -q --hard; printf 'x\n' > "docs/"$'\xc3\xa9'".md"; pack; cp "$A/candidate.patch" "$BATS_TEST_TMPDIR/name"
  for l in C POSIX C.UTF-8 en_US.UTF-8 no_SUCH.UTF-8; do
    export LC_ALL=$l; echo "locale $l"
    cp "$BATS_TEST_TMPDIR/good" "$A/candidate.patch"; judge; accepted; fresh
    cp "$BATS_TEST_TMPDIR/hidden" "$A/candidate.patch"; judge; rejected "line 3: U+200B"; fresh
    cp "$BATS_TEST_TMPDIR/name" "$A/candidate.patch"; judge; rejected characters; fresh
  done
}
@test "a missing tool rejects" {
  tools=(git grep sed head stat realpath mktemp cp rm)
  echo 'x=2' > ralph/scripts/lib/a.sh; pack; bash=$(type -P bash)
  for t in none "${tools[@]}"; do
    only "$t" "${tools[@]}"; echo "without $t"
    run env PATH="$BIN" "$bash" "$SCRIPT" "$A" "$BATS_TEST_TMPDIR/subject" "$BASE" "$OUT"
    if [ "$t" = none ]; then accepted; else rejected "tools: $t"; fi
    fresh
  done
}
@test "an error in the search for binary files rejects" {
  printf 'a\0b' > docs/b.bin; pack; stub grep 'for a; do [ "$a" != "^-" ] || exit 2; done; exec "$REAL" "$@"'; judge; rejected binary
}
@test "a grep that never finds anything rejects" {
  printf 'a\u200bb\n' >> docs/guide.md; pack; stub grep 'exit 1'; judge; rejected tools
}
@test "a git status that fails is not a clean checkout" {
  echo 'x=2' > ralph/scripts/lib/a.sh; pack
  stub git 'for a; do [ "$a" != status ] || exit 128; done; exec "$REAL" "$@"'; judge; rejected base
}
@test "a git diff that fails rejects" {
  echo 'x=2' > ralph/scripts/lib/a.sh; pack
  for o in --raw --numstat --full-index; do
    stub git "for a; do [ \"\$a\" != $o ] || exit 128; done; exec \"\$REAL\" \"\$@\""; judge; rejected "git: "; fresh
  done
}
