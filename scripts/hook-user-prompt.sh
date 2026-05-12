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

THROTTLE="${USAGE_MONITOR_PROMPT_THROTTLE:-900}"   # default 15 min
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

# Always inject when in pause state (cheap, no refresh). Throttle warn/ok.
should_inject=false
case "$combined" in
  pause)
    should_inject=true
    ;;
  warn)
    if [ $((now - last)) -ge "$THROTTLE" ]; then
      should_inject=true
    fi
    ;;
  *)
    # ok/unknown — silent
    exit 0
    ;;
esac

if [ "$should_inject" = "false" ]; then
  exit 0
fi

# Build inject text from ONLY the active vendor summaries. With one vendor
# inactive the line collapses to just the active one. With both inactive we
# already exit'd above (combined was 'unknown' which falls into the silent
# branch).
parts=""
[ -n "$claude_summary" ] && parts="$claude_summary"
[ -n "$codex_summary" ]  && parts="${parts:+$parts | }$codex_summary"
ctx="usage-monitor (${combined}): ${parts}"

# Update the throttle file
printf '%d\n' "$now" > "$last_file"

esc_ctx=$(printf '%s' "$ctx" | python3 -c 'import sys,json; print(json.dumps(sys.stdin.read())[1:-1])' 2>/dev/null || \
  printf '%s' "$ctx" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' -e ':a;N;$!ba;s/\n/\\n/g')

printf '{"hookSpecificOutput":{"hookEventName":"UserPromptSubmit","additionalContext":"%s"}}\n' "$esc_ctx"
exit 0
