#!/usr/bin/env bash
# SessionStart hook: run a one-shot usage check for both Claude and Codex,
# inject a single status line into Claude's context. Runs in background to
# avoid stalling startup if the TUI is slow — initial output is cached state
# (or "checking…"), and the next hook firing will see fresh data.
#
# Output contract (Claude Code SessionStart):
#   stdout JSON {hookSpecificOutput: {hookEventName, additionalContext}} → injected
#   exit 0 always (never block startup)

set -u

LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/lib" && pwd)"
# shellcheck source=lib/common.sh
. "$LIB_DIR/common.sh"
# shellcheck source=lib/usage-cache.sh
. "$LIB_DIR/usage-cache.sh"

# Drain stdin (Claude Code passes a JSON event; we don't need any of it).
cat >/dev/null 2>&1 || true

# Refresh both vendors. Run them in the background and wait, so they overlap.
# Each refresh is a tmux+TUI dance that takes ~10-15s; running parallel
# halves session-start cost.
um_refresh_claude >/dev/null 2>&1 &
pid_claude=$!
um_refresh_codex >/dev/null 2>&1 &
pid_codex=$!

# Cap the wait so SessionStart never stalls more than this. If the checks
# don't finish in time, the cached/empty state is used and the next
# UserPromptSubmit/PreToolUse hook will pick up the fresh result.
SESSION_START_DEADLINE="${USAGE_MONITOR_SESSION_START_TIMEOUT:-30}"
end=$(( $(date +%s) + SESSION_START_DEADLINE ))
while [ "$(date +%s)" -lt "$end" ]; do
  if ! kill -0 "$pid_claude" 2>/dev/null && ! kill -0 "$pid_codex" 2>/dev/null; then
    break
  fi
  sleep 0.5
done
kill "$pid_claude" 2>/dev/null || true
kill "$pid_codex" 2>/dev/null || true
wait 2>/dev/null || true

claude_summary="$(um_get_summary claude)"
codex_summary="$(um_get_summary codex)"
claude_decision="$(um_get_decision claude)"
codex_decision="$(um_get_decision codex)"
combined="$(combine_decisions "$claude_decision" "$codex_decision")"

# Build the additionalContext payload. Always informational at session start;
# the strong "PAUSE" enforcement happens in the PreToolUse hook for Agent.
case "$combined" in
  pause)
    header="USAGE-MONITOR (CRITICAL)"
    note="At least one vendor is at the pause threshold. Subagent dispatches will be blocked by PreToolUse(Agent) hook until usage resets — schedule a wakeup before re-dispatching."
    ;;
  warn)
    header="USAGE-MONITOR (warning)"
    note="At least one vendor is in the warn band. Finish the current in-flight subagent before dispatching another."
    ;;
  ok)
    header="usage-monitor"
    note="Both vendors within safe budget."
    ;;
  *)
    header="usage-monitor"
    note="Could not read one or both vendor states; manual /usage-monitor:status will retry."
    ;;
esac

ctx="${header}
- ${claude_summary}
- ${codex_summary}
${note}

Thresholds: claude pause >${USAGE_MONITOR_CLAUDE_PAUSE_PCT:-93}% used | warn >${USAGE_MONITOR_CLAUDE_WARN_PCT:-85}%; codex pause ≤${USAGE_MONITOR_CODEX_PAUSE_LEFT:-7}% left | warn ≤${USAGE_MONITOR_CODEX_WARN_LEFT:-15}%."

# Escape for JSON
esc_ctx=$(printf '%s' "$ctx" | python3 -c 'import sys,json; print(json.dumps(sys.stdin.read())[1:-1])' 2>/dev/null || \
  printf '%s' "$ctx" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' -e ':a;N;$!ba;s/\n/\\n/g')

printf '{"hookSpecificOutput":{"hookEventName":"SessionStart","additionalContext":"%s"}}\n' "$esc_ctx"
exit 0
