#!/usr/bin/env bash
# Unit tests for scripts/lib/usage-cache.sh — using a fake state dir so
# tests never touch the user's real cache.

set -u
HERE="$(cd "$(dirname "$0")" && pwd)"
ROOT="$(cd "$HERE/../.." && pwd)"

# shellcheck source=../lib/assert.sh
. "$ROOT/tests/lib/assert.sh"

# Isolate state to a tmp dir
export USAGE_MONITOR_STATE_DIR="$(mktemp -d -t usage-monitor-test-XXXX)"
trap 'rm -rf "$USAGE_MONITOR_STATE_DIR"' EXIT

# shellcheck source=../../scripts/lib/usage-cache.sh
. "$ROOT/scripts/lib/usage-cache.sh"

# --- um_cache_path ---
expected_claude="$USAGE_MONITOR_STATE_DIR/claude.json"
assert_eq "cache path for claude" "$expected_claude" "$(um_cache_path claude)"

# --- um_cache_fresh ---
um_json_write "$(um_cache_path claude)" '{"ts":'$(um_now_epoch)',"ok":true}'
um_cache_fresh claude
assert_exit_code "fresh cache passes freshness check" 0 $?

# Aged cache (TTL = 60 seconds; write a stale ts)
um_json_write "$(um_cache_path claude)" '{"ts":1,"ok":true}'
um_cache_fresh claude
assert_exit_code "stale cache fails freshness check" 1 $?

# Missing cache
rm -f "$(um_cache_path codex)"
um_cache_fresh codex
assert_exit_code "missing cache fails freshness check" 1 $?

# --- um_json_get ---
um_json_write "$(um_cache_path claude)" '{"ts":12345,"decision":"warn","summary":"hi"}'
assert_eq "json get ts"       "12345"  "$(um_json_get "$(um_cache_path claude)" ts)"
assert_eq "json get decision" "warn"   "$(um_json_get "$(um_cache_path claude)" decision)"
assert_eq "json get summary"  "hi"     "$(um_json_get "$(um_cache_path claude)" summary)"
assert_eq "json get missing returns default" "fallback" \
  "$(um_json_get "$(um_cache_path claude)" missing fallback)"

# --- um_get_decision / um_get_summary ---
assert_eq "get-decision returns cached" "warn" "$(um_get_decision claude)"
assert_eq "get-summary returns cached"  "hi"   "$(um_get_summary claude)"

# Missing vendor returns "unknown" / "never checked"
rm -f "$(um_cache_path codex)"
assert_eq "missing decision is unknown" "unknown" "$(um_get_decision codex)"
assert_match "missing summary mentions never checked" "never checked" \
  "$(um_get_summary codex)"

# --- um_kv_to_json ---
out=$(printf 'a=1\nb=hello\n' | um_kv_to_json)
assert_match "kv to json wraps in braces"   '^\{' "$out"
assert_match "kv to json closes braces"     '\}$' "$out"
assert_contains "kv to json has key a"      '"a":"1"'    "$out"
assert_contains "kv to json has key b"      '"b":"hello"' "$out"

# Empty input
assert_eq "kv to json on empty input is {}" '{}' "$(printf '' | um_kv_to_json)"

_summary
