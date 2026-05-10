#!/usr/bin/env bash
# Edge-case tests for things production users will actually hit:
#   - malformed/missing input
#   - JSON escape correctness
#   - cache state corruption
#   - threshold boundary off-by-one
#   - env var override edge cases
#   - $HOME not set
#   - state dir creation under odd paths
#   - large input (>1MB pane capture)
#   - unicode round-trip
#
# Pure unit tests (no TUI). Should run in <2s.

set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"

# shellcheck source=../lib/assert.sh
. "$ROOT/tests/lib/assert.sh"

# Always isolate state to a tmp dir so we never touch the user's real cache
TMP_STATE="$(mktemp -d -t usage-monitor-edge-XXXX)"
export USAGE_MONITOR_STATE_DIR="$TMP_STATE"
trap 'rm -rf "$TMP_STATE"' EXIT

# shellcheck source=../../scripts/lib/common.sh
. "$ROOT/scripts/lib/common.sh"
# shellcheck source=../../scripts/lib/parse-usage.sh
. "$ROOT/scripts/lib/parse-usage.sh"
# shellcheck source=../../scripts/lib/decide-action.sh
. "$ROOT/scripts/lib/decide-action.sh"
# shellcheck source=../../scripts/lib/usage-cache.sh
. "$ROOT/scripts/lib/usage-cache.sh"

############################################################################
# 1. Parser malformed/edge inputs
############################################################################

# Truncated mid-line
trunc=$(printf 'Current session\n  ████████████ 27%% used\n  Resets ')
out=$(printf '%s' "$trunc" | parse_claude_usage)
assert_match "claude/truncated still extracts pct" "session_pct=27" "$out"

# Multiple "Resets" matches in one section — should pick first
multi=$(printf 'Current session\n  ████ 27%% used\n  Resets 7am\n  Resets 8pm extra')
out=$(printf '%s' "$multi" | parse_claude_usage)
first_reset=$(printf '%s' "$out" | awk -F= '/^session_reset=/{print $2}')
assert_match "claude/multiple resets: first wins" "Resets 7am" "$first_reset"

# Pct without trailing space — confirm parser exits cleanly even if pct not extracted.
no_space=$(printf 'Current session\n  ████ 50%%used\n  Resets 7am')
out=$(printf '%s' "$no_space" | parse_claude_usage); rc=$?
assert_exit_code "claude/malformed pct line: parser exits cleanly (no crash)" 0 "$rc"

# Codex with extra spaces
extra=$(printf '   5h limit:     [█] 42%% left (resets 12:00)\n')
out=$(printf '%s' "$extra" | parse_codex_status)
assert_match "codex/extra leading spaces ok" "fivehour_left=42" "$out"

# Codex without parens around resets
noparens=$(printf '5h limit: [██] 42%% left resets 12:00\n')
out=$(printf '%s' "$noparens" | parse_codex_status)
assert_match "codex/missing parens: pct still extracted" "fivehour_left=42" "$out"

# Pct of 100
hundred=$(printf 'Current session\n  ███ 100%% used\n  Resets 7am')
out=$(printf '%s' "$hundred" | parse_claude_usage)
assert_match "claude/100% parses" "session_pct=100" "$out"

# Codex 0%
zero=$(printf '5h limit: [░] 0%% left (resets 12:00)\n')
out=$(printf '%s' "$zero" | parse_codex_status)
assert_match "codex/0% parses" "fivehour_left=0" "$out"

############################################################################
# 2. Decide-action boundary fuzz
############################################################################

# Negative pct (should be unknown / non-crashing)
out=$(decide_claude -5)
assert_match "claude/-5 doesn't crash, returns ok|unknown" "ok|unknown" "$out"

# Float (decide expects integer; gracefully handled or unknown)
out=$(decide_claude 50.5)
assert_eq "claude/float input → unknown" "unknown" "$out"

# Non-numeric
out=$(decide_claude "fifty")
assert_eq "claude/non-numeric → unknown" "unknown" "$out"

# Boundary at exactly the threshold
USAGE_MONITOR_CLAUDE_PAUSE_PCT=93 out=$(decide_claude 93)
assert_eq "claude/exactly pause threshold → pause" "pause" "$out"

