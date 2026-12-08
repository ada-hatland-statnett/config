#!/usr/bin/env bash
# Live smoke check: two short Copilot requests in one archived session.
set -euo pipefail

session=$(opencode run --model github-copilot/task-auto --archived --format json \
  'Reply with one word: peach.' | jq -ser '.[0].sessionID')
opencode run --session "$session" --format json \
  'Diagnose a race condition during distributed failover. Give one possible cause in one sentence, without tools.' >/dev/null

opencode api session.context --param sessionID="$session" | jq -e '
  [.data[] | select(.type == "assistant") | [.model.id, .model.variant]] ==
    [["mai-code-2-flash", "low"], ["gpt-6.2-astra", "high"]]'
