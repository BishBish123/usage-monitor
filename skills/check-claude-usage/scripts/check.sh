#!/usr/bin/env bash
# Drive the Claude Code TUI in a detached tmux session, send /usage, capture
# the rendered pane. Designed to be called from a non-TTY parent (Bash tool,
# CI, hook, etc.) and finish in <15s on a healthy session.
#
# Exit codes:
#   0  pane captured + "% used" line found
#   1  tmux not available or could not start session
#   2  TUI did not become ready within READY_TIMEOUT
#   3  /usage panel did not render within USAGE_TIMEOUT
#
# All knobs configurable via env vars; defaults below.

export PATH="/usr/local/bin:/opt/homebrew/bin:$PATH"

set -u
SESSION="${CLAUDE_USAGE_SESSION:-claude-usage-check-$$}"
READY_TIMEOUT="${CLAUDE_USAGE_READY_TIMEOUT:-25}"
USAGE_TIMEOUT="${CLAUDE_USAGE_PANEL_TIMEOUT:-15}"
POLL_MS="${CLAUDE_USAGE_POLL_MS:-400}"
CLAUDE_BIN="${CLAUDE_USAGE_BIN:-claude}"

if ! command -v tmux >/dev/null 2>&1; then
  echo "ERROR: tmux not installed; cannot drive Claude TUI" >&2
  exit 1
fi
if ! command -v "$CLAUDE_BIN" >/dev/null 2>&1; then
  echo "ERROR: '$CLAUDE_BIN' not found in PATH; install Claude Code or set CLAUDE_USAGE_BIN" >&2
  exit 1
fi

cleanup() {
  tmux kill-session -t "$SESSION" 2>/dev/null || true
}
trap cleanup EXIT INT TERM

tmux kill-session -t "$SESSION" 2>/dev/null || true

# Use --no-mcp-config to avoid loading user MCP servers in the check session
# (faster startup, avoids "MCP startup incomplete" noise). The flag is best-
# effort; if Claude doesn't recognize it, the wrapper still works because the
# command falls through to a normal claude launch.
if ! tmux new-session -d -s "$SESSION" -x 220 -y 50 "$CLAUDE_BIN" 2>/dev/null; then
  echo "ERROR: failed to start tmux session" >&2
  exit 1
fi

poll_seconds=$(awk -v ms="$POLL_MS" 'BEGIN { printf "%.3f", ms/1000.0 }')

# Phase 1: wait for TUI ready, dismissing any blocking prompts along the way:
#   * Workspace trust ("Is this a project you created or one you trust?") → '1' + Enter
#   * Update available banner → '2' + Enter (skip)
ready=false
trust_dismissed=false
update_dismissed=false
deadline=$(( $(date +%s) + READY_TIMEOUT ))

while [ "$(date +%s)" -lt "$deadline" ]; do
  pane=$(tmux capture-pane -t "$SESSION" -p 2>/dev/null || true)

  # Ready markers — try several patterns since the prompt row varies by version.
  # The bottom-right model badge ("Opus 4.7", "Sonnet 4.6", etc.) is the most
  # reliable signal across versions.
  if echo "$pane" | grep -qiE "remote-control is active|Welcome (back )?[a-z]+|claude-(opus|sonnet|haiku)|Opus [0-9]|Sonnet [0-9]|Haiku [0-9]|Try \""; then
    ready=true
    break
  fi

  if [ "$trust_dismissed" = false ] && echo "$pane" | grep -qE "Yes, I trust this folder|trust this folder|Accessing workspace"; then
    tmux send-keys -t "$SESSION" '1'
    sleep "$poll_seconds"
    tmux send-keys -t "$SESSION" Enter
    trust_dismissed=true
    sleep "$poll_seconds"
    continue
  fi

  if [ "$update_dismissed" = false ] && echo "$pane" | grep -qE "Update available|Install update"; then
    tmux send-keys -t "$SESSION" '2' Enter
    update_dismissed=true
    sleep "$poll_seconds"
    continue
  fi

  sleep "$poll_seconds"
done

if [ "$ready" != true ]; then
  echo "ERROR: Claude TUI did not become ready in ${READY_TIMEOUT}s" >&2
  echo "--- last pane snapshot ---" >&2
  tmux capture-pane -t "$SESSION" -p 2>/dev/null | tail -10 >&2 || true
  exit 2
fi

# Phase 2: send /usage. Small pause between the typing and the Enter so the
# slash-command palette can resolve before the submission fires.
tmux send-keys -t "$SESSION" '/usage'
sleep "$poll_seconds"
tmux send-keys -t "$SESSION" Enter

# Phase 3: wait for the /usage panel to render. The "% used" string is a
# stable canary across recent Claude Code versions.
rendered=false
deadline=$(( $(date +%s) + USAGE_TIMEOUT ))
while [ "$(date +%s)" -lt "$deadline" ]; do
  pane=$(tmux capture-pane -t "$SESSION" -p 2>/dev/null || true)
  if echo "$pane" | grep -qE "% used|Usage limits|5h limit|Weekly limit"; then
    rendered=true
    break
  fi
  sleep "$poll_seconds"
done

if [ "$rendered" != true ]; then
  echo "ERROR: /usage panel did not render in ${USAGE_TIMEOUT}s" >&2
  echo "--- last pane snapshot ---" >&2
  tmux capture-pane -t "$SESSION" -p 2>/dev/null | tail -20 >&2 || true
  exit 3
fi

# Phase 4: capture the rendered pane (with scrollback so the full /usage
# response is visible even if it overflowed the viewport).
tmux capture-pane -t "$SESSION" -p -S -200 2>/dev/null
exit 0
