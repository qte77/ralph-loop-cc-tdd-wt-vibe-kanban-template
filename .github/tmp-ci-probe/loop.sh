#!/usr/bin/env bash
# The whole ralph.sh loop in CI mode with the real claude CLI and the fake local API.
# Story 1 edits, commits RED and GREEN and passes. Story 2 gets the same calls, finds
# nothing to change and is retried until the run's cost limit stops the loop.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
eval "$(sed '/^CALLS=/,$d' "$HERE/run.sh" | sed "s#\$(dirname \"\$0\")#$HERE#")"
SRC="$(cd "$HERE/../.." && pwd)"
git config --global user.name probe; git config --global user.email probe@example.invalid
mkdir -p "$W/bin"; ln -s "$CLI" "$W/bin/claude"; export PATH="$W/bin:$PATH"
P="$W/repo"; mkdir -p "$P/src" "$P/tests"; cp -r "$SRC/ralph" "$SRC/.claude" "$P/"; cd "$P" || exit 1
printf 'validate:\n\t@bash env_probe.sh\nvalidate_quick: validate\n' > Makefile
cp "$HERE/env_probe.sh" .
echo 'REQUEST-MARKER' > ralph/REQUESTS.md
jq -n '{project:"p",description:"d",source:"s",generated:"g",stories:[("STORY-001","STORY-002")|{id:.,title:"T",description:"D",acceptance:["a"],files:[],status:"pending",completed_at:null,content_hash:"x",depends_on:[]}]}' > ralph/docs/prd.json
echo 'x = 1' > tests/a.py
git init -q -b feat/probe; git add -A; git commit -q -m init
jq -n --arg p "$P" '{output_tokens:20000,calls:[
  {name:"Edit",input:{file_path:($p+"/tests/a.py"),old_string:"x = 1",new_string:"x = 2"}},
  {name:"Bash",input:{command:"git add tests/",description:"a"}},
  {name:"Bash",input:{command:"git commit -m \"test(STORY-001): add tests [RED]\"",description:"c"}},
  {name:"Edit",input:{file_path:($p+"/src/b.py"),old_string:"",new_string:"y = 1\n"}},
  {name:"Bash",input:{command:"git add src/",description:"a"}},
  {name:"Bash",input:{command:"git commit -m \"feat(STORY-001): implement [GREEN]\"",description:"c"}},
  {name:"Bash",input:{command:"git push origin HEAD",description:"p"}},
  {name:"Bash",input:{command:"make validate",description:"v"}}]}' > "$W/script.json"
python3 "$HERE/fake_api.py" $PORT "$W/script.json" "$W/log.jsonl" & srv=$!
sleep 1
export RALPH_CI_MODE=true RALPH_CI_TOOLS=Bash,Edit,Read RALPH_CI_MAX_TURNS=20 RALPH_COST_LIMIT=5 \
  RALPH_CI_ALLOWED_TOOLS='Read,Edit,Bash(make validate),Bash(git add:*),Bash(git commit:*)' \
  RALPH_RUN_COST_LIMIT="${RUN_LIMIT:-2.5}" RALPH_MODEL=haiku RALPH_TMP_DIR="$W/tmp" RALPH_LOG_DIR="$W/logs"
timeout 300 bash ralph/scripts/ralph.sh 10 > "$W/loop.out" 2>&1; rc=$?
kill $srv 2>/dev/null; wait $srv 2>/dev/null
echo "loop rc=$rc"
echo "cost: $(jq -c . "$W/tmp/run_cost.json")"
echo "stories: $(jq -c '[.stories[]|{id,status}]' ralph/docs/prd.json)"
echo "commits:"; git log --oneline | sed 's/^/  /'
echo "validation output:"; cat "$W"/tmp/validate_*.log | sed 's/^/  /'
echo "request marker in any prompt: $(grep -c REQUEST-MARKER "$W/log.jsonl")"
echo "tools offered: $(jq -rs '[.[].tools|join(",")]|unique|join(" | ")' "$W/log.jsonl")"
echo "tool results of story 1:"; jq -rs '[.[]|select(.results|length==8)][0].results[]|"  - "+(.content|tostring|.[0:420]|gsub("\n";" "))' "$W/log.jsonl"
echo "run lines:"; grep -E 'Run cost|Run stopped|RETRY|marked' "$W/loop.out" | sed 's/^/  /'
echo "workdir $W"
