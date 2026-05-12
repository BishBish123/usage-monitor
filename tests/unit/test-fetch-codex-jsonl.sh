#!/usr/bin/env bash
# Unit tests for scripts/lib/fetch-codex-jsonl.sh — the tier-1 fast-path that
# tails the most-recent rollout-*.jsonl for the rate_limits payload that codex
# writes on every assistant turn. ~10ms vs ~400ms for the RPC path.

set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"
SCRIPT="$ROOT/scripts/lib/fetch-codex-jsonl.sh"

# shellcheck source=../lib/assert.sh
. "$ROOT/tests/lib/assert.sh"

TMP="$(mktemp -d -t um-fcj-XXXX)"
trap 'rm -rf "$TMP"' EXIT

# Helper: write a synthetic rollout file with a token_count event_msg holding
# the given rate_limits.
#   $1 = output path
#   $2 = primary used_percent (number)
#   $3 = secondary used_percent (number, "null" to omit)
#   $4 = primary resets_at epoch
#   $5 = secondary resets_at epoch
_write_rollout() {
  local path="$1" pri="$2" sec="$3" pri_rt="$4" sec_rt="$5"
  mkdir -p "$(dirname "$path")"
  # Add some non-rate_limits lines first so the tail-search has to skip them.
  cat > "$path" <<EOF
{"timestamp":"2026-05-11T02:35:00.000Z","type":"session_meta","payload":{"id":"x"}}
{"timestamp":"2026-05-11T02:35:01.000Z","type":"event_msg","payload":{"type":"agent_message","message":"hi"}}
EOF
  if [ "$sec" = "null" ]; then
    cat >> "$path" <<EOF
{"timestamp":"2026-05-11T02:35:18.000Z","type":"event_msg","payload":{"type":"token_count","rate_limits":{"limit_id":"codex","limit_name":null,"primary":{"used_percent":$pri,"window_minutes":300,"resets_at":$pri_rt},"secondary":null,"credits":null,"plan_type":"plus","rate_limit_reached_type":null}}}
EOF
  else
    cat >> "$path" <<EOF
{"timestamp":"2026-05-11T02:35:18.000Z","type":"event_msg","payload":{"type":"token_count","rate_limits":{"limit_id":"codex","limit_name":null,"primary":{"used_percent":$pri,"window_minutes":300,"resets_at":$pri_rt},"secondary":{"used_percent":$sec,"window_minutes":10080,"resets_at":$sec_rt},"credits":null,"plan_type":"plus","rate_limit_reached_type":null}}}
EOF
  fi
  # Trailing line that does NOT contain rate_limits — verifies tail-search picks
  # the most recent rate_limits line, not just the last line.
  cat >> "$path" <<EOF
{"timestamp":"2026-05-11T02:35:19.000Z","type":"event_msg","payload":{"type":"agent_message","message":"bye"}}
EOF
}

############################################################################
# 1. Happy path: fresh rollout with primary + secondary
############################################################################

CODEX_HOME="$TMP/codex_home_1"
_write_rollout "$CODEX_HOME/sessions/2026/05/10/rollout-2026-05-10T22-30-00-aaa.jsonl" 25 40 1778391999 1778642642

out=$(CODEX_HOME="$CODEX_HOME" bash "$SCRIPT" 2>/dev/null); rc=$?
assert_exit_code "happy: exit 0" 0 "$rc"
assert_match "happy: fivehour_left=75 (100-25)" "fivehour_left=75" "$out"
assert_match "happy: weekly_left=60 (100-40)"   "weekly_left=60"   "$out"
assert_match "happy: fivehour_reset HH:MM"      "fivehour_reset=[0-9]{2}:[0-9]{2}" "$out"
assert_match "happy: weekly_reset HH:MM on D Mon" "weekly_reset=[0-9]{2}:[0-9]{2} on [0-9]+ [A-Za-z]+" "$out"

############################################################################
# 2. Picks the NEWEST rollout file across multiple date dirs
############################################################################

