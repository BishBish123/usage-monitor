#!/usr/bin/env bash
# PreToolUse hook with per-tool vendor gating (v0.2.2 redesign).
#
# Replaces the previous "Agent|Task only, strictest-wins-combined" gating
# with per-tool routing:
#   - Agent / Task         → claude vendor
#   - Bash w/ first word `claude`|`codex` → that vendor (with optional path
#     prefix like /opt/homebrew/bin/codex)
#   - Everything else      → no gating (fast no-op return)
#
# Only the resolved vendor's state contributes to the block/allow decision.
# This eliminates the v0.2.0 bug where a claude-only user got Agent
# dispatches blocked by codex's pause band even when they weren't using
# codex in the dispatch.
#
# On pause-block we also write a wake-marker file ($state_dir/wake-<vendor>.until)
# so subsequent hook fires can detect the reset event and inject a "you can
# retry" notice — making "pause and continue" work even when ScheduleWakeup
# is forgotten / not used by the agent.
#
# Output contract (Claude Code PreToolUse):
#   exit 2 + stderr message   → blocks the tool call
#   exit 0 with empty body    → silently allow
#   exit 0 with hookSpecificOutput.additionalContext → inject + allow

set -u

# Recursion guard
[ "${USAGE_MONITOR_PROBE:-0}" = "1" ] && exit 0

LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/lib" && pwd)"
# shellcheck source=lib/common.sh
. "$LIB_DIR/common.sh"
# shellcheck source=lib/usage-cache.sh
. "$LIB_DIR/usage-cache.sh"

# Parse event JSON. tool_name is required; tool_input only needed for Bash.
event_json=$(cat 2>/dev/null || true)
tool_name=$(printf '%s' "$event_json" | python3 -c 'import sys,json
try:
  d=json.load(sys.stdin); print(d.get("tool_name",""))
except Exception: print("")
' 2>/dev/null || true)

# Empty tool_name (e.g. test or malformed event): default to gating as Agent
# — safest behavior if something upstream broke and we can't tell what tool
# this is.
[ -z "$tool_name" ] && tool_name="Agent"

# tool_input may be missing — only matters for Bash. Pass full event JSON
# into um_tool_vendor; it parses .tool_input.command itself.
tool_input_json=$(printf '%s' "$event_json" | python3 -c 'import sys,json
try:
  d=json.load(sys.stdin); print(json.dumps(d.get("tool_input", {})))
except Exception: print("{}")
' 2>/dev/null || echo '{}')

# Resolve which vendor (if any) this tool will invoke.
vendor=$(um_tool_vendor "$tool_name" "$tool_input_json")

# Fast no-op for tools that don't hit a vendor (~5ms instead of ~75ms — no
# cache read, no jq, just exit). This is the case for npm, ls, Read, Edit,
# WebFetch, etc — the vast majority of tool calls.
if [ -z "$vendor" ]; then
  exit 0
fi

# Respect explicit opt-out via USAGE_MONITOR_VENDORS even if the tool tries
# to invoke this vendor. The user explicitly said "don't monitor codex" —
# we honor that, the call goes through (and may fail upstream; the user
# accepted that risk).
if ! um_should_gate_vendor "$vendor"; then
  exit 0
fi

# Refresh just this vendor's cache if stale. Other vendor is untouched.
pid_refresh=
if ! um_cache_fresh "$vendor"; then
  case "$vendor" in
    claude) um_refresh_claude >/dev/null 2>&1 & pid_refresh=$! ;;
    codex)  um_refresh_codex  >/dev/null 2>&1 & pid_refresh=$! ;;
  esac
fi

# Bound the wait. Single vendor → tighter default than the v0.2.0 25s.
PRE_TOOL_DEADLINE="${USAGE_MONITOR_PRE_AGENT_TIMEOUT:-25}"
end=$(( $(date +%s) + PRE_TOOL_DEADLINE ))
while [ -n "$pid_refresh" ] && [ "$(date +%s)" -lt "$end" ]; do
  kill -0 "$pid_refresh" 2>/dev/null || break
  sleep 0.5
done
[ -n "$pid_refresh" ] && kill "$pid_refresh" 2>/dev/null || true
wait 2>/dev/null || true

# Wake-marker check after refresh: if the reset window just passed (or already
# had), the refresh would have surfaced the new ok state; the marker check
# clears the marker file + emits a notice we'll fold into context.
wake_notice="$(um_check_wake_markers 2>/dev/null || true)"

# Read this vendor's decision + summary + reset.
IFS=$'\t' read -r decision summary reset_string < <(um_get_all "$vendor")

case "$decision" in
  pause)
    # Compute wake epoch (precise if reset_string parses; fallback to now+1h
    # for coarse polling).
    wake_epoch=$(_um_parse_reset_to_epoch "$reset_string" 2>/dev/null || true)
    case "$wake_epoch" in
      ''|*[!0-9]*) wake_epoch=$(( $(date +%s) + 3600 )) ;;
    esac
    um_write_wake_marker "$vendor" "$wake_epoch"

    reset_hint="${vendor} reset: ${reset_string:-unknown}"
    reason="USAGE-MONITOR PAUSE: blocking ${tool_name} dispatch (${vendor} quota exhausted).
- ${summary}

Required action before retrying:
1. Save a checkpoint via TodoWrite describing what was about to be dispatched.
2. Use ScheduleWakeup(delaySeconds=<seconds-until-reset+60>, reason='usage-monitor pause until reset', prompt=<your current /loop or autonomous-loop prompt; pass <<autonomous-loop-dynamic>> if you have no user prompt>). ${reset_hint}.
3. Post one short status line to the user: 'usage limit hit, paused, will resume at <reset>'.
4. On wake, this hook will recheck and allow the dispatch when ${vendor} usage has reset. A wake-marker has been written to detect the reset automatically."

    printf 'usage-monitor: pause threshold reached (%s)\n%s\n' "$vendor" "$reason" >&2
    exit 2
    ;;
  warn)
    ctx="USAGE-MONITOR WARN: ${summary}. Finish in-flight work; do not dispatch additional parallel ${tool_name} calls."
    [ -n "$wake_notice" ] && ctx="${ctx}
${wake_notice}"
    esc_ctx=$(printf '%s' "$ctx" | python3 -c 'import sys,json; print(json.dumps(sys.stdin.read())[1:-1])' 2>/dev/null || \
      printf '%s' "$ctx" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' -e ':a;N;$!ba;s/\n/\\n/g')
    printf '{"hookSpecificOutput":{"hookEventName":"PreToolUse","additionalContext":"%s"}}\n' "$esc_ctx"
    exit 0
    ;;
  ok|unknown|*)
    # If a wake marker just fired, surface the notice so claude knows the
    # vendor is back. Otherwise silent allow.
    if [ -n "$wake_notice" ]; then
      esc_ctx=$(printf '%s' "$wake_notice" | python3 -c 'import sys,json; print(json.dumps(sys.stdin.read())[1:-1])' 2>/dev/null || \
        printf '%s' "$wake_notice" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' -e ':a;N;$!ba;s/\n/\\n/g')
      printf '{"hookSpecificOutput":{"hookEventName":"PreToolUse","additionalContext":"%s"}}\n' "$esc_ctx"
    fi
    exit 0
    ;;
esac
