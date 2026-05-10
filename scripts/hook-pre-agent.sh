#!/usr/bin/env bash
# PreToolUse hook for the Agent tool: runs before every subagent dispatch.
# This is the choke point — subagent dispatches are the highest-burn-rate
# action, so we read cached usage state (refreshing if stale) and DENY the
# dispatch when usage is over the pause threshold.
#
# Output contract (Claude Code PreToolUse):
#   exit 2 + stderr message  → blocks the tool call, message goes to Claude
#   stdout JSON {hookSpecificOutput: {permissionDecision: "deny", permissionDecisionReason: "..."}}
#                            → also blocks; reason goes to Claude
#   stdout JSON {hookSpecificOutput: {additionalContext: "..."}} (exit 0)
#                            → inject context, allow tool to proceed
#   exit 0 with empty body   → silently allow

set -u

# Recursion guard: probe-child claudes spawned by check.sh must not re-enter
# the hook flow.
[ "${USAGE_MONITOR_PROBE:-0}" = "1" ] && exit 0

LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/lib" && pwd)"
# shellcheck source=lib/common.sh
. "$LIB_DIR/common.sh"
# shellcheck source=lib/usage-cache.sh
. "$LIB_DIR/usage-cache.sh"

# Read the event JSON to confirm this is an Agent-tool call. If matcher in
# hooks.json was wrong we'd see other tools — defensively bail.
event_json=$(cat 2>/dev/null || true)
tool_name=$(printf '%s' "$event_json" | python3 -c 'import sys,json
try:
  d=json.load(sys.stdin)
  print(d.get("tool_name",""))
except Exception:
  print("")
' 2>/dev/null || true)

case "$tool_name" in
  ""|Agent|Task) ;;  # Claude Code variants name the subagent dispatch tool either "Agent" or "Task". Accept both.
  *) exit 0 ;;
esac

# Refresh state if cache is stale. Running both in parallel.
# Using explicit `if !` blocks rather than `cmd1 || cmd2 &` because the
# latter parses as `cmd1 || (cmd2 &)` — the & only backgrounds cmd2, and
# pid=$! then captures whatever the LAST background job was (often unrelated).
pid_claude=
pid_codex=
if ! um_cache_fresh claude; then
  um_refresh_claude >/dev/null 2>&1 &
  pid_claude=$!
fi
if ! um_cache_fresh codex; then
  um_refresh_codex >/dev/null 2>&1 &
  pid_codex=$!
fi

# Bound the wait — PreToolUse must not stall the user for >30s.
PRE_AGENT_DEADLINE="${USAGE_MONITOR_PRE_AGENT_TIMEOUT:-25}"
end=$(( $(date +%s) + PRE_AGENT_DEADLINE ))
while [ "$(date +%s)" -lt "$end" ]; do
  alive=0
  [ -n "$pid_claude" ] && kill -0 "$pid_claude" 2>/dev/null && alive=1
  [ -n "$pid_codex" ] && kill -0 "$pid_codex" 2>/dev/null && alive=1
  [ "$alive" = "0" ] && break
  sleep 0.5
done
[ -n "$pid_claude" ] && kill "$pid_claude" 2>/dev/null || true
[ -n "$pid_codex" ] && kill "$pid_codex" 2>/dev/null || true
wait 2>/dev/null || true

claude_decision="$(um_get_decision claude)"
codex_decision="$(um_get_decision codex)"
claude_summary="$(um_get_summary claude)"
codex_summary="$(um_get_summary codex)"
combined="$(combine_decisions "$claude_decision" "$codex_decision")"

# Try to read reset times to suggest a concrete wake delay.
claude_reset=$(um_json_get "$(um_cache_path claude)" "fields" "{}" \
  | python3 -c 'import sys,json
try:
  d=json.loads(sys.stdin.read())
  print(d.get("session_reset",""))
except Exception:
  print("")
' 2>/dev/null || true)
codex_reset=$(um_json_get "$(um_cache_path codex)" "fields" "{}" \
  | python3 -c 'import sys,json
try:
  d=json.loads(sys.stdin.read())
  print(d.get("fivehour_reset",""))
except Exception:
  print("")
' 2>/dev/null || true)

case "$combined" in
  pause)
    # Build a strong directive. Claude sees this as the deny reason and per
    # its CLAUDE.md should ScheduleWakeup before retrying.
    reason="USAGE-MONITOR PAUSE: blocking subagent dispatch.
- ${claude_summary}
- ${codex_summary}

Required action before retrying any Agent dispatch:
1. Save a checkpoint via TodoWrite describing what was about to be dispatched.
2. Use ScheduleWakeup(delaySeconds=<seconds-until-reset+60>, reason='usage-monitor pause until reset', prompt=<your current /loop or autonomous-loop prompt; pass <<autonomous-loop-dynamic>> if you have no user prompt>) — pick the EARLIEST reset between Claude and Codex when both are limited. Claude session reset: ${claude_reset:-unknown}. Codex 5h reset: ${codex_reset:-unknown}.
3. Post one short status line to the user: 'usage limit hit, paused, will resume at <reset>'.
4. On wake, this same hook will recheck and allow the dispatch when usage has reset."
    # Use exit 2 + stderr (the most reliable block per docs).
    printf 'usage-monitor: pause threshold reached\n%s\n' "$reason" >&2
    exit 2
    ;;
  warn)
    # Inject a warning context but allow the dispatch.
    ctx="USAGE-MONITOR WARN: ${claude_summary} | ${codex_summary}. Finish in-flight work; do not dispatch additional parallel subagents."
    esc_ctx=$(printf '%s' "$ctx" | python3 -c 'import sys,json; print(json.dumps(sys.stdin.read())[1:-1])' 2>/dev/null || \
      printf '%s' "$ctx" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' -e ':a;N;$!ba;s/\n/\\n/g')
    printf '{"hookSpecificOutput":{"hookEventName":"PreToolUse","additionalContext":"%s"}}\n' "$esc_ctx"
    exit 0
    ;;
  ok|unknown|*)
    exit 0
    ;;
esac