CODEX_HOME="$TMP/codex_home_2"
# Old file (March)
_write_rollout "$CODEX_HOME/sessions/2026/03/15/rollout-old.jsonl" 90 90 1700000000 1700100000
# Newer file (May) — this should be picked
_write_rollout "$CODEX_HOME/sessions/2026/05/10/rollout-new.jsonl" 5 10 1778391999 1778642642
# Touch the new file so its mtime is fresh (within stale window)
touch "$CODEX_HOME/sessions/2026/05/10/rollout-new.jsonl"
# Make the old file actually older
touch -t 202603151200 "$CODEX_HOME/sessions/2026/03/15/rollout-old.jsonl" 2>/dev/null || true

out=$(CODEX_HOME="$CODEX_HOME" bash "$SCRIPT" 2>/dev/null); rc=$?
assert_exit_code "newest: exit 0" 0 "$rc"
assert_match "newest: picks fresh file (left=95, not 10)" "fivehour_left=95" "$out"

############################################################################
# 3. No rollout files at all → exit 2 (caller falls through to RPC)
############################################################################

CODEX_HOME="$TMP/codex_home_empty"
mkdir -p "$CODEX_HOME/sessions"
out=$(CODEX_HOME="$CODEX_HOME" bash "$SCRIPT" 2>/dev/null); rc=$?
assert_exit_code "no rollouts: exit 2" 2 "$rc"

############################################################################
# 4. Codex home dir does not exist at all → exit 2
############################################################################

CODEX_HOME="$TMP/does_not_exist"
out=$(CODEX_HOME="$CODEX_HOME" bash "$SCRIPT" 2>/dev/null); rc=$?
assert_exit_code "no codex home: exit 2" 2 "$rc"

############################################################################
# 5. Rollout file is too stale (>MAX_STALE) → exit 2
############################################################################

CODEX_HOME="$TMP/codex_home_stale"
_write_rollout "$CODEX_HOME/sessions/2026/05/10/rollout-stale.jsonl" 50 60 1778391999 1778642642
# Force mtime to be 1 hour old
touch -t 202012010000 "$CODEX_HOME/sessions/2026/05/10/rollout-stale.jsonl"

out=$(USAGE_MONITOR_CODEX_JSONL_MAX_STALE=600 CODEX_HOME="$CODEX_HOME" bash "$SCRIPT" 2>/dev/null); rc=$?
assert_exit_code "stale: exit 2" 2 "$rc"

############################################################################
# 6. Rollout file with no rate_limits line at all → exit 2
############################################################################

CODEX_HOME="$TMP/codex_home_no_rl"
mkdir -p "$CODEX_HOME/sessions/2026/05/10"
cat > "$CODEX_HOME/sessions/2026/05/10/rollout-bare.jsonl" <<EOF
{"timestamp":"2026-05-11T02:35:00.000Z","type":"session_meta","payload":{"id":"x"}}
{"timestamp":"2026-05-11T02:35:01.000Z","type":"event_msg","payload":{"type":"agent_message","message":"hi"}}
EOF
out=$(CODEX_HOME="$CODEX_HOME" bash "$SCRIPT" 2>/dev/null); rc=$?
assert_exit_code "no rate_limits in file: exit 2" 2 "$rc"

############################################################################
# 7. Rollout file with rate_limits but secondary=null → still emits primary
############################################################################

CODEX_HOME="$TMP/codex_home_no_sec"
_write_rollout "$CODEX_HOME/sessions/2026/05/10/rollout-pri.jsonl" 40 null 1778391999 0

out=$(CODEX_HOME="$CODEX_HOME" bash "$SCRIPT" 2>/dev/null); rc=$?
assert_exit_code "no secondary: exit 0" 0 "$rc"
assert_match "no secondary: fivehour_left=60 emitted" "fivehour_left=60" "$out"
if echo "$out" | grep -q '^weekly_'; then
  _fail "no secondary: omits weekly_*" "got: $(echo "$out" | grep '^weekly_')"
else
  _pass "no secondary: omits weekly_*"
fi

############################################################################
# 8. Multi-rate_limits in one file: picks the LAST (most recent) one
############################################################################

