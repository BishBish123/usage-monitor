#!/usr/bin/env bash
# UserPromptSubmit hook: lightweight throttled status injection. Does NOT
# refresh the cache (refresh is expensive and the SessionStart + PreToolUse
# hooks already handle it). Just reads cached state and injects a one-line
# nudge if either vendor is in warn or pause band.
#
# Output contract:
#   stdout JSON {hookSpecificOutput: {additionalContext: "..."}} (exit 0)
#                  → injects, doesn't block
#   stdout empty (exit 0)
#                  → silently passes through
#
# Throttling: writes a timestamp under state dir; only injects if last
# injection was >USAGE_MONITOR_PROMPT_THROTTLE seconds ago.

set -u

# Recursion guard: probe-child claudes spawned by check.sh must not re-enter
# the hook flow.
[ "${USAGE_MONITOR_PROBE:-0}" = "1" ] && exit 0

LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/lib" && pwd)"
# shellcheck source=lib/common.sh
. "$LIB_DIR/common.sh"
# shellcheck source=lib/usage-cache.sh
. "$LIB_DIR/usage-cache.sh"

# Drain stdin
cat >/dev/null 2>&1 || true

# v0.2.2: separate throttles for warn (default 15 min) and pause (default
# 5 min). The previous "pause always injects, no throttle" was burning context
# tokens — ~150 chars × every message in a long session. SessionStart and
# PreToolUse blocks remain the loud channels for the moment-of-decision.
WARN_THROTTLE="${USAGE_MONITOR_PROMPT_THROTTLE:-900}"
PAUSE_THROTTLE="${USAGE_MONITOR_PAUSE_THROTTLE:-300}"
state_dir="$(um_state_dir)"
last_file="$state_dir/last-prompt-injection.ts"

now=$(um_now_epoch)
last=0
if [ -f "$last_file" ]; then
  last=$(cat "$last_file" 2>/dev/null || echo 0)
  # Guard against corrupted state: a half-written or non-numeric value would
  # crash the arithmetic at `$((now - last))` below. Treat any non-int as 0.
  case "$last" in
    ''|*[!0-9]*) last=0 ;;
  esac
fi

# Wake-marker check up top: if a paused vendor just reset, this clears the
# marker file, invalidates that vendor's cache, and returns a "X reset"
# notice on stdout. We fold that notice into the inject text below (it also
# forces an inject regardless of throttle so the user/agent learns about the
# reset immediately on the next prompt).
wake_notice="$(um_check_wake_markers 2>/dev/null || true)"

# Per-vendor active check before the cache read. Inactive vendors (not in
# USAGE_MONITOR_VENDORS, or codex with no recent activity) contribute neither
# a cache fetch nor a slot in the injected status line. Without this, a
# claude-only user gets noisy codex pause-band injections every message.
claude_decision="unknown"; claude_summary=""
codex_decision="unknown";  codex_summary=""
if um_vendor_active claude; then
  IFS=$'\t' read -r claude_decision claude_summary _ < <(um_get_all claude)
fi
if um_vendor_active codex; then
  IFS=$'\t' read -r codex_decision codex_summary _ < <(um_get_all codex)
fi
combined="$(combine_decisions "$claude_decision" "$codex_decision")"

# Wake notice ALWAYS injects (overrides throttle / ok-silent path) so the
# reset event is surfaced exactly once. Otherwise: warn/pause respect their
# own throttle, ok is silent.
should_inject=false
if [ -n "$wake_notice" ]; then
  should_inject=true
else
  case "$combined" in
    pause)
      if [ $((now - last)) -ge "$PAUSE_THROTTLE" ]; then
        should_inject=true
      fi
      ;;
    warn)
      if [ $((now - last)) -ge "$WARN_THROTTLE" ]; then
        should_inject=true
      fi
      ;;
    *)
      # ok/unknown — silent
      exit 0
      ;;
  esac
fi

if [ "$should_inject" = "false" ]; then
  exit 0
fi

# Build inject text from ONLY the active vendor summaries. With one vendor
# inactive the line collapses to just the active one. Wake notice (if any)
# gets appended on a new line.
parts=""
[ -n "$claude_summary" ] && parts="$claude_summary"
[ -n "$codex_summary" ]  && parts="${parts:+$parts | }$codex_summary"
if [ -n "$parts" ]; then
  ctx="usage-monitor (${combined}): ${parts}"
else
  # No active vendor states (e.g. wake fired but both inactive) — just the notice
  ctx="usage-monitor"
fi
[ -n "$wake_notice" ] && ctx="${ctx}
${wake_notice}"

# Update the throttle file
printf '%d\n' "$now" > "$last_file"

esc_ctx=$(printf '%s' "$ctx" | python3 -c 'import sys,json; print(json.dumps(sys.stdin.read())[1:-1])' 2>/dev/null || \
  printf '%s' "$ctx" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' -e ':a;N;$!ba;s/\n/\\n/g')

printf '{"hookSpecificOutput":{"hookEventName":"UserPromptSubmit","additionalContext":"%s"}}\n' "$esc_ctx"
exit 0