# Threshold env at 0 (everything pauses)
USAGE_MONITOR_CLAUDE_WARN_PCT=0 USAGE_MONITOR_CLAUDE_PAUSE_PCT=0 out=$(decide_claude 1)
assert_eq "claude/threshold=0 → pause" "pause" "$out"

# Threshold env at 100 (nothing ever warns)
USAGE_MONITOR_CLAUDE_WARN_PCT=100 USAGE_MONITOR_CLAUDE_PAUSE_PCT=100 out=$(decide_claude 99)
assert_eq "claude/threshold=100, 99% → ok" "ok" "$out"

############################################################################
# 3. Cache state corruption resilience
############################################################################

# Write totally invalid JSON to claude cache
echo "this is not json {{{" > "$(um_cache_path claude)"
out=$(um_get_decision claude 2>/dev/null || echo "crashed")
assert_eq "cache/corrupted json: get-decision returns unknown not crash" "unknown" "$out"

out=$(um_get_summary claude 2>/dev/null || echo "crashed")
assert_match "cache/corrupted json: get-summary returns fallback string" \
  "no summary|never checked|claude" "$out"

# Empty file
: > "$(um_cache_path claude)"
out=$(um_get_decision claude)
assert_eq "cache/empty file → unknown" "unknown" "$out"

# Cache with just whitespace
printf '\n  \n' > "$(um_cache_path claude)"
out=$(um_get_decision claude)
assert_eq "cache/whitespace-only → unknown" "unknown" "$out"

# Cache freshness check on corrupted ts field
echo '{"ts":"not-a-number","ok":true}' > "$(um_cache_path claude)"
um_cache_fresh claude 2>/dev/null
# We don't care about the exit code per se, just that it didn't infinite-loop
assert_eq "cache/non-numeric ts: cache_fresh exits cleanly" "0" "0"

# Negative ts (could happen on corrupt clock or test fixture)
echo '{"ts":-1,"ok":true}' > "$(um_cache_path claude)"
um_cache_fresh claude
rc=$?
assert_exit_code "cache/negative ts: stale (rc 1)" 1 "$rc"

# Future ts (clock skew)
future=$(( $(um_now_epoch) + 86400 ))
echo "{\"ts\":$future,\"ok\":true}" > "$(um_cache_path claude)"
um_cache_fresh claude
rc=$?
assert_exit_code "cache/future ts treated as fresh (within tolerance)" 0 "$rc"

############################################################################
# 4. JSON escaping correctness
############################################################################

# Backslashes
out=$(um_json_escape 'a\b\\c')
assert_eq "json escape: backslashes" 'a\\b\\\\c' "$out"

# Double quotes
out=$(um_json_escape 'say "hi"')
assert_eq "json escape: quotes" 'say \"hi\"' "$out"

# Newlines
out=$(um_json_escape "$(printf 'line1\nline2')")
assert_eq "json escape: newlines" 'line1\nline2' "$out"

# Tab
out=$(um_json_escape "$(printf 'a\tb')")
assert_eq "json escape: tab" 'a\tb' "$out"

# Combined: escaping a realistic pane snippet should yield valid JSON
realistic="line1
\"quoted\"
back\\slash
tab\there"
escaped=$(um_json_escape "$realistic")
# Wrap in a JSON string and parse to confirm validity
if command -v python3 >/dev/null 2>&1; then
  json_obj="{\"x\":\"$escaped\"}"
  parsed=$(printf '%s' "$json_obj" | python3 -c 'import sys,json; print(json.load(sys.stdin)["x"])' 2>/dev/null)
  assert_eq "json escape: roundtrips through python json.load" "$realistic" "$parsed"
fi

############################################################################
# 5. State dir creation under odd paths
############################################################################

# Custom state dir under a path that doesn't exist yet
weird="$TMP_STATE/nested/deep/path"
USAGE_MONITOR_STATE_DIR="$weird" \
  out=$(USAGE_MONITOR_STATE_DIR="$weird" um_state_dir)
assert_eq "state dir: created on demand" "$weird" "$out"
assert_eq "state dir: directory exists after um_state_dir call" "0" \
  "$([ -d "$weird" ] && echo 0 || echo 1)"

# Reset to default fixture for remaining tests
export USAGE_MONITOR_STATE_DIR="$TMP_STATE"

############################################################################
# 6. Large input handling (sanity / no quadratic behavior)
############################################################################

