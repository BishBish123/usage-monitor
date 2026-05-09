#!/usr/bin/env bash
# Integration tests that ACTUALLY drive the Claude + Codex TUI. Slow (~30s
# total). Skipped if the binaries aren't installed, so the suite still passes
# in lightweight environments.

set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"

# shellcheck source=../lib/assert.sh
. "$ROOT/tests/lib/assert.sh"

if ! command -v tmux >/dev/null 2>&1; then
  _skip "tmux not installed; cannot run TUI tests"
  _summary
  exit 0
fi

# --- check-claude-usage script ---

if command -v claude >/dev/null 2>&1; then
  out=$("$ROOT/skills/check-claude-usage/scripts/check.sh" 2>/dev/null)
  rc=$?
  assert_exit_code "check-claude-usage: exit 0" 0 "$rc"
  assert_match "check-claude-usage: pane contains '% used'" "% used" "$out"
  assert_match "check-claude-usage: pane contains 'Resets'" "Resets" "$out"

  # Pipe through parser to make sure the format is still parseable
  parsed=$("$ROOT/scripts/lib/parse-usage.sh" claude <<< "$out")
  assert_match "check-claude-usage: parser emits session_pct" \
    "^session_pct=[0-9]+$" "$parsed"
else
  _skip "claude binary not installed; skipping check-claude-usage"
fi

# --- check-codex-usage script ---

if command -v codex >/dev/null 2>&1; then
  out=$("$ROOT/skills/check-codex-usage/scripts/check.sh" 2>/dev/null)
  rc=$?
  assert_exit_code "check-codex-usage: exit 0" 0 "$rc"
  assert_match "check-codex-usage: pane contains '5h limit:' or 'Weekly limit:'" \
    "5h limit:|Weekly limit:" "$out"

  parsed=$("$ROOT/scripts/lib/parse-usage.sh" codex <<< "$out")
  assert_match "check-codex-usage: parser emits fivehour_left" \
    "^fivehour_left=[0-9]+$" "$parsed"
else
  _skip "codex binary not installed; skipping check-codex-usage"
fi

_summary