CODEX_HOME="$TMP/codex_home_multi"
mkdir -p "$CODEX_HOME/sessions/2026/05/10"
F="$CODEX_HOME/sessions/2026/05/10/rollout-multi.jsonl"
# Write a sequence: 10%, 20%, 30%. Tail-search should pick 30% (the newest).
cat > "$F" <<EOF
{"timestamp":"2026-05-11T02:35:00.000Z","type":"event_msg","payload":{"type":"token_count","rate_limits":{"limit_id":"codex","primary":{"used_percent":10,"window_minutes":300,"resets_at":1778391999},"secondary":null}}}
{"timestamp":"2026-05-11T02:35:10.000Z","type":"event_msg","payload":{"type":"token_count","rate_limits":{"limit_id":"codex","primary":{"used_percent":20,"window_minutes":300,"resets_at":1778391999},"secondary":null}}}
{"timestamp":"2026-05-11T02:35:20.000Z","type":"event_msg","payload":{"type":"token_count","rate_limits":{"limit_id":"codex","primary":{"used_percent":30,"window_minutes":300,"resets_at":1778391999},"secondary":null}}}
EOF
out=$(CODEX_HOME="$CODEX_HOME" bash "$SCRIPT" 2>/dev/null); rc=$?
assert_exit_code "multi rate_limits: exit 0" 0 "$rc"
assert_match "multi: picks newest (left=70 from 30% used)" "fivehour_left=70" "$out"

############################################################################
# 9. Stale check disabled (max_stale=0) → uses any file regardless of age
############################################################################

CODEX_HOME="$TMP/codex_home_stale_disabled"
_write_rollout "$CODEX_HOME/sessions/2026/05/10/rollout-old.jsonl" 50 60 1778391999 1778642642
touch -t 202012010000 "$CODEX_HOME/sessions/2026/05/10/rollout-old.jsonl"

out=$(USAGE_MONITOR_CODEX_JSONL_MAX_STALE=0 CODEX_HOME="$CODEX_HOME" bash "$SCRIPT" 2>/dev/null); rc=$?
assert_exit_code "stale disabled: exit 0 even on old file" 0 "$rc"
assert_match "stale disabled: fivehour_left=50" "fivehour_left=50" "$out"

############################################################################
# 10. UM_FETCH_RAW_OUT side-channel writes the rate_limits JSON to disk
############################################################################

CODEX_HOME="$TMP/codex_home_raw"
_write_rollout "$CODEX_HOME/sessions/2026/05/10/rollout-raw.jsonl" 25 40 1778391999 1778642642

raw_out="$TMP/codex-raw.json"
CODEX_HOME="$CODEX_HOME" UM_FETCH_RAW_OUT="$raw_out" bash "$SCRIPT" >/dev/null 2>&1
if [ -s "$raw_out" ] && grep -q "rate_limits\|primary" "$raw_out"; then
  _pass "raw side-channel: wrote payload to disk"
else
  _fail "raw side-channel: no payload written" "$(ls -la "$raw_out" 2>&1; cat "$raw_out" 2>&1)"
fi

############################################################################
# 11. used_percent edge cases (0 and 100)
############################################################################

CODEX_HOME="$TMP/codex_home_edges"
_write_rollout "$CODEX_HOME/sessions/2026/05/10/rollout-edges.jsonl" 0 100 1778391999 1778642642
out=$(CODEX_HOME="$CODEX_HOME" bash "$SCRIPT" 2>/dev/null); rc=$?
assert_exit_code "edges: exit 0" 0 "$rc"
assert_match "edges: 0 used → 100 left" "fivehour_left=100" "$out"
assert_match "edges: 100 used → 0 left" "weekly_left=0" "$out"

############################################################################
# 12. Float used_percent (e.g. 81.0) handled correctly
############################################################################

CODEX_HOME="$TMP/codex_home_float"
mkdir -p "$CODEX_HOME/sessions/2026/05/10"
F="$CODEX_HOME/sessions/2026/05/10/rollout-float.jsonl"
cat > "$F" <<EOF
{"timestamp":"2026-05-11T02:35:00.000Z","type":"event_msg","payload":{"type":"token_count","rate_limits":{"limit_id":"codex","primary":{"used_percent":81.0,"window_minutes":300,"resets_at":1778391999},"secondary":{"used_percent":63.5,"window_minutes":10080,"resets_at":1778642642}}}}
EOF
out=$(CODEX_HOME="$CODEX_HOME" bash "$SCRIPT" 2>/dev/null); rc=$?
assert_exit_code "float pct: exit 0" 0 "$rc"
assert_match "float: 81.0 used → 19 left" "fivehour_left=19" "$out"
# 63.5 rounds to 64 used → 36 left
assert_match "float: 63.5 used → 36 left" "weekly_left=36" "$out"

_summary