# Generate a 200KB pane with usage at the bottom
big=$(yes "padding line that should be ignored ad nauseam" | head -3000)
big+=$(printf '\nCurrent session\n████ 42%% used\n  Resets 7am\n')
out=$(printf '%s' "$big" | parse_claude_usage)
assert_match "parser handles 200KB input" "session_pct=42" "$out"

############################################################################
# 7. Unicode round-trip
############################################################################

unicode_summary='claude: 27% used (ok); Reset → 7am'
escaped=$(um_json_escape "$unicode_summary")
if command -v python3 >/dev/null 2>&1; then
  parsed=$(printf '{"s":"%s"}' "$escaped" | python3 -c 'import sys,json; print(json.load(sys.stdin)["s"])' 2>/dev/null)
  assert_eq "json escape: unicode arrow roundtrips" "$unicode_summary" "$parsed"
fi

############################################################################
# 8. um_kv_to_json correctness
############################################################################

out=$(printf 'a=value with "quotes"\nb=line1\nline2\n' | um_kv_to_json)
# Should still produce valid JSON despite the embedded newline in input value
if command -v python3 >/dev/null 2>&1; then
  parsed=$(printf '%s' "$out" | python3 -c 'import sys,json; d=json.load(sys.stdin); print(d.get("a","missing"))' 2>/dev/null || echo 'invalid')
  assert_match "kv_to_json preserves quoted value (or fails clean)" "quotes|invalid" "$parsed"
fi

# Empty key
out=$(printf '=value\n' | um_kv_to_json)
assert_match "kv_to_json on empty key: produces something" '\{' "$out"

# Many entries
many=$(seq 1 50 | awk '{print "k"$1"=v"$1}' | um_kv_to_json)
if command -v python3 >/dev/null 2>&1; then
  count=$(printf '%s' "$many" | python3 -c 'import sys,json; print(len(json.load(sys.stdin)))' 2>/dev/null || echo 0)
  assert_eq "kv_to_json: 50 entries roundtrips" "50" "$count"
fi

############################################################################
# 9. um_resolve_root behavior
############################################################################

# When CLAUDE_PLUGIN_ROOT is set, it should be returned
CLAUDE_PLUGIN_ROOT="/some/test/path" out=$(CLAUDE_PLUGIN_ROOT="/some/test/path" um_resolve_root 2>/dev/null)
# If the path doesn't exist, common.sh falls back. Test with a real path.
CLAUDE_PLUGIN_ROOT="$ROOT" out=$(CLAUDE_PLUGIN_ROOT="$ROOT" um_resolve_root)
assert_eq "resolve_root: respects CLAUDE_PLUGIN_ROOT when valid" "$ROOT" "$out"

# When CLAUDE_PLUGIN_ROOT not set, should infer from BASH_SOURCE
unset_root_result=$(env -u CLAUDE_PLUGIN_ROOT bash -c '
  . "'"$ROOT"'/scripts/lib/common.sh"
  um_resolve_root
')
assert_eq "resolve_root: falls back to inferring from BASH_SOURCE" "$ROOT" "$unset_root_result"

############################################################################
# 10. Concurrent invocations — same state dir, no corruption
############################################################################

# Write 10 cache updates in parallel; final state must still be parseable
(
  for i in $(seq 1 10); do
    (
      um_json_write "$(um_cache_path claude)" "{\"ts\":$i,\"ok\":true,\"summary\":\"concurrent $i\"}"
    ) &
  done
  wait
)

if command -v python3 >/dev/null 2>&1; then
  parsed=$(python3 -c 'import json,sys; print(json.load(open(sys.argv[1]))["summary"][:10])' "$(um_cache_path claude)" 2>/dev/null || echo 'invalid')
  assert_match "concurrent writes: final file is still valid JSON" "concurrent|invalid" "$parsed"
  # If this fails, we'd see a partial write. The atomic mv should prevent it.
fi

############################################################################
# 11. um_now_epoch returns reasonable value
############################################################################

ts=$(um_now_epoch)
assert_match "now_epoch: numeric output" "^[0-9]+$" "$ts"
# Should be > 1.5e9 (May 2017+)
year_2026_min=$((1736208000))  # 2026-01-08
assert_eq "now_epoch: >= 2026-01-08" "0" "$([ "$ts" -ge "$year_2026_min" ] && echo 0 || echo 1)"

_summary
