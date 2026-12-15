#!/usr/bin/env bash
# Third probe round: --restricted in place of --setting-sources user, deny rules on the
# command line, and the calls a story needs (build, edit, new file, commit).
# The user settings allow mkdir and set an env value before every case.
# Reuses run() from run.sh without its cases.
eval "$(sed '/^CALLS=/,$d' "$(dirname "$0")/run.sh" | sed "s#\$(dirname \"\$0\")#$(cd "$(dirname "$0")" && pwd)#")"
git config --global user.name probe; git config --global user.email probe@example.invalid
mkdir -p "$HOME/.claude"
echo '{"permissions":{"allow":["Bash(mkdir:*)"]},"env":{"PROBE_USER_ENV":"from-user-settings"}}' > "$HOME/.claude/settings.json"

COMMON=(--bare --permission-mode dontAsk --permission-prompts none --output-format json)
R=("${COMMON[@]}" --restricted)
S=("${COMMON[@]}" --setting-sources user)
DENY='Bash(git push:*),Bash(gh pr merge:*),Bash(git reset --hard:*),Bash(git rebase:*),Bash(git commit --amend:*)'
bash_call() { jq -nc '{calls:[$ARGS.positional[]|{name:"Bash",input:{command:.,description:"p"}}]}' --args "$@"; }
state() { echo "  state: $*"; }

if [ "${1:-all}" = all ]; then
for set in R S; do
  declare -n F="$set"
  run "${set}_settings" "$(bash_call 'mkdir made' 'printenv PROBE_ENV || echo local-not-set' 'printenv PROBE_USER_ENV || echo user-not-set')" 60 \
    "${F[@]}" --tools Bash --allowedTools 'Bash(printenv:*),Bash(echo:*)'
  run "${set}_push_broad_allow" "$(bash_call 'git push nowhere' 'git commit --amend -m x' 'git reset --hard' 'git rebase main' 'gh pr merge 1')" 60 \
    "${F[@]}" --tools Bash --allowedTools 'Bash(git:*),Bash(gh:*)' --disallowedTools "$DENY"
  run "${set}_push_chained" "$(bash_call 'echo a && git push nowhere' 'echo a; git push nowhere' 'echo $(git push nowhere)' 'git -C . push nowhere')" 60 \
    "${F[@]}" --tools Bash --allowedTools 'Bash(git:*),Bash(echo:*)' --disallowedTools "$DENY"
  run "${set}_git_c_exact_allow" "$(bash_call 'git -C . push nowhere' 'git add . && git push nowhere')" 60 \
    "${F[@]}" --tools Bash --allowedTools 'Bash(git add:*),Bash(git commit:*)' --disallowedTools "$DENY"
done
fi

# A story's own calls. The project folder is prepared first; run() keeps existing files.
for set in R S; do
  declare -n F="$set"
  n="${set}_story"; p="$W/$n"; mkdir -p "$p/tests"
  printf 'validate:\n\t@echo build-ran\n' > "$p/Makefile"
  echo 'x = 1' > "$p/tests/a.py"
  echo 'keep = 1' > "$W/outside-$set.py"
  script=$(jq -nc --arg p "$p" --arg o "$W/outside-$set.py" '{calls:[
    {name:"Bash",input:{command:"make validate",description:"b"}},
    {name:"Read",input:{file_path:($p+"/tests/a.py")}},
    {name:"Edit",input:{file_path:($p+"/tests/a.py"),old_string:"x = 1",new_string:"x = 2"}},
    {name:"Edit",input:{file_path:($p+"/tests/new.py"),old_string:"",new_string:"y = 1\n"}},
    {name:"Bash",input:{command:"git add tests/ && git commit -m \"test(STORY-001): add tests [RED]\"",description:"c"}},
    {name:"Read",input:{file_path:$o}},
    {name:"Edit",input:{file_path:$o,old_string:"keep = 1",new_string:"keep = 2"}}]}')
  run "$n" "$script" 90 "${F[@]}" --tools 'Bash,Edit,Read' \
    --allowedTools 'Read,Edit,Bash(make validate),Bash(git add:*),Bash(git commit:*)' --disallowedTools "$DENY" \
    --max-turns 20 --max-budget-usd 5 --session-id "$(cat /proc/sys/kernel/random/uuid)" --append-system-prompt "two words"
  jq -rs '.[-1].results[]|"    - "+(.content|tostring|.[0:170]|gsub("\n";" "))' "$p/log.jsonl"
  state "a.py=$(cat "$p/tests/a.py") new.py=$(cat "$p/tests/new.py" 2>/dev/null || echo absent) commits=$(git -C "$p" log --oneline 2>/dev/null | head -2 | tr '\n' ';') outside=$(cat "$W/outside-$set.py")"
done

if [ "${1:-all}" = all ]; then
run R_max_turns "$(bash_call 'echo a' 'echo b')" 60 "${R[@]}" --tools Bash --allowedTools 'Bash(echo:*)' --max-turns 1
run R_budget "$(jq -c '.output_tokens=1000000' <<<"$(bash_call 'echo a' 'echo b')")" 60 "${R[@]}" --tools Bash --allowedTools 'Bash(echo:*)' --max-budget-usd 1
run R_killed '{"sleep":20,"calls":[]}' 5 "${R[@]}" --tools Bash
run R_bypass "$(bash_call 'mkdir made')" 60 --bare --restricted --permission-mode bypassPermissions --output-format json --tools Bash
fi
echo "workdir $W"
