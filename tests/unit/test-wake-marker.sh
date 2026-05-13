#!/usr/bin/env bash
# Unit tests for the wake-marker mechanism in usage-cache.sh.
#
# Design: when a tool is blocked on pause, the hook writes
# $state_dir/wake-<vendor>.until containing the reset epoch. On every hook
# fire, um_check_wake_markers checks each .until file; if its epoch <= now,
# it invalidates that vendor's cache, removes the marker, and emits a
# "vendor X reset" notice on stdout.

set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"

# shellcheck source=../lib/assert.sh
. "$ROOT/tests/lib/assert.sh"

export USAGE_MONITOR_STATE_DIR="$(mktemp -d -t um-wake-test-XXXX)"
export TMP_CODEX_HOME="$(mktemp -d -t um-wake-codex-XXXX)"
export CODEX_HOME="$TMP_CODEX_HOME"
trap 'rm -rf "$USAGE_MONITOR_STATE_DIR" "$TMP_CODEX_HOME"' EXIT

# shellcheck source=../../scripts/lib/usage-cache.sh
. "$ROOT/scripts/lib/usage-cache.sh"

# --- um_write_wake_marker: write a wake marker for a vendor ---

now=$(date +%s)
future=$((now + 3600))
past=$((now - 10))

um_write_wake_marker claude "$future"
[ -f "$USAGE_MONITOR_STATE_DIR/wake-claude.until" ] \
  && _pass "wake-marker file created for claude" \
  || _fail "wake-marker file missing" "expected $USAGE_MONITOR_STATE_DIR/wake-claude.until"

contents=$(cat "$USAGE_MONITOR_STATE_DIR/wake-claude.until" 2>/dev/null)
assert_eq "wake-marker contents = future epoch" "$future" "$contents"

# Overwrite with a different epoch
um_write_wake_marker claude "$past"
assert_eq "wake-marker overwrite works" "$past" \
  "$(cat "$USAGE_MONITOR_STATE_DIR/wake-claude.until")"

# Multi-vendor independence
um_write_wake_marker codex "$future"
[ -f "$USAGE_MONITOR_STATE_DIR/wake-codex.until" ] \
  && _pass "wake-marker for codex independent of claude" \
  || _fail "codex marker missing" "ls $USAGE_MONITOR_STATE_DIR"

# --- um_check_wake_markers: future epochs do nothing, past epochs fire ---

# Reset to clean state
rm -f "$USAGE_MONITOR_STATE_DIR/wake-claude.until" \
      "$USAGE_MONITOR_STATE_DIR/wake-codex.until"

# No markers: function should be silent + return 0
out=$(um_check_wake_markers 2>&1)
rc=$?
assert_exit_code "no markers: rc 0" 0 "$rc"
assert_eq "no markers: silent output" "" "$out"

# Future marker: ignored
um_write_wake_marker codex "$future"
out=$(um_check_wake_markers 2>&1)
rc=$?
assert_exit_code "future marker: rc 0" 0 "$rc"
assert_eq "future marker: silent" "" "$out"
[ -f "$USAGE_MONITOR_STATE_DIR/wake-codex.until" ] \
  && _pass "future marker preserved" \
  || _fail "future marker should still exist"

# Past marker: triggers
um_write_wake_marker codex "$past"
out=$(um_check_wake_markers 2>&1)
rc=$?
assert_exit_code "past marker: rc 0" 0 "$rc"
assert_contains "past marker: notice mentions codex reset" "codex" "$out"
assert_contains "past marker: notice mentions reset/retry" "reset" "$out"
[ ! -f "$USAGE_MONITOR_STATE_DIR/wake-codex.until" ] \
  && _pass "past marker removed after firing" \
  || _fail "past marker should be deleted after firing"

# --- Cache invalidation side effect ---

# Pre-seed a fresh codex.json (ts = now), then fire a past wake marker.
# After firing, the cache file should reflect "needs refresh" — either
# removed or with ts=0 / source=wake-trigger / decision=unknown.

cat > "$USAGE_MONITOR_STATE_DIR/codex.json" <<EOF
{"ts":$now,"ok":true,"source":"jsonl","fields":{"fivehour_left":"0"},"decision":"pause","summary":"codex: 0% left (pause)"}
EOF

um_write_wake_marker codex "$past"
um_check_wake_markers >/dev/null 2>&1

# Verify cache was marked stale (ts=0 OR removed OR source=wake-trigger)
if [ -f "$USAGE_MONITOR_STATE_DIR/codex.json" ]; then
  ts=$(jq -r '.ts' "$USAGE_MONITOR_STATE_DIR/codex.json" 2>/dev/null)
  src=$(jq -r '.source' "$USAGE_MONITOR_STATE_DIR/codex.json" 2>/dev/null)
  if [ "$ts" = "0" ] || [ "$src" = "wake-trigger" ]; then
    _pass "cache invalidated after wake (ts=$ts source=$src)"
  else
    _fail "cache should be invalidated" "ts=$ts source=$src"
  fi
else
  _pass "cache removed after wake"
fi

# --- Multi-vendor: claude reset shouldn't clobber codex marker (and vv) ---

rm -f "$USAGE_MONITOR_STATE_DIR/wake-claude.until" \
      "$USAGE_MONITOR_STATE_DIR/wake-codex.until"
um_write_wake_marker claude "$past"
um_write_wake_marker codex "$future"

out=$(um_check_wake_markers 2>&1)
assert_contains "multi-vendor: claude (past) fires" "claude" "$out"
[ ! -f "$USAGE_MONITOR_STATE_DIR/wake-claude.until" ] \
  && _pass "multi-vendor: claude marker removed" \
  || _fail "claude marker should be removed"
[ -f "$USAGE_MONITOR_STATE_DIR/wake-codex.until" ] \
  && _pass "multi-vendor: codex (future) marker preserved" \
  || _fail "codex future marker should still exist"
if echo "$out" | grep -q codex; then
  _fail "future codex marker mentioned in output" "out: $out"
else
  _pass "future codex marker NOT mentioned"
fi

# --- Garbage in marker file: graceful ignore ---

rm -f "$USAGE_MONITOR_STATE_DIR/wake-claude.until" \
      "$USAGE_MONITOR_STATE_DIR/wake-codex.until"

echo "not-a-number" > "$USAGE_MONITOR_STATE_DIR/wake-claude.until"
out=$(um_check_wake_markers 2>&1)
rc=$?
assert_exit_code "garbage marker: rc 0 (no crash)" 0 "$rc"
# Garbage should NOT fire (treated as future / unknown) AND should be cleaned
# up so a corrupted file doesn't haunt every hook fire forever.
# Implementation choice: garbage = remove the file silently.
[ ! -f "$USAGE_MONITOR_STATE_DIR/wake-claude.until" ] \
  && _pass "garbage marker cleaned up" \
  || _fail "garbage marker should be removed"

# Empty marker file: same handling
: > "$USAGE_MONITOR_STATE_DIR/wake-codex.until"
out=$(um_check_wake_markers 2>&1)
assert_exit_code "empty marker: rc 0" 0 "$?"
[ ! -f "$USAGE_MONITOR_STATE_DIR/wake-codex.until" ] \
  && _pass "empty marker cleaned up" \
  || _fail "empty marker should be removed"

_summary
