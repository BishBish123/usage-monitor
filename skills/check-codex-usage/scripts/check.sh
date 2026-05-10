#!/usr/bin/env bash
# Drive the Codex TUI in a detached tmux session, dismiss any update prompt,
# send /status, capture the rendered pane. Designed for non-TTY callers.
#
# Exit codes:
#   0  pane captured + 5h or weekly limit line found
#   1  tmux not available or could not start session
#   2  TUI did not become ready within READY_TIMEOUT
#   3  /status panel did not render within STATUS_TIMEOUT
#
# Env knobs (all optional):
#   CODEX_USAGE_SESSION         tmux session name (default: codex-usage-check-$$)
#   CODEX_USAGE_READY_TIMEOUT   seconds to wait for TUI ready (default: 25)
#   CODEX_USAGE_STATUS_TIMEOUT  seconds to wait for /status render (default: 20)
#   CODEX_USAGE_POLL_MS         poll interval in ms (default: 300)
#   CODEX_USAGE_BIN             codex binary (default: codex)

export PATH="/usr/local/bin:/opt/homebrew/bin:$PATH"

set -u
SESSION="${CODEX_USAGE_SESSION:-codex-usage-check-$$}"
READY_TIMEOUT="${CODEX_USAGE_READY_TIMEOUT:-25}"
STATUS_TIMEOUT="${CODEX_USAGE_STATUS_TIMEOUT:-20}"
POLL_MS="${CODEX_USAGE_POLL_MS:-300}"
CODEX_BIN="${CODEX_USAGE_BIN:-codex}"

if ! command -v tmux >/dev/null 2>&1; then
  echo "ERROR: tmux not installed; cannot drive Codex TUI" >&2
  exit 1
fi
if ! command -v "$CODEX_BIN" >/dev/null 2>&1; then
  echo "ERROR: '$CODEX_BIN' not found in PATH; install Codex CLI or set CODEX_USAGE_BIN" >&2
  exit 1
fi

cleanup() {
  tmux kill-session -t "$SESSION" 2>/dev/null || true
}
trap cleanup EXIT INT TERM

tmux kill-session -t "$SESSION" 2>/dev/null || true

# USAGE_MONITOR_PROBE=1 is harmless for codex today (no codex hooks) but
# kept for symmetry with the claude check, and so any future plugin that
# inspects this var sees a consistent contract.
if ! tmux new-session -d -s "$SESSION" -x 220 -y 50 -e USAGE_MONITOR_PROBE=1 "$CODEX_BIN" 2>/dev/null; then
  echo "ERROR: failed to start tmux session" >&2
  exit 1
fi

poll_seconds=$(awk -v ms="$POLL_MS" 'BEGIN { printf "%.3f", ms/1000.0 }')

# Phase 1: handle update / trust prompts dynamically. Codex's ready signal is
# the input-row placeholder (e.g. "› Implement {feature}") which only renders
# AFTER MCP startup completes and codex is accepting keystrokes. The model
# badge appears earlier but sending /status at that point drops keystrokes.
ready=false
update_dismissed=false
trust_dismissed=false
mcp_warning_seen=false
deadline=$(( $(date +%s) + READY_TIMEOUT ))

while [ "$(date +%s)" -lt "$deadline" ]; do
  pane=$(tmux capture-pane -t "$SESSION" -p 2>/dev/null || true)

  # Strong ready signal: the input prompt row "›" with placeholder text.
  # This only renders once codex is past MCP boot and accepting input.
  # We deliberately do NOT match "esc to interrupt" — that string appears
  # during background work (MCP server startup) when codex is BUSY, and
  # sending keystrokes then makes them get dropped or interpreted as cancel.
  if echo "$pane" | grep -qE "^›[[:space:]]"; then
    ready=true
    break
  fi

  # MCP startup incomplete — warning only, doesn't block /status. Note it but
  # don't treat as an error.
  if [ "$mcp_warning_seen" = false ] && echo "$pane" | grep -qE "MCP startup incomplete"; then
    mcp_warning_seen=true
  fi

  if [ "$update_dismissed" = false ] && echo "$pane" | grep -qE "Update available|Update Codex|new version"; then
    tmux send-keys -t "$SESSION" '2' Enter
    update_dismissed=true
    sleep "$poll_seconds"
    continue
  fi

  if [ "$trust_dismissed" = false ] && echo "$pane" | grep -qE "Trust this folder|Do you trust|Allow this directory"; then
    tmux send-keys -t "$SESSION" 'y' Enter
    trust_dismissed=true
    sleep "$poll_seconds"
    continue
  fi

  sleep "$poll_seconds"
done

if [ "$ready" != true ]; then
  echo "ERROR: Codex TUI did not become ready in ${READY_TIMEOUT}s" >&2
  echo "--- last pane snapshot ---" >&2
  tmux capture-pane -t "$SESSION" -p 2>/dev/null | tail -15 >&2 || true
  exit 2
fi

# Settle delay: even with the input prompt visible, codex may still be in
# late-stage MCP startup. Sending the slash command immediately can drop it.
sleep 2

# Phase 2: send /status. Codex submits on C-m (carriage return), not Enter
# — sending Enter alone leaves "/status" sitting unsent in the input buffer.
tmux send-keys -t "$SESSION" '/status'
sleep "$poll_seconds"
tmux send-keys -t "$SESSION" 'C-m'

# Phase 3: wait for /status panel. Codex's /status output reliably contains
# "5h limit:" and/or "Weekly limit:" lines.
rendered=false
deadline=$(( $(date +%s) + STATUS_TIMEOUT ))
while [ "$(date +%s)" -lt "$deadline" ]; do
  pane=$(tmux capture-pane -t "$SESSION" -p 2>/dev/null || true)
  if echo "$pane" | grep -qE "5h limit:|Weekly limit:|Rate limits|ChatGPT plan|Account:"; then
    rendered=true
    break
  fi
  sleep "$poll_seconds"
done

if [ "$rendered" != true ]; then
  echo "ERROR: /status panel did not render in ${STATUS_TIMEOUT}s" >&2
  echo "--- last pane snapshot ---" >&2
  tmux capture-pane -t "$SESSION" -p 2>/dev/null | tail -25 >&2 || true
  exit 3
fi

# Phase 4: capture pane with scrollback.
tmux capture-pane -t "$SESSION" -p -S -200 2>/dev/null
exit 0
