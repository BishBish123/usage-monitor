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

# Recursion guard: when this hook fires inside the probe-child claude that
# check.sh just spawned in tmux, exit before doing any work. Without this,
# every probe spawns its own probe → exponential cascade (load 24+ from
# 4 simultaneous user terminals on resume).
[ "${USAGE_MONITOR_PROBE:-0}" = "1" ] && exit 0

LIB_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/lib" && pwd)"
# shellcheck source=lib/common.sh
. "$LIB_DIR/common.sh"
# shellcheck source=lib/usage-cache.sh
. "$LIB_DIR/usage-cache.sh"

# Drain stdin (Claude Code passes a JSON event; we don't need any of it).
cat >/dev/null 2>&1 || true

# Refresh ONLY when cache is stale. With the default 60s TTL this collapses
# a burst of SessionStart events (e.g. multi-terminal resume) to one probe
# per vendor — the second-Nth tmux find a fresh cache and skip.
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

# Cap the wait so SessionStart never stalls more than this. If the checks
# don't finish in time, the cached/empty state is used and the next
# UserPromptSubmit/PreToolUse hook will pick up the fresh result.
SESSION_START_DEADLINE="${USAGE_MONITOR_SESSION_START_TIMEOUT:-30}"
end=$(( $(date +%s) + SESSION_START_DEADLINE ))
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

# Wake-marker check: if a paused vendor's reset window has passed, this
# invalidates the relevant cache and emits a "X reset, you can retry" notice
# that we fold into the inject context below.
wake_notice="$(um_check_wake_markers 2>/dev/null || true)"

# Per-vendor active check: skip vendors the user isn't using right now.
claude_decision="unknown"; claude_summary=""
codex_decision="unknown";  codex_summary=""
if um_vendor_active claude; then
  IFS=$'\t' read -r claude_decision claude_summary _ < <(um_get_all claude)
fi
if um_vendor_active codex; then
  IFS=$'\t' read -r codex_decision codex_summary _ < <(um_get_all codex)
fi
combined="$(combine_decisions "$claude_decision" "$codex_decision")"

# v0.2.2: silent on ok-state (unless a wake notice fired). The "everything is
# fine" 5-line block wastes ~300 tokens per session for no information gain;
# user can /usage-monitor:status to confirm the plugin is alive.
if [ "$combined" = "ok" ] && [ -z "$wake_notice" ]; then
  exit 0
fi

# Build the additionalContext payload for warn/pause/unknown/(or wake-notice).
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

# Vendor lines: only mention active vendors. With one vendor inactive the
# context shows just the active one — no empty bullets, no "codex: never
# checked" noise to a claude-only user.
vendor_lines=""
[ -n "$claude_summary" ] && vendor_lines="- $claude_summary"
[ -n "$codex_summary" ]  && vendor_lines="${vendor_lines:+$vendor_lines
}- $codex_summary"
# Threshold reminder also collapses to whichever vendors are reported.
thresh_parts=""
[ -n "$claude_summary" ] && thresh_parts="claude pause >${USAGE_MONITOR_CLAUDE_PAUSE_PCT:-93}% used | warn >${USAGE_MONITOR_CLAUDE_WARN_PCT:-85}%"
[ -n "$codex_summary" ]  && thresh_parts="${thresh_parts:+$thresh_parts; }codex pause ≤${USAGE_MONITOR_CODEX_PAUSE_LEFT:-7}% left | warn ≤${USAGE_MONITOR_CODEX_WARN_LEFT:-15}%"

# Fold in wake notice if any vendor just reset
wake_section=""
[ -n "$wake_notice" ] && wake_section="
${wake_notice}"

ctx="${header}
${vendor_lines}
${note}${wake_section}

Thresholds: ${thresh_parts}."

# Escape for JSON
esc_ctx=$(printf '%s' "$ctx" | python3 -c 'import sys,json; print(json.dumps(sys.stdin.read())[1:-1])' 2>/dev/null || \
  printf '%s' "$ctx" | sed -e 's/\\/\\\\/g' -e 's/"/\\"/g' -e ':a;N;$!ba;s/\n/\\n/g')

printf '{"hookSpecificOutput":{"hookEventName":"SessionStart","additionalContext":"%s"}}\n' "$esc_ctx"
exit 0
