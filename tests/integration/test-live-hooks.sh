#!/usr/bin/env bash
# Live test: spawn a real Claude Code session via tmux with the plugin
# installed, verify SessionStart fires (state file gets written, plugin
# script paths get used), then tear down.
#
# This test is the canonical "does it actually work for real" assertion.
# Skipped when:
#   - tmux/claude not available
#   - USAGE_MONITOR_SKIP_LIVE=1 set (CI)
# Takes ~45 s in the success path.

set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"

# shellcheck source=../lib/assert.sh
. "$ROOT/tests/lib/assert.sh"

if [ "${USAGE_MONITOR_SKIP_LIVE:-0}" = "1" ]; then
  _skip "USAGE_MONITOR_SKIP_LIVE=1 set"
  _summary
  exit 0
fi
if ! command -v tmux >/dev/null 2>&1 || ! command -v claude >/dev/null 2>&1; then
  _skip "tmux or claude not installed"
  _summary
  exit 0
fi

# Check that the usage-monitor plugin is actually enabled in the user's
# Claude Code config. If not, the spawned claude session won't load this
# plugin and SessionStart hooks won't fire — there'd be nothing to test.
_settings="$HOME/.claude/settings.json"
if [ -f "$_settings" ] && command -v jq >/dev/null 2>&1; then
  if ! jq -e '.enabledPlugins | to_entries | map(select(.key | test("usage-monitor"))) | map(.value) | any' \
       "$_settings" >/dev/null 2>&1; then
    _skip "usage-monitor not enabled in ~/.claude/settings.json (plugin install required)"
    _summary
    exit 0
  fi
fi

# Use a private state dir so we don't disturb the user's actual cache. The
# hook scripts honor USAGE_MONITOR_STATE_DIR.
TEST_STATE="$(mktemp -d -t usage-monitor-live-XXXX)"
trap 'rm -rf "$TEST_STATE"; tmux kill-session -t um-live-test 2>/dev/null' EXIT

# Pre-condition: state dir is empty
[ -z "$(ls -A "$TEST_STATE" 2>/dev/null)" ] || _fail "pre-state-dir-empty" "leftover files"

# Spawn an INTERACTIVE claude session (not --print) in tmux. SessionStart
# hooks don't fire in --print mode, so we need a real interactive session.
# We let it sit briefly while the hook fires, then quit gracefully.
tmux kill-session -t um-live-test 2>/dev/null || true
tmux new-session -d -s um-live-test -x 200 -y 50 -e USAGE_MONITOR_STATE_DIR="$TEST_STATE" \
  -e USAGE_MONITOR_DEBUG=1 -e USAGE_MONITOR_SESSION_START_TIMEOUT=40 \
  "claude --model claude-haiku-4-5-20251001"

# Wait up to 60 s for the SessionStart hook to write BOTH state files.
# Even with the new fast-paths (jsonl/http <1s), the TUI startup adds a few
# seconds before SessionStart fires. 60s is generous.
deadline=$(( $(date +%s) + 60 ))
codex_at=""
claude_at=""
while [ "$(date +%s)" -lt "$deadline" ]; do
  now=$(date +%s)
  [ -z "$codex_at" ] && [ -f "$TEST_STATE/codex.json" ] && codex_at=$now
  [ -z "$claude_at" ] && [ -f "$TEST_STATE/claude.json" ] && claude_at=$now
  [ -n "$codex_at" ] && [ -n "$claude_at" ] && break
  sleep 2
done

# Capture the tmux pane regardless for diagnostics
pane_dump=$(tmux capture-pane -t um-live-test -p -S -200 2>/dev/null || true)

if [ -n "$codex_at" ]; then
  _pass "SessionStart hook fired (codex.json written)"
else
  _fail "codex.json NOT written within 80s" "$(echo "$pane_dump" | tail -3)"
fi

if [ -n "$claude_at" ]; then
  _pass "SessionStart hook fired (claude.json written)"
else
  _fail "claude.json NOT written within 80s" "$(echo "$pane_dump" | tail -3)"
fi

tmux kill-session -t um-live-test 2>/dev/null || true

# If state appeared, validate its content
if [ -f "$TEST_STATE/claude.json" ]; then
  if command -v python3 >/dev/null 2>&1; then
    valid_json=$(python3 -c 'import json,sys; json.load(open(sys.argv[1])); print("ok")' \
      "$TEST_STATE/claude.json" 2>/dev/null || echo "invalid")
    assert_eq "claude state file is valid JSON" "ok" "$valid_json"

    decision=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1])).get("decision","missing"))' \
      "$TEST_STATE/claude.json" 2>/dev/null)
    assert_match "claude state file has a decision" "ok|warn|pause|unknown" "$decision"
  fi
fi

if [ -f "$TEST_STATE/codex.json" ]; then
  if command -v python3 >/dev/null 2>&1; then
    valid_json=$(python3 -c 'import json,sys; json.load(open(sys.argv[1])); print("ok")' \
      "$TEST_STATE/codex.json" 2>/dev/null || echo "invalid")
    assert_eq "codex state file is valid JSON" "ok" "$valid_json"
  fi
fi

# Did the debug log get any entries? (We set USAGE_MONITOR_DEBUG=1 above.)
# The log only writes if hooks reached um_log() — currently only invoked when
# the check binary path is missing. Skip if no log.
if [ -f "$TEST_STATE/debug.log" ]; then
  _pass "USAGE_MONITOR_DEBUG=1 wrote a debug log entry"
else
  _skip "no debug log entries (expected only when scripts hit log calls)"
fi

_summary
