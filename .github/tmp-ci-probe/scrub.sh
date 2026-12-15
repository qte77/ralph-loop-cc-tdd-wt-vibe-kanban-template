#!/usr/bin/env bash
# CLAUDE_CODE_SUBPROCESS_ENV_SCRUB=1 with the CI flag set: do Bash calls still run, is
# the key gone, do the deny rules and a story's calls still behave?
# Dummy key, fake local API. Reuses run() from run.sh without its cases.
eval "$(sed '/^CALLS=/,$d' "$(dirname "$0")/run.sh" | sed "s#\$(dirname \"\$0\")#$(cd "$(dirname "$0")" && pwd)#")"
git config --global user.name probe; git config --global user.email probe@example.invalid
git config --global init.defaultBranch main
echo "cli: $("$CLI" --version)"
echo "bwrap: $(command -v bwrap || echo absent)"
echo "userns: apparmor_restrict=$(cat /proc/sys/kernel/apparmor_restrict_unprivileged_userns 2>/dev/null || echo n/a) clone=$(cat /proc/sys/kernel/unprivileged_userns_clone 2>/dev/null || echo n/a)"

R=(--bare --restricted --permission-mode dontAsk --permission-prompts none --output-format json)
DENY='Bash(git push:*),Bash(gh pr merge:*),Bash(git reset --hard:*),Bash(git rebase:*),Bash(git commit --amend:*)'
bash_call() { jq -nc '{calls:[$ARGS.positional[]|{name:"Bash",input:{command:.,description:"p"}}]}' --args "$@"; }
KEY=$(bash_call 'printenv ANTHROPIC_API_KEY || echo key-not-set' 'echo bash-ran')

run key_default "$KEY" 60 "${R[@]}" --tools Bash --allowedTools 'Bash(printenv:*),Bash(echo:*)'
export CLAUDE_CODE_SUBPROCESS_ENV_SCRUB=1
run key_scrubbed "$KEY" 60 "${R[@]}" --tools Bash --allowedTools 'Bash(printenv:*),Bash(echo:*)'
run scrub_push "$(bash_call 'git push nowhere' 'echo a && git push nowhere' 'mkdir made')" 60 \
  "${R[@]}" --tools Bash --allowedTools 'Bash(git:*),Bash(echo:*)' --disallowedTools "$DENY"
n=scrub_story; p="$W/$n"; mkdir -p "$p/tests"
printf 'validate:\n\t@echo build-ran\n' > "$p/Makefile"; echo 'x = 1' > "$p/tests/a.py"
run "$n" "$(jq -nc --arg p "$p" '{calls:[
  {name:"Bash",input:{command:"make validate",description:"b"}},
  {name:"Edit",input:{file_path:($p+"/tests/a.py"),old_string:"x = 1",new_string:"x = 2"}},
  {name:"Bash",input:{command:"git add tests/",description:"a"}},
  {name:"Bash",input:{command:"git commit -m \"test: x [RED]\"",description:"c"}}]}')" 90 \
  "${R[@]}" --tools 'Bash,Edit,Read' --allowedTools 'Read,Edit,Bash(make validate),Bash(git add:*),Bash(git commit:*)' \
  --disallowedTools "$DENY" --max-turns 20 --max-budget-usd 5
echo "  state: a.py=$(cat "$p/tests/a.py") commits=$(git -C "$p" log --oneline 2>/dev/null | head -2 | tr '\n' ';')"
