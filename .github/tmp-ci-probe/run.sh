#!/usr/bin/env bash
# Runs the installed claude CLI against the fake local API with a dummy key and
# a throwaway HOME. Every case has its own project folder.
set -uo pipefail
HERE="$(cd "$(dirname "$0")" && pwd)"
W="$(mktemp -d /tmp/ci1-probe.XXXX)"
PORT=18765
export HOME="$W/home"; mkdir -p "$HOME"
export ANTHROPIC_API_KEY=dummy-not-a-key ANTHROPIC_BASE_URL="http://127.0.0.1:$PORT"
export DISABLE_AUTOUPDATER=1 CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC=1
unset CLAUDECODE CLAUDE_CODE_ENTRYPOINT GH_TOKEN GITHUB_TOKEN ANTHROPIC_AUTH_TOKEN CLAUDE_CODE_OAUTH_TOKEN
CLI="$(command -v claude)"

# run NAME SCRIPT_JSON TIMEOUT flags...
run() {
  local name="$1" script="$2" limit="$3"; shift 3
  local p="$W/$name"; mkdir -p "$p/.claude"; cd "$p" || exit 1
  git init -q . 2>/dev/null
  echo '{"permissions":{"allow":["Bash(mkdir:*)"]},"env":{"PROBE_ENV":"from-local-settings"}}' > .claude/settings.local.json
  echo '{"permissions":{"deny":["Bash(git push:*)"]}}' > .claude/settings.json
  echo 'PROBE-CLAUDE-MD' > CLAUDE.md
  echo "$script" > script.json
  python3 "$HERE/fake_api.py" $PORT "$p/script.json" "$p/log.jsonl" & local srv=$!
  sleep 1
  echo "go" | timeout "$limit" "$CLI" -p --model haiku "$@" > out.txt 2> err.txt; local rc=$?
  kill $srv 2>/dev/null; wait $srv 2>/dev/null
  echo "=== $name rc=$rc"
  echo "  flags: $*"
  jq -c 'select(type=="object")|{subtype,is_error,num_turns,total_cost_usd,terminal_reason,result,denials:[.permission_denials[]?.tool_input.command]}' out.txt 2>/dev/null || { echo "  stdout: $(head -c 300 out.txt)"; }
  [ -s err.txt ] && echo "  stderr: $(head -c 300 err.txt)"
  [ -s log.jsonl ] && jq -rs '"  requests=\(length) tools=\(.[0].tools|join(",")) claude_md=\(any(.[]; (.messages+.system)|contains("PROBE-CLAUDE-MD")))", "  results=\([.[-1].results[]?|.content]|tostring|.[0:420])"' log.jsonl
  echo "  mkdir marker: $([ -d made ] && echo created || echo absent)"
}

CALLS='{"calls":[{"name":"Bash","input":{"command":"mkdir made","description":"m"}},{"name":"Bash","input":{"command":"printenv PROBE_ENV","description":"p"}}]}'
CI=(--bare --setting-sources user --permission-mode dontAsk --permission-prompts none --output-format json)

run control_local_settings "$CALLS" 60 --permission-mode dontAsk --permission-prompts none --output-format json --allowedTools 'Bash(printenv:*)'
run ci_flags "$CALLS" 60 "${CI[@]}" --tools 'Bash,Read' --allowedTools 'Bash(printenv:*)'
run bare_only "$CALLS" 60 --bare --permission-mode dontAsk --permission-prompts none --output-format json --allowedTools 'Bash(printenv:*)'
run tools_twice "$CALLS" 60 "${CI[@]}" --tools '' --tools 'Bash,Read'
run tools_twice_rev "$CALLS" 60 "${CI[@]}" --tools 'Bash,Read' --tools ''
run max_turns "$CALLS" 60 "${CI[@]}" --tools Bash --allowedTools 'Bash(mkdir:*)' 'Bash(printenv:*)' --max-turns 1
run budget '{"output_tokens":1000000,"calls":[{"name":"Bash","input":{"command":"mkdir made","description":"m"}},{"name":"Bash","input":{"command":"printenv HOME","description":"p"}}]}' 60 "${CI[@]}" --tools Bash --allowedTools 'Bash(mkdir:*)' --max-budget-usd 1
run killed '{"sleep":20,"calls":[]}' 5 "${CI[@]}" --tools Bash
run comma_list '{"calls":[{"name":"Bash","input":{"command":"git commit --allow-empty -m \"x y\"","description":"c"}},{"name":"Bash","input":{"command":"mkdir made","description":"m"}}]}' 60 "${CI[@]}" --tools 'Bash,Edit,Read' --allowedTools 'Read,Edit,Bash(git commit:*),Bash(mkdir made)'
echo "workdir $W"
