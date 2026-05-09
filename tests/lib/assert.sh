#!/usr/bin/env bash
# Tiny zero-dep test framework. Sourced by individual test scripts.
# Tracks counts in env vars (use _summary at the end of each test file).

UM_TEST_PASS_COUNT=${UM_TEST_PASS_COUNT:-0}
UM_TEST_FAIL_COUNT=${UM_TEST_FAIL_COUNT:-0}
UM_TEST_SKIP_COUNT=${UM_TEST_SKIP_COUNT:-0}

# ANSI-free; tests run in CI logs. Keep output greppable.
_pass() {
  UM_TEST_PASS_COUNT=$((UM_TEST_PASS_COUNT+1))
  printf 'ok %d - %s\n' "$((UM_TEST_PASS_COUNT+UM_TEST_FAIL_COUNT+UM_TEST_SKIP_COUNT))" "$1"
}
_fail() {
  UM_TEST_FAIL_COUNT=$((UM_TEST_FAIL_COUNT+1))
  printf 'not ok %d - %s\n' "$((UM_TEST_PASS_COUNT+UM_TEST_FAIL_COUNT+UM_TEST_SKIP_COUNT))" "$1"
  if [ -n "${2:-}" ]; then
    printf '  ---\n  %s\n  ---\n' "$2"
  fi
}
_skip() {
  UM_TEST_SKIP_COUNT=$((UM_TEST_SKIP_COUNT+1))
  printf 'ok %d # SKIP %s\n' "$((UM_TEST_PASS_COUNT+UM_TEST_FAIL_COUNT+UM_TEST_SKIP_COUNT))" "$1"
}

assert_eq() {
  local label="$1" expected="$2" actual="$3"
  if [ "$expected" = "$actual" ]; then
    _pass "$label"
  else
    _fail "$label" "expected: '$expected'\n  actual:   '$actual'"
  fi
}

assert_match() {
  local label="$1" pattern="$2" actual="$3"
  if echo "$actual" | grep -qE "$pattern"; then
    _pass "$label"
  else
    _fail "$label" "pattern: '$pattern'\n  actual:  '$actual'"
  fi
}

assert_contains() {
  local label="$1" needle="$2" haystack="$3"
  if echo "$haystack" | grep -qF "$needle"; then
    _pass "$label"
  else
    _fail "$label" "needle: '$needle'\n  haystack: '$haystack'"
  fi
}

assert_exit_code() {
  local label="$1" expected="$2" actual="$3"
  if [ "$expected" = "$actual" ]; then
    _pass "$label"
  else
    _fail "$label" "expected exit $expected, got $actual"
  fi
}

_summary() {
  local total=$((UM_TEST_PASS_COUNT+UM_TEST_FAIL_COUNT+UM_TEST_SKIP_COUNT))
  printf '\n1..%d\n' "$total"
  printf '# pass=%d fail=%d skip=%d\n' "$UM_TEST_PASS_COUNT" "$UM_TEST_FAIL_COUNT" "$UM_TEST_SKIP_COUNT"
  if [ "$UM_TEST_FAIL_COUNT" -gt 0 ]; then
    return 1
  fi
}
