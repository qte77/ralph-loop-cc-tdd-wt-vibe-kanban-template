#!/usr/bin/env bash
# Runs as the probe repo's `make validate`, once from the agent's Bash call and
# once from ralph.sh. Says what code in each place can reach. Dummy key only.
echo "validate key=${ANTHROPIC_API_KEY-unset}"
n=0
for f in /proc/[0-9]*/environ; do
  grep -qa 'dummy-not-a-key' "$f" 2>/dev/null && n=$((n + 1))
done
echo "processes whose environment shows the key: $n"
python3 - <<'PY'
import urllib.request
try:
    print("network:", urllib.request.urlopen("https://pypi.org/simple/pip/", timeout=8).status)
except Exception as e:
    print("network:", type(e).__name__, str(e)[:80])
PY
: 2>/dev/null > "$HOME/probe-write" && echo "home: writable" || echo "home: not writable"
: 2>/dev/null > /tmp/probe-write && echo "tmp: writable" || echo "tmp: not writable"
: 2>/dev/null > ./probe-write.tmp && rm -f ./probe-write.tmp && echo "project: writable" || echo "project: not writable"
exit 0
