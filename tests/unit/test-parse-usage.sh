#!/usr/bin/env bash
# Unit tests for scripts/lib/parse-usage.sh against fixtures.

set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
FIX="$ROOT/tests/fixtures"

# shellcheck source=../lib/assert.sh
. "$ROOT/tests/lib/assert.sh"
# shellcheck source=../../scripts/lib/parse-usage.sh
. "$ROOT/scripts/lib/parse-usage.sh"

# Helper: parse fixture, return the value for a key (or empty if missing).
_get_field() {
  local fixture="$1" parser="$2" key="$3"
  case "$parser" in
    claude) parse_claude_usage < "$fixture" ;;
    codex)  parse_codex_status < "$fixture" ;;
  esac | awk -F= -v k="$key" '$1==k {print $2; exit}'
}

# --- Claude parser ---

assert_eq "claude/typical session_pct" "21" \
  "$(_get_field "$FIX/claude-typical.txt" claude session_pct)"
assert_eq "claude/typical week_all_pct" "37" \
  "$(_get_field "$FIX/claude-typical.txt" claude week_all_pct)"
assert_eq "claude/typical week_sonnet_pct" "30" \
  "$(_get_field "$FIX/claude-typical.txt" claude week_sonnet_pct)"
assert_match "claude/typical session_reset has Toronto tz" "Toronto" \
  "$(_get_field "$FIX/claude-typical.txt" claude session_reset)"

assert_eq "claude/near-limit session_pct" "94" \
  "$(_get_field "$FIX/claude-near-limit.txt" claude session_pct)"
assert_eq "claude/near-limit week_all_pct" "81" \
  "$(_get_field "$FIX/claude-near-limit.txt" claude week_all_pct)"

# --- Codex parser ---

assert_eq "codex/typical fivehour_left" "89" \
  "$(_get_field "$FIX/codex-typical.txt" codex fivehour_left)"
assert_eq "codex/typical weekly_left" "65" \
  "$(_get_field "$FIX/codex-typical.txt" codex weekly_left)"
assert_eq "codex/typical fivehour_reset" "06:54" \
  "$(_get_field "$FIX/codex-typical.txt" codex fivehour_reset)"
assert_eq "codex/typical weekly_reset" "20:29 on 5 May" \
  "$(_get_field "$FIX/codex-typical.txt" codex weekly_reset)"

assert_eq "codex/low fivehour_left" "5" \
  "$(_get_field "$FIX/codex-low.txt" codex fivehour_left)"
assert_eq "codex/low weekly_left" "35" \
  "$(_get_field "$FIX/codex-low.txt" codex weekly_left)"

# --- Real-output fixtures (captured during development) ---

if [ -f "$FIX/claude-usage-real.txt" ]; then
  out="$(parse_claude_usage < "$FIX/claude-usage-real.txt")"
  assert_match "claude/real has session_pct" "^session_pct=[0-9]+$" "$out"
  assert_match "claude/real has session_reset" "Resets" "$out"
fi

if [ -f "$FIX/codex-status-real.txt" ]; then
  out="$(parse_codex_status < "$FIX/codex-status-real.txt")"
  assert_match "codex/real has fivehour_left" "^fivehour_left=[0-9]+$" "$out"
  assert_match "codex/real has weekly_left" "^weekly_left=[0-9]+$" "$out"
fi

# --- Empty / malformed input handling ---

assert_eq "claude/empty input emits nothing" "" \
  "$(parse_claude_usage < /dev/null)"
assert_eq "codex/empty input emits nothing" "" \
  "$(parse_codex_status < /dev/null)"

assert_eq "claude/garbage input emits nothing" "" \
  "$(echo 'garbage random text no markers' | parse_claude_usage)"
assert_eq "codex/garbage input emits nothing" "" \
  "$(echo 'garbage random text no markers' | parse_codex_status)"

_summary
